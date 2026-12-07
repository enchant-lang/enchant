(ns ec.image)

;; ============================================================================
;; ec.image — Bitemporal Living Image (Zero Image Rot), Time-Travel `as-of`,
;; Speculative World Branching & Bidirectional Editable Provenance Lenses
;; ============================================================================

(defn new-image []
  {:tx-log [] :next-tx 1})

(defn transact [img datoms]
  (let [tx-id (:next-tx img)]
    {:tx-id tx-id
     :image (assoc img
                   :tx-log (conj (:tx-log img) {:tx tx-id :datoms datoms})
                   :next-tx (+ tx-id 1))}))

(defn as-of [img max-tx]
  (reduce (fn [world entry]
            (if (<= (:tx entry) max-tx)
              (reduce (fn [w [op e a v]]
                        (if (= op :add)
                          (assoc-in w [e a] v)
                          (update w e (fn [m] (dissoc (or m {}) a)))))
                      world
                      (:datoms entry))
              world))
          {}
          (:tx-log img)))

(defn branch-from [img base-tx]
  {:tx-log (vec (filter (fn [e] (<= (:tx e) base-tx)) (:tx-log img)))
   :next-tx (+ base-tx 1)})

(defn project-editable
  "Project a source entity attribute through `forward-fn` while retaining
   exact provenance `{:e :a :backward :valid?}` for direct UI putback."
  [entity attr forward-fn backward-fn valid-fn]
  {:value (forward-fn (get entity attr))
   :provenance {:e (:db/id entity)
                :a attr
                :backward backward-fn
                :valid? valid-fn}})

(defn putback
  "Convert a user edit to a projected view back into a minimal, invariant-checked Datom tx."
  [projected new-val]
  (let [p (:provenance projected)]
    (if (and (:valid? p) (not ((:valid? p) new-val)))
      {:ok false :error :invariant-violation :value new-val}
      {:ok true
       :tx [[:add (:e p) (:a p) ((:backward p) new-val)]]})))
