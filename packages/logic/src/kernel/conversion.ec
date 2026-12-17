(ns logic.kernel.conversion (:require [logic.kernel.memo :as memo] [logic.kernel.level :as level]
                                     [logic.kernel.decimal :as decimal]))

(defn cache-inferred [env]
  (if-let [cs (:caches env)] (nth cs 0) (:inferred env)))

(defn- cache-heads [env]
  (if-let [cs (:caches env)] (nth cs 1) (:heads env)))

(defn- cache-verdicts [env]
  (if-let [cs (:caches env)] (nth cs 2) (:verdicts env)))

(defn- cache-equations [env]
  (if-let [cs (:caches env)] (nth cs 3) (:equations env)))

(defn- cache-redexes [env]
  (if-let [cs (:caches env)] (nth cs 4) (:redexes env)))

(defn cache-support [env]
  (if-let [cs (:caches env)] (nth cs 5) (:support env)))

(defn- cache-index-checks [env]
  (if-let [cs (:caches env)] (nth cs 6) (:index-checks env)))

(defn env-closed-bits [env ctx]
  (let [sc (:scope env)]
    (if (and sc (identical? ctx (nth sc 0))) (nth sc 4) 0)))

(defn env-scope-id [env]
  (if-let [sc (:scope env)] (nth sc 3) (:scope-id env)))

(defn ensure! [ok reason data]
  (when-not ok (throw (ex-info (str "Kernel rejected " reason) (assoc data :reason reason)))))

;; Descend left to right. Capture depends on first use, and only the
;; body of a binder sees the extra index. A frame retains its parent
;; depth even when a child traverses several more binders.
;; Use the same explicit stack for specializing polymorphic terms. A
;; shared node carries both free variables and its own universe arguments.
(defn- rewrite [root initial levels change]
  (loop [t root depth initial stack nil returning false]
    (if returning
      (if-let [[op parent d a b c] stack]
        (case op
          :right (recur b d [:pair parent d a t] false)
          :pair (recur [a b t] d parent true)
          :value (recur a d [:body parent d t b] false)
          :body (recur b (inc d) [:let parent d a t] false)
          :let (recur [:let a b t] d parent true)
          :project (recur [:project a b t] d parent true)
          :shared (let [slots (conj c t) i (count slots)]
                    (if (= i (count b))
                      (recur [:shared (second a) slots (nth a 3)] d parent true)
                      (recur (nth b i) d [:shared parent d a b slots] false)))
          t)
        t)
      (let [[op a b c] t]
        (case op
          :var (recur (if (or levels (< a depth)) t (change a depth)) depth stack true)
          :sort (recur (if levels [:sort (levels a)] t) depth stack true)
          :const (recur (if levels [:const a (mapv levels b)] t) depth stack true)
          :metadata (if levels (recur a depth stack false) (recur t depth stack true))
          :pi (recur a depth [:right stack (inc depth) op b] false)
          :lambda (recur a depth [:right stack (inc depth) op b] false)
          :app (recur a depth [:right stack depth op b] false)
          :let (recur a depth [:value stack depth b c] false)
          :project (recur c depth [:project stack depth a b] false)
          :shared (let [node (if levels [:shared a b (mapv levels c)] t)]
                    (if (seq b)
                      (recur (first b) depth [:shared stack depth node b []] false)
                      (recur node depth stack true)))
          (recur t depth stack true))))))

;; Pure JIT-eligible recursive lift (returns nil on depth > 64 or non-empty :shared
;; so outer `lift` falls back to stack-safe `rewrite` without polluting this hot path
;; with closures or mapv!).
(defn- lift-rec [t n depth rem]
  (if (= rem 0)
    nil
    (let [op (nth t 0)]
      (case op
        :var (let [a (nth t 1)] (if (< a depth) t [:var (+ a n)]))
        :app (let [a (nth t 1) b (nth t 2)
                   a' (lift-rec a n depth (dec rem))]
               (if (nil? a') nil
                 (let [b' (lift-rec b n depth (dec rem))]
                   (if (nil? b') nil
                     (if (and (identical? a' a) (identical? b' b)) t [:app a' b'])))))
        :pi (let [a (nth t 1) b (nth t 2)
                  a' (lift-rec a n depth (dec rem))]
              (if (nil? a') nil
                (let [b' (lift-rec b n (inc depth) (dec rem))]
                  (if (nil? b') nil
                    (if (and (identical? a' a) (identical? b' b)) t [:pi a' b'])))))
        :lambda (let [a (nth t 1) b (nth t 2)
                      a' (lift-rec a n depth (dec rem))]
                  (if (nil? a') nil
                    (let [b' (lift-rec b n (inc depth) (dec rem))]
                      (if (nil? b') nil
                        (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b'])))))
        :let (let [a (nth t 1) b (nth t 2) c (nth t 3)
                   a' (lift-rec a n depth (dec rem))]
               (if (nil? a') nil
                 (let [b' (lift-rec b n depth (dec rem))]
                   (if (nil? b') nil
                     (let [c' (lift-rec c n (inc depth) (dec rem))]
                       (if (nil? c') nil
                         (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c'])))))))
        :project (let [c (nth t 3)
                       c' (lift-rec c n depth (dec rem))]
                   (if (nil? c') nil
                     (if (identical? c' c) t [:project (nth t 1) (nth t 2) c'])))
        :shared (let [b (nth t 2) cnt (count b)]
                  (cond
                    (= cnt 0) t
                    (= cnt 1) (let [b0 (nth b 0) b0' (lift-rec b0 n depth (dec rem))]
                                (if (nil? b0') nil (if (identical? b0' b0) t [:shared (nth t 1) [b0'] (nth t 3)])))
                    (= cnt 2) (let [b0 (nth b 0) b0' (lift-rec b0 n depth (dec rem))]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (lift-rec b1 n depth (dec rem))]
                                    (if (nil? b1') nil
                                      (if (and (identical? b0' b0) (identical? b1' b1)) t [:shared (nth t 1) [b0' b1'] (nth t 3)])))))
                    (= cnt 3) (let [b0 (nth b 0) b0' (lift-rec b0 n depth (dec rem))]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (lift-rec b1 n depth (dec rem))]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (lift-rec b2 n depth (dec rem))]
                                        (if (nil? b2') nil
                                          (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2)) t [:shared (nth t 1) [b0' b1' b2'] (nth t 3)])))))))
                    (= cnt 4) (let [b0 (nth b 0) b0' (lift-rec b0 n depth (dec rem))]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (lift-rec b1 n depth (dec rem))]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (lift-rec b2 n depth (dec rem))]
                                        (if (nil? b2') nil
                                          (let [b3 (nth b 3) b3' (lift-rec b3 n depth (dec rem))]
                                            (if (nil? b3') nil
                                              (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2) (identical? b3' b3)) t [:shared (nth t 1) [b0' b1' b2' b3'] (nth t 3)])))))))))
                    :else nil))
        t))))

(defn lift [t n]
  (if (= n 0) t
    (case (nth t 0)
      :var [:var (+ (nth t 1) n)]
      :sort t
      :const t
      :nat t
      :string t
      :shared (if (empty? (nth t 2)) t (rewrite t 0 nil (fn [i _] [:var (+ i n)])))
      (let [r (lift-rec t n 0 64)]
        (if (nil? r) (rewrite t 0 nil (fn [i _] [:var (+ i n)])) r)))))

(declare charge-iter)
;; Fast recursive size/closed scan for depth <= 64. Returns bit-packed
;; ((remaining << 1) | open-bit), or -1 if depth > 64 so callers fall back
;; to stack-safe charge-iter. Zero external calls -> native x86-64 JIT!
(defn- charge-arg-rec [t depth budget open rem]
  (cond
    (= rem 0) -1
    (not (pos? budget)) (throw (ex-info "Kernel rejected :expansion-budget" {:phase :substitution :reason :expansion-budget}))
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var (bit-or (bit-shift-left n 1) (if (or (= open 1) (>= (nth t 1) depth)) 1 0))
        :app (let [r1 (charge-arg-rec (nth t 1) depth n open (dec rem))]
               (if (< r1 0) -1
                 (charge-arg-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :pi (let [r1 (charge-arg-rec (nth t 1) depth n open (dec rem))]
              (if (< r1 0) -1
                (charge-arg-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :lambda (let [r1 (charge-arg-rec (nth t 1) depth n open (dec rem))]
                  (if (< r1 0) -1
                    (charge-arg-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :let (let [r1 (charge-arg-rec (nth t 1) depth n open (dec rem))]
               (if (< r1 0) -1
                 (let [r2 (charge-arg-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem))]
                   (if (< r2 0) -1
                     (charge-arg-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem))))))
        :project (charge-arg-rec (nth t 3) depth n open (dec rem))
        :shared (let [b (nth t 2)]
                  (when-not (<= (count b) n)
                    (throw (ex-info "Kernel rejected :expansion-budget" {:phase :substitution :reason :expansion-budget})))
                  (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                    (if (= i (count b)) cur
                      (let [r (charge-arg-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem))]
                        (if (< r 0) -1 (recur (inc i) r))))))
        (bit-or (bit-shift-left n 1) open)))))

;; Count occurrences in the result before lifting. A value comes from
;; the caller's scope, so count it without substituting into it again.
;; Shared templates stay closed and only their bindings are traversed.
;; A slice contains the argument vector, half-open range and slot order.
;; Measure each non-atomic argument once per slot, then charge that
;; size for every use. The slot order stays fixed for this substitution.
;; Lifting changes indices only. The nested charge has nil bindings, so
;; caller variables cannot trigger another substitution or recursion.
;; With bindings return nil for a closed body, else slot measurements.
;; Without bindings return [size closed?] for this argument.
;; Only indices at or above their binder depth can change when
;; lifting an argument.
(defn- charge-iter [remaining root initial bindings]
  (loop [budget remaining pending [root initial nil] closed? true weights (when bindings {})]
    (if-let [[t depth tail] pending]
      (do
        (when-not (pos? budget)
          (ensure! false :expansion-budget {:phase :substitution}))
        (let [[op a b c] t n (dec budget)]
          (case op
            :var
            (if bindings
              (let [[args start end forward?] bindings j (- a depth)]
                (if (and (<= 0 j) (< j (- end start)))
                  (let [arg (nth args (if forward? (+ start j) (- (dec end) j)))]
                    (case (nth arg 0)
                      :var (recur n tail false weights)
                      :sort (recur n tail false weights)
                      :const (recur n tail false weights)
                      :nat (recur n tail false weights)
                      :string (recur n tail false weights)
                      (let [cached (get weights j)
                            k (or cached (let [r (charge-arg-rec arg 0 budget 0 64)]
                                           (if (neg? r)
                                             (charge-iter budget arg 0 nil)
                                             [(- budget (bit-shift-right r 1)) (zero? (bit-and r 1))])))
                            size (nth k 0)]
                        (when-not (<= size budget)
                          (ensure! false :expansion-budget {:phase :substitution}))
                        (recur (- budget size) tail false (if cached weights (assoc weights j k))))))
                  (recur n tail (and closed? (< j 0)) weights)))
              (recur n tail (and closed? (< a depth)) weights))
            :app (recur n [a depth [b depth tail]] closed? weights)
            :pi (recur n [a depth [b (inc depth) tail]] closed? weights)
            :lambda (recur n [a depth [b (inc depth) tail]] closed? weights)
            :let (recur n [a depth [b depth [c (inc depth) tail]]] closed? weights)
            :project (recur n [c depth tail] closed? weights)
            :shared (do (when-not (<= (count b) n)
                          (ensure! false :expansion-budget {:phase :substitution}))
                        (recur n (reduce (fn [pending v] [v depth pending]) tail b) closed? weights))
            (recur n tail closed? weights))))
      (if bindings (when-not closed? weights) [(- remaining budget) closed?]))))

;; Fast recursive budget/closedness scan for substitution (depth <= 64).
;; Packs invariant slice args into `spec` = [args start end n-args forward? wcell]
;; so arity is 6 (<= 8). Returns bit-packed ((remaining << 1) | open-bit), or -1 if depth > 64.
(defn- charge-sub-rec [t depth budget open rem spec]
  (cond
    (= rem 0) -1
    (not (pos? budget)) (throw (ex-info "Kernel rejected :expansion-budget" {:phase :substitution :reason :expansion-budget}))
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var
        (let [a (nth t 1)
              n-args (nth spec 3)
              j (- a depth)]
          (if (and (<= 0 j) (< j n-args))
            (let [args (nth spec 0)
                  arg (nth args (if (nth spec 4) (+ (nth spec 1) j) (- (dec (nth spec 2)) j)))]
              (case (nth arg 0)
                :var (bit-or (bit-shift-left n 1) 1)
                :sort (bit-or (bit-shift-left n 1) 1)
                :const (bit-or (bit-shift-left n 1) 1)
                :nat (bit-or (bit-shift-left n 1) 1)
                :string (bit-or (bit-shift-left n 1) 1)
                (let [wcell (nth spec 5)
                      wm @wcell
                      cached (when wm (get wm j))
                      k (or cached
                            (let [r (charge-arg-rec arg 0 budget 0 64)]
                              (if (< r 0)
                                (charge-iter budget arg 0 nil)
                                [(- budget (bit-shift-right r 1)) (= 0 (bit-and r 1))])))
                      size (nth k 0)]
                  (when-not (<= size budget)
                    (throw (ex-info "Kernel rejected :expansion-budget" {:phase :substitution :reason :expansion-budget})))
                  (when-not cached
                    (reset! wcell (assoc (or wm {}) j k)))
                  (bit-or (bit-shift-left (- budget size) 1) 1))))
            (bit-or (bit-shift-left n 1) (if (or (= open 1) (>= j 0)) 1 0))))
        :app (let [r1 (charge-sub-rec (nth t 1) depth n open (dec rem) spec)]
               (if (< r1 0) -1
                 (charge-sub-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) spec)))
        :pi (let [r1 (charge-sub-rec (nth t 1) depth n open (dec rem) spec)]
              (if (< r1 0) -1
                (charge-sub-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) spec)))
        :lambda (let [r1 (charge-sub-rec (nth t 1) depth n open (dec rem) spec)]
                  (if (< r1 0) -1
                    (charge-sub-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) spec)))
        :let (let [r1 (charge-sub-rec (nth t 1) depth n open (dec rem) spec)]
               (if (< r1 0) -1
                 (let [r2 (charge-sub-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) spec)]
                   (if (< r2 0) -1
                     (charge-sub-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem) spec)))))
        :project (charge-sub-rec (nth t 3) depth n open (dec rem) spec)
        :shared (let [b (nth t 2)]
                  (when-not (<= (count b) n)
                    (throw (ex-info "Kernel rejected :expansion-budget" {:phase :substitution :reason :expansion-budget})))
                  (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                    (if (= i (count b)) cur
                      (let [r (charge-sub-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem) spec)]
                        (if (< r 0) -1 (recur (inc i) r))))))
        (bit-or (bit-shift-left n 1) open)))))

;; Pure zero-atom, zero-map, non-throwing budget/closedness scan when every substituted arg is atomic.
;; Returns bit-packed ((remaining << 1) | open-bit), -1 on depth > 64, or -2 on budget exhaustion.
(defn- charge-sub-atomic-rec [t depth budget open rem n-args]
  (cond
    (= rem 0) -1
    (not (pos? budget)) -2
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var (let [j (- (nth t 1) depth)]
               (bit-or (bit-shift-left n 1) (if (or (= open 1) (>= j 0)) 1 0)))
        :app (let [r1 (charge-sub-atomic-rec (nth t 1) depth n open (dec rem) n-args)]
               (if (< r1 0) r1
                 (charge-sub-atomic-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) n-args)))
        :pi (let [r1 (charge-sub-atomic-rec (nth t 1) depth n open (dec rem) n-args)]
              (if (< r1 0) r1
                (charge-sub-atomic-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) n-args)))
        :lambda (let [r1 (charge-sub-atomic-rec (nth t 1) depth n open (dec rem) n-args)]
                  (if (< r1 0) r1
                    (charge-sub-atomic-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) n-args)))
        :let (let [r1 (charge-sub-atomic-rec (nth t 1) depth n open (dec rem) n-args)]
               (if (< r1 0) r1
                 (let [r2 (charge-sub-atomic-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) n-args)]
                   (if (< r2 0) r2
                     (charge-sub-atomic-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem) n-args)))))
        :project (charge-sub-atomic-rec (nth t 3) depth n open (dec rem) n-args)
        :shared (let [b (nth t 2)]
                  (if-not (<= (count b) n)
                    -2
                    (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                      (if (= i (count b)) cur
                        (let [r (charge-sub-atomic-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem) n-args)]
                          (if (< r 0) r (recur (inc i) r)))))))
        (bit-or (bit-shift-left n 1) open)))))

;; Non-throwing size/closedness probe for pre-measuring small substitution args
;; (budget <= 2048, depth <= 64). Returns bit-packed ((remaining << 1) | open-bit),
;; or -1 if budget exhausted or depth > 64 (caller falls back to exact lazy path).
;; 100% pure -> native x86-64 JIT!
(defn- measure-arg-rec [t depth budget open rem]
  (cond
    (= rem 0) -1
    (not (pos? budget)) -1
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var (bit-or (bit-shift-left n 1) (if (or (= open 1) (>= (nth t 1) depth)) 1 0))
        :app (let [r1 (measure-arg-rec (nth t 1) depth n open (dec rem))]
               (if (< r1 0) -1
                 (measure-arg-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :pi (let [r1 (measure-arg-rec (nth t 1) depth n open (dec rem))]
              (if (< r1 0) -1
                (measure-arg-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :lambda (let [r1 (measure-arg-rec (nth t 1) depth n open (dec rem))]
                  (if (< r1 0) -1
                    (measure-arg-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem))))
        :let (let [r1 (measure-arg-rec (nth t 1) depth n open (dec rem))]
               (if (< r1 0) -1
                 (let [r2 (measure-arg-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem))]
                   (if (< r2 0) -1
                     (measure-arg-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem))))))
        :project (measure-arg-rec (nth t 3) depth n open (dec rem))
        :shared (let [b (nth t 2)]
                  (if-not (<= (count b) n)
                    -1
                    (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                      (if (= i (count b)) cur
                        (let [r (measure-arg-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem))]
                          (if (< r 0) -1 (recur (inc i) r)))))))
        (bit-or (bit-shift-left n 1) open)))))

;; Pure zero-atom, zero-map, non-throwing budget/closedness scan for single pre-measured arg.
;; Returns bit-packed ((remaining << 1) | open-bit), -1 on depth > 64, or -2 on budget exhaustion.
(defn- charge-one-sized-rec [t depth budget open rem arg-size]
  (cond
    (= rem 0) -1
    (not (pos? budget)) -2
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var (let [j (- (nth t 1) depth)]
               (if (= j 0)
                 (if-not (<= arg-size budget)
                   -2
                   (bit-or (bit-shift-left (- budget arg-size) 1) 1))
                 (bit-or (bit-shift-left n 1) (if (or (= open 1) (> j 0)) 1 0))))
        :app (let [r1 (charge-one-sized-rec (nth t 1) depth n open (dec rem) arg-size)]
               (if (< r1 0) r1
                 (charge-one-sized-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) arg-size)))
        :pi (let [r1 (charge-one-sized-rec (nth t 1) depth n open (dec rem) arg-size)]
              (if (< r1 0) r1
                (charge-one-sized-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) arg-size)))
        :lambda (let [r1 (charge-one-sized-rec (nth t 1) depth n open (dec rem) arg-size)]
                  (if (< r1 0) r1
                    (charge-one-sized-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) arg-size)))
        :let (let [r1 (charge-one-sized-rec (nth t 1) depth n open (dec rem) arg-size)]
               (if (< r1 0) r1
                 (let [r2 (charge-one-sized-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) arg-size)]
                   (if (< r2 0) r2
                     (charge-one-sized-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem) arg-size)))))
        :project (charge-one-sized-rec (nth t 3) depth n open (dec rem) arg-size)
        :shared (let [b (nth t 2)]
                  (if-not (<= (count b) n)
                    -2
                    (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                      (if (= i (count b)) cur
                        (let [r (charge-one-sized-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem) arg-size)]
                          (if (< r 0) r (recur (inc i) r)))))))
        (bit-or (bit-shift-left n 1) open)))))

;; Pure zero-atom, zero-map, non-throwing budget/closedness scan for multi-arg pre-measured `sizes` vector
;; (indexed in slot order `j = 0..n-args-1`). Eligible for native x86-64 JIT!
(defn- charge-sized-rec [t depth budget open rem sizes]
  (cond
    (= rem 0) -1
    (not (pos? budget)) -2
    :else
    (let [n (dec budget) op (nth t 0)]
      (case op
        :var (let [j (- (nth t 1) depth)
                   n-args (count sizes)]
               (if (and (<= 0 j) (< j n-args))
                 (let [sz (nth sizes j)]
                   (if-not (<= sz budget)
                     -2
                     (bit-or (bit-shift-left (- budget sz) 1) 1)))
                 (bit-or (bit-shift-left n 1) (if (or (= open 1) (>= j 0)) 1 0))))
        :app (let [r1 (charge-sized-rec (nth t 1) depth n open (dec rem) sizes)]
               (if (< r1 0) r1
                 (charge-sized-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) sizes)))
        :pi (let [r1 (charge-sized-rec (nth t 1) depth n open (dec rem) sizes)]
              (if (< r1 0) r1
                (charge-sized-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) sizes)))
        :lambda (let [r1 (charge-sized-rec (nth t 1) depth n open (dec rem) sizes)]
                  (if (< r1 0) r1
                    (charge-sized-rec (nth t 2) (inc depth) (bit-shift-right r1 1) (bit-and r1 1) (dec rem) sizes)))
        :let (let [r1 (charge-sized-rec (nth t 1) depth n open (dec rem) sizes)]
               (if (< r1 0) r1
                 (let [r2 (charge-sized-rec (nth t 2) depth (bit-shift-right r1 1) (bit-and r1 1) (dec rem) sizes)]
                   (if (< r2 0) r2
                     (charge-sized-rec (nth t 3) (inc depth) (bit-shift-right r2 1) (bit-and r2 1) (dec rem) sizes)))))
        :project (charge-sized-rec (nth t 3) depth n open (dec rem) sizes)
        :shared (let [b (nth t 2)]
                  (if-not (<= (count b) n)
                    -2
                    (loop [i 0 cur (bit-or (bit-shift-left n 1) open)]
                      (if (= i (count b)) cur
                        (let [r (charge-sized-rec (nth b i) depth (bit-shift-right cur 1) (bit-and cur 1) (dec rem) sizes)]
                          (if (< r 0) r (recur (inc i) r)))))))
        (bit-or (bit-shift-left n 1) open)))))

(defn- arg-measure [arg]
  (case (nth arg 0)
    :var 2046
    :sort 2046
    :const 2046
    :nat 2046
    :string 2046
    (measure-arg-rec arg 0 1024 0 64)))

;; Pre-measure up to 16 args in slot order (returning [sizes open-mask max-open-size] or nil
;; if any arg exceeds 1024 nodes / depth 64 so caller uses exact lazy path).
;; Unrolled n=2,3 fast paths stay 100% loop-free native x86-64 JIT!
(defn- premeasure-args [args start end forward?]
  (let [n (- end start)]
    (cond
      (= n 2)
      (let [r0 (arg-measure (nth args (if forward? start (dec end))))]
        (if (< r0 0) nil
          (let [r1 (arg-measure (nth args (if forward? (inc start) (- end 2))))]
            (if (< r1 0) nil
              (let [s0 (- 1024 (bit-shift-right r0 1))
                    o0 (bit-and r0 1)
                    s1 (- 1024 (bit-shift-right r1 1))
                    o1 (bit-and r1 1)
                    om (bit-or o0 (bit-shift-left o1 1))
                    mo (max (if (= o0 1) s0 0) (if (= o1 1) s1 0))]
                [[s0 s1] om mo])))))
      (= n 3)
      (let [r0 (arg-measure (nth args (if forward? start (dec end))))]
        (if (< r0 0) nil
          (let [r1 (arg-measure (nth args (if forward? (inc start) (- end 2))))]
            (if (< r1 0) nil
              (let [r2 (arg-measure (nth args (if forward? (+ start 2) (- end 3))))]
                (if (< r2 0) nil
                  (let [s0 (- 1024 (bit-shift-right r0 1))
                        o0 (bit-and r0 1)
                        s1 (- 1024 (bit-shift-right r1 1))
                        o1 (bit-and r1 1)
                        s2 (- 1024 (bit-shift-right r2 1))
                        o2 (bit-and r2 1)
                        om (bit-or o0 (bit-or (bit-shift-left o1 1) (bit-shift-left o2 2)))
                        mo (max (if (= o0 1) s0 0) (max (if (= o1 1) s1 0) (if (= o2 1) s2 0)))]
                    [[s0 s1 s2] om mo])))))))
      (> n 16)
      nil
      :else
      (loop [j 0 sizes [] open-mask 0 max-open 0]
        (if (= j n)
          [sizes open-mask max-open]
          (let [r (arg-measure (nth args (if forward? (+ start j) (- (dec end) j))))]
            (if (< r 0)
              nil
              (let [sz (- 1024 (bit-shift-right r 1))
                    open? (not= 0 (bit-and r 1))]
                (recur (inc j)
                       (conj sizes sz)
                       (if open? (bit-or open-mask (bit-shift-left 1 j)) open-mask)
                       (if (and open? (> sz max-open)) sz max-open))))))))))

(defn- all-atomic-args? [args start end]
  (loop [i start]
    (if (= i end) true
      (case (nth (nth args i) 0)
        :var (recur (inc i))
        :sort (recur (inc i))
        :const (recur (inc i))
        :nat (recur (inc i))
        :string (recur (inc i))
        false))))

(defn- any-open-weight? [weights]
  (if (empty? weights)
    false
    (loop [vs (vals weights)]
      (if (seq vs)
        (if (nth (first vs) 1) (recur (rest vs)) true)
        false))))

(defn- charge [remaining root initial bindings]
  (if bindings
    (let [[args start end forward?] bindings
          n-args (- end start)
          atomic? (all-atomic-args? args start end)]
      (if atomic?
        (let [r (charge-sub-atomic-rec root initial remaining 0 64 n-args)]
          (cond
            (< r 0) (charge-iter remaining root initial bindings)
            (= 0 (bit-and r 1)) nil
            :else {}))
        (let [wcell (atom nil)
              spec [args start end n-args forward? wcell]
              r (charge-sub-rec root initial remaining 0 64 spec)]
          (cond
            (< r 0) (charge-iter remaining root initial bindings)
            (= 0 (bit-and r 1)) nil
            :else (or @wcell {})))))
    (let [r (charge-arg-rec root initial remaining 0 64)]
      (if (< r 0)
        (charge-iter remaining root initial nil)
        [(- remaining (bit-shift-right r 1)) (= 0 (bit-and r 1))]))))

(defn- sub-var [i depth spec]
  (let [args (nth spec 0) start (nth spec 1) end (nth spec 2)
        n (nth spec 3) forward? (nth spec 4) weights (nth spec 5) lifts (nth spec 6)
        j (- i depth)]
    (if (>= j n)
      (do (when forward? (ensure! false :invalid-shared-node {}))
          [:var (- i n)])
      (let [arg (nth args (if forward? (+ start j) (- (dec end) j)))]
        (if (= depth 0) arg
          (case (nth arg 0)
            :sort arg
            :const arg
            :nat arg
            :string arg
            :var [:var (+ (nth arg 1) depth)]
            (if (second (get weights j)) arg
              (let [key [j depth] m @lifts]
                (or (when m (get m key))
                    (let [v (lift arg depth)]
                      (reset! lifts (assoc (or m {}) key v))
                      v))))))))))

(defn- sub-rec [t depth rem spec]
  (if (= rem 0)
    (rewrite t depth nil (fn [i d] (sub-var i d spec)))
    (let [[op a b c] t]
      (case op
        :var (if (< a depth) t (sub-var a depth spec))
        :app (let [a' (sub-rec a depth (dec rem) spec)
                   b' (sub-rec b depth (dec rem) spec)]
               (if (and (identical? a' a) (identical? b' b)) t [:app a' b']))
        :pi (let [a' (sub-rec a depth (dec rem) spec)
                  b' (sub-rec b (inc depth) (dec rem) spec)]
              (if (and (identical? a' a) (identical? b' b)) t [:pi a' b']))
        :lambda (let [a' (sub-rec a depth (dec rem) spec)
                      b' (sub-rec b (inc depth) (dec rem) spec)]
                  (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b']))
        :let (let [a' (sub-rec a depth (dec rem) spec)
                   b' (sub-rec b depth (dec rem) spec)
                   c' (sub-rec c (inc depth) (dec rem) spec)]
               (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c']))
        :project (let [c' (sub-rec c depth (dec rem) spec)]
                   (if (identical? c' c) t [:project a b c']))
        :shared (if (empty? b) t
                  [:shared a (mapv #(sub-rec % depth (dec rem) spec) b) c])
        t))))

;; Telescope arguments run from outermost to innermost. Closure bindings
;; are already in slot order and must cover every free index.
;; A closed body still pays for every node. Only the second walk
;; can be skipped. An escaping index needs renumbering even when
;; it refers to a variable outside the substituted range.
;; Pure JIT-eligible substitution for a single closed or atomic arg (returns nil
;; on depth > 64 or non-empty :shared so caller falls back to `sub-rec`).
(defn- sub-one-closed-rec [t depth rem arg forward?]
  (if (= rem 0)
    nil
    (let [op (nth t 0)]
      (case op
        :var (let [a (nth t 1)]
               (if (< a depth) t
                 (if (= a depth)
                   (if (and (pos? depth) (= :var (nth arg 0)))
                     [:var (+ (nth arg 1) depth)]
                     arg)
                   (do (when forward?
                         (throw (ex-info "Kernel rejected :invalid-shared-node" {:reason :invalid-shared-node})))
                       [:var (dec a)]))))
        :app (let [a (nth t 1) b (nth t 2)
                   a' (sub-one-closed-rec a depth (dec rem) arg forward?)]
               (if (nil? a') nil
                 (let [b' (sub-one-closed-rec b depth (dec rem) arg forward?)]
                   (if (nil? b') nil
                     (if (and (identical? a' a) (identical? b' b)) t [:app a' b'])))))
        :pi (let [a (nth t 1) b (nth t 2)
                  a' (sub-one-closed-rec a depth (dec rem) arg forward?)]
              (if (nil? a') nil
                (let [b' (sub-one-closed-rec b (inc depth) (dec rem) arg forward?)]
                  (if (nil? b') nil
                    (if (and (identical? a' a) (identical? b' b)) t [:pi a' b'])))))
        :lambda (let [a (nth t 1) b (nth t 2)
                      a' (sub-one-closed-rec a depth (dec rem) arg forward?)]
                  (if (nil? a') nil
                    (let [b' (sub-one-closed-rec b (inc depth) (dec rem) arg forward?)]
                      (if (nil? b') nil
                        (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b'])))))
        :let (let [a (nth t 1) b (nth t 2) c (nth t 3)
                   a' (sub-one-closed-rec a depth (dec rem) arg forward?)]
               (if (nil? a') nil
                 (let [b' (sub-one-closed-rec b depth (dec rem) arg forward?)]
                   (if (nil? b') nil
                     (let [c' (sub-one-closed-rec c (inc depth) (dec rem) arg forward?)]
                       (if (nil? c') nil
                         (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c'])))))))
        :project (let [c (nth t 3)
                       c' (sub-one-closed-rec c depth (dec rem) arg forward?)]
                   (if (nil? c') nil
                     (if (identical? c' c) t [:project (nth t 1) (nth t 2) c'])))
        :shared (let [b (nth t 2) cnt (count b)]
                  (cond
                    (= cnt 0) t
                    (= cnt 1) (let [b0 (nth b 0) b0' (sub-one-closed-rec b0 depth (dec rem) arg forward?)]
                                (if (nil? b0') nil (if (identical? b0' b0) t [:shared (nth t 1) [b0'] (nth t 3)])))
                    (= cnt 2) (let [b0 (nth b 0) b0' (sub-one-closed-rec b0 depth (dec rem) arg forward?)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-one-closed-rec b1 depth (dec rem) arg forward?)]
                                    (if (nil? b1') nil
                                      (if (and (identical? b0' b0) (identical? b1' b1)) t [:shared (nth t 1) [b0' b1'] (nth t 3)])))))
                    (= cnt 3) (let [b0 (nth b 0) b0' (sub-one-closed-rec b0 depth (dec rem) arg forward?)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-one-closed-rec b1 depth (dec rem) arg forward?)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-one-closed-rec b2 depth (dec rem) arg forward?)]
                                        (if (nil? b2') nil
                                          (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2)) t [:shared (nth t 1) [b0' b1' b2'] (nth t 3)])))))))
                    (= cnt 4) (let [b0 (nth b 0) b0' (sub-one-closed-rec b0 depth (dec rem) arg forward?)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-one-closed-rec b1 depth (dec rem) arg forward?)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-one-closed-rec b2 depth (dec rem) arg forward?)]
                                        (if (nil? b2') nil
                                          (let [b3 (nth b 3) b3' (sub-one-closed-rec b3 depth (dec rem) arg forward?)]
                                            (if (nil? b3') nil
                                              (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2) (identical? b3' b3)) t [:shared (nth t 1) [b0' b1' b2' b3'] (nth t 3)])))))))))
                    :else nil))
        t))))

;; Pure JIT-eligible substitution when EVERY substituted arg is closed or atomic
;; (no `lifts` atom, no `weights` map needed!). Returns nil on depth > 64 or :shared.
(defn- sub-closed-rec [t depth rem spec]
  (if (= rem 0)
    nil
    (let [op (nth t 0)]
      (case op
        :var (let [a (nth t 1)]
               (if (< a depth) t
                 (let [n (nth spec 3)
                       j (- a depth)]
                   (if (>= j n)
                     (do (when (nth spec 4)
                           (throw (ex-info "Kernel rejected :invalid-shared-node" {:reason :invalid-shared-node})))
                         [:var (- a n)])
                     (let [args (nth spec 0)
                           arg (nth args (if (nth spec 4) (+ (nth spec 1) j) (- (dec (nth spec 2)) j)))]
                       (if (and (pos? depth) (= :var (nth arg 0)))
                         [:var (+ (nth arg 1) depth)]
                         arg))))))
        :app (let [a (nth t 1) b (nth t 2)
                   a' (sub-closed-rec a depth (dec rem) spec)]
               (if (nil? a') nil
                 (let [b' (sub-closed-rec b depth (dec rem) spec)]
                   (if (nil? b') nil
                     (if (and (identical? a' a) (identical? b' b)) t [:app a' b'])))))
        :pi (let [a (nth t 1) b (nth t 2)
                  a' (sub-closed-rec a depth (dec rem) spec)]
              (if (nil? a') nil
                (let [b' (sub-closed-rec b (inc depth) (dec rem) spec)]
                  (if (nil? b') nil
                    (if (and (identical? a' a) (identical? b' b)) t [:pi a' b'])))))
        :lambda (let [a (nth t 1) b (nth t 2)
                      a' (sub-closed-rec a depth (dec rem) spec)]
                  (if (nil? a') nil
                    (let [b' (sub-closed-rec b (inc depth) (dec rem) spec)]
                      (if (nil? b') nil
                        (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b'])))))
        :let (let [a (nth t 1) b (nth t 2) c (nth t 3)
                   a' (sub-closed-rec a depth (dec rem) spec)]
               (if (nil? a') nil
                 (let [b' (sub-closed-rec b depth (dec rem) spec)]
                   (if (nil? b') nil
                     (let [c' (sub-closed-rec c (inc depth) (dec rem) spec)]
                       (if (nil? c') nil
                         (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c'])))))))
        :project (let [c (nth t 3)
                       c' (sub-closed-rec c depth (dec rem) spec)]
                   (if (nil? c') nil
                     (if (identical? c' c) t [:project (nth t 1) (nth t 2) c'])))
        :shared (let [b (nth t 2) cnt (count b)]
                  (cond
                    (= cnt 0) t
                    (= cnt 1) (let [b0 (nth b 0) b0' (sub-closed-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil (if (identical? b0' b0) t [:shared (nth t 1) [b0'] (nth t 3)])))
                    (= cnt 2) (let [b0 (nth b 0) b0' (sub-closed-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-closed-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (if (and (identical? b0' b0) (identical? b1' b1)) t [:shared (nth t 1) [b0' b1'] (nth t 3)])))))
                    (= cnt 3) (let [b0 (nth b 0) b0' (sub-closed-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-closed-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-closed-rec b2 depth (dec rem) spec)]
                                        (if (nil? b2') nil
                                          (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2)) t [:shared (nth t 1) [b0' b1' b2'] (nth t 3)])))))))
                    (= cnt 4) (let [b0 (nth b 0) b0' (sub-closed-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-closed-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-closed-rec b2 depth (dec rem) spec)]
                                        (if (nil? b2') nil
                                          (let [b3 (nth b 3) b3' (sub-closed-rec b3 depth (dec rem) spec)]
                                            (if (nil? b3') nil
                                              (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2) (identical? b3' b3)) t [:shared (nth t 1) [b0' b1' b2' b3'] (nth t 3)])))))))))
                    :else nil))
        t))))

;; Pure JIT-eligible substitution for small open args (max-open-size <= 32, zero atoms!).
;; Calls native x86-64 `lift-rec` directly when `depth > 0` and bit `j` of `open-mask` is set.
(defn- sub-open-small-rec [t depth rem spec]
  (if (= rem 0)
    nil
    (let [op (nth t 0)]
      (case op
        :var (let [a (nth t 1)]
               (if (< a depth) t
                 (let [n (nth spec 3)
                       j (- a depth)]
                   (if (>= j n)
                     (do (when (nth spec 4)
                           (throw (ex-info "Kernel rejected :invalid-shared-node" {:reason :invalid-shared-node})))
                         [:var (- a n)])
                     (let [args (nth spec 0)
                           arg (nth args (if (nth spec 4) (+ (nth spec 1) j) (- (dec (nth spec 2)) j)))]
                       (if (= depth 0)
                         arg
                         (if (= :var (nth arg 0))
                           [:var (+ (nth arg 1) depth)]
                           (if (= 0 (bit-and (nth spec 5) (bit-shift-left 1 j)))
                             arg
                             (lift-rec arg depth 0 64)))))))))
        :app (let [a (nth t 1) b (nth t 2)
                   a' (sub-open-small-rec a depth (dec rem) spec)]
               (if (nil? a') nil
                 (let [b' (sub-open-small-rec b depth (dec rem) spec)]
                   (if (nil? b') nil
                     (if (and (identical? a' a) (identical? b' b)) t [:app a' b'])))))
        :pi (let [a (nth t 1) b (nth t 2)
                  a' (sub-open-small-rec a depth (dec rem) spec)]
              (if (nil? a') nil
                (let [b' (sub-open-small-rec b (inc depth) (dec rem) spec)]
                  (if (nil? b') nil
                    (if (and (identical? a' a) (identical? b' b)) t [:pi a' b'])))))
        :lambda (let [a (nth t 1) b (nth t 2)
                      a' (sub-open-small-rec a depth (dec rem) spec)]
                  (if (nil? a') nil
                    (let [b' (sub-open-small-rec b (inc depth) (dec rem) spec)]
                      (if (nil? b') nil
                        (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b'])))))
        :let (let [a (nth t 1) b (nth t 2) c (nth t 3)
                   a' (sub-open-small-rec a depth (dec rem) spec)]
               (if (nil? a') nil
                 (let [b' (sub-open-small-rec b depth (dec rem) spec)]
                   (if (nil? b') nil
                     (let [c' (sub-open-small-rec c (inc depth) (dec rem) spec)]
                       (if (nil? c') nil
                         (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c'])))))))
        :project (let [c (nth t 3)
                       c' (sub-open-small-rec c depth (dec rem) spec)]
                   (if (nil? c') nil
                     (if (identical? c' c) t [:project (nth t 1) (nth t 2) c'])))
        :shared (let [b (nth t 2) cnt (count b)]
                  (cond
                    (= cnt 0) t
                    (= cnt 1) (let [b0 (nth b 0) b0' (sub-open-small-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil (if (identical? b0' b0) t [:shared (nth t 1) [b0'] (nth t 3)])))
                    (= cnt 2) (let [b0 (nth b 0) b0' (sub-open-small-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-open-small-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (if (and (identical? b0' b0) (identical? b1' b1)) t [:shared (nth t 1) [b0' b1'] (nth t 3)])))))
                    (= cnt 3) (let [b0 (nth b 0) b0' (sub-open-small-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-open-small-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-open-small-rec b2 depth (dec rem) spec)]
                                        (if (nil? b2') nil
                                          (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2)) t [:shared (nth t 1) [b0' b1' b2'] (nth t 3)])))))))
                    (= cnt 4) (let [b0 (nth b 0) b0' (sub-open-small-rec b0 depth (dec rem) spec)]
                                (if (nil? b0') nil
                                  (let [b1 (nth b 1) b1' (sub-open-small-rec b1 depth (dec rem) spec)]
                                    (if (nil? b1') nil
                                      (let [b2 (nth b 2) b2' (sub-open-small-rec b2 depth (dec rem) spec)]
                                        (if (nil? b2') nil
                                          (let [b3 (nth b 3) b3' (sub-open-small-rec b3 depth (dec rem) spec)]
                                            (if (nil? b3') nil
                                              (if (and (identical? b0' b0) (identical? b1' b1) (identical? b2' b2) (identical? b3' b3)) t [:shared (nth t 1) [b0' b1' b2' b3'] (nth t 3)])))))))))
                    :else nil))
        t))))

(defn- substitute-tree [body args start end forward?]
  (let [n-args (- end start)]
    (if (= n-args 1)
      (let [arg (nth args start)
            arg-op (nth arg 0)
            atomic? (case arg-op :var true :sort true :const true :nat true :string true false)]
        (if atomic?
          (let [r (charge-sub-atomic-rec body 0 50000 0 64 1)]
            (cond
              (< r 0) (if-let [weights (charge-iter 50000 body 0 [args start end forward?])]
                        (sub-rec body 0 64 [args start end 1 forward? weights nil])
                        body)
              (= 0 (bit-and r 1)) body
              :else (let [res (sub-one-closed-rec body 0 64 arg forward?)]
                      (if (nil? res)
                        (sub-rec body 0 64 [args start end 1 forward? {} nil])
                        res))))
          (let [mr (measure-arg-rec arg 0 1024 0 64)]
            (if (>= mr 0)
              (let [arg-size (- 1024 (bit-shift-right mr 1))
                    arg-closed? (= 0 (bit-and mr 1))
                    r (charge-one-sized-rec body 0 50000 0 64 arg-size)]
                (cond
                  (< r 0) (if-let [weights (charge-iter 50000 body 0 [args start end forward?])]
                            (sub-rec body 0 64 [args start end 1 forward? weights (when-not arg-closed? (atom nil))])
                            body)
                  (= 0 (bit-and r 1)) body
                  arg-closed? (let [res (sub-one-closed-rec body 0 64 arg forward?)]
                                (if (nil? res)
                                  (sub-rec body 0 64 [args start end 1 forward? {0 [arg-size true]} nil])
                                  res))
                  (<= arg-size 64) (let [res (sub-open-small-rec body 0 64 [args start end 1 forward? 1])]
                                     (if (nil? res)
                                       (sub-rec body 0 64 [args start end 1 forward? {0 [arg-size false]} (atom nil)])
                                       res))
                  :else (sub-rec body 0 64 [args start end 1 forward? {0 [arg-size false]} (atom nil)])))
              (let [wcell (atom nil)
                    cspec [args start end 1 forward? wcell]
                    r (charge-sub-rec body 0 50000 0 64 cspec)
                    weights (cond
                              (< r 0) (charge-iter 50000 body 0 [args start end forward?])
                              (= 0 (bit-and r 1)) nil
                              :else (or @wcell {}))]
                (if weights
                  (let [k (get weights 0)]
                    (if (or (nil? k) (nth k 1))
                      (let [res (sub-one-closed-rec body 0 64 arg forward?)]
                        (if (nil? res)
                          (sub-rec body 0 64 [args start end 1 forward? weights nil])
                          res))
                      (sub-rec body 0 64 [args start end 1 forward? weights (atom nil)])))
                  body))))))
      (let [atomic? (all-atomic-args? args start end)]
        (if atomic?
          (let [r (charge-sub-atomic-rec body 0 50000 0 64 n-args)]
            (cond
              (< r 0) (if-let [weights (charge-iter 50000 body 0 [args start end forward?])]
                        (sub-rec body 0 64 [args start end n-args forward? weights nil])
                        body)
              (= 0 (bit-and r 1)) body
              :else (let [res (sub-closed-rec body 0 64 [args start end n-args forward?])]
                      (if (nil? res)
                        (sub-rec body 0 64 [args start end n-args forward? {} nil])
                        res))))
          (let [pm (premeasure-args args start end forward?)]
            (if pm
              (let [sizes (nth pm 0)
                    open-mask (nth pm 1)
                    max-open (nth pm 2)
                    r (charge-sized-rec body 0 50000 0 64 sizes)]
                (cond
                  (< r 0) (if-let [weights (charge-iter 50000 body 0 [args start end forward?])]
                            (sub-rec body 0 64 [args start end n-args forward? weights (when (not= 0 open-mask) (atom nil))])
                            body)
                  (= 0 (bit-and r 1)) body
                  (= open-mask 0) (let [res (sub-closed-rec body 0 64 [args start end n-args forward?])]
                                    (if (nil? res)
                                      (sub-rec body 0 64 [args start end n-args forward? {} nil])
                                      res))
                  (<= max-open 64) (let [res (sub-open-small-rec body 0 64 [args start end n-args forward? open-mask])]
                                     (if (nil? res)
                                       (let [weights (into {} (map (fn [j] [j [(nth sizes j) (= 0 (bit-and open-mask (bit-shift-left 1 j)))]]) (range n-args)))]
                                         (sub-rec body 0 64 [args start end n-args forward? weights (atom nil)]))
                                       res))
                  :else (let [weights (into {} (map (fn [j] [j [(nth sizes j) (= 0 (bit-and open-mask (bit-shift-left 1 j)))]]) (range n-args)))]
                          (sub-rec body 0 64 [args start end n-args forward? weights (atom nil)]))))
              (let [wcell (atom nil)
                    cspec [args start end n-args forward? wcell]
                    r (charge-sub-rec body 0 50000 0 64 cspec)
                    weights (cond
                              (< r 0) (charge-iter 50000 body 0 [args start end forward?])
                              (= 0 (bit-and r 1)) nil
                              :else (or @wcell {}))]
                (if weights
                  (if (any-open-weight? weights)
                    (sub-rec body 0 64 [args start end n-args forward? weights (atom nil)])
                    (let [res (sub-closed-rec body 0 64 [args start end n-args forward?])]
                      (if (nil? res)
                        (sub-rec body 0 64 [args start end n-args forward? weights nil])
                        res)))
                  body)))))))))

;; 100% pure, zero-TryPush fast substitution for native x86-64 JIT.
;; Returns the substituted term on the common path (< 50k nodes, depth <= 64, no non-empty :shared,
;; open args <= 64 nodes), or nil so `delayed-substitution` falls back to `delayed-retry`/`substitute`.
(defn- substitute-fast [body args start end forward?]
  (let [op (nth body 0)]
    (case op
      :sort body
      :const body
      :string body
      :nat body
      :var (let [i (nth body 1) n (- end start)]
             (if (>= i n)
               (if forward? nil [:var (- i n)])
               (let [arg (nth args (if forward? (+ start i) (- (dec end) i)))]
                 (case (nth arg 0)
                   :var arg
                   :sort arg
                   :const arg
                   :nat arg
                   :string arg
                   (if (>= (measure-arg-rec arg 0 1024 0 64) 0) arg nil)))))
      (let [n-args (- end start)]
        (if (= n-args 1)
          (let [arg (nth args start)
                arg-op (nth arg 0)
                atomic? (case arg-op :var true :sort true :const true :nat true :string true false)]
            (if atomic?
              (let [r (charge-sub-atomic-rec body 0 50000 0 64 1)]
                (cond
                  (< r 0) nil
                  (= 0 (bit-and r 1)) body
                  :else (sub-one-closed-rec body 0 64 arg forward?)))
              (let [mr (measure-arg-rec arg 0 1024 0 64)]
                (if (< mr 0)
                  nil
                  (let [arg-size (- 1024 (bit-shift-right mr 1))
                        arg-closed? (= 0 (bit-and mr 1))
                        r (charge-one-sized-rec body 0 50000 0 64 arg-size)]
                    (cond
                      (< r 0) nil
                      (= 0 (bit-and r 1)) body
                      arg-closed? (sub-one-closed-rec body 0 64 arg forward?)
                      (<= arg-size 64) (sub-open-small-rec body 0 64 [args start end 1 forward? 1])
                      :else nil))))))
          (let [atomic? (all-atomic-args? args start end)]
            (if atomic?
              (let [r (charge-sub-atomic-rec body 0 50000 0 64 n-args)]
                (cond
                  (< r 0) nil
                  (= 0 (bit-and r 1)) body
                  :else (sub-closed-rec body 0 64 [args start end n-args forward?])))
              (let [pm (premeasure-args args start end forward?)]
                (if (nil? pm)
                  nil
                  (let [sizes (nth pm 0)
                        open-mask (nth pm 1)
                        max-open (nth pm 2)
                        r (charge-sized-rec body 0 50000 0 64 sizes)]
                    (cond
                      (< r 0) nil
                      (= 0 (bit-and r 1)) body
                      (= open-mask 0) (sub-closed-rec body 0 64 [args start end n-args forward?])
                      (<= max-open 64) (sub-open-small-rec body 0 64 [args start end n-args forward? open-mask])
                      :else nil)))))))))))

(defn- substitute [body args start end forward?]
  (case (nth body 0)
    :sort body
    :const body
    :string body
    :nat body
    :var (let [i (nth body 1) n (- end start)]
           (if (>= i n)
             (do (when forward? (ensure! false :invalid-shared-node {}))
                 [:var (- i n)])
             (let [arg (nth args (if forward? (+ start i) (- (dec end) i)))]
               (case (nth arg 0)
                 :var arg
                 :sort arg
                 :const arg
                 :nat arg
                 :string arg
                 (do (charge 50000 arg 0 nil) arg)))))
    (substitute-tree body args start end forward?)))

(declare delayed-substitution)
(defn open
  ([body value] (substitute body [value] 0 1 false))
  ([env body value] (delayed-substitution env body [value] 0 1 false)))

;; Compact free indices into slots, in first-use order. Traversing nested
;; handles visits their argument vectors without expanding their templates.
;; This prevents an unused binder from growing every delayed substitution.
(defn- capture-var [i depth slots args]
  (let [index (- i depth)
        sm @slots
        slot (or (get sm index)
                 (let [av @args n (count av)]
                   (reset! slots (assoc sm index n))
                   (reset! args (conj av [:var index]))
                   n))]
    [:var (+ depth slot)]))

(defn- capture-rec [t depth rem slots args]
  (if (= rem 0)
    (rewrite t depth nil (fn [i d] (capture-var i d slots args)))
    (let [[op a b c] t]
      (case op
        :var (if (< a depth) t (capture-var a depth slots args))
        :app (let [a' (capture-rec a depth (dec rem) slots args)
                   b' (capture-rec b depth (dec rem) slots args)]
               (if (and (identical? a' a) (identical? b' b)) t [:app a' b']))
        :pi (let [a' (capture-rec a depth (dec rem) slots args)
                  b' (capture-rec b (inc depth) (dec rem) slots args)]
              (if (and (identical? a' a) (identical? b' b)) t [:pi a' b']))
        :lambda (let [a' (capture-rec a depth (dec rem) slots args)
                      b' (capture-rec b (inc depth) (dec rem) slots args)]
                  (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b']))
        :let (let [a' (capture-rec a depth (dec rem) slots args)
                   b' (capture-rec b depth (dec rem) slots args)
                   c' (capture-rec c (inc depth) (dec rem) slots args)]
               (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c']))
        :project (let [c' (capture-rec c depth (dec rem) slots args)]
                   (if (identical? c' c) t [:project a b c']))
        :shared (if (empty? b) t
                  [:shared a (mapv #(capture-rec % depth (dec rem) slots args) b) c])
        t))))

(defn capture [body]
  (let [slots (atom {}) args (atom [])
        compact (capture-rec body 0 64 slots args)]
    [compact @args]))

;; Restrict a variable substitution to its transitive support. Entries
;; refer only to the tail of the context, so one scan from newest to
;; oldest suffices. Preserve local definitions as well as their types.
(defn- collect-free [root out]
  (loop [pending [root 0 nil] acc out]
    (if-let [[t depth tail] pending]
      (let [[op a b c] t]
        (case op
          :var (recur tail (if (>= a depth) (conj acc (- a depth)) acc))
          :app (recur [a depth [b depth tail]] acc)
          :pi (recur [a depth [b (inc depth) tail]] acc)
          :lambda (recur [a depth [b (inc depth) tail]] acc)
          :let (recur [a depth [b depth [c (inc depth) tail]]] acc)
          :project (recur [c depth tail] acc)
          :shared (recur (reduce (fn [p v] [v depth p]) tail b) acc)
          (recur tail acc)))
      acc)))

(defn- dependencies [cache entry]
  (or (memo/lookup cache entry)
      (let [free (if (= :binding (nth entry 0))
                   (collect-free (nth entry 2) (collect-free (nth entry 1) #{}))
                   (collect-free entry #{}))]
        (memo/remember! cache entry (vec free)))))

(defn- renumber-rec [t depth old new positions rem]
  (if (= rem 0)
    (rewrite t depth nil (fn [i d]
                           (let [j (get positions (+ old (- i d)))]
                             (when-not (and (some? j) (>= j new))
                               (ensure! false :scope {:index i}))
                             [:var (+ d (- j new))])))
    (let [[op a b c] t]
      (case op
        :var (if (< a depth) t
               (let [j (get positions (+ old (- a depth)))]
                 (when-not (and (some? j) (>= j new))
                   (ensure! false :scope {:index a}))
                 [:var (+ depth (- j new))]))
        :app (let [a' (renumber-rec a depth old new positions (dec rem))
                   b' (renumber-rec b depth old new positions (dec rem))]
               (if (and (identical? a' a) (identical? b' b)) t [:app a' b']))
        :pi (let [a' (renumber-rec a depth old new positions (dec rem))
                  b' (renumber-rec b (inc depth) old new positions (dec rem))]
              (if (and (identical? a' a) (identical? b' b)) t [:pi a' b']))
        :lambda (let [a' (renumber-rec a depth old new positions (dec rem))
                      b' (renumber-rec b (inc depth) old new positions (dec rem))]
                  (if (and (identical? a' a) (identical? b' b)) t [:lambda a' b']))
        :let (let [a' (renumber-rec a depth old new positions (dec rem))
                   b' (renumber-rec b depth old new positions (dec rem))
                   c' (renumber-rec c (inc depth) old new positions (dec rem))]
               (if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c']))
        :project (let [c' (renumber-rec c depth old new positions (dec rem))]
                   (if (identical? c' c) t [:project a b c']))
        :shared (if (empty? b) t
                  [:shared a (mapv #(renumber-rec % depth old new positions (dec rem)) b) c])
        t))))

(defn- renumber [t old new positions]
  (renumber-rec t 0 old new positions 64))

(defn restrict [cache ctx args]
  (when (and (seq ctx) (vector? args) (every? #(= :var (first %)) args))
    (doseq [arg args]
      (let [i (second arg)]
        (ensure! (and (vector? arg) (= 2 (count arg)) (int? i) (<= 0 i) (< i (count ctx)))
                 :scope {:index i})))
    (let [used (loop [xs ctx i 0 needed (set (map second args))]
                 (if (seq xs)
                   (recur (rest xs) (inc i)
                          (if (contains? needed i)
                            (reduce (fn [s j] (conj s (+ i 1 j))) needed
                                    (dependencies cache (first xs)))
                            needed))
                   needed))]
      (when (< (count used) (count ctx))
        (let [slots (vec (sort used)) positions (zipmap slots (range (count slots)))
              entry (fn [i]
                      (let [x (nth ctx i)
                            remap #(renumber % (inc i) (inc (get positions i)) positions)]
                        (if (= :binding (first x))
                          [:binding (remap (second x)) (remap (nth x 2))]
                          (remap x))))]
          [(mapv entry slots) (mapv #(renumber % 0 0 positions) args) slots])))))

(defn weaken [t slots] (renumber t 0 0 slots))

(defn node-builder
  "Intern open templates within one declaration. Equal templates can
   occur under different binders. Each use retains its own arguments."
  [nodes decl]
  (let [templates (atom {}) signature (select-keys decl [:params :us])]
    (fn [id arity body]
      (let [[template args] (if (zero? arity) [body []] (capture body))
            key (or (get @templates template)
                    (let [k [(:name decl) id]]
                      (swap! templates assoc template k)
                      (swap! nodes assoc k [(count args) template signature])
                      k))]
        [:shared key args (:us decl)]))))

;; A shared proof node is a closure over its free de Bruijn indices.
;; Materialize one layer only. Nested nodes keep delayed substitutions.
(declare instance)
(defn- identity-bindings? [bindings arity]
  (loop [i 0]
    (if (= i arity) true
      (let [b (nth bindings i)]
        (if (and (= :var (nth b 0)) (= i (nth b 1)))
          (recur (inc i))
          false)))))

(defn realize [env id bindings levels]
  (let [[arity body decl] (or (get (:nodes env) id)
                              (when-let [table (cache-redexes env)] (get @table id)))]
    (when-not (and body (vector? bindings) (= arity (count bindings)))
      (ensure! false :invalid-shared-node {:id id}))
    ;; Specialize the template before inserting arguments from the caller.
    (let [template (instance decl levels body)]
      (if (identity-bindings? bindings arity)
        template
        (delayed-substitution env template bindings 0 arity true)))))

;; Pure loop-free level-vector specialization (handles 0..4 levels in native x86-64 JIT;
;; returns nil for >4 so `specialize` falls back to `rewrite` without blocking JIT!).
(defn- spec-levels [us b rem-budget]
  (let [n (count b)]
    (cond
      (= n 0) [b rem-budget]
      (= n 1) (let [l0 (nth b 0)
                    r0 (level/subst-rec us l0 1 rem-budget)
                    l0' (nth r0 0)]
                [(if (identical? l0' l0) b [l0']) (nth r0 1)])
      (= n 2) (let [l0 (nth b 0) l1 (nth b 1)
                    r0 (level/subst-rec us l0 1 rem-budget)
                    l0' (nth r0 0)
                    r1 (level/subst-rec us l1 1 (nth r0 1))
                    l1' (nth r1 0)]
                [(if (and (identical? l0' l0) (identical? l1' l1)) b [l0' l1']) (nth r1 1)])
      (= n 3) (let [l0 (nth b 0) l1 (nth b 1) l2 (nth b 2)
                    r0 (level/subst-rec us l0 1 rem-budget)
                    l0' (nth r0 0)
                    r1 (level/subst-rec us l1 1 (nth r0 1))
                    l1' (nth r1 0)
                    r2 (level/subst-rec us l2 1 (nth r1 1))
                    l2' (nth r2 0)]
                [(if (and (identical? l0' l0) (identical? l1' l1) (identical? l2' l2)) b [l0' l1' l2']) (nth r2 1)])
      (= n 4) (let [l0 (nth b 0) l1 (nth b 1) l2 (nth b 2) l3 (nth b 3)
                    r0 (level/subst-rec us l0 1 rem-budget)
                    l0' (nth r0 0)
                    r1 (level/subst-rec us l1 1 (nth r0 1))
                    l1' (nth r1 0)
                    r2 (level/subst-rec us l2 1 (nth r1 1))
                    l2' (nth r2 0)
                    r3 (level/subst-rec us l3 1 (nth r2 1))
                    l3' (nth r3 0)]
                [(if (and (identical? l0' l0) (identical? l1' l1) (identical? l2' l2) (identical? l3' l3)) b [l0' l1' l2' l3']) (nth r3 1)])
      :else nil)))

;; Pure zero-atom, JIT-eligible specialization (returns [term remaining-budget],
;; or nil on depth > 64 or non-empty :shared so `specialize` falls back to `rewrite`).
(defn- spec-pure-rec [t us rem bud]
  (if (= rem 0)
    nil
    (let [op (nth t 0)]
      (case op
        :sort (let [a (nth t 1)
                    r (level/subst-rec us a 1 bud)
                    a' (nth r 0)]
                [(if (identical? a' a) t [:sort a']) (nth r 1)])
        :const (let [b (nth t 2)]
                 (if (empty? b)
                   [t bud]
                   (let [r (spec-levels us b bud)]
                     (if (nil? r) nil
                       (let [b' (nth r 0)]
                         [(if (identical? b' b) t [:const (nth t 1) b']) (nth r 1)])))))
        :metadata (spec-pure-rec (nth t 1) us (dec rem) bud)
        :app (let [a (nth t 1) b (nth t 2)
                   r1 (spec-pure-rec a us (dec rem) bud)]
               (if (nil? r1) nil
                 (let [a' (nth r1 0)
                       r2 (spec-pure-rec b us (dec rem) (nth r1 1))]
                   (if (nil? r2) nil
                     (let [b' (nth r2 0)]
                       [(if (and (identical? a' a) (identical? b' b)) t [:app a' b']) (nth r2 1)])))))
        :pi (let [a (nth t 1) b (nth t 2)
                  r1 (spec-pure-rec a us (dec rem) bud)]
              (if (nil? r1) nil
                (let [a' (nth r1 0)
                      r2 (spec-pure-rec b us (dec rem) (nth r1 1))]
                  (if (nil? r2) nil
                    (let [b' (nth r2 0)]
                      [(if (and (identical? a' a) (identical? b' b)) t [:pi a' b']) (nth r2 1)])))))
        :lambda (let [a (nth t 1) b (nth t 2)
                      r1 (spec-pure-rec a us (dec rem) bud)]
                  (if (nil? r1) nil
                    (let [a' (nth r1 0)
                          r2 (spec-pure-rec b us (dec rem) (nth r1 1))]
                      (if (nil? r2) nil
                        (let [b' (nth r2 0)]
                          [(if (and (identical? a' a) (identical? b' b)) t [:lambda a' b']) (nth r2 1)])))))
        :let (let [a (nth t 1) b (nth t 2) c (nth t 3)
                   r1 (spec-pure-rec a us (dec rem) bud)]
               (if (nil? r1) nil
                 (let [a' (nth r1 0)
                       r2 (spec-pure-rec b us (dec rem) (nth r1 1))]
                   (if (nil? r2) nil
                     (let [b' (nth r2 0)
                           r3 (spec-pure-rec c us (dec rem) (nth r2 1))]
                       (if (nil? r3) nil
                         (let [c' (nth r3 0)]
                           [(if (and (identical? a' a) (identical? b' b) (identical? c' c)) t [:let a' b' c']) (nth r3 1)])))))))
        :project (let [c (nth t 3)
                       r1 (spec-pure-rec c us (dec rem) bud)]
                   (if (nil? r1) nil
                     (let [c' (nth r1 0)]
                       [(if (identical? c' c) t [:project (nth t 1) (nth t 2) c']) (nth r1 1)])))
        :shared (let [b (nth t 2) c (nth t 3)
                      cr (spec-levels us c bud)]
                  (if (nil? cr) nil
                    (let [c' (nth cr 0) bud0 (nth cr 1) cnt (count b)]
                      (cond
                        (= cnt 0) [(if (identical? c' c) t [:shared (nth t 1) b c']) bud0]
                        (= cnt 1) (let [b0 (nth b 0) r0 (spec-pure-rec b0 us (dec rem) bud0)]
                                    (if (nil? r0) nil
                                      (let [b0' (nth r0 0)]
                                        [(if (and (identical? c' c) (identical? b0' b0)) t [:shared (nth t 1) [b0'] c']) (nth r0 1)])))
                        (= cnt 2) (let [b0 (nth b 0) r0 (spec-pure-rec b0 us (dec rem) bud0)]
                                    (if (nil? r0) nil
                                      (let [b0' (nth r0 0) b1 (nth b 1) r1 (spec-pure-rec b1 us (dec rem) (nth r0 1))]
                                        (if (nil? r1) nil
                                          (let [b1' (nth r1 0)]
                                            [(if (and (identical? c' c) (identical? b0' b0) (identical? b1' b1)) t [:shared (nth t 1) [b0' b1'] c']) (nth r1 1)])))))
                        :else nil))))
        [t bud]))))

(defn specialize [us t]
  (let [bindings (or us {})
        res (spec-pure-rec t bindings 64 50000)]
    (if (nil? res)
      (rewrite t 0 (level/specializer bindings) nil)
      (nth res 0))))

(defn leaf-specializer
  "Fast leaf transform for `logic.lean/term`: leaves without non-trivial universe
   expressions (`:var`, `:nat`, `:string`, `:sort :zero`, empty-`us` `:const`)
   return in O(1) without allocating a level budget or walking `rewrite`."
  [us]
  (let [levels (level/specializer (or us {}))]
    (fn [t]
      (case (nth t 0)
        :sort (let [a (nth t 1)]
                (if (= :zero a) t [:sort (levels a)]))
        :const (let [b (nth t 2)]
                 (if (empty? b) t [:const (nth t 1) (mapv levels b)]))
        t))))

(defn instance [d us t]
  (when-not (= (count (:params d)) (count us))
    (ensure! false :universe-arity {:params (:params d) :us us}))
  ;; Admission already validated universes and stripped metadata.
  ;; Reusing an identical parameter assignment preserves term sharing.
  (if (or (empty? us) (= us (:us d))) t
    (specialize (zipmap (:params d) us) t)))

(defn- instance-type-miss [cache key d us t]
  (memo/remember! cache key (specialize (zipmap (:params d) us) t)))

(defn instance-type
  "Memoized constant type instantiation preserving pointer identity across calls."
  [env d us]
  (when-not (= (count (:params d)) (count us))
    (ensure! false :universe-arity {:params (:params d) :us us}))
  (let [t (:type d)]
    (if (or (empty? us) (= us (:us d))) t
      (if-let [cache (:instances env)]
        (let [key [(:name d) us]]
          (or (memo/lookup cache key)
              (instance-type-miss cache key d us t)))
        (specialize (zipmap (:params d) us) t)))))

(defn apps [f args] (reduce (fn [t x] [:app t x]) f args))
(defn spine [t]
  (let [[op a b] t]
    (if (= :app op)
      (if (= :app (nth a 0))
        (loop [f a args (cons b nil)]
          (let [[op2 a2 b2] f]
            (if (= :app op2)
              (recur a2 (cons b2 args))
              [f (vec args)])))
        [a [b]])
      [t []])))

(declare whnf equal? instantiate)

;; For a singleton proposition with no fields the major proof is irrelevant
;; only after its indices agree with those of the canonical constructor.
(defn- k-reduction [env d us args]
  (when-let [ctor (:singleton-proof d)]
    (let [ty (instance ctor (vec (take-last (count (:params ctor)) us)) (:type ctor))
          result (reduce (fn [t a] (open env (nth t 2) a)) ty (take (:parameters d) args))
          actual (drop (:parameters d) (second (spine result)))
          wanted (take (- (:major d) (:prefix d)) (drop (:prefix d) args))]
      ;; Index conversion may consult local types, even when no local
      ;; definitions exist. A result enclosing this step must stay out
      ;; of the context-independent head cache, including a stuck result.
      (when-let [checks (cache-index-checks env)]
        (when (not= actual wanted)
          (swap! checks inc)))
      (when (and (= (count actual) (count wanted)) (every? true? (map #(equal? env %1 %2) actual wanted)))
        (get (:rules d) (:name ctor))))))
(defn- iota [env d us args major]
  (let [i (:major d)]
    (when (< i (count args))
      (let [[[op ctor] fields] (spine major)
            [family sole size] (:structure d)
            direct (when (= op :const) (get (:rules d) ctor))
            rule (or direct (get (:rules d) sole) (k-reduction env d us args))]
        (when rule
          (let [[arity body] rule
                xs (concat (take (:prefix d) args)
                           (if direct (drop (:parameters d) fields)
                             (when sole (map (fn [j] [:project family j (nth args i)]) (range size)))))
                extra (drop (inc i) args)]
            ;; A partially applied constructor cannot borrow a parameter
            ;; or field from the eliminator's trailing arguments.
            (when (and (or (not direct) (<= (:parameters d) (count fields)))
                       (= arity (count xs)))
              (apps (instantiate env (instance d us body) (vec xs) 0 arity) extra))))))))

;; Recognize concrete numerals without expanding millions of successors.
(defn- predecessor [s]
  (loop [i (dec (count s)) trailing ""]
    (let [digit (parse-long (subs s i (inc i)))]
      (if (zero? digit) (recur (dec i) (str "9" trailing))
        (str (subs s 0 i) (if (and (zero? i) (= 1 digit) (seq trailing)) "" (str (dec digit))) trailing)))))

;; Promote a suffix before it can overflow a host word. The bounded
;; decimal operations return nil on overflow, leaving ordinary reduction.
(defn- add-offset [x y]
  (if (and (int? x) (int? y))
    (let [n (+ x y)] (if (<= n 999999999999) n (str n)))
    (decimal/calculate "add" x y)))

(defn- subtract-offset [x y]
  (if (and (int? x) (int? y)) (- x y)
    (decimal/calculate "sub" x y)))

(defn- offset-less? [x y]
  (if (and (int? x) (int? y)) (< x y) (decimal/less? x y)))

(defn- literal-value [term]
  (let [s (second term)]
    (if (<= (count s) 12) (parse-long s) s)))

;; Keep a certified addition on a neutral base compact. A concrete
;; suffix represents that many applications of Nat.succ to the base.
(defn- offset [env value]
  (loop [v value acc 0]
    (cond
      (= :nat (first v))
      (when-let [n (add-offset acc (literal-value v))] [nil n])
      (and (= :app (first v)) (= :app (first (second v)))
           (= [:const ["Nat" "add"] []] (second (second v)))
           (contains? (:arithmetic env) ["Nat" "add"])
           (= :nat (first (nth v 2))))
      (when-let [n (add-offset acc (literal-value (nth v 2)))]
        (recur (nth (second v) 2) n))
      :else
      (let [[head args] (spine (whnf env v))]
        (cond
          (= head [:const ["Nat" "zero"] []]) [nil acc]
          (and (= head [:const ["Nat" "succ"] []]) (= 1 (count args)))
          (when-let [n (add-offset acc 1)] (recur (first args) n))
          :else [v acc])))))

(defn- plus [base n]
  (if (or (= n 0) (= n "0")) base (apps [:const ["Nat" "add"] []] [base [:nat (str n)]])))

(defn- bounded-product [a b]
  (if (= a 0) 0 (when (and (not= a 0) (<= b (quot 1000000000000 a))) (* a b))))

(defn- closed [env t]
  (when-let [[base n] (offset env t)] (when-not base n)))

;; A positive divisor decreases the dividend at least once per
;; recursive step. With fuel greater than x the zero-fuel case is
;; unreachable. Leave open, short-fuel and zero-divisor calls alone.
(defn- divide [env name args]
  (when (and (= 3 (count name)) (= 5 (count args)) (contains? (:arithmetic env) name))
    (when-let [y (closed env (first args))]
      (when (or (string? y) (pos? y))
        (when-let [x (closed env (nth args 3))]
          (when-let [fuel (closed env (nth args 2))]
            (let [quotient? (= name ["Nat" "div" "go"])]
              (if (or (string? x) (string? y) (string? fuel))
                (when (decimal/less? x fuel)
                  (when-let [n (decimal/calculate (if quotient? "div" "mod") x y)] [:nat n]))
                (when (< x fuel)
                  [:nat (str (if quotient? (quot x y) (mod x y)))])))))))))

(defn- small-result [op x y]
  (if (or (= "ble" op) (= "beq" op))
    (let [yes (if (= op "ble") (<= x y) (= x y))]
      [:const ["Bool" (if yes "true" "false")] []])
    (when-let [result
               (case op
                 "add" (when (<= (+ x y) 1000000000000) (+ x y))
                 "sub" (max 0 (- x y))
                 "mul" (bounded-product x y)
                 "pow" (when (<= y 64)
                         (reduce (fn [z _] (when z (bounded-product z x))) 1 (range y)))
                 nil)]
      [:nat (str result)])))

;; Only certified closed operations enter the decimal path. The word
;; path stays cheap for small inputs. Overflow or a large literal can
;; use bounded decimal arithmetic without a floating-point conversion.
(defn- closed-result [op x y]
  (or (when (and (int? x) (int? y)) (small-result op x y))
      (if (or (= "ble" op) (= "beq" op))
        (let [yes (if (= op "ble") (not (decimal/less? y x)) (= (str x) (str y)))]
          [:const ["Bool" (if yes "true" "false")] []])
        (when-let [n (decimal/calculate op x y)] [:nat n]))))

;; Avoid expanding thousands of predecessor calls on an unknown value.
;; With a concrete RHS we can strip the entire smaller successor suffix.
;; With a neutral RHS even simultaneous cancellation need not hold by
;; conversion. Preserve both sides and retry ordinary unfolding in equal?.
(defn- compact-difference [base x other y]
  (let [lhs (if other (if base (plus base x) [:nat (str x)]) base)
        rhs (if other (plus other y) [:nat (str (subtract-offset y x))])]
    [:stuck (apps [:const ["Nat" "sub"] []] [lhs rhs])]))

(defn- addition [env lhs rhs]
  ;; Addition recurses on its right operand. Looking through the left
  ;; operand first recursively forces every preceding addition of an
  ;; open multiplication. Preserve it until a consumer needs the tail.
  (when-let [y (closed env rhs)]
    ;; A closed left operand with a large right operand can hide a closed sum
    ;; (e.g. BitVec/Int32/Char arithmetic). Preserve open terms so an open
    ;; multiplication is not forced eagerly.
    (or (when (or (= :nat (first lhs)) (= lhs [:const ["Nat" "zero"] []]) (string? y)
                  (and (> y 32) (closed-terms? [lhs] 256)))
          (when-let [x (closed env lhs)] (closed-result "add" x y)))
        (if (or (= y 0) (= y "0")) lhs
          [:app [:const ["Nat" "succ"] []] (plus lhs (subtract-offset y 1))]))))

(defn- zero-offset? [x] (or (= x 0) (= x "0")))

(defn- open-compare [env op base x other y]
  ;; Cancel common successor suffixes using certified ble/beq equations:
  ;; ble (succ a) (succ b) = ble a b, ble 0 b = true, ble (succ a) 0 = false;
  ;; beq (succ a) (succ b) = beq a b, beq 0 (succ b) = false, beq (succ a) 0 = false.
  (when (contains? (:arithmetic env) ["Nat" "add"])
    (let [x-less? (offset-less? x y)
          m (if x-less? x y)
          rx (if x-less? 0 (subtract-offset x y))
          ry (if x-less? (subtract-offset y x) 0)]
      (when (and rx ry)
        (cond
          (and (nil? base) (zero-offset? rx))
          (if (= op "ble")
            [:const ["Bool" "true"] []]
            (when-not (zero-offset? ry) [:const ["Bool" "false"] []]))

          (and (nil? other) (zero-offset? ry) (not (zero-offset? rx)))
          [:const ["Bool" "false"] []]

          (not (zero-offset? m))
          (apps [:const ["Nat" op] []]
                [(if base (plus base rx) [:nat (str rx)])
                 (if other (plus other ry) [:nat (str ry)])])

          :else nil)))))

(defn- calculate [env name args]
  (when (and (contains? (:arithmetic env) name) (= 2 (count name) (count args)))
    (let [op (second name) [lhs rhs] args]
      (if (= op "add")
        (addition env lhs rhs)
        (when-let [[base x] (offset env lhs)]
          (when (or (nil? base) (= "sub" op) (= "ble" op) (= "beq" op))
            (when-let [[other y] (offset env rhs)]
              (cond
                (and (nil? other) (nil? base)) (closed-result op x y)
                (or (= op "ble") (= op "beq")) (open-compare env op base x other y)
                (not (and (= op "sub") (contains? (:arithmetic env) ["Nat" "add"]))) nil
                ;; pred (succ t) cancels one step. Only a concrete
                ;; right operand licenses iterating this equation.
                (and (nil? other) (not (offset-less? x y)))
                (plus base (subtract-offset x y))
                (and (not (:expand-open env)) (offset-less? 32 y))
                (compact-difference base x other y)))))))))

(defn string-term [s]
  (let [char [:const ["Char"] []]
        nil-list [:app [:const ["List" "nil"] [:zero]] char]
        add (fn [xs code]
              (apps [:const ["List" "cons"] [:zero]]
                    [char [:app [:const ["Char" "ofNat"] []] [:nat (str code)]] xs]))]
    [:app [:const ["String" "ofList"] []]
     (reduce add nil-list (reverse (String/to_charlist s)))]))

(defn instantiate
  "Open a telescope body under arguments [start,end) simultaneously.
   All arguments are in the caller context and never rewrite one another.
   With a judgment, oversized substitutions may retain local handles."
  ([body args start end]
   (if (= start end) body (substitute body args start end false)))
  ([env body args start end]
   (delayed-substitution env body args start end false)))

;; Abstract both free variables and concrete :nat literals into slots
;; for judgment-local :beta templates so repeated iterations over
;; different numerals reuse one template without exhausting :beta-storage.
(defn- capture-slot [key val depth slots args]
  (let [sm @slots
        slot (or (get sm key)
                 (let [av @args n (count av)]
                   (reset! slots (assoc sm key n))
                   (reset! args (conj av val))
                   n))]
    [:var (+ depth slot)]))

(defn- capture-beta-iter [root initial slots args]
  (loop [t root depth initial stack nil returning false]
    (if returning
      (if-let [[op parent d a b c] stack]
        (case op
          :right (recur b d [:pair parent d a t] false)
          :pair (recur [a b t] d parent true)
          :value (recur a d [:body parent d t b] false)
          :body (recur b (inc d) [:let parent d a t] false)
          :let (recur [:let a b t] d parent true)
          :project (recur [:project a b t] d parent true)
          :shared (let [vs (conj c t) i (count vs)]
                    (if (= i (count b))
                      (recur [:shared (second a) vs (nth a 3)] d parent true)
                      (recur (nth b i) d [:shared parent d a b vs] false)))
          t)
        t)
      (let [[op a b c] t]
        (case op
          :var (recur (if (< a depth) t (capture-slot (- a depth) [:var (- a depth)] depth slots args)) depth stack true)
          :nat (recur (capture-slot t t depth slots args) depth stack true)
          :pi (recur a depth [:right stack (inc depth) op b] false)
          :lambda (recur a depth [:right stack (inc depth) op b] false)
          :app (recur a depth [:right stack depth op b] false)
          :let (recur a depth [:value stack depth b c] false)
          :project (recur c depth [:project stack depth a b] false)
          :shared (if (seq b)
                    (recur (first b) depth [:shared stack depth t b []] false)
                    (recur t depth stack true))
          (recur t depth stack true))))))

(defn- capture-beta-rec [t depth rem slots args]
  (if (= rem 0)
    (capture-beta-iter t depth slots args)
    (let [[op a b c] t]
      (case op
        :var (if (< a depth) t (capture-slot (- a depth) [:var (- a depth)] depth slots args))
        :nat (capture-slot t t depth slots args)
        :app [:app (capture-beta-rec a depth (dec rem) slots args)
                   (capture-beta-rec b depth (dec rem) slots args)]
        :pi [:pi (capture-beta-rec a depth (dec rem) slots args)
                 (capture-beta-rec b (inc depth) (dec rem) slots args)]
        :lambda [:lambda (capture-beta-rec a depth (dec rem) slots args)
                         (capture-beta-rec b (inc depth) (dec rem) slots args)]
        :let [:let (capture-beta-rec a depth (dec rem) slots args)
                   (capture-beta-rec b depth (dec rem) slots args)
                   (capture-beta-rec c (inc depth) (dec rem) slots args)]
        :project [:project a b (capture-beta-rec c depth (dec rem) slots args)]
        :shared (if (empty? b) t
                  [:shared a (mapv #(capture-beta-rec % depth (dec rem) slots args) b) c])
        t))))

(defn- capture-beta [body]
  (let [slots (atom {}) args (atom [])
        compact (capture-beta-rec body 0 64 slots args)]
    [compact @args]))

(defn- store-beta [table arg]
  (charge 50000 arg 0 nil)
  (let [[body slots] (capture-beta arg)
        entry [(count slots) body {:params [] :us []}]
        ;; Compare templates only. The new handle keeps its own slots.
        ;; At most 64 entries are searched, even on a miss.
        tmap @table
        known (some (fn [[id stored]] (when (= entry stored) id)) tmap)
        id (or known [:beta (count tmap)])]
    (when-not known
      (when-not (< (second id) 64)
        (ensure! false :expansion-budget {:phase :beta-storage}))
      (reset! table (assoc tmap id entry)))
    [:shared id slots []]))

;; A recursor step can duplicate its motive and branches before reducing
;; the recursive call. Keep those arguments in this judgment only. Their
;; levels are already instantiated and only free local variables travel
;; with each use. Imported template IDs always start with a Lean name.
(defn- suspend [table arg]
  (case (nth arg 0)
    :var arg
    :const arg
    :nat arg
    :sort arg
    :string arg
    :shared (let [slots (nth arg 2)]
              (if (and (<= (count slots) 1)
                       (every? #(let [op (nth % 0)] (or (= :var op) (= :nat op))) slots))
                arg
                (store-beta table arg)))
    (store-beta table arg)))

;; Opening a shared node can duplicate an argument just like opening
;; a lambda. Preserve the slot order on both attempts. A retry can
;; only replace the caller's arguments by judgment-local handles.
(defn- delayed-retry [env body args start end forward?]
  (try (substitute body args start end forward?)
       (catch Exception e
         (let [table (cache-redexes env)]
           (if (and table (= :expansion-budget (:reason (ex-data e))))
             ;; The failed charge may have stopped before visiting the
             ;; whole body. Bound that scan independently, then suspend
             ;; only referenced slots in their original argument order.
             (let [_ (charge 50000 body 0 nil)
                   used (set (map second (second (capture body))))
                   slots (mapv (fn [i]
                                 (let [v (nth args i)
                                       j (if forward? (- i start) (- (dec end) i))]
                                   (if (contains? used j) (suspend table v) v)))
                               (range start end))]
               (substitute body slots 0 (count slots) forward?))
             (throw e))))))

(defn- delayed-substitution [env body args start end forward?]
  (if (= start end) body
    (case (nth body 0)
      :sort body
      :const body
      :nat body
      :string body
      (let [fast (substitute-fast body args start end forward?)]
        (if (some? fast)
          fast
          (if (cache-redexes env)
            (delayed-retry env body args start end forward?)
            (substitute body args start end forward?)))))))

;; The telescope shape is independent of universe arguments. Only
;; specialize the part that survives, before inserting any caller terms.
(defn- apply-body [env head args project? decl us]
  (loop [body head n 0]
    (if (and (< n (count args)) (= :lambda (first body)))
      (recur (nth body 2) (inc n))
      (let [result (instantiate env (if decl (instance decl us body) body) args 0 n)]
        (cond
          (= n (count args)) result
          ;; A projector can leave the selected function's arguments
          ;; untouched while forcing its receiver. On a neutral receiver
          ;; rebuild the instantiated projection, never the original call.
          (and project? (= :project (first result)))
          (let [[_ name index value] result]
            [:force value :project (get (:defs env) name) (subvec args n (count args)) index result])
          :else (apps result (drop n args)))))))

(defn- beta [env head args project?] (apply-body env head args project? nil nil))

(defn- branch-template [rec us args ctor [arity rule]]
  ;; The constructor fields are fresh variables inside the wrapper
  ;; telescope. Lift all references to the original parameters.
  (let [n (- arity (:prefix rec))]
    (ensure! (<= 0 n 8) :dispatch-limit {})
    (let [fields (mapv (fn [i] [:var (- (dec n) i)]) (range n))
          values (into (mapv #(lift % n) (take (:prefix rec) args)) fields)
          body (instantiate (instance rec us rule) values 0 arity)
          [head xs] (spine body)
          reduced (if (and (seq xs) (= :lambda (first head)))
                    (beta {} head xs false) body)]
      (charge 512 reduced 0 nil)
      [ctor [n reduced]])))

;; Only compile already checked transparent wrappers ending exactly
;; at the major argument of a reconstructed multi-constructor recursor.
;; The result contains the wrapper arity, position of its major, number
;; of constructor parameters and a table indexed by constructor name.
;; Any size cutoff here leaves ordinary delta and iota reduction intact.
(defn compile-cases [env body]
  (loop [t body n 0]
    (cond
      (> n 12) nil
      (= :lambda (first t)) (recur (nth t 2) (inc n))
      (and (pos? n) (= :app (first t)))
      (let [[[op name us] args] (spine t)
            rec (when (= :const op) (get (:defs env) name))]
        (when (and (= :rec (:kind rec))
                   (not (:structure rec)) (not (:singleton-proof rec))
                   (= (inc (:major rec)) (count args))
                   (<= 2 (count (:rules rec)) 8) (= :var (first (peek args)))
                   (<= 0 (second (peek args)) (dec n)))
          (try
            (charge 512 t 0 nil)
            (let [rules (into {} (map (fn [[ctor r]] (branch-template rec us args ctor r))
                                      (:rules rec)))]
              [n (- (dec n) (second (peek args))) (:parameters rec) rules])
            (catch Exception e
              (when-not (contains? #{:dispatch-limit :expansion-budget :universe-budget}
                                   (:reason (ex-data e))) (throw e))
              nil))))
      :else nil)))

(defn- dispatch [env d us args major]
  (let [[n _ skip rules] (:dispatch d)
        [[op ctor] fields] (spine major)]
    (when (= op :const)
      (when-let [[k body] (get rules ctor)]
        (when (= (+ skip k) (count fields))
          (let [values (into (subvec args 0 n) (drop skip fields))
                result (instantiate env (instance d us body) values 0 (+ n k))]
            (apps result (drop n args))))))))

;; A compiled call with no matching constructor is stuck after delta
;; and beta. Restore that application with the original major. K and
;; structure reduction are excluded when the table is constructed.
(defn- residual [env frame parent]
  (let [[_ _ tag d args us projection] frame]
    (case tag
      :project (if projection (apps projection args) parent)
      :dispatch (beta env (instance d us (:body d)) args false)
      parent)))

(defn- local-value [env i]
  (let [ctx (:ctx env)]
    (when (and ctx (< i (count ctx)))
      (let [entry (nth ctx i)]
        (when (= :binding (nth entry 0)) (nth entry 2))))))

;; Compact values and source literals need the same constructors.
(defn natural-literals? [env]
  (let [nat [:const ["Nat"] []]
        defs (:defs env)
        z (get defs ["Nat" "zero"])
        s (get defs ["Nat" "succ"])]
    (and (= :ctor (:kind z) (:kind s)) (= nat (:type z)) (= [:pi nat nat] (:type s)))))

;; A let-bound natural may feed another division or occur on both
;; sides of an addition. Check the actual uses before forcing the value.
;; An inconclusive bounded scan leaves ordinary substitution in place.
(defn- used-at-least? [body required]
  (loop [todo [body 0 nil] need required left 50000]
    (cond
      (zero? need) true
      (or (nil? todo) (zero? left)) false
      :else
      (let [[[op a b c] depth tail] todo n (dec left)]
        (case op
          :var (recur tail (if (= a depth) (dec need) need) n)
          :app (recur [b depth [a depth tail]] need n)
          :pi (recur [b (inc depth) [a depth tail]] need n)
          :lambda (recur [b (inc depth) [a depth tail]] need n)
          :let (recur [c (inc depth) [b depth [a depth tail]]] need n)
          :project (recur [c depth tail] need n)
          :shared (if (<= (count b) n)
                    (recur (reduce (fn [xs t] [t depth xs]) tail b) need n) false)
          (recur tail need n))))))

(defn- share-value? [env type value body]
  (when (and (= type [:const ["Nat"] []]) (= :app (first value)) (natural-literals? env))
    (let [[op name] (first (spine value))]
      (cond
        (= :lambda op) (used-at-least? body 2)
        (and (= :const op) (= ["HDiv" "hDiv"] name)) (used-at-least? body 1)
        :else false))))

(def ^:private quot-major {["Quot" "lift"] 5 ["Quot" "ind"] 4})

(defn- reduction-budget! [env]
  (throw (ex-info "Reduction budget"
                  {:reason :reduction-budget
                   :cache-entries {:inference (memo/entries (cache-inferred env))
                                   :equations (memo/entries (cache-equations env))
                                   :heads (memo/entries (cache-heads env))}})))

(defn- congruence-stop! []
  (throw (ex-info "Unfold" {:reason :congruence-stop})))

(defn- head-step [env t]
  (let [fuel (:fuel env)
        left (dec @fuel)]
    (reset! fuel left)
    (when-not (pos? left) (reduction-budget! env))
    (when-let [stop (:congruence-stop env)]
      (when (< left stop) (congruence-stop!))))
  (let [[head args] (spine t)
        [op a b c] head]
    (case op
      :var (when-let [value (local-value env a)] (apps (lift value (inc a)) args))
      :shared (apps (realize env a b c) args)
      :string (string-term a)
      :nat (if (= "0" a) [:const ["Nat" "zero"] []]
             [:app [:const ["Nat" "succ"] []] [:nat (predecessor a)]])
      :lambda (when (seq args) (beta env head args true))
      :let (if (share-value? env a b c)
             [:force b :nat-let c args b]
             (apps (open env c b) args))
      :const (let [d (get (:defs env) a)]
               (case (:kind d)
                 ;; Apply supplied arguments directly to a transparent
                 ;; lambda telescope before rebuilding the residual spine.
                 :def (or (calculate env a args) (divide env a args)
                          (when-let [[n i] (:dispatch d)]
                            (when (<= n (count args)) [:force (nth args i) :dispatch d args b]))
                          (apply-body env (:body d) args true d b))
                 :quot (let [i (quot-major a)]
                         (when (and i (< i (count args)))
                           [:force (nth args i) :quot i args]))
                 :rec (let [i (:major d)]
                        (when (< i (count args)) [:force (nth args i) :rec d args b]))
                 nil))
      :project [:force c :project (get (:defs env) a) args b]
      nil)))

(defn- resume-head [env [_ _ op info args b] major]
  (case op
    ;; Divisions and lambda applications only select the evaluation order.
    ;; Compact the value only after ordinary reduction proves a numeral.
    :nat-let (apps (open env info (if-let [v (closed env major)] [:nat (str v)] b)) args)
    :dispatch (dispatch env info b args major)
    :rec (iota env info b args major)
    :quot (let [[[k ctor] fields] (spine major)]
            (when (and (= :const k) (= ctor ["Quot" "mk"]))
              (apps (nth args 3) (cons (nth fields 2) (drop (inc info) args)))))
    :project (let [[[k name] fields] (spine major)]
               (when (and (= k :const) (= name (:projection-ctor info)))
                 (beta env (nth fields (+ (:parameters info) b)) args false)))
    nil))

;; Neutral applications already have a weak head form. In particular,
;; hashing a large dependent type just to rediscover the same inductive
;; head can cost more than comparing its arguments.
(defn- normal-head? [env term]
  (let [defs (:defs env) ctx (:ctx env) sc (:scope env)
        no-bindings? (and sc (not (nth sc 2))
                          (or (identical? ctx (nth sc 0))
                              (and (empty? ctx) (empty? (nth sc 0)))))]
    (loop [head term applied false]
      (let [op (nth head 0)]
        (case op
          :app (recur (nth head 1) true)
          :var (if (or no-bindings? (nil? ctx))
                 true
                 (let [a (nth head 1)]
                   (if (< a (count ctx))
                     (not= :binding (nth (nth ctx a) 0))
                     true)))
          :sort true
          :pi true
          :lambda (not applied)
          :const (let [k (:kind (get defs (nth head 1)))]
                   (and (not= :def k) (not= :rec k) (not= :quot k)))
          false)))))

(defn- entry-closed? [entry]
  (let [ty (if (= :binding (nth entry 0)) (nth entry 1) entry)]
    (case (nth ty 0)
      :sort true
      :const true
      :nat true
      :string true
      false)))

(defn- has-bindings? [ctx]
  (if (vector? ctx)
    (let [n (count ctx)]
      (loop [i 0]
        (if (= i n)
          false
          (if (= :binding (nth (nth ctx i) 0)) true (recur (inc i))))))
    (loop [xs ctx]
      (if (seq xs)
        (if (= :binding (nth (first xs) 0)) true (recur (rest xs)))
        false))))

(defn in-scope [env ctx]
  (let [cache (cache-inferred env)
        sc (:scope env)]
    (if (and sc
             (identical? cache (nth sc 1))
             (or (identical? ctx (nth sc 0))
                 (and (empty? ctx) (empty? (nth sc 0))))
             (or (nil? cache) (some? (nth sc 3))))
      (if (or (identical? ctx (:ctx env)) (and (empty? ctx) (empty? (:ctx env))))
        env
        (assoc env :ctx ctx))
      (if (empty? ctx)
        (assoc env :ctx ctx :scope [ctx cache false (when cache 0) 0])
        (let [hb (has-bindings? ctx)
              sid (when cache (memo/scope! cache ctx))]
          (assoc env :ctx ctx :scope [ctx cache hb sid 0]))))))

(defn under [env domain]
  (let [prev-ctx (:ctx env)
        ctx (cons domain prev-ctx)
        sc (:scope env)
        cache (cache-inferred env)
        same? (and sc (or (identical? prev-ctx (nth sc 0))
                          (and (empty? prev-ctx) (empty? (nth sc 0)))))
        hb (if same?
             (or (nth sc 2) (= :binding (nth domain 0)))
             (has-bindings? ctx))
        prev-cb (if same? (nth sc 4) 0)
        cb (bit-or (bit-shift-left (bit-and prev-cb 0x1FFFFFFFFFFF) 1)
                   (if (entry-closed? domain) 1 0))
        sid (when cache
              (if (and same? (some? (nth sc 3)) (identical? cache (nth sc 1)))
                (memo/scope-step! cache (nth sc 3) domain)
                (memo/scope! cache ctx)))]
    (assoc env :ctx ctx :scope [ctx cache hb sid cb])))

;; A term is independent of the caller when every local reference
;; is bound inside it. Only binder bodies gain an index. Template
;; arguments carry all free references, including delayed substitutions.
;; Stop at the scan limit and retain the original scope on uncertainty.
(defn- closed-iter? [terms budget]
  (loop [pending (reduce (fn [p t] [t 0 p]) nil terms) remaining budget]
    (if-let [[t depth tail] pending]
      (if (zero? remaining) false
        (let [[op x y z] t left (dec remaining)]
          (case op
            :app (recur [x depth [y depth tail]] left)
            :project (recur [z depth tail] left)
            :shared (if (and (vector? y) (<= (count y) left))
                      (recur (reduce (fn [p v] [v depth p]) tail y) left) false)
            :lambda (recur [y (inc depth) [x depth tail]] left)
            :pi (recur [y (inc depth) [x depth tail]] left)
            :let (recur [z (inc depth) [x depth [y depth tail]]] left)
            :var (if (and (int? x) (<= 0 x) (< x depth))
                   (recur tail left) false)
            :const (recur tail left)
            :sort (recur tail left)
            :nat (recur tail left)
            :string (recur tail left)
            false)))
      true)))

;; Returns remaining budget >= 0 if closed, -1 if open/exhausted, -2 if depth > 64.
(defn- closed-rec [t depth remaining rem]
  (cond
    (= rem 0) -2
    (= remaining 0) -1
    :else
    (let [left (dec remaining) op (nth t 0)]
      (case op
        :var (let [x (nth t 1)] (if (and (int? x) (<= 0 x) (< x depth)) left -1))
        :const left
        :sort left
        :nat left
        :string left
        :app (let [r1 (closed-rec (nth t 1) depth left (dec rem))]
               (if (< r1 0) r1 (closed-rec (nth t 2) depth r1 (dec rem))))
        :project (closed-rec (nth t 3) depth left (dec rem))
        :lambda (let [r1 (closed-rec (nth t 1) depth left (dec rem))]
                  (if (< r1 0) r1 (closed-rec (nth t 2) (inc depth) r1 (dec rem))))
        :pi (let [r1 (closed-rec (nth t 1) depth left (dec rem))]
              (if (< r1 0) r1 (closed-rec (nth t 2) (inc depth) r1 (dec rem))))
        :let (let [r1 (closed-rec (nth t 1) depth left (dec rem))]
               (if (< r1 0) r1
                 (let [r2 (closed-rec (nth t 2) depth r1 (dec rem))]
                   (if (< r2 0) r2 (closed-rec (nth t 3) (inc depth) r2 (dec rem))))))
        :shared (let [y (nth t 2)]
                  (if (and (vector? y) (<= (count y) left))
                    (loop [i 0 cur left]
                      (if (= i (count y)) cur
                        (let [r (closed-rec (nth y i) depth cur (dec rem))]
                          (if (< r 0) r (recur (inc i) r)))))
                    -1))
        -1))))

(defn- closed-terms? [terms budget]
  (loop [i 0 cur budget]
    (if (= i (count terms)) true
      (let [r (closed-rec (nth terms i) 0 cur 64)]
        (cond
          (>= r 0) (recur (inc i) r)
          (= r -1) false
          :else (closed-iter? terms budget))))))

(defn whnf [env term]
  ;; Descending into a major premise suspends the eliminator. Resume
  ;; with the same scope, cache key and fuel. A stuck eliminator returns
  ;; the eliminator with its unreduced major and extra arguments.
  ;; Only local definitions can reduce a variable. With assumptions
  ;; alone, the very same indices are neutral regardless of their types.
  ;; Inference and typed conversion still require the full scope.
  ;; Every enclosing reduction sees the same counter. Never publish
  ;; its result if a nested index comparison could have read types.
  (if (normal-head? env term)
    term
    (let [cache (cache-heads env)
          existing-checks (cache-index-checks env)
          checks (when cache (or existing-checks (atom 0)))
          before (when checks @checks)
          env (if (and checks (not existing-checks))
                (if-let [cs (:caches env)]
                  (assoc env :caches (assoc cs 6 checks))
                  (assoc env :index-checks checks))
                env)
          scope (when cache
                  (let [ctx (:ctx env)
                        sc (:scope env)
                        same? (and sc (or (identical? ctx (nth sc 0))
                                          (and (empty? ctx) (empty? (nth sc 0)))))
                        hb (if same? (nth sc 2) (has-bindings? ctx))]
                    (when hb (or (when same? (nth sc 3)) (:scope-id env) ctx))))]
      (loop [t term key nil mode :enter pending nil]
        (case mode
          :enter (if (normal-head? env t)
                   (recur t nil :return pending)
                   (let [k (when cache [(if (and scope (not (closed-terms? [t] 96))) scope :neutral) t])]
                     (if-let [hit (when cache (memo/promote! cache k))]
                       (recur hit nil :return pending)
                       (recur t k :step pending))))
          :step (let [result (head-step env t)]
                  (cond
                    (nil? result) (recur t key :return pending)
                    (= :stuck (first result)) (recur (second result) key :return pending)
                    (= :force (first result))
                    (recur (second result) nil :enter (cons [t key result] pending))
                    :else (recur result key :step pending)))
          :return (do
                    (when (and key (= before @checks)) (memo/remember! cache key t))
                    (if-let [[parent k frame] (first pending)]
                      (if-let [next-t (resume-head env frame t)]
                        (recur next-t k :step (rest pending))
                        (recur (residual env frame parent) k :return (rest pending)))
                      t))
          t)))))

(declare equal? congruent-args?)

(defn- offset-form? [t]
  (let [op (nth t 0)]
    (or (= :nat op)
        (and (= :app op)
             (let [f (nth t 1)]
               (or (= [:const ["Nat" "succ"] []] f)
                   (and (= :app (nth f 0))
                        (= [:const ["Nat" "add"] []] (nth f 1))
                        (= :nat (nth (nth t 2) 0)))))))))

;; Cancel common certified Nat.add / Nat.succ suffixes when comparing two
;; Nat.succ applications. Congruence of Nat.succ validates :true; non-Prop
;; inductive metadata on Nat validates early :false on zero vs succ.
(defn- succ-equal? [env u v]
  (when (and (contains? (:arithmetic env) ["Nat" "add"])
             (or (offset-form? u) (offset-form? v)))
    (when-let [[bu m] (offset env u)]
      (when-let [[bv n] (offset env v)]
        (let [m-less? (offset-less? m n)
              k (if m-less? m n)
              rm (if m-less? 0 (subtract-offset m n))
              rn (if m-less? (subtract-offset n m) 0)]
          (when (and rm rn)
            (let [nat-def (get (:defs env) ["Nat"])
                  nat-type? (and (:constructors nat-def)
                                 (some? (:sort nat-def))
                                 (not (level/equivalent? :zero (:sort nat-def))))]
              (cond
                (and (nil? bu) (nil? bv))
                (if (and (zero-offset? rm) (zero-offset? rn)) :true (when nat-type? :false))

                (and (nil? bu) (zero-offset? rm) (not (zero-offset? rn)) nat-type?) :false
                (and (nil? bv) (zero-offset? rn) (not (zero-offset? rm)) nat-type?) :false

                (not (zero-offset? k))
                (if (equal? env
                            (if bu (plus bu rm) [:nat (str rm)])
                            (if bv (plus bv rn) [:nat (str rn)]))
                  :true
                  (when nat-type? :false))

                :else nil))))))))

(defn- levels-equivalent? [xs ys]
  (let [n (count xs)]
    (if (= n (count ys))
      (loop [i 0]
        (if (= i n)
          true
          (if (level/equivalent? (nth xs i) (nth ys i))
            (recur (inc i))
            false)))
      false)))

(defn- congruent? [env lhs rhs]
  (let [[op a b c] lhs [op2 x y z] rhs]
    (and (= op op2)
         (case op
           :sort (level/equivalent? a x)
           :const (and (= a x) (levels-equivalent? b y))
           :pi (and (equal? env a x) (equal? (under env a) b y))
           :lambda (and (equal? env a x) (equal? (under env a) b y))
           :project (and (= a x) (= b y) (equal? env c z))
           :app (if (and (= [:const ["Nat" "succ"] []] a) (= [:const ["Nat" "succ"] []] x))
                  (let [r (succ-equal? env b y)]
                    (if r (= r :true) (equal? env b y)))
                  (let [[f xs] (spine lhs) [g ys] (spine rhs)]
                    (if (and (= (count xs) (count ys))
                             (or (= f g)
                                 (and (= :const (nth f 0)) (= :const (nth g 0))
                                      (= (nth f 1) (nth g 1))
                                      (levels-equivalent? (nth f 2) (nth g 2)))))
                      (congruent-args? env xs ys)
                      (if (and (= :const (nth f 0)) (= :const (nth g 0))
                               (not= (nth f 1) (nth g 1))
                               (let [defs (:defs env)
                                     df (get defs (nth f 1))
                                     dg (get defs (nth g 1))]
                                 (and (or (= :ctor (:kind df)) (:constructors df))
                                      (or (= :ctor (:kind dg)) (:constructors dg)))))
                        false
                        (and (equal? env a x) (equal? env b y))))))
           false))))

;; A structure with no fields has a unique inhabitant even when
;; neither expression exposes a constructor. Use only the kernel's
;; reconstructed structure metadata and require full application.
(defn- fieldless? [env ty]
  (let [[[op name] args] (spine (whnf env ty))
        defs (:defs env)
        d (when (= op :const) (get defs name))
        ctor (:single d)]
    (and ctor (= (:parameters d) (count args))
         (= 0 (:fields (get defs ctor))))))

;; Proof irrelevance and fieldless structure eta both require that
;; the inferred types agree, including all their parameters.
(defn- irrelevant? [env a b]
  (when-let [infer (:infer env)]
    (let [op (nth a 0)]
      (when-not (or (= :sort op) (= :pi op))
        (let [ctx (:ctx env) ty (infer env ctx a) sort (whnf env (infer env ctx ty))]
          (and (= :sort (first sort))
               (or (level/equivalent? (second sort) :zero) (fieldless? env ty))
               (equal? env ty (infer env ctx b))))))))

;; A fully applied structure constructor can be compared field by field
;; with a neutral value of the same instantiated structure type.
(defn- structure-eta? [env x y]
  (when-let [infer (:infer env)]
    (let [[[op name] args] (spine x)
          defs (:defs env)
          ctor (when (= op :const) (get defs name))
          owner (:owner ctor)
          info (when owner (get defs owner))]
      (and info (= name (:single info))
           (= (count args) (+ (:parameters info) (:fields ctor)))
           (not= [:const name] (vec (take 2 (first (spine y)))))
           (equal? env (infer env (:ctx env) x) (infer env (:ctx env) y))
           (every? (fn [i] (equal? env (nth args (+ (:parameters info) i))
                                  [:project owner i y])) (range (:fields ctor)))))))

;; Comparing partial applications can expose functions with different
;; domains before their enclosing applications unfold. Eta expansion is
;; valid only when the fresh argument has the other function's domain.
(defn- function-eta? [env lam other]
  (when (and (= :lambda (first lam)) (not= :lambda (first other)))
    (when-let [infer (:infer env)]
      (let [[op domain] (whnf env (infer env (:ctx env) other))]
        (and (= op :pi) (equal? env (second lam) domain)
             (equal? (under env domain)
                     (nth lam 2) [:app (lift other 1) [:var 0]]))))))

(defn- compact-sub? [t]
  (and (= :app (first t)) (= :app (first (second t)))
       (= [:const ["Nat" "sub"] []] (second (second t)))))

(defn- congruence-allowance [remaining levels a b]
  ;; A common argument such as a vector of unknown values may cost
  ;; much more to force than comparing the preceding coefficients.
  ;; Keep the short cutoff on universe-polymorphic calls, where
  ;; discarded functor and instance arguments can dominate the cost.
  (if (and (>= remaining 8192) (empty? levels) (= :app (first (second a)))
           (= :app (first (nth a 2))) (= (nth a 2) (nth b 2)))
    4096 256))

;; For identical heads, compare corresponding arguments directly.
;; Asking for conversion of every partial application can unfold the
;; same function at every prefix. A mismatch still lets the caller
;; reduce both complete terms, including functions that erase inputs.
(defn- congruent-args? [env xs ys]
  (and (= (count xs) (count ys))
       (loop [i 0]
         (cond
           (= (count xs) i) true
           (equal? env (nth xs i) (nth ys i)) (recur (inc i))
           :else false))))

(defn- congruence-guarded? [env stop xs ys]
  (try (congruent-args? (assoc env :congruence-stop stop) xs ys)
       (catch Exception e
         (if (= :congruence-stop (:reason (ex-data e))) false (throw e)))))

;; Give nested calls a single cutoff. On expiry continue with ordinary
;; weak-head conversion. Every step counts against the original fuel.
(defn- try-congruence? [env a b [op k levels] xs ys]
  (if (and (:fuel env) (not (:congruence-stop env)) (= op :const) (= :def (:kind (get (:defs env) k))))
    (let [remaining @(:fuel env)
          stop (- remaining (congruence-allowance remaining levels a b))]
      (congruence-guarded? env stop xs ys))
    (congruent-args? env xs ys)))

(defn- align [env term target]
  ;; A wrapper can expose the other application in a single delta step.
  ;; Check the template first, before opening its binders. Only the
  ;; instantiated result can witness conversion.
  (let [[[op name] args] (spine term)
        d (when (= :const op) (get (:defs env) name))]
    (when (= :def (:kind d))
      (loop [body (:body d) n (count args)]
        (if (and (pos? n) (= :lambda (first body)))
          (recur (nth body 2) (dec n))
          (when (and (= :app (first body)) (= target (first (spine body))))
            (let [x (head-step env term)]
              (when (and (= :app (first x)) (= target (first (spine x)))) x))))))))

(defn- align-guarded? [env a b]
  (try
    (let [local (assoc env :congruence-stop (- @(:fuel env) 1024))
          x (if (= :shared (nth a 0)) (head-step local a) a)
          y (if (= :shared (nth b 0)) (head-step local b) b)
          lhs (when (= :app (nth x 0)) (first (spine x)))
          rhs (when (= :app (nth y 0)) (first (spine y)))]
      (when (and lhs rhs (= :const (nth lhs 0)) (= :const (nth rhs 0)))
        (if (= lhs rhs)
          (congruent? local x y)
          (if-let [u (align local x rhs)]
            (congruent? local u y)
            (when-let [v (align local y lhs)]
              (congruent? local x v))))))
    (catch Exception e
      (if (= :congruence-stop (:reason (ex-data e))) false (throw e)))))

(defn- aligned? [env a b]
  ;; Open at most one shared application. Never follow a chain of
  ;; handles or start a fresh speculative budget inside congruence.
  (when (and (:fuel env) (not (:congruence-stop env)))
    (let [op-a (nth a 0) op-b (nth b 0)]
      (when (or (and (= :app op-a) (= :shared op-b))
                (and (= :app op-b) (= :shared op-a))
                (and (= :app op-a) (= :app op-b)))
        (align-guarded? env a b)))))

(defn- scope-key [env]
  (let [ctx (:ctx env)
        sc (:scope env)]
    (if (and sc
             (some? (nth sc 3))
             (or (identical? ctx (nth sc 0)) (and (empty? ctx) (empty? (nth sc 0))))
             (identical? (cache-inferred env) (nth sc 1)))
      (nth sc 3)
      ctx)))

(defn- compare-terms [env a b]
  (let [op-a (nth a 0) op-b (nth b 0)]
    (if (and (= :nat op-a) (= :nat op-b))
      false
      (let [cache (cache-equations env)
            defs (:defs env)
            constants? (and cache (= :const op-a) (= :const op-b)
                            (= :def (:kind (get defs (nth a 1))))
                            (= :def (:kind (get defs (nth b 1)))))
            handles? (and cache (= :shared op-a) (= :shared op-b))
            cacheable? (or handles? constants? (and cache (or (= :app op-a) (= :app op-b))))
            key (when (and cacheable? (pos? (count @cache)))
                  (if handles?
                    [:handles (scope-key env) (some? (:infer env)) (:expand-open env) a b]
                    [a b]))]
        (or (and key (memo/lookup cache key))
            (let [before (when cacheable? @(:fuel env))
                  apps? (and (= :app op-a) (= :app op-b))
                  [f xs] (when apps? (spine a))
                  [g ys] (when apps? (spine b))
                  tried (and apps? (= f g))
                  ok (or (and tried (try-congruence? env a b f xs ys))
                         (and (not tried) (aligned? env a b))
                         (let [x (whnf env a) y (whnf env b)]
                           ;; Avoid repeating a failed comparison of unchanged heads.
                           (or (= x y)
                               (and (not (and tried (= x a) (= y b))) (congruent? env x y))
                               (function-eta? env x y) (function-eta? env y x)
                               (structure-eta? env x y) (structure-eta? env y x)
                               (irrelevant? env x y)
                               (and (not (:expand-open env)) (or (compact-sub? x) (compact-sub? y))
                                    (equal? (if-let [cs (:caches env)]
                                              (assoc env :expand-open true :caches (assoc cs 1 (atom {})))
                                              (assoc env :expand-open true :heads (atom {}))) x y)))))]
              (when (and ok cacheable? (or handles? constants? (and (> (- before @(:fuel env)) 40) (closed-terms? [a b] 512))))
                (memo/remember! cache
                  (or key (if handles?
                            [:handles (scope-key env) (some? (:infer env)) (:expand-open env) a b]
                            [a b]))
                  true))
              ok))))))

(defn- request! [calls limit]
  (let [n (inc @calls)]
    (when (and limit (> n limit))
      (throw (ex-info "Conversion request budget"
                      {:reason :comparison-budget :phase :conversion :requests n})))
    (reset! calls n)))

(defn- equal-fast [a b]
  (cond
    (= a b) :true
    (and (= :nat (nth a 0)) (= :nat (nth b 0))) :false
    (and (= :sort (nth a 0)) (= :sort (nth b 0))) (if (level/equivalent? (nth a 1) (nth b 1)) :true :false)
    :else nil))

(defn- equal-slow [env a b]
  (let [calls (:comparisons env)
        before (when calls (request! calls (:comparison-limit env)))]
    (if (not (and calls (cache-verdicts env)))
      (compare-terms env a b)
      (let [cache (cache-verdicts env)
            non-empty? (pos? (count @cache))
            key (when non-empty? [(scope-key env) (some? (:infer env)) (:expand-open env) a b])
            hit (when key (memo/lookup cache key))]
        (if hit
          (= :equal hit)
          (let [ok (compare-terms env a b)]
            (when (> (- @calls before) 4)
              (memo/remember! cache
                (or key [(scope-key env) (some? (:infer env)) (:expand-open env) a b])
                (if ok :equal :different)))
            ok))))))

(defn equal? [env a b]
  ;; Cached heads can hide a large comparison tree from the reduction
  ;; counter. Remember completed comparisons in this judgment only.
  ;; Both verdicts require the exact local context and conversion mode.
  ;; Charge every lookup, including a syntactic match or a cached hit.
  (let [fast (equal-fast a b)]
    (if (some? fast)
      (do (when-let [calls (:comparisons env)]
            (request! calls (:comparison-limit env)))
          (identical? :true fast))
      (equal-slow env a b))))

;; Certify the defining equations on fresh variables before using the
;; bounded host arithmetic operations for closed numerals.
(defn enable-arithmetic [env name]
  (let [op (second name) z [:const ["Nat" "zero"] []]
        s (fn [x] [:app [:const ["Nat" "succ"] []] x])
        x [:var 0] y [:var 1] f (fn [a b] (apps [:const name []] [a b]))
        nat [:const ["Nat"] []] result (if (contains? #{"ble" "beq"} op) [:const ["Bool"] []] nat)
        recurrence (fn [base step]
                     (and (equal? env (f x z) base) (equal? env (f x (s y)) step)))]
    ;; A valid prelude can assign these names to unrelated definitions.
    ;; Probe the equations only for the monomorphic constructor language.
    (if (and (= :def (get-in env [:defs name :kind]))
             (empty? (get-in env [:defs name :params]))
             (= [:pi nat [:pi nat result]] (get-in env [:defs name :type]))
             (natural-literals? env)
             (or (= nat result)
                 (every? (fn [k]
                           (let [ctor (get-in env [:defs ["Bool" k]])]
                             (and (= :ctor (:kind ctor)) (= result (:type ctor)))))
                         ["false" "true"]))
             (case op
               "ble" (and (equal? env (f z y) [:const ["Bool" "true"] []])
                          (equal? env (f (s x) z) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) (s y)) (f x y)))
               "beq" (and (equal? env (f z z) [:const ["Bool" "true"] []])
                          (equal? env (f z (s y)) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) z) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) (s y)) (f x y)))
               "sub" (let [pred (fn [v] [:app [:const ["Nat" "pred"] []] v])]
                       (and (empty? (get-in env [:defs ["Nat" "pred"] :params]))
                            (= [:pi nat nat] (get-in env [:defs ["Nat" "pred"] :type]))
                            (equal? env (pred z) z)
                            (equal? env (pred (s x)) x)
                            (recurrence x (pred (f x y)))))
               "add" (recurrence x (s (f x y)))
               "mul" (and (contains? (:arithmetic env) ["Nat" "add"])
                          (recurrence z (apps [:const ["Nat" "add"] []] [(f x y) x])))
               "pow" (and (contains? (:arithmetic env) ["Nat" "mul"])
                          (recurrence (s z) (apps [:const ["Nat" "mul"] []] [(f x y) x])))
               false))
      (update env :arithmetic conj name) env)))
