(ns ec.dbsp)

;; ============================================================================
;; ec.dbsp — Incremental Z-Set Views & Zero-VDOM Reactive DOM Patches
;; ============================================================================

(defn zset-add [z k weight]
  (let [nv (+ (get z k 0) weight)]
    (if (= nv 0) (dissoc z k) (assoc z k nv))))

(defn init-group-sum
  "Build an initial joined group-sum view from `rows` (`[row-id join-key val]`)
   and `key->group` map."
  [rows key->group]
  (let [totals (reduce (fn [acc [_ k v]]
                         (let [g (get key->group k)]
                           (if (nil? g)
                             acc
                             (assoc acc g (+ (get acc g 0) v)))))
                       {}
                       rows)]
    {:key->group key->group :totals totals}))

(defn step-delta
  "Apply one Z-Set delta `{:key k :val v :weight (+1|-1)}` in O(1),
   returning `{:state next-state :group g :total new-total :patch hiccup-patch}`."
  [state delta render-fn]
  (let [g (get (:key->group state) (:key delta))
        old-t (get (:totals state) g 0)
        new-t (+ old-t (* (:val delta) (:weight delta)))
        next-st (assoc-in state [:totals g] new-t)]
    {:state next-st
     :group g
     :total new-t
     :patch (when render-fn (render-fn g new-t))}))
