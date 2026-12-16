(ns datom.count-product-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.index.derived :as derived] [datom.query.live :as live] [dev.verify.model :as model]))

(def schema (into live/schema
              [{:db/ident :desk/job :db/valueType :db.type/long :db/index true}
               {:db/ident :desk/slot :db/valueType :db.type/long :db/index true
                :db/cardinality :db.cardinality/many}
               {:db/ident :desk/plain :db/valueType :db.type/long}]))
(def q '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/slot 7]])
(def queries [q
              '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/slot 8]]
              '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/job 8]]
              '[:find (count ?s) :with ?j :where [?j :desk/job 7] [?s :desk/slot 7]]
              '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/job 7]]])
(def excluded
  ['[:find (count ?j) :where [?j :desk/job 7] [?s :desk/slot 7]]
   '[:find (count ?j) :with ?j :where [?j :desk/job 7] [?j :desk/slot 7]]
   '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/slot ?v]]
   '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/slot 7] [(< ?j ?s)]]
   '[:find (count ?j) :with ?s :where [?j :desk/job 7] [?s :desk/plain 7]]])
(def path (store/fresh-path ".count-product"))
(assert (= #{} (live/product-rows [9223372036854775807 0]) (live/product-rows [0 0])))
(assert (= #{[9223372036854775807]} (live/product-rows [1 9223372036854775807])))
(assert (try (live/product-rows [2 4611686018427387904]) false
             (catch e (= :count-overflow (:reason (ex-data e))))))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn proof [before report]
  (let [after (:db-after report)
        agrees? (fn [q]
                  (let [old (live/materialize before q)
                        v (live/advance old report)
                        scan (live/materialize after q)
                        gap (live/catch-up old after)]
                    (and (= :count-product (get-in v [:plan :strategy]))
                         (zero? (:pages v)) (nil? (:groups v))
                         (= (:factors v) (:factors scan) (:factors gap))
                         (= (:rows v) (:rows scan) (:rows gap) (d/q q after)
                            (into (reduce disj (:rows old) (:removed v)) (:added v))))))
        result (model/forall (model/gen-elements queries) agrees? {})]
    (assert (= [:proven-bounded (count queries)] [(:modality result) (:tried result)]))))
(try
  (let [c (open)]
    (try
      (doseq [query excluded]
        (assert (= :indexed-delta (:strategy (live/explain (d/db c) query)))))
      (doseq [ops [[[:db/add 10 :desk/job 7] [:db/add 20 :desk/slot 7] [:db/add 21 :desk/slot 7]]
                   [[:db/add 11 :desk/job 7] [:db/retract 20 :desk/slot 7] [:db/add 21 :desk/slot 8]]
                   [[:db/retract 11 :desk/job 7] [:db/add 11 :desk/job 7] [:db/add 21 :desk/slot 7]]
                   [[:db/add 10 :desk/job 8] [:db/retractEntity 21]]
                   [[:db/retractEntity 11] [:db/add 20 :desk/slot 7]]]]
        (let [before (d/db c) report (d/transact! c ops)] (proof before report)))
      ;; A retraction and assertion for the same eid straddle a physical page.
      (d/load-facts! c (mapv #(vector :db/add % :desk/job 7) (range 100 370)))
      (let [snapshot (d/db c) v (live/materialize snapshot q)]
        (assert (= [270 1] (:factors v)))
        (assert (= 4 (:pages v)))
        (live/save! c "desk" v)
        (assert (zero? (:pages (live/restore (d/db c) "desk" q))))
        (d/transact! c [[:db/retract 223 :desk/job 7]])
        (assert (= [270 1] (:factors (live/materialize snapshot q))))
        (assert (= [269 1] (:factors (live/catch-up v (d/db c)))))
        (assert (try (live/advance v (d/transact! c [[:db/add 20 :desk/plain 1]])) false
                     (catch e (= :rebuild-required (:reason (ex-data e)))))))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (let [v (live/restore (d/db c) "desk" q)]
        (assert (= [269 1] (:factors v)))
        (assert (= 3 (:pages v)))
        (assert (live/verify! v (d/db c))))
      (let [read! (live/reader c 1)]
        (assert (= :build (:method (read! q 0))))
        (d/transact! c [[:db/add 25 :desk/plain 7]])
        (assert (= :reuse (:method (read! q 0))))
        (d/transact! c [[:db/add 25 :desk/slot 7]])
        ;; Four slot assertions at seven and two retractions.
        (assert (= {:method :rescan :rows #{[538]} :visited 6}
                   (select-keys (read! q 0) [:method :rows :visited])))
        (assert (= :reuse (:method (read! q 0)))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))

;; A tracked reader can bridge gaps after a process restart. Compare with
;; ordinary Datalog, including two changes to one entity and a self-product.
(defn tracked []
  (d/connect-with (disk/open path {:layout :paged-ranges})
    (mapv #(assoc % :live/track true) schema)))
(try
  (let [c (tracked)]
    (try
      (d/transact! c [[:db/add 10 :desk/job 7] [:db/add 20 :desk/slot 7]])
      (live/save! c "gap" (live/materialize (d/db c) q))
      (let [before (d/db c)
            report (d/transact! c [[:db/add 10 :desk/job 8] [:db/add 11 :desk/job 7]
                                   [:db/retract 20 :desk/slot 7] [:db/add 21 :desk/slot 7]
                                   [:db/add 21 :desk/slot 8]])]
        (proof before report))
      (d/transact! c [[:db/add 33 :desk/plain 1]])
      (d/transact! c [[:db/add 10 :desk/job 7]])
      (finally (d/close! c))))
  (let [c (tracked)]
    (try
      (let [v (live/restore (d/db c) "gap" q)]
        (assert (= [[2 1] 5 10 0] [(:factors v) (:visited v) (:probes v) (:pages v)]))
        (assert (live/verify! v (d/db c)))
        (d/load-facts! c [[:db/add 100 :desk/job 7]])
        (let [past (d/db c) one (live/catch-up v past)]
          (assert (= [2 [3 1]] [(:probes one) (:factors one)]))
          (d/transact! c [[:db/retract 100 :desk/job 7]])
          (let [historic (live/catch-up v past)]
            (assert (pos? (:pages historic)))
            (assert (= (:rows one) (:rows historic))))
          ;; Collide with the slot for the bulk write, with intervening
          ;; transactions unrelated to either factor.
          (doseq [i (range 30)] (d/transact! c [[:db/add 33 :desk/plain (+ 2 i)]]))
          (d/transact! c [[:db/add 101 :desk/job 7]])
          (let [wrapped (live/catch-up v (d/db c))]
            (assert (pos? (:pages wrapped)))
            (assert (live/verify! wrapped (d/db c)))
            (d/load-facts! c (mapv #(vector :db/add % :desk/job 7) (range 200 234)))
            (d/transact! c [[:db/add 234 :desk/job 7]])
            (let [large (live/catch-up wrapped (d/db c))]
              (assert (= [38 1] (:factors large)))
              (assert (pos? (:pages large)))
              (assert (live/verify! large (d/db c)))))))
      ;; Hints retain entity IDs, so excision must clear these as well.
      (let [t (d/basis-t (d/db c))
            hint #(derived/get-record (:store c) [:datom.recent/v1 :desk/job (mod t 32)])]
        (assert (= [234] (get (hint) 2)))
        (d/excise! c [[:entity 234]])
        (assert (nil? (hint))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
