(ns datom.subscription-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.repair :as r] [datom.replica.attributes :as a]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.replica.apply :as log]))

(def p (a/causal-plan "team" {:owner :register :calendar :register :hours :counter}))
(def q (g/plan p "counts" :owner :calendar))
(def feed (sub/plan q "inbox" ["busy" "free"]))
(def root (store/fresh-path ".subscription"))
(defn open [suffix schema] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn write! [c nonce ops]
  (:id (a/accept! c p (a/prepare (d/db c) p nonce ops))))
(defn update! [c v] (g/advance! c v q 8 16384 nil))

(assert (= feed (sub/plan q "inbox" ["free" "busy"])))
(doseq [groups [[] [1] ["busy" "busy"] (mapv str (range 257))]]
  (assert (= :invalid-subscription (refused #(sub/plan q "inbox" groups)))))

(let [x (open "x" r/schema) y (open "y" r/schema)
      v (open "v" g/schema) w (open "w" g/schema)
      out (open "out" sub/schema)
      owner (log/handoff! out "inbox" 0 nil "east")
      east (write! x "task" [["one" :owner :put "Ada"] ["Ada" :calendar :put "busy"]])
      west (write! y "other" [["two" :owner :put "Bo"] ["Bo" :calendar :put "free"]])
      via ["east" 1] serve (r/serve x p "east" 1)
      pull (fn [] (r/round! y p (fn [_ _] serve) "east" 1 8 16384))
      switch (fn [token] (sub/advance! out token feed y w [] via))]
  (try
    (update! x v) (update! y w)
    (let [[cursor token]
          (try
            (assert (= :writer-fenced (refused #(switch nil))))
            (assert (= 1 (sub/advance! out owner feed x v [east] nil)))
            (let [head (sub/next-change! out feed nil)
                  cursor (:cursor head)
                  next (log/handoff! out "inbox" 1 owner "west")]
              (assert (= {"busy" 1} (:changes head)))
              (assert (= :writer-fenced (refused #(switch owner))))
              ;; Same local position, entirely different contents.
              (assert (= :unverified-cut (refused #(sub/ready! out next feed y w [] via))))
              (assert (= :unverified-cut (refused #(switch next))))
              (assert (= :diverged (refused #(sub/advance! out next feed y w [] nil))))
              (assert (= :behind (refused #(sub/advance! out next feed y w [east] via))))
              ;; The remote page extends beyond the saved cut. A worker
              ;; just through the first receipt can still switch safely.
              (write! x "later" [["one" :hours :add 1]])
              (assert (zero? (:pending (pull))))
              (assert (= :behind (refused #(switch next))))
              (g/advance! y w q 1 16384 nil)
              (assert (= :unverified-cut (refused #(sub/advance! out next feed y w [] ["east" 2]))))
              (assert (nil? (sub/next-change! out feed cursor)))
              (assert (= 1 (sub/ready! out next feed y w [] via)))
              (with-redefs [a/entry (fn [& _] (throw (ex-info "Unexpected full event read" {})))]
                (assert (= 2 (switch next))))
              (assert (= {"free" 1} (:changes (sub/next-change! out feed cursor))))
              (disk/checkpoint! (:store out))
              [cursor next])
            (finally (d/close! out)))
          reopened (open "out" sub/schema)
          publish (fn [] (sub/advance! reopened token feed y w [east west] via))]
      (try
        ;; Retry after losing the reply and both in-memory positions.
        (assert (= 2 (publish)))
        (assert (= cursor (:cursor (sub/next-change! reopened feed nil))))
        (assert (= :diverged (refused #(sub/next-change! reopened feed (assoc cursor :prefix "bad")))))
        (assert (= :wrong-subscription
                   (refused #(sub/next-change! reopened (sub/plan q "inbox" ["free"]) nil))))
        (let [second-page (sub/next-change! reopened feed cursor)]
          (assert (= {"free" 1} (:changes second-page)))
          (assert (nil? (sub/next-change! reopened feed (:cursor second-page))))
          (write! y "noise" [["one" :hours :add 1]])
          (update! y w)
          (assert (= 3 (publish)))
          (let [quiet (sub/next-change! reopened feed (:cursor second-page))]
            (assert (= {} (:changes quiet)))
            ;; Coalesce two input changes in one complete sampled cut.
            (write! y "move" [["Ada" :calendar :put "free"]])
            (update! y w)
            (write! y "third" [["three" :owner :put "Ada"]])
            (update! y w)
            (assert (= 4 (publish)))
            (let [last-page (sub/next-change! reopened feed (:cursor quiet))]
              (assert (= {"busy" -1 "free" 2} (:changes last-page)))
              (assert (= 4 (publish)))
              (assert (nil? (sub/next-change! reopened feed (:cursor last-page))))
              (assert (= {"busy" 0 "free" 3}
                         (reduce (fn [totals page] (merge-with + totals (:changes page)))
                                 {} [(sub/next-change! reopened feed nil) second-page quiet last-page])
                         (:counts (g/read! w q ["free" "busy"] 5)))))))
        (finally (d/close! reopened))))
    (finally
      (doseq [c [x y v w]] (d/close! c))
      (doseq [suffix ["x" "y" "v" "w" "out"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root suffix ext))))))
;; A publisher can lose its token while sampling the grouped worker.
;; The check in the actual output transaction must reject that publisher.
(let [src (open "race-source" r/schema) v (open "race-view" g/schema) out (open "race-output" sub/schema)
      old (log/handoff! out "inbox" 0 nil "old")
      read-view g/read! next (atom nil)]
  (try
    (write! src "a" [["1" :owner :put "Ada"] ["Ada" :calendar :put "free"]])
    (update! src v)
    (with-redefs [g/read! (fn [view query groups floor]
                            (let [result (read-view view query groups floor)]
                              (reset! next (log/handoff! out "inbox" 0 old "new"))
                              result))]
      (assert (= :writer-fenced (refused #(sub/advance! out old feed src v [] nil)))))
    (assert (nil? (sub/next-change! out feed nil)))
    (assert (= 1 (sub/advance! out @next feed src v [] nil)))
    (assert (= {"free" 1} (:changes (sub/next-change! out feed nil))))
    (let [ready (sub/ready! out @next feed src v [] nil)]
      (assert (= 1 ready))
      (write! src "b" [["Ada" :calendar :put "busy"]])
      (update! src v)
      (assert (= 2 (sub/advance! out @next feed src v [] nil)))
      (assert (= :position-changed (refused #(log/handoff! out "inbox" ready @next "late"))))
      (assert (= 2 (sub/ready! out @next feed src v [] nil))))
    (finally
      (doseq [c [src v out]] (d/close! c))
      (doseq [name ["race-source" "race-view" "race-output"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
