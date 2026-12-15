(ns datom.subscription-window-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.transfer :as t] [dev.verify.model :as model]))

(def root (store/fresh-path ".window"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn clean! [suffix]
  (doseq [ext ["" ".blobs"]] (ec.io.files/rm-rf (str root suffix ext))))
(def p (a/causal-plan "schedule" {:owner :register :status :register}))
(def q (g/plan p "by-status" :owner :status))
(def feed (sub/plan q "feed" ["free" "busy"]))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn enroll! [out] (log/handoff! out "feed" 0 nil "import"))
(defn exchange! [serve read!]
  (let [path (str root ".sock") [status listener] (ec.io.net/listen-unix path :line)]
    (assert (= :ok status))
    (try
      (let [job (Task/async (fn [] (serve listener)))
            reply (attempt #(read! path))]
        (assert (= :sent (Task/await job 15000)))
        reply)
      (finally (ec.io.net/close listener) (ec.io.files/rm-rf path)))))

;; Compare every reader position with an uninterrupted reference log
;; for every retained suffix, including an empty tail.
(defn suffix! [out cursors base]
  (let [mirror (open "suffix" sub/schema) token (enroll! mirror)
        cursor (nth cursors base) tip (last cursors)]
    (try
      (sub/seed! mirror token feed cursor (when cursor (sub/snapshot! out feed base)) 4)
      (assert (= tip (sub/accept-page! mirror token feed (sub/page! out feed base 4))))
      (doseq [i (range 5)]
        (let [after (nth cursors i)
              read! (fn [c] (sub/confirmed-changes! c feed after tip 4))]
          (if (< i base)
            (do
              (assert (= :resnapshot-required (attempt #(read! mirror))))
              (assert (= :resnapshot-required (attempt #(sub/page! mirror feed i 1)))))
            (do
              (assert (= (read! out) (read! mirror)))
              (assert (= (sub/page! out feed i 4) (sub/page! mirror feed i 4)))
              (when (pos? i)
                (assert (= (sub/snapshot! out feed i) (sub/snapshot! mirror feed i))))))))
      true
      (finally (d/close! mirror) (clean! "suffix")))))

(let [src (open "events" a/schema) view (open "view" g/schema)
      out (open "original" sub/schema) owner (enroll! out)
      lagging (open "lagging" sub/schema) old (enroll! lagging)]
  (try
    (doseq [[id edits] [["one" [["task" :owner :put "Ada"] ["Ada" :status :put "free"]]]
                        ["two" [["next" :owner :put "Ada"]]]
                        ["three" [["Ada" :status :put "busy"]]]
                        ["four" [["last" :owner :put "Ada"]]]]]
      (a/accept! src p (a/prepare (d/db src) p id edits))
      (g/advance! src view q 8 16384 nil)
      (sub/advance! out owner feed src view [] nil))
    (let [cursors (reduce (fn [xs _] (conj xs (:cursor (sub/next-change! out feed (peek xs)))))
                          [nil] (range 4))
          [_ first-row base third tip] cursors
          snapshot (sub/snapshot! out feed 2)
          proof (model/forall (model/gen-elements [0 1 2 3 4]) #(suffix! out cursors %) {})
          mirror (open "new" sub/schema) token (enroll! mirror)
          seed! (fn [data] (sub/seed! mirror token feed base data 1))]
      (try
        (assert (= :proven-bounded (:modality proof)))
        (assert (= 5 (:tried proof)))
        (assert (= :invalid-limit (attempt #(sub/seed! mirror token feed nil nil 0))))
        (assert (= :invalid-snapshot (attempt #(seed! (assoc snapshot :secret 1)))))
        (assert (= :invalid-row (attempt #(seed! (assoc-in snapshot [:row 2] [1 1])))))
        (assert (= :diverged (attempt #(seed! (assoc snapshot :position 3)))))
        (assert (= :diverged (attempt #(sub/seed! mirror token feed third snapshot 1))))
        (assert (= :not-empty (attempt #(sub/seed! out owner feed base snapshot 1))))
        (assert (= 0 (log/position (d/db mirror) "feed")))
        ;; The transaction happened but no durable receipt reached the caller.
        (let [sync store/sync!]
          (with-redefs [store/sync! (fn [s]
                                      (sync s)
                                      (throw (ex-info "Lost receipt" {:kind :interrupted})))]
            (assert (= :interrupted (attempt #(seed! snapshot))))))
        (assert (= base (sub/mirror-cursor! mirror token feed)))
        (let [basis (d/basis-t (d/db mirror))]
          (assert (= base (exchange! #(t/serve-snapshot! out feed %)
                                     #(t/pull-snapshot! mirror token feed base % 1))))
          (assert (= basis (d/basis-t (d/db mirror)))))
        (assert (= :not-empty (attempt #(sub/seed! mirror token feed base snapshot 2))))
        (assert (= :window-full (attempt #(sub/accept-page! mirror token feed (sub/page! out feed 2 2)))))
        (assert (= base (sub/mirror-cursor! mirror token feed)))
        (assert (= third (sub/accept-page! mirror token feed (sub/page! out feed 2 1))))
        (assert (= :resnapshot-required
                   (exchange! #(t/serve-subscription! mirror feed %)
                              #(t/pull-subscription! lagging old feed % 4))))
        (let [reset! (fn [cursor]
                       (exchange! #(t/serve-ack! mirror token feed %)
                                  #(t/confirmed-replacement! mirror feed cursor "import" 1 %)))]
          (assert (= {:cursor third :counts {"busy" 2 "free" 0}} (reset! first-row)))
          (assert (= :diverged (reset! (assoc base :prefix "bad")))))
        (assert (= :mirror-behind
                   (exchange! #(t/serve-ack! mirror token feed %)
                              #(t/confirmed-replacement! out feed tip "import" 1 %))))
        (disk/checkpoint! (:store mirror))
        (finally (d/close! mirror)))
      (let [restored (open "new" sub/schema)]
        (try
          (assert (= third (sub/mirror-cursor! restored token feed)))
          (assert (= :resnapshot-required (attempt #(sub/next-change! restored feed nil))))
          (assert (= :window-full (attempt #(sub/advance! restored token feed src view [] nil))))
          (let [new-owner (log/handoff! restored "feed" 3 token "publisher")]
            (assert (= :writer-fenced (attempt #(sub/seed! restored token feed base snapshot 1))))
            (assert (= :window-full (attempt #(sub/advance! restored new-owner feed src view [] nil))))
            (assert (= third (sub/mirror-cursor! restored new-owner feed))))
          (finally (d/close! restored)))))
    (finally
      (doseq [c [src view out lagging]] (d/close! c))
      (doseq [name ["events" "view" "original" "lagging" "new"]] (clean! name)))))
