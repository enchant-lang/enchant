(ns ec.datom.writer-contention-test
  (:require [datom :as d] [datom.store.durable :as disk] [datom.store.ec :as legacy]
            [datom.offline.native :as audit]))

;; Make every caller ready before releasing the gate. Retry loops that
;; execute callbacks more than once would duplicate the side effects here.
(defn race [n f]
  (let [gate (atom false) ready (atom 0)
        tasks (mapv (fn [i]
                      (Task/async (fn []
                                    (swap! ready inc)
                                    (loop [tries 0]
                                      (when (and (not @gate) (< tries 5000))
                                        (ec.system.process/sleep 1)
                                        (recur (inc tries))))
                                    (assert @gate)
                                    (f i)))) (range n))]
    (loop [tries 0]
      (when (and (< @ready n) (< tries 5000))
        (ec.system.process/sleep 1)
        (recur (inc tries))))
    (reset! gate true)
    (assert (= n @ready))
    (mapv #(Task/await % 30000) tasks)))

(let [name (keyword (str "agent-" (ec.sys/unique-id)))
      create (fn [_] (Agent/start (fn [] 0) {:name name}))
      starts (race 8 create)
      wins (filterv #(= :ok (elem % 0)) starts)
      pid (elem (first wins) 1) calls (atom 0)]
  (try
    (assert (= 1 (count wins)))
    (let [results (race 16
                    (fn [i]
                      (Agent/get_and_update (if (even? i) pid name)
                        (fn [x] (swap! calls inc) (ec.system.process/sleep 2) (tuple x (inc x))))))]
      (assert (= 16 @calls (Agent/get pid identity)))
      (assert (= (set (range 16)) (set results))))
    (assert (try (Agent/update pid (fn [_] (throw (ex-info "abort" {})))) false (catch _ true)))
    (assert (= 16 (Agent/get name identity)))
    (finally (Agent/stop name))))

(def schema [{:db/ident :user/key :db/valueType :db.type/long :db/unique :db.unique/identity}
             {:db/ident :user/version :db/valueType :db.type/long}])

(doseq [[open checkpoint audit] [[legacy/open legacy/checkpoint! audit/check-store-ec!]
                               [disk/open disk/checkpoint! audit/check-durable!]
                               [#(disk/open % {:layout :paged-ranges}) disk/checkpoint! audit/check-durable!]
                               [#(disk/open % {:layout :ranges}) disk/checkpoint! audit/check-durable!]]]
  (let [p (str (ec.sys/tmp-dir) "/writers-" (ec.sys/pid) "-" (ec.sys/unique-id))
        st (open p) a (d/connect-with st schema) b (d/connect-with st schema)
        before (d/db a) q '[:find ?e ?v :where [?e :user/key ?v]]]
    (try
      (let [reports (race 16 (fn [i]
                               (d/transact! (if (even? i) a b)
                                 [{:db/id -1 :user/key (mod i 4) :user/version (- 0 i)}])))
            txs (mapv :tx reports)
            rows (d/q q (d/db b))]
        (assert (= 16 (count (set txs))))
        (assert (= (apply max txs) (d/basis-t (d/db a)) (d/basis-t (d/db b))))
        (assert (= 4 (count rows) (count (set (map #(get (:tempids %) -1) reports)))))
        (assert (empty? (d/q q before)))
        (checkpoint st)
        (audit st)
        (d/close! a)
        (let [c (d/connect-with (open p) schema)]
          (try
            (assert (= rows (d/q q (d/db c))))
            (doseq [[e v] rows] (assert (= e (d/lookup-ref (d/db c) [:user/key v]))))
            (audit (:store c))
            (finally (d/close! c)))))
      (finally (d/close! a) (ec.io.files/rm-rf p) (ec.io.files/rm-rf (str p ".blobs"))))))
