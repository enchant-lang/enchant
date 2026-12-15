(ns datom.indexed-counter-test
  (:require [datom.store :as store] [datom.store.durable :as disk]
            [datom.conn :as conn] [datom.tx :as tx] [datom.schema :as schema] [datom.index :as index]
            [datom.codec.key :as format] [datom.codec.value :as codec]
            [ec.data.durable :as wal]))

(def layout (schema/install-all (schema/empty-schema)
              [{:db/ident :person/age :db/valueType :db.type/long :db/index true}
               {:db/ident :person/manager :db/valueType :db.type/ref :db/index true}
               {:db/ident :person/peer :db/valueType :db.type/ref}]))
(def facts [[11 :db/doc "one" 901 true]
            [11 :person/age -3 901 true]
            [11 :person/manager 22 901 true]
            [12 :person/peer 11 901 true]
            [11 :person/manager 22 902 false]
            [11 :person/manager 33 902 true]
            [13 :db/doc "another" 902 true]])
(def side [[:put "m" {:basis 902}] [:delete "z"]])
(def ordered (reduce (fn [ops d] (into ops (index/put-ops layout d))) [] facts))
(defn encoded [op]
  (if (= :put (first op)) [:put (second op) (codec/encode-slot (get op 2))] op))
(def path (store/fresh-path ".indexed"))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))

;; Compare both encoder choices against the individual key builders.
(assert (= [2 3 4 4 4 4 2] (mapv #(count (index/put-ops layout %)) facts)))
(assert (= ordered (index/index-ops layout facts identity)))
(let [calls (atom 0)
      encode (fn [d] (swap! calls inc) (codec/encode-slot d))]
  (assert (= (mapv encoded ordered) (index/index-ops layout facts encode)))
  (assert (= (count facts) @calls)))

(try
  (let [s (disk/open path {:layout :paged-ranges})
        commit wal/commit!
        seen (atom [])
        counter ["sequence" nil 902]
        expect (mapv encoded (conj (into (conj ordered [:put format/KEY format/CURRENT]) side)
                                   [:put "sequence" 902]))]
    (try
      (with-redefs [wal/commit! (fn [h ops sync? guard]
                                 (swap! seen conj [ops sync? guard])
                                 (commit h ops sync? guard))]
        (assert (= :reserved-index-format-key
                   (refusal #(index/write-datoms s layout facts [[:delete format/KEY]] counter))))
        ;; All three metadata keys have a valid UTF-8 spelling and
        ;; an unequal raw-buffer spelling. Both occupy one physical key.
        (doseq [[key kind] [[format/KEY :reserved-index-format-key]
                            [conn/ENTITY-COUNTER-KEY :reserved-counter-key]
                            [conn/TX-COUNTER-KEY :reserved-counter-key]]
                k [key (ec.data.bytes/part key 0 2)]
                op [[:put k 5] (list :delete k) (tuple :put k 2)]
                guard [nil counter]]
          (assert (= kind (refusal #(index/write-datoms s layout facts [op] guard)))))
        (doseq [[_ k _] (index/put-ops layout (nth facts 2))
                op [[:delete k] [:put k "changed"]]]
          (assert (= :reserved-index-key
                     (refusal #(index/write-datoms s layout facts [op] counter)))))
        (doseq [k [format/KEY (ec.data.bytes/part format/KEY 0 2)
                   conn/ENTITY-COUNTER-KEY (second (first ordered))]]
          (assert (contains? #{:reserved-index-key :reserved-index-format-key :reserved-counter-key}
                    (refusal #(index/write-datoms s layout facts [] [k nil 1])))))
        (assert (= :invalid-store-key
                   (refusal #(index/write-datoms s layout facts [[:delete [0 107]]] counter))))
        (assert (empty? @seen))
        (assert (empty? (store/-range s nil nil)))
        (index/write-datoms s layout facts side counter)
        (assert (= [[expect true ["sequence" nil]]] @seen))
        ;; A later invalid side op must not publish an earlier encoded
        ;; projection or advance the existing guarded counter.
        (doseq [guard [nil ["sequence" 902 903]]]
          (let [ops [[:put "m" :overwritten] (tuple :delete (ec.data.bytes/part format/KEY 0 2))]]
            (assert (= :reserved-index-format-key
                       (refusal #(index/write-datoms s layout facts ops guard))))))
        (let [builds (atom 0) prepare format/checked-extra-ops]
          (with-redefs [format/checked-extra-ops (fn [ops encode]
                                                  (swap! builds inc)
                                                  (prepare ops encode))]
            (assert (= :counter-changed (refusal #(index/write-datoms s layout facts side counter))))
            (assert (zero? @builds))))
        (assert (= 1 (count @seen))))
      (finally (disk/close! s))))
  (let [s (disk/open path {:layout :paged-ranges})]
    (try
      (doseq [[_ key d] ordered] (assert (= d (store/-get s key))))
      (assert (= format/CURRENT (store/-get s format/KEY)))
      (assert (= 902 (store/-get s "sequence")))
      (assert (= {:basis 902} (store/-get s "m")))
      (finally (disk/close! s))))
  (finally (ec.io.files/rm-rf path)))

;; Preserve operation order even when forms mix scalar and many-valued vectors.
(let [sch (schema/install layout {:db/ident :tags :db/valueType :db.type/long
                                  :db/cardinality :db.cardinality/many})
      forms [{:db/id 9 :tags [1 2 1]} [:db/retract 9 :tags 1]
             {:db/id 9 :tags []} {:db/id 10 :tags [3 4]}
             {:db/id 11 :single [5 6]}]]
  (assert (= [[:db/add 9 :tags 1] [:db/add 9 :tags 2] [:db/add 9 :tags 1]
              [:db/retract 9 :tags 1] [:db/add 10 :tags 3] [:db/add 10 :tags 4]
              [:db/add 11 :single [5 6]]]
             (tx/expand sch forms)))
  (assert (= [] (tx/expand sch []))))

;; Ordinary transactions use the same covering slots without allocating a
;; counter or changing who supplies the durability barrier.
(let [path (store/fresh-path ".ordinary")
      expected (mapv encoded (into (conj ordered [:put format/KEY format/CURRENT]) side))
      calls (atom []) writes (atom []) slot codec/encode-slot commit wal/commit!]
  (try
    (let [s (disk/open path {:layout :paged-ranges})]
      (try
        (with-redefs [codec/encode-slot (fn [v] (swap! calls conj v) (slot v))
                      wal/commit! (fn [h ops sync? guard]
                                    (swap! writes conj [ops sync? guard])
                                    (commit h ops sync? guard))]
          (index/write-datoms s layout facts side))
        (assert (= [[expected false nil]] @writes))
        (assert (= facts (filterv #(contains? (set facts) %) @calls)))
        (assert (= (+ 2 (count facts)) (count @calls)))
        (store/sync! s)
        (finally (disk/close! s))))
    (let [s (disk/open path {:layout :paged-ranges})]
      (try
        (doseq [[_ key d] ordered] (assert (= d (store/-get s key))))
        (assert (= {:basis 902} (store/-get s "m")))
        (assert (nil? (store/-get s "sequence")))
        (finally (disk/close! s))))
    (finally (ec.io.files/rm-rf path))))
