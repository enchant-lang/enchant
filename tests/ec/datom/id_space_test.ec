(ns datom.id-space-test
  (:require [dev.verify.model :as model]
            [datom :as d] [datom.conn :as conn] [datom.store :as s]
            [datom.store.durable :as disk]))
(def path (s/fresh-path ".ids"))
(def schema [{:db/ident :thing/key :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :thing/ref :db/valueType :db.type/ref}])
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(def high conn/FIRST-HIGH-ENTITY)
(defn error [f] (try (f) nil (catch e (ex-data e))))
(defn check-pair [db tx]
  (let [x (d/entity db [:thing/key "x"])
        y (d/entity db [:thing/key "y"])
        transaction (d/entity db tx)]
    (assert (= high (:db/id x)))
    (assert (= (inc high) (:db/id y) (:thing/ref x)))
    (assert (nil? (:db/txInstant x)))
    (assert (nil? (:db/txInstant y)))
    (assert (some? (:db/txInstant transaction)))
    (assert (nil? (:thing/key transaction)))))
(try
  (let [c (open) st (:store c)]
    (try
      ;; A two-ID reservation would include the first transaction.
      (s/-put st conn/ENTITY-COUNTER-KEY (- conn/FIRST-TX 2))
      (let [rows [{:db/id -1 :thing/key "x" :thing/ref -2} {:db/id -2 :thing/key "y"}]
            preview (d/with c rows)]
        (assert (= (- conn/FIRST-TX 2) (s/-get st conn/ENTITY-COUNTER-KEY)))
        (check-pair (:db-after preview) (:tx preview))
        (let [r (d/transact! c rows)]
          (assert (= (:tempids preview) (:tempids r)))
          (assert (= (inc high) (s/-get st conn/ENTITY-COUNTER-KEY)))
          (check-pair (d/db c) (:tx r))
          (s/sync! st)))
      (finally (d/close! c))))
  (let [c (open) st (:store c)]
    (try
      (check-pair (d/db c) (d/basis-t (d/db c)))
      (let [r (d/transact! c [{:db/id -1 :thing/key "z"}])]
        (assert (= (+ high 2) (get (:tempids r) -1))))
      (doseq [[key bad reason] [[conn/ENTITY-COUNTER-KEY conn/FIRST-TX :overlapping-id-space]
                               [conn/TX-COUNTER-KEY (dec high) :exhausted]]]
        (let [saved (s/-get st key)]
          (try
            (s/-put st key bad)
            (let [before (s/-range st nil nil)]
              (doseq [f [#(d/load-facts! c [[:db/add 83 :db/doc "no"]])
                         #(d/transact! c [[:db/add -1 :db/doc "no"]])]]
                (let [err (error f)]
                  (assert (= :invalid-store-counter (:kind err)))
                  (assert (= reason (:reason err)))))
              (assert (= before (s/-range st nil nil))))
            (finally (s/-put st key saved)))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))

;; Caller-supplied IDs may intersect a future allocation without ever
;; advancing a counter. Test both pre-existing and same-turn conflicts.
(let [p (s/fresh-path ".claims") c (d/connect-with (disk/open p) []) st (:store c)]
  (try
    (doseq [f [#(d/load-facts! c [[:db/add conn/FIRST-TX :db/doc "wrong"]])
               #(d/transact! c [[:db/add conn/FIRST-TX :db/doc "wrong"]])]]
      (assert (= :reserved-entity-id (:kind (error f)))))
    (assert (= :reserved-entity-id
              (:kind (error #(d/transact! c [[:db/add 1 :db/doc "explicit"]
                                             [:db/add -1 :db/doc "generated"]])))))
    (assert (empty? (d/datoms (d/db c) :eavt 1)))
    (let [reserved (+ 2 conn/FIRST-TX)
          r (d/load-facts! c [[:db/add reserved :db/doc "explicit"]
                              [:db/add :db/current-tx :db/doc "metadata"]
                              [:db/add high :db/doc "prior high"]])]
      (assert (= "metadata" (:db/doc (d/entity (d/db c) (:tx r)))))
      (doseq [f [#(d/load-facts! c [[:db/add 9 :db/doc "wrong"]])
                 #(d/transact! c [[:db/add 9 :db/doc "wrong"]])]]
        (assert (= :occupied-id (:reason (error f)))))
      (assert (nil? (:db/txInstant (d/entity (d/db c) reserved))))
      (s/-put st conn/ENTITY-COUNTER-KEY (dec conn/FIRST-TX))
      (assert (= :occupied-id (:reason (error #(d/transact! c [[:db/add -1 :db/doc "wrong"]])))))
      (assert (= "prior high" (:db/doc (d/entity (d/db c) high)))))
    (finally (d/close! c) (ec.io.files/rm-rf p) (ec.io.files/rm-rf (str p ".blobs")))))

(defn reservation-law [st [prior n]]
  (let [maximum 9223372036854775807
        room-low (- (dec conn/FIRST-TX) prior)
        room-high (- maximum prior)
        overlap (and (>= prior conn/FIRST-TX) (< prior high))
        expected (cond overlap :overlapping-id-space
                       (< room-high n) :exhausted
                       :else (let [start (if (and (< prior conn/FIRST-TX) (< room-low n))
                                            high (inc prior))]
                               (mapv #(+ start %) (range n))))]
    (s/-put st conn/ENTITY-COUNTER-KEY prior)
    (let [actual (try (conn/reserve-entity-ids st n) (catch e (:reason (ex-data e))))
          final (s/-get st conn/ENTITY-COUNTER-KEY)]
      (and (= expected actual)
           (if (keyword? expected) (= prior final)
             (and (= final (peek actual)) (= n (count (set actual)))
                  (every? (fn [id] (and (> id prior) (or (< id conn/FIRST-TX) (>= id high)))) actual)))))))

;; Exhaust the bounded domain through the durable counter callback itself.
(let [p (s/fresh-path ".reservation") st (disk/open p)
      bases [0 999995 999996 999997 999998 999999 conn/FIRST-TX
             (dec high) high (inc high) 9223372036854775803 9223372036854775804
             9223372036854775805 9223372036854775806 9223372036854775807]
      cases (vec (for [base bases n [1 2 3 4]] [base n]))]
  (try
    (let [proof (model/forall (model/gen-elements cases) #(reservation-law st %) {})]
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 60 (:tried proof))))
    (finally (s/close st) (ec.io.files/rm-rf p) (ec.io.files/rm-rf (str p ".blobs")))))
