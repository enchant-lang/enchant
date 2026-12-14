(ns ec.datom.batched-ids-test
  (:require [datom :as d] [datom.store :as store] [datom.conn :as conn]
            [datom.store.durable :as disk] [datom.tx :as tx] [veritas.model :as v]))

(def schema [{:db/ident :sample/key :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :sample/ref :db/valueType :db.type/ref}])
(defn counter [c] (store/-get (:store c) conn/ENTITY-COUNTER-KEY))
(defn probe [c]
  (let [base (counter c)
        tx [{:db/id -5 :sample/key "a" :sample/ref -9}
            {:db/id -7 :sample/key "a"}
            {:db/id -4 :sample/key "b"}]
        ids (:tempids (d/transact! c tx))]
    (assert (= {-5 (+ base 1) -7 (+ base 1) -4 (+ base 2) -9 (+ base 3)} ids))
    (assert (= (+ base 3) (counter c)))
    (let [u (:tempids (d/transact! c [{:db/id -3 :sample/key "b"}
                                      {:db/id -2 :sample/key "new" :sample/ref -3}]))]
      (assert (= {-3 (+ base 2) -2 (+ base 4)} u))
      (assert (= (+ base 4) (counter c))))
    (d/transact! c [{:db/id -1 :sample/key "a"}])
    (assert (= (+ base 4) (counter c)))))

(defn history [c]
  (let [base (counter c)
        law (v/model "Only distinct new identities advance the counter"
              {:state #{} :init (fn [] c)
               :commands {:write {:next (fn [keys xs] (into keys xs))
                                  :run (fn [db xs]
                                         (d/transact! db
                                           (mapv (fn [i] {:db/id (- -1 i) :sample/key (nth xs i)})
                                                 (range (count xs))))
                                         nil)}}
               :invariants {:exact-count (fn [keys db]
                                           (= (+ base (count keys)) (counter db)))}})]
    (assert (:ok (v/replay law [[:write ["x" "y" "x"]] [:write ["y" "x"]]
                                 [:write ["z" "x" "w"]] [:write ["z"]]])))))

(defn check-reservation [c]
  (let [calls (atom [])
        allocate (fn [n] (swap! calls conj n) (range 100 (+ 100 n)))
        ops [[:db/add -1 :sample/key "u"] [:db/add -2 :sample/key "u"]
             [:db/add -3 :sample/ref -4]]
        run (fn [xs] (tx/resolve-tempids-batched (:store c) (d/schema c) xs allocate))
        result (run ops)
        next-id (atom 99)]
    (assert (= {-1 100 -2 100 -3 101 -4 102} (second result)))
    (assert (= result (tx/resolve-tempids (:store c) (d/schema c) ops (fn [] (swap! next-id inc)))))
    (run [[:db/add -1 :sample/key "a"]])
    (run [[:db/add 99 :sample/key "q"]])
    (assert (= [3] @calls))))

(let [p (str (ec.sys/tmp-dir) "/bulk-probe-" (ec.sys/pid) "-" (ec.sys/unique-id))
      c (d/connect-with (disk/open p) schema)]
  (try
    (probe c)
    (check-reservation c)
    (history c)
    (finally
      (d/close! c)
      (ec.io.files/rm-rf p)
      (ec.io.files/rm-rf (str p ".blobs")))))
