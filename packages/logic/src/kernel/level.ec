(ns logic.kernel.level)

;; A small universe can occur many times in an instantiated signature.
;; Charge each output occurrence, including the full replacement at its
;; insertion depth. Universe arguments belong to the caller, so never
;; substitute into them a second time.
(defn- visit [remaining us u depth]
  (when (or (> depth 256) (neg? (swap! remaining dec)))
    (throw (ex-info "Universe expansion limit"
                    {:reason :universe-budget :phase :generated-level :depth depth})))
  (if (= :zero u) u
    (do
      (when-not (and (vector? u) (= (count u) (if (contains? #{:param :succ} (first u)) 2 3)))
        (throw "Malformed universe"))
      (let [[op a b] u child (inc depth)]
        (case op
          :param
          (do
            (when-not (and (vector? a) (seq a)
                           (every? #(or (string? %) (and (int? %) (<= 0 %))) a))
              (throw "Malformed universe parameter"))
            (if us
              (let [value (or (get us a) (throw (ex-info "Unbound universe"
                                                          {:reason :unbound-universe :level u})))]
                (if (= value :zero) value
                  (do (swap! remaining inc)
                      (visit remaining nil value depth))))
              u))
          :succ (let [x (visit remaining us a child)] (if us [:succ x] u))
          (do
            (when-not (contains? #{:max :imax} op) (throw "Unknown universe"))
            (let [x (visit remaining us a child) y (visit remaining us b child)]
              (if us [op x y] u))))))))

(defn specializer [us]
  (let [remaining (atom 50000) bindings (or us {})]
    (fn [u] (visit remaining bindings u 1))))

(defn substitute [us u] ((specializer us) u))

(defn validate! [u] (visit (atom 50000) nil u 1))

;; On a fixed branch a level is max(c, u+i, v+j, ...). An unrestricted
;; parameter ranges from zero. On its positive branch write it as 1+u,
;; where the residual u is again an arbitrary natural number.
(defn- dominated? [lhs rhs]
  (every? (fn [[k i]]
            (<= i (if (= k :constant) (apply max (vals rhs)) (get rhs k -1))))
          lhs))

(defn- offsets [u assignments]
  (if (= u :zero) {:constant 0}
    (let [[op a b] u]
      (case op
        :param (case (get assignments a)
                 :zero {:constant 0}
                 :positive {a 1}
                 {a 0})
        :succ (let [child (offsets a assignments)]
                (if (:split child) child
                  (into {} (map (fn [[k i]] [k (inc i)]) child))))
        (let [right (offsets b assignments)]
          (if (or (:split right) (and (= :imax op) (= right {:constant 0})))
            right
            (let [left (offsets a assignments)]
              (cond
                (:split left) left
                ;; imax is ordinary max when its right operand is
                ;; positive. Otherwise only its zero case can differ.
                (and (= :imax op) (every? zero? (vals right)))
                ;; A nonzero right operand dominates one as well as
                ;; every summand of right. The zero branch returns zero.
                (if (dominated? left (assoc right :constant 1)) right
                  {:split (first (keys (dissoc right :constant)))})
                :else (merge-with max left right)))))))))

(defn- search [u v emit!]
  ;; Zero branches precede positive branches in the serialized plan.
  (loop [pending (list {}) splits 0]
    (if-let [assignments (first pending)]
      (let [lhs (offsets u assignments)
            rhs (when-not (:split lhs) (offsets v assignments))]
        (if-let [k (or (:split lhs) (:split rhs))]
          (do
            (when (>= splits 1023)
              (throw (ex-info "Universe partition limit" {:reason :universe-budget})))
            (when emit! (emit! k))
            (recur (cons (assoc assignments k :zero)
                         (cons (assoc assignments k :positive) (rest pending)))
                   (inc splits)))
          (if (dominated? lhs rhs)
            (do (when emit! (emit! :leaf)) (recur (rest pending) splits))
            false)))
      true)))

(defn partition-plan
  "Return a complete preorder split plan, or nil on a failed comparison.
   Explicit evidence requires normalization even for reflexive judgments."
  [u v]
  (let [plan (atom [])]
    (when (search (validate! u) (validate! v) #(swap! plan conj %)) @plan)))

(defn leq? [u v]
  (or (= u v) (= u :zero) (search u v nil)))

(defn equivalent? [u v] (and (leq? u v) (leq? v u)))
