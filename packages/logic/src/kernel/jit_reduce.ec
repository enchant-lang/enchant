(ns logic.kernel.jit-reduce
  "Frontiers #3 & #4: Certified JIT Reduction (NBE-by-JIT) and TAG_IMMORTAL
   Zero-RC Frozen Proof Libraries.

   Instead of interpreting Lean definitions one de Bruijn substitution at a time
   like Lean 4's C++ `whnf_core` (or breaking soundness with `native_decide`'s
   unverified `Lean.ofReduceBool` axiom), `logic.kernel.jit-reduce` lowers
   already-kernel-checked transparent definitions directly into pure Enchant
   functions. Enchant's Tier-1 x86-64/ARM64 JIT automatically promotes those
   functions to bare-metal machine code on ground terms while bailing out cleanly
   (`::stuck`) to symbolic `whnf` on any neutral variable, overflow, or fuel
   exhaustion.

   `freeze-env` promotes an admitted library environment (`:defs`, `:nodes`,
   `:arithmetic`) into `TAG_IMMORTAL` zero-atomic-RC memory so multi-worker
   proof checking reads the entire library with zero cross-core cache-line
   bouncing."
  (:require [live.frozen :as frozen]
            [logic.kernel.conversion :as c]))

(def ^:private stuck-sentinel :logic.kernel.jit-reduce/stuck)
(def ^:private max-safe-nat 1000000000000)

;; ── Frontier #4: TAG_IMMORTAL Zero-RC Frozen Proof Libraries ────────────────

(defn freeze-env
  "Promote an admitted proof environment's immutable library state (`:defs`,
   `:nodes`, `:arithmetic`) into `TAG_IMMORTAL` zero-RC memory so concurrent
   workers share it with zero atomic refcount traffic."
  [env]
  (let [defs (get env :defs {})
        frozen-defs (reduce-kv (fn [m k v] (assoc m k (frozen/freeze-value v))) {} defs)
        frozen-nodes (when-let [ns (:nodes env)] (frozen/freeze-value ns))
        frozen-arith (when-let [ar (:arithmetic env)] (frozen/freeze-value ar))]
    (cond-> (assoc env :defs (frozen/freeze-value frozen-defs) :frozen? true)
      frozen-nodes (assoc :nodes frozen-nodes)
      frozen-arith (assoc :arithmetic frozen-arith))))

(defn frozen-env?
  "True iff `env`'s declaration table is promoted to `TAG_IMMORTAL`."
  [env]
  (and (true? (:frozen? env)) (frozen/immortal? (:defs env))))

(defn with-judgment-arena
  "Execute `(f)` inside a thread-local request bump arena reset on entry & exit."
  [f]
  (frozen/with-request-arena f))

;; ── Ground Term <-> Native Runtime Value Codec ──────────────────────────────

(defn- decode-nat
  "Decode a closed ground Nat term into a bounded host integer, or nil if open/large."
  [t]
  (loop [cur t acc 0]
    (when (<= acc max-safe-nat)
      (let [op (nth cur 0)]
        (cond
          (= :nat op)
          (let [s (nth cur 1)]
            (when (<= (count s) 12)
              (let [n (+ acc (parse-long s))]
                (when (<= n max-safe-nat) n))))

          (and (= :const op) (= ["Nat" "zero"] (nth cur 1)))
          acc

          (and (= :app op) (= [:const ["Nat" "succ"] []] (nth cur 1)))
          (recur (nth cur 2) (inc acc))

          :else nil)))))

(defn- encode-nat [n]
  [:nat (str n)])

(defn- decode-ground
  "Decode a closed Lean ground term into a fast native Enchant value for JIT
   reduction, returning `stuck-sentinel` on any open/neutral/unrecognized term."
  [env t]
  (if-let [n (decode-nat t)]
    [:n n]
    (let [[head args] (c/spine t)
          op (nth head 0)]
      (cond
        (and (= :const op) (= ["Bool" "true"] (nth head 1)) (empty? args))
        [:b true]

        (and (= :const op) (= ["Bool" "false"] (nth head 1)) (empty? args))
        [:b false]

        (= :const op)
        (let [nm (nth head 1)
              d (get (:defs env) nm)]
          (if (= :ctor (:kind d))
            (let [nargs (count args)]
              (loop [i 0 out []]
                (if (= i nargs)
                  [:ctor nm out]
                  (let [v (decode-ground env (nth args i))]
                    (if (identical? v stuck-sentinel)
                      stuck-sentinel
                      (recur (inc i) (conj out v)))))))
            stuck-sentinel))

        :else stuck-sentinel))))

(defn- encode-ground
  "Re-encode a reduced native Enchant value back into a canonical Lean kernel term."
  [v]
  (if (identical? v stuck-sentinel)
    stuck-sentinel
    (case (nth v 0)
      :n (encode-nat (nth v 1))
      :b [:const ["Bool" (if (nth v 1) "true" "false")] []]
      :ctor (let [nm (nth v 1)
                  fs (nth v 2)]
              (c/apps [:const nm []] (mapv encode-ground fs)))
      stuck-sentinel)))

;; ── Certified Core Term -> Native Enchant S-Expression Compiler ─────────────
;;
;; Lowers a kernel-checked Lean definition over Nat / Bool / inductive constructors
;; into a pure Enchant `(fn ...)` whose hot loops & recursions auto-tier to native
;; x86-64 machine code via `compiler.jit`. Any neutral term, integer overflow, or
;; fuel exhaustion returns `stuck-sentinel` so the kernel falls back to `whnf`.

(defn- var-sym [depth] (symbol (str "v" depth)))

(declare lower-expr)

(defn- lower-nat-rec [env name params-cnt args var-env depth]
  ;; Standard `Nat.rec motive z s major` -> native integer loop!
  ;; Note: `args` = [motive z s major] (or with extra trailing args).
  (when (= 4 (count args))
    (let [z-form (lower-expr env name params-cnt (nth args 1) var-env depth)
          s-term (nth args 2)
          m-form (lower-expr env name params-cnt (nth args 3) var-env depth)]
      (when (and z-form m-form)
        ;; If `s` is `[:lambda _ [:lambda _ body]]`, inline the loop step directly
        ;; with zero closure allocation so Enchant's Tier-1 int/value JIT compiles
        ;; the entire loop to ~40 bytes of x86-64 instructions!
        (if (and (= :lambda (nth s-term 0))
                 (= :lambda (nth (nth s-term 2) 0)))
          (let [n-sym (var-sym depth)
                ih-sym (var-sym (inc depth))
                s-body (nth (nth s-term 2) 2)
                s-form (lower-expr env name params-cnt s-body
                                   (cons ih-sym (cons n-sym var-env))
                                   (+ depth 2))]
            (when s-form
              (let [lim-sym (symbol (str "lim" depth))
                    acc-sym (symbol (str "acc" depth))]
                (list 'let [lim-sym m-form]
                  (list 'if (list 'not (list 'and (list 'vector? lim-sym)
                                             (list '= :n (list 'nth lim-sym 0))))
                    stuck-sentinel
                    (list 'let [lim-sym (list 'nth lim-sym 1)
                                acc-sym z-form]
                      (list 'if (list 'identical? acc-sym stuck-sentinel)
                        stuck-sentinel
                        (list 'loop [n-sym 0 acc-sym acc-sym]
                          (list 'if (list '= n-sym lim-sym)
                            acc-sym
                            (list 'let [n-sym [:n n-sym]
                                        ih-sym acc-sym
                                        'nxt s-form]
                              (list 'if (list 'identical? 'nxt stuck-sentinel)
                                stuck-sentinel
                                (list 'recur (list 'inc (list 'nth n-sym 1)) 'nxt))))))))))))
          nil)))))

(defn- lower-bool-rec [env name params-cnt args var-env depth]
  ;; `Bool.rec motive f t major` -> native `if`
  (when (= 4 (count args))
    (let [f-form (lower-expr env name params-cnt (nth args 1) var-env depth)
          t-form (lower-expr env name params-cnt (nth args 2) var-env depth)
          m-form (lower-expr env name params-cnt (nth args 3) var-env depth)]
      (when (and f-form t-form m-form)
        (let [ms (symbol (str "bm" depth))]
          (list 'let [ms m-form]
            (list 'if (list 'and (list 'vector? ms) (list '= :b (list 'nth ms 0)))
              (list 'if (list 'nth ms 1) t-form f-form)
              stuck-sentinel)))))))

(defn- lower-certified-arith [nm args env name params-cnt var-env depth]
  (when (and (contains? (:arithmetic env) nm) (= 2 (count args)))
    (let [op (nth nm 1)
          a (lower-expr env name params-cnt (nth args 0) var-env depth)
          b (lower-expr env name params-cnt (nth args 1) var-env depth)]
      (when (and a b)
        (let [sa (symbol (str "a" depth))
              sb (symbol (str "b" depth))
              xa (symbol (str "xa" depth))
              xb (symbol (str "xb" depth))]
          (list 'let [sa a sb b]
            (list 'if (list 'and (list 'vector? sa) (list '= :n (list 'nth sa 0))
                                 (list 'vector? sb) (list '= :n (list 'nth sb 0)))
              (list 'let [xa (list 'nth sa 1) xb (list 'nth sb 1)]
                (case op
                  "add" (list 'let ['r (list '+ xa xb)]
                          (list 'if (list '<= 'r max-safe-nat) [:n 'r] stuck-sentinel))
                  "sub" [:n (list 'max 0 (list '- xa xb))]
                  "mul" (list 'if (list '= xa 0) [:n 0]
                          (list 'if (list '<= xb (list 'quot max-safe-nat xa))
                            [:n (list '* xa xb)]
                            stuck-sentinel))
                  "ble" [:b (list '<= xa xb)]
                  "beq" [:b (list '= xa xb)]
                  stuck-sentinel))
              stuck-sentinel)))))))

(defn- lower-expr [env name params-cnt term var-env depth]
  (let [op (nth term 0)]
    (case op
      :var
      (let [idx (nth term 1)]
        (when (< idx (count var-env))
          (nth var-env idx)))

      :nat
      (let [s (nth term 1)]
        (when (<= (count s) 12)
          [:n (parse-long s)]))

      :const
      (let [nm (nth term 1)]
        (cond
          (= nm ["Nat" "zero"]) [:n 0]
          (= nm ["Bool" "true"]) [:b true]
          (= nm ["Bool" "false"]) [:b false]
          (= :ctor (:kind (get (:defs env) nm))) [:ctor nm []]
          :else nil))

      :let
      (let [val-form (lower-expr env name params-cnt (nth term 2) var-env depth)
            s (var-sym depth)
            body-form (lower-expr env name params-cnt (nth term 3) (cons s var-env) (inc depth))]
        (when (and val-form body-form)
          (list 'let [s val-form]
            (list 'if (list 'identical? s stuck-sentinel) stuck-sentinel body-form))))

      :app
      (let [[head args] (c/spine term)
            hop (nth head 0)]
        (cond
          ;; Nat.succ x -> [:n (inc x)]
          (and (= :const hop) (= ["Nat" "succ"] (nth head 1)) (= 1 (count args)))
          (when-let [af (lower-expr env name params-cnt (nth args 0) var-env depth)]
            (let [s (symbol (str "sn" depth))]
              (list 'let [s af]
                (list 'if (list 'and (list 'vector? s) (list '= :n (list 'nth s 0))
                                     (list '< (list 'nth s 1) max-safe-nat))
                  [:n (list 'inc (list 'nth s 1))]
                  stuck-sentinel))))

          ;; Nat.pred x -> [:n (max 0 (dec x))]
          (and (= :const hop) (= ["Nat" "pred"] (nth head 1)) (= 1 (count args))
               (contains? (:arithmetic env) ["Nat" "sub"]))
          (when-let [af (lower-expr env name params-cnt (nth args 0) var-env depth)]
            (let [s (symbol (str "pn" depth))]
              (list 'let [s af]
                (list 'if (list 'and (list 'vector? s) (list '= :n (list 'nth s 0)))
                  [:n (list 'max 0 (list 'dec (list 'nth s 1)))]
                  stuck-sentinel))))

          ;; Certified arithmetic (`Nat.add`, `Nat.sub`, `Nat.mul`, `Nat.ble`, `Nat.beq`)
          (and (= :const hop) (contains? (:arithmetic env) (nth head 1)) (= 2 (count args)))
          (lower-certified-arith (nth head 1) args env name params-cnt var-env depth)

          ;; Nat.rec -> tight native integer loop!
          (and (= :const hop) (= ["Nat" "rec"] (nth head 1)))
          (lower-nat-rec env name params-cnt args var-env depth)

          ;; Bool.rec -> native branch!
          (and (= :const hop) (= ["Bool" "rec"] (nth head 1)))
          (lower-bool-rec env name params-cnt args var-env depth)

          ;; Self-call to the function being compiled (bounded by fuel!)
          (and (= :const hop) (= name (nth head 1)) (= params-cnt (count args)))
          (let [aforms (mapv #(lower-expr env name params-cnt % var-env depth) args)]
            (when (every? some? aforms)
              (list 'if (list '<= 'fuel 0)
                stuck-sentinel
                (apply list 'recur (list 'dec 'fuel) aforms))))

          ;; Constructor application
          (and (= :const hop) (= :ctor (:kind (get (:defs env) (nth head 1)))))
          (let [nm (nth head 1)
                aforms (mapv #(lower-expr env name params-cnt % var-env depth) args)]
            (when (every? some? aforms)
              [:ctor nm aforms]))

          :else nil))

      nil)))

(def ^:private !jit-counter (atom 0))

(defn- eval-jit-fn
  "Compile an Enchant function form as a named `defn` so Enchant's Tier-0 VM
   and Tier-1 x86-64/ARM64 Option-C JIT promote its hot loops to native machine code."
  [params body-form]
  (let [id (swap! !jit-counter inc)
        sym (symbol (str "jit-reduced-fn-" id))
        form (list 'defn sym params body-form)]
    [(eval form) form]))

(defn compile-def
  "Lower a kernel-admitted transparent Lean `:def` (with lambda telescope over
   Nat/Bool/inductive constructors) into a live native Enchant reducer map
   `{:name :arity :fn :source :generation}`.

   Returns nil if the definition uses unsupported constructs (e.g. higher-order
   closures or uncompiled helpers), leaving ordinary `whnf` untouched."
  [env name]
  (let [d (get (:defs env) name)]
    (when (and (= :def (:kind d)) (:body d) (empty? (:params d)))
      (loop [t (:body d) ps [] depth 0]
        (if (= :lambda (nth t 0))
          (recur (nth t 2) (conj ps (var-sym depth)) (inc depth))
          (when (pos? (count ps))
            (let [var-env (reverse ps)
                  body-form (lower-expr env name (count ps) t var-env depth)]
              (when body-form
                (let [[compiled fn-form] (eval-jit-fn (into ['fuel] ps) body-form)]
                  {:name name
                   :arity (count ps)
                   :fn compiled
                   :source fn-form
                   :generation (ec.env/binding-generation)})))))))))

(defn compile-nat-fn
  "Compile a pure integer-level Lean definition (taking N Nat args and returning
   a Nat or Bool) into a raw unboxed-int Enchant function so Enchant's Tier-1
   Option-C integer JIT compiles loops/recursions to pure x86-64 register math
   with zero vector boxing!

   Built from the same kernel-checked AST (`:body`) via unboxed int lowering."
  [env name]
  (let [d (get (:defs env) name)]
    (when (and (= :def (:kind d)) (:body d) (empty? (:params d)))
      (letfn [(lower-int [term var-env depth]
                (case (nth term 0)
                  :var (let [idx (nth term 1)] (when (< idx (count var-env)) (nth var-env idx)))
                  :nat (let [s (nth term 1)] (when (<= (count s) 12) (parse-long s)))
                  :const (when (= ["Nat" "zero"] (nth term 1)) 0)
                  :app (let [[head args] (c/spine term)
                             hop (nth head 0)]
                         (cond
                           (and (= :const hop) (= ["Nat" "succ"] (nth head 1)) (= 1 (count args)))
                           (when-let [x (lower-int (nth args 0) var-env depth)]
                             (list '+ x 1))

                           (and (= :const hop) (= ["Nat" "add"] (nth head 1)) (= 2 (count args))
                                (contains? (:arithmetic env) ["Nat" "add"]))
                           (let [a (lower-int (nth args 0) var-env depth)
                                 b (lower-int (nth args 1) var-env depth)]
                             (when (and a b) (list '+ a b)))

                           (and (= :const hop) (= ["Nat" "sub"] (nth head 1)) (= 2 (count args))
                                (contains? (:arithmetic env) ["Nat" "sub"]))
                           (let [a (lower-int (nth args 0) var-env depth)
                                 b (lower-int (nth args 1) var-env depth)]
                             (when (and a b) (list 'let ['r (list '- a b)] (list 'if (list '< 'r 0) 0 'r))))

                           (and (= :const hop) (= ["Nat" "mul"] (nth head 1)) (= 2 (count args))
                                (contains? (:arithmetic env) ["Nat" "mul"]))
                           (let [a (lower-int (nth args 0) var-env depth)
                                 b (lower-int (nth args 1) var-env depth)]
                             (when (and a b) (list '* a b)))

                           (and (= :const hop) (= ["Nat" "rec"] (nth head 1)) (= 4 (count args)))
                           (let [z (lower-int (nth args 1) var-env depth)
                                 s-term (nth args 2)
                                 m (lower-int (nth args 3) var-env depth)]
                             (when (and z m (= :lambda (nth s-term 0)) (= :lambda (nth (nth s-term 2) 0)))
                               (let [ns (var-sym depth)
                                     ihs (var-sym (inc depth))
                                     sf (lower-int (nth (nth s-term 2) 2) (cons ihs (cons ns var-env)) (+ depth 2))]
                                 (when sf
                                   (let [ls (symbol (str "lim" depth))]
                                     (list 'let [ls m]
                                       (list 'loop [ns 0 ihs z]
                                         (list 'if (list '< ns ls)
                                           (list 'recur (list '+ ns 1) sf)
                                           ihs))))))))
                           :else nil))
                  nil))]
        (loop [t (:body d) ps [] depth 0]
          (if (= :lambda (nth t 0))
            (recur (nth t 2) (conj ps (var-sym depth)) (inc depth))
            (when (pos? (count ps))
              (when-let [bf (lower-int t (reverse ps) depth)]
                (let [[compiled fn-form] (eval-jit-fn ps bf)]
                  {:name name :arity (count ps) :int-fn compiled :source fn-form})))))))))

(defn reduce-compiled
  "Try reducing `(apps [:const name []] args)` using a certified JIT reducer.
   Returns the canonical Lean kernel term on ground hits, or nil if stuck/neutral
   so callers fall back cleanly to symbolic `whnf`."
  [env compiled args fuel]
  (when (= (:arity compiled) (count args))
    (if-let [ifn (:int-fn compiled)]
      (let [ns (mapv decode-nat args)]
        (when (every? some? ns)
          (let [res (apply ifn ns)]
            (when (and (int? res) (<= 0 res max-safe-nat))
              (encode-nat res)))))
      (let [gargs (mapv #(decode-ground env %) args)]
        (when-not (some #(identical? % stuck-sentinel) gargs)
          (let [res (apply (:fn compiled) fuel gargs)]
            (when-not (identical? res stuck-sentinel)
              (let [term (encode-ground res)]
                (when-not (identical? term stuck-sentinel) term)))))))))

(defn compile-env
  "Compile all eligible transparent definitions in `env` and attach them under
   `:jit-reducers` so conversion and tactics can evaluate ground calls natively."
  [env]
  (let [compiled (reduce-kv (fn [acc name _]
                              (if-let [c (or (compile-nat-fn env name) (compile-def env name))]
                                (assoc acc name c)
                                acc))
                            {}
                            (:defs env))]
    (assoc env :jit-reducers compiled)))

(defn jit-whnf
  "Accelerated weak-head normal form: tries certified native x86-64 JIT reduction
   on ground applications of compiled definitions, falling back cleanly to `c/whnf`
   for any neutral/open/higher-order term."
  [env term]
  (let [[head args] (c/spine term)]
    (if (and (= :const (nth head 0)) (seq args))
      (if-let [compiled (get (:jit-reducers env) (nth head 1))]
        (or (reduce-compiled env compiled args (if-let [f (:fuel env)] @f 100000))
            (c/whnf env term))
        (c/whnf env term))
      (c/whnf env term))))
