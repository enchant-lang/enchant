(ns datom.shared-desk-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log] [datom.replica.repair :as repair]
            [datom.replica.ballot :as b] [datom.replica.routing :as route] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub] [datom.change.dbsp.publication :as pub]
            [datom.change.dbsp.totals :as totals] [dev.verify.model :as model]))

(def root (store/fresh-path ".shared-desk-test"))
(defn open [id schema] (d/connect-with (disk/open (str root "/" id) {:layout :paged-ranges}) schema))
(def p (a/causal-plan "work" {:job :register :slot :register}))
(def q (g/product-plan p "joined" :job :slot))
(def groups ["a" "b"])
(def feed (sub/plan q "counts" groups))
(defn refused [f] (try (f) (catch e (or (:kind (ex-data e)) (:reason (ex-data e))))))
(defn edit! [c nonce ops] (a/accept! c p (a/prepare (d/db c) p nonce ops)))
(defn answer [view] (:counts (g/read! view q groups 0)))
(defn replay [view]
  (loop [cursor nil counts {"a" 0 "b" 0}]
    (if-let [row (g/next-change! view q cursor)]
      (recur (:cursor row) (merge-with + counts (:changes row)))
      counts)))

;; Independent oracle enumerates pairs of visible register values.
(defn oracle [db]
  (let [get-value (fn [id attr] (:value (a/inspect db p id attr)))
        jobs (mapv #(get-value % :job) ["j1" "j2"])
        slots (mapv #(get-value % :slot) ["s1" "s2"])]
    (merge {"a" 0 "b" 0} (frequencies (for [x jobs y slots :when (and x (= x y))] x)))))

(defn schedule [[reverse? page]]
  (let [id (str reverse? "-" page)
        source (open (str id "-source") a/schema)
        view (open (str id "-view") g/schema)
        refresh (fn []
                  (loop []
                    (when (pos? (:pending (g/advance! source view q page 65536 nil))) (recur)))
                  (assert (= (oracle (d/db source)) (answer view) (replay view))))]
    (try
      (edit! source "base" [["j1" :job :put "a"] ["j2" :job :put "a"] ["s1" :slot :put "a"]])
      (refresh)
      ;; Two jobs x one slot becomes one job x two slots. The total
      ;; stays at two. Losing the new factors breaks the next delta.
      (edit! source "swap" [["j2" :job :put nil] ["s2" :slot :put "a"]])
      (refresh)
      (assert (= {"a" 2 "b" 0} (answer view)))
      (let [db (d/db source)
            x (a/prepare db p "x" [["j1" :job :put "b"] ["s2" :slot :put "b"]])
            y (a/prepare db p "y" [["j1" :job :put "a"] ["j2" :job :put "a"]])]
        (doseq [e (if reverse? [y x] [x y])] (a/accept! source p e))
        (assert (= :behind (refused #(g/read-after! source view q groups [(:id x)]))))
        (refresh)
        (assert (= :conflict (:status (a/inspect (d/db source) p "j1" :job))))
        (assert (= {"a" 1 "b" 0} (answer view)))
        (assert (:duplicate (a/accept! source p x)))
        (edit! source "resolved" [["j1" :job :put "b"] ["s1" :slot :put "b"]])
        (refresh)
        (assert (= {"a" 0 "b" 2} (answer view)))
        (assert (= :wrong-query (refused #(g/read! view (g/plan p "joined" :job :slot) groups 0))))
        true)
      (finally (d/close! view) (d/close! source)))))

(defn snapshot [high amounts]
  (let [hash (a/digest [high]) parent (:id feed)
        prefix (a/digest [parent high hash amounts])]
    {:subscription parent :position 1 :parent parent :row [high hash amounts prefix]}))
(defn import! [high amounts]
  (let [s (snapshot high amounts)]
    (sub/replacement feed {:position 1 :prefix (last (:row s))} s)))

(try
  (let [proof (model/forall (model/gen-tuple [(model/gen-bool) (model/gen-elements [1 2 8])]) schedule {})]
    (assert (= [:proven-bounded 6] [(:modality proof) (:tried proof)])))
  ;; A concurrent write while awaiting coverage cannot enter this vote.
  ;; Replaying the first reply cannot authorize the next vote either.
  (let [names ["a1" "a2" "a3"] group (b/window-group "confirmed" names 4)
        voters (mapv #(open % b/schema) names)
        dir (b/directory group (mapv b/local voters names))
        out (open "covered" sub/schema) token (log/handoff! out "counts" 0 nil "host")
        east (open "east" repair/schema) west (open "west" repair/schema)
        view (open "view" g/schema) origin ["east" 1] receiver ["west" 1]
        serve (repair/serve east p "east" 1)
        copy #(repair/round! west p (fn [_ _] serve) "east" 1 1 32768)
        confirm (repair/serve-coverage west p origin receiver)
        publish (fn [fetch] (pub/publish-covered! dir feed out token east view [] nil origin receiver fetch))
        stale (atom nil)]
    (try
      (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
      (edit! east "one" [["job" :job :put "a"] ["slot" :slot :put "a"]])
      (g/advance! east view q 1 32768 nil)
      (copy)
      (publish (fn [request]
                 (reset! stale (confirm request))
                 (edit! east "two" [["second" :job :put "a"]])
                 (g/advance! east view q 1 32768 nil)
                 @stale))
      (assert (= [1 0] (get-in (b/latest! dir "counts" nil) [:page :rows 0 2])))
      (assert (= :unconfirmed (refused #(publish (fn [_] @stale)))))
      (assert (= 1 (:revision (b/latest! dir "counts" nil))))
      (copy)
      (let [routes (open "placement" route/schema)
            home (assoc (route/local east p "east" "one") :repair-source origin)
            config (atom {:epoch 1 :nodes [home (route/remote-copy "west" "one" 1 confirm)]})
            client (route/client routes p "desk" #(deref config) 2)
            attempt #(pub/publish-placed! dir feed out token east view [] nil origin client)]
        (try
          ;; The same failure domain cannot supply both copies.
          (assert (= :insufficient-copies (refused attempt)))
          (let [moving (fn [request]
                         (let [reply (confirm request)]
                           (reset! config {:epoch 3 :nodes [home]})
                           reply))]
            (reset! config {:epoch 2 :nodes [home (route/remote-copy "west" "two" 1 moving)]})
            (assert (= :membership-changed (refused attempt))))
          (assert (= 1 (:revision (b/latest! dir "counts" nil))))
          ;; The source has advanced beyond the view. Confirm the view's
          ;; exact prefix and stop after the first independent copy.
          (edit! east "three" [["third" :job :put "a"]])
          (let [extra (atom 0)]
            (reset! config {:epoch 4 :nodes [home (route/remote-copy "west" "two" 1 confirm)
                                              (route/remote-copy "other" "three" 1 (fn [_] (swap! extra inc)))]})
            (attempt)
            (assert (zero? @extra)))
          (finally (d/close! routes))))
      (assert (= [2 0] (get-in (b/latest! dir "counts" nil) [:page :rows 0 2])))
      (finally (doseq [db (into voters [east west view out])] (d/close! db)))))
  ;; Sixty-four cells per edit. Split equally they support 1024 pairs.
  (let [c (open "full" a/schema) v (open "matches" g/schema)]
    (try
      (edit! c "full" (into [] (mapcat (fn [i] [[(str "j" i) :job :put "a"]
                                               [(str "s" i) :slot :put "a"]])) (range 32)))
      (assert (= 1 (:visited (g/advance! c v q 1 65536 nil))))
      (assert (= {"a" 1024 "b" 0} (answer v) (:counts (import! 1 [1024 0]))))
      (finally (d/close! c) (d/close! v))))
  (assert (= :invalid-row (refused #(import! 1 [1023 2]))))
  (assert (= :invalid-row (refused #(import! 100000000 [9223372036854775807 9223372036854775807]))))
  (assert (= :invalid-totals (refused #(totals/ordered-counts (totals/start groups) [[1 "a" -1]] :cpu))))
  ;; Exercise the private transport with synthetic, correctly chained
  ;; counts. Never expand a nine-quintillion change into device lanes.
  (let [names ["n1" "n2" "n3"] group (b/window-group "wide" names 2)
        voters (mapv #(open % b/schema) names)
        dir (b/directory group (mapv b/local voters names))
        out (open "out" sub/schema) token (log/handoff! out "counts" 0 nil "host")
        decide (fn [prior parent high total]
                 (let [hash (a/digest [high]) amounts [total 0] i (inc (get prior :revision 0))
                       row [high hash amounts (a/digest [parent high hash amounts])]]
                   (b/decide! dir "counts" prior
                     {:group (:id group) :publication :counts.v1 :revision i
                      :page {:subscription (:id feed) :parent parent :after (dec i) :rows [row]}})))]
    (try
      (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
      (let [first-vote (decide nil (:id feed) 99999999 9000000000000000000)]
        ;; Remove one of three billion slots with three billion jobs.
        (decide first-vote (get-in first-vote [:page :rows 0 3]) 100000000 8999999997000000000)
        (pub/follow! dir feed out token 2)
        (let [v (pub/materialize! dir feed out token nil 1 :auto)
              end (pub/materialize! dir feed out token v 1 :cpu)]
          (assert (= 9000000000000000000 (get-in v [:counts "a"])))
          (assert (= {"a" 8999999997000000000 "b" 0} (:counts end)))
          (assert (= end (pub/materialize! dir feed out token nil 2 :auto)))
          (assert (= :invalid-totals (refused #(pub/materialize! dir feed out token nil 2 :gpu))))))
      (finally (doseq [db (conj voters out)] (d/close! db)))))
  (finally (ec.io.files/rm-rf root)))
