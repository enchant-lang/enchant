(ns logic.kernel.level)

(defn- fail-level!
  ([msg] (throw msg))
  ([msg data] (throw (ex-info msg data))))

(defn- valid-param-name? [a]
  (if (and (vector? a) (pos? (count a)))
    (let [n (count a)]
      (loop [i 0]
        (if (= i n)
          true
          (let [seg (nth a i)]
            (if (or (string? seg) (and (int? seg) (<= 0 seg)))
              (recur (inc i))
              false)))))
    false))

;; A small universe can occur many times in an instantiated signature.
;; Charge each output occurrence, including the full replacement at its
;; insertion depth. Universe arguments belong to the caller, so never
;; substitute into them a second time.
(defn- visit [remaining us u depth]
  (let [left (dec @remaining)]
    (reset! remaining left)
    (when (or (> depth 256) (< left 0))
      (fail-level! "Universe expansion limit"
                   {:reason :universe-budget :phase :generated-level :depth depth})))
  (if (= :zero u) u
    (let [[op a b] u]
      (when-not (and (vector? u)
                     (= (count u) (case op :param 2 :succ 2 3)))
        (fail-level! "Malformed universe"))
      (let [child (inc depth)]
        (case op
          :param
          (do
            (when-not (valid-param-name? a)
              (fail-level! "Malformed universe parameter"))
            (if us
              (let [value (or (get us a) (fail-level! "Unbound universe"
                                                      {:reason :unbound-universe :level u}))]
                (if (= value :zero) value
                  (do (reset! remaining (inc @remaining))
                      (visit remaining nil value depth))))
              u))
          :succ (let [x (visit remaining us a child)] (if us [:succ x] u))
          :max (let [x (visit remaining us a child) y (visit remaining us b child)]
                 (if us [:max x y] u))
          :imax (let [x (visit remaining us a child) y (visit remaining us b child)]
                  (if us [:imax x y] u))
          (fail-level! "Unknown universe"))))))

(defn specializer [us]
  (let [remaining (atom 50000) bindings (or us {})]
    (fn [u] (visit remaining bindings u 1))))

(defn substitute [us u] ((specializer us) u))

;; Zero-atom, zero-closure recursive validator for universe levels (depth <= 256, budget <= 50000).
;; Eligible for native x86-64 JIT via cold_throw uncommon traps!
(defn- validate-rec [u depth remaining]
  (let [left (dec remaining)]
    (when (or (> depth 256) (< left 0))
      (throw (ex-info "Universe expansion limit"
                      {:reason :universe-budget :phase :generated-level :depth depth})))
    (if (= :zero u)
      left
      (do
        (when-not (vector? u)
          (throw "Malformed universe"))
        (let [op (nth u 0)
              n (count u)
              child (inc depth)]
          (case op
            :param (do (when-not (= n 2) (throw "Malformed universe"))
                       (when-not (valid-param-name? (nth u 1))
                         (throw "Malformed universe parameter"))
                       left)
            :succ (do (when-not (= n 2) (throw "Malformed universe"))
                      (validate-rec (nth u 1) child left))
            :max (do (when-not (= n 3) (throw "Malformed universe"))
                     (let [r1 (validate-rec (nth u 1) child left)]
                       (validate-rec (nth u 2) child r1)))
            :imax (do (when-not (= n 3) (throw "Malformed universe"))
                      (let [r1 (validate-rec (nth u 1) child left)]
                        (validate-rec (nth u 2) child r1)))
            (throw "Unknown universe")))))))

(defn validate! [u]
  (if (= :zero u)
    u
    (do (validate-rec u 1 50000) u)))

;; Pure zero-atom, JIT-eligible level substitution for common cases (returns [result remaining]).
;; Preserves identical universe budget & depth validation semantics as `visit`.
(defn subst-rec [us u depth remaining]
  (let [left (dec remaining)]
    (when (or (> depth 256) (< left 0))
      (throw (ex-info "Universe expansion limit"
                      {:reason :universe-budget :phase :generated-level :depth depth})))
    (if (= :zero u)
      [u left]
      (do
        (when-not (vector? u)
          (throw "Malformed universe"))
        (let [op (nth u 0)
              n (count u)
              child (inc depth)]
          (case op
            :param (do (when-not (= n 2) (throw "Malformed universe"))
                       (let [a (nth u 1)]
                         (when-not (valid-param-name? a)
                           (throw "Malformed universe parameter"))
                         (let [value (get us a)]
                           (when-not value
                             (throw (ex-info "Unbound universe" {:reason :unbound-universe :level u})))
                           (if (= value :zero)
                             [value left]
                             [value (validate-rec value depth (inc left))]))))
            :succ (do (when-not (= n 2) (throw "Malformed universe"))
                      (let [r (subst-rec us (nth u 1) child left)
                            x (nth r 0)]
                        [(if (identical? x (nth u 1)) u [:succ x]) (nth r 1)]))
            :max (do (when-not (= n 3) (throw "Malformed universe"))
                     (let [r1 (subst-rec us (nth u 1) child left)
                           x (nth r1 0)
                           r2 (subst-rec us (nth u 2) child (nth r1 1))
                           y (nth r2 0)]
                       [(if (and (identical? x (nth u 1)) (identical? y (nth u 2))) u [:max x y]) (nth r2 1)]))
            :imax (do (when-not (= n 3) (throw "Malformed universe"))
                      (let [r1 (subst-rec us (nth u 1) child left)
                            x (nth r1 0)
                            r2 (subst-rec us (nth u 2) child (nth r1 1))
                            y (nth r2 0)]
                        [(if (and (identical? x (nth u 1)) (identical? y (nth u 2))) u [:imax x y]) (nth r2 1)]))
            (throw "Unknown universe")))))))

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
              (fail-level! "Universe partition limit" {:reason :universe-budget}))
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

(defn equivalent? [u v] (or (= u v) (and (leq? u v) (leq? v u))))
