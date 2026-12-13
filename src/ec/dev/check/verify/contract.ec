(ns ^:native ec.dev.check.verify.contract
  (:require [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.smt :as smt]
            [ec.dev.check.verify.model :as model]))

;; ============================================================================
;; ec.dev.check.verify.contract — Pure-Enchant IR, Inline Contract Lowerer
;;                                & Automatic Modal Escalator
;;
;; Soundness-hardened symbolic lowerer over ordinary Enchant `defn`/`defn-`:
;;   - Multi-arity `defn` verifies EVERY arity clause
;;   - Alpha-renames `loop` bindings (no parameter shadowing / vacuous UNSAT!)
;;   - Collects ALL `recur` transitions with exact THEN/ELSE branch guards
;;   - Lowers map literals, set literals, `if-not`, `if-let`, `when-let`,
;;     `case`, `cond`, `try`/`catch`, `for`/`doseq`, and ALL args of `min`/`max`
;;   - Handles higher-order ops (`map`, `reduce`, `update`, `sort`, ...) soundly
;;     by checking their fn argument (pure op / fn literal vs effect vs dynamic)
;;   - Zero-obligation functions return `:unchecked`, NEVER `:proven`!
;;   - Static alloc-site check prevents self-attested bogus AARA `:bound` claims
;; ============================================================================

;; ── 1. Effect Classification ────────────────────────────────────────────────

(def known-effect-ops
  {'swap!               :state/write
   'reset!              :state/write
   'alter-var-root      :state/write
   'vreset!             :state/write
   'vswap!              :state/write
   'set!                :state/write
   'atom                :state/alloc
   'deref               :state/read
   'send                :concurrent/send
   'deliver             :concurrent/deliver
   'throw               :control/throw
   'println             :io/stdout
   'print               :io/stdout
   'prn                 :io/stdout
   'pr                  :io/stdout
   'spit                :io/fs
   'slurp               :io/fs-read
   'ec.sys/write-out    :io/stdout
   'ec.sys/write-err    :io/stdout
   'ec.sys/shell        :io/exec
   'ec.sys/cmd          :io/exec
   'ec.io.fs/write      :io/fs
   'ec.io.fs/rm         :io/fs
   'ec.io.fs/rm-rf      :io/fs
   'ec.io.fs/mkdir-p    :io/fs
   'ec.io.fs/read       :io/fs-read
   'ec.net/connect      :io/net
   'ec.http/request     :io/net
   'datom/transact!     :datom/write
   'datom/q             :datom/read
   'datom/entity        :datom/read
   'datom/db            :datom/read
   'datom.wal/transact! :datom/write
   'datom.wal/open      :io/fs
   'ec.table/put        :state/write
   'ec.table/delete     :state/write
   'ec.table/new        :state/write})

;; Strictly FIRST-ORDER pure core ops (higher-order ops like `map`, `update`, `sort`
;; are handled separately so they can NEVER smuggle impure/dynamic callbacks!).
(def ^:private pure-first-order-ops
  #{'+ '- '* '/ 'quot 'rem 'mod 'inc 'dec 'min 'max 'abs
    '= 'not= '< '<= '> '>= 'and 'or 'not 'pos? 'neg? 'zero?
    'nil? 'some? 'int? 'boolean? 'map? 'vector? 'keyword? 'string? 'seq? 'list? 'set? 'symbol? 'empty?
    'get 'get-in 'assoc 'assoc-in 'dissoc 'contains? 'keys 'vals 'count 'nth 'subvec
    'first 'second 'rest 'next 'last 'conj 'disj 'into 'vec 'list 'hash-map 'set 'str 'name 'namespace
    'subs 'range 'reverse 'distinct 'zipmap 'select-keys 'merge 'pr-str 'concat 'take 'drop
    'bit-and 'bit-or 'bit-xor 'bit-shift-left 'bit-shift-right
    'ec.str/starts-with? 'ec.str/ends-with? 'ec.str/contains? 'ec.str/trim 'ec.str/split 'ec.str/index-of})

;; Higher-order stdlib ops -> index of their callback function argument
(def ^:private higher-order-fn-arg-idx
  {'map       0
   'mapv      0
   'filter    0
   'filterv   0
   'remove    0
   'keep      0
   'some      0
   'every?    0
   'reduce    0
   'reduce-kv 0
   'mapcat    0
   'sort-by   0
   'update    2
   'update-in 2})

(def ^:private alloc-ops
  #{'conj 'assoc 'assoc-in 'vec 'list 'hash-map 'set 'str 'atom 'into 'merge 'zipmap 'mapv 'filterv})

(def ^:private dynamic-dispatch-ops
  #{'apply 'eval 'load-string})

;; ── 2. Form Parsing & Contract Extraction ───────────────────────────────────

(defn- form-seq? [x]
  (or (list? x) (seq? x)))

(defn- subst-expr [expr subst]
  (cond
    (symbol? expr) (get subst expr expr)
    (form-seq? expr) (apply list (map #(subst-expr % subst) expr))
    (vector? expr)   (mapv #(subst-expr % subst) expr)
    (map? expr)      (reduce-kv (fn [m k v] (assoc m (subst-expr k subst) (subst-expr v subst))) {} expr)
    :else            expr))

(defn- ast-size [expr limit]
  (let [n (atom 0)]
    (letfn [(walk [e]
              (when (<= (swap! n inc) limit)
                (cond
                  (form-seq? e) (doseq [x e] (walk x))
                  (vector? e)   (doseq [x e] (walk x))
                  (map? e)      (doseq [[k v] e] (walk k) (walk v))
                  (set? e)      (doseq [x e] (walk x)))))]
      (walk expr)
      @n)))

(defn- parse-clause [params raw-body]
  (let [guarded (= :when (first raw-body))
        guard (if guarded (second raw-body) true)
        raw-body (if guarded (vec (drop 2 raw-body)) raw-body)
        [cond-map body2]
        (if (and (>= (count raw-body) 2)
                 (map? (first raw-body))
                 (or (contains? (first raw-body) :pre)
                     (contains? (first raw-body) :post)))
          [(first raw-body) (subvec raw-body 1)]
          [{} raw-body])
        body-expr (if (= 1 (count body2))
                    (first body2)
                    (apply list 'do body2))]
    {:params params :guard guard :guarded? guarded
     :body   body-expr
     :pre    (vec (or (:pre cond-map) []))
     :post   (vec (or (:post cond-map) []))}))

(defn- guarded-clauses [arities]
  ;; Ordered dispatch for simple fixed-arity parameters. Rename each
  ;; earlier guard to this clause's parameters before excluding it.
  (mapv (fn [idx]
          (let [cl (nth arities idx) ps (:params cl)
                prior (filter #(= (count ps) (count (:params %))) (take idx arities))
                excluded (mapv (fn [old]
                                 (list 'not (subst-expr (get old :guard true)
                                                       (zipmap (:params old) ps)))) prior)]
            (if (or (:guarded? cl) (seq prior))
              (update cl :pre into (conj excluded (get cl :guard true)))
              cl)))
        (range (count arities))))

(defn parse-defn
  "Parse a `(defn ...)` or `(defn- ...)` form (including ALL arity clauses)
   into a structured definition map, or nil if `form` is not a defn."
  ([ns-name form] (parse-defn ns-name form nil))
  ([ns-name form ns-hash]
   (when (and (form-seq? form)
              (contains? #{'defn 'defn-} (first form))
              (>= (count form) 3))
     (let [head    (first form)
           name-sy (second form)
           smeta   (or (meta name-sy) {})
           rest1   (vec (drop 2 form))
           [doc rest2] (if (string? (first rest1))
                         [(first rest1) (subvec rest1 1)]
                         [nil rest1])
           [amap rest3] (if (map? (first rest2))
                          [(first rest2) (subvec rest2 1)]
                          [{} rest2])
           ;; Parse ALL arities (single-arity OR multi-arity!)
           arities
           (cond
             (vector? (first rest3))
             [(parse-clause (first rest3) (subvec rest3 1))]

             (every? #(and (form-seq? %) (vector? (first %))) rest3)
             (mapv #(parse-clause (first %) (vec (rest %))) rest3)

             :else
             [(parse-clause [] rest3)])
           first-cl    (first arities)
           merged-meta (merge smeta amap)
           requires    (vec (or (:requires merged-meta) []))
           ensures     (vec (or (:ensures merged-meta) []))
           effects     (cond
                         (set? (:effects merged-meta)) (:effects merged-meta)
                         (:pure merged-meta)           #{}
                         :else                         nil)
           qname       (if ns-name (str ns-name "/" (name name-sy)) (name name-sy))
           ;; Include file ns-header hash so swapping `:require` aliases invalidates hash!
           fhash       (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str [ns-hash form])))]
       {:name        (name name-sy)
        :sym         name-sy
        :qname       qname
        :ns          ns-name
        :private?    (= head 'defn-)
        :doc         doc
        :params      (:params first-cl)
        :body        (:body first-cl)
        :arities     arities
        :requires    (vec (concat requires (:pre first-cl)))
        :ensures     (vec (concat ensures (:post first-cl)))
        :base-requires requires
        :base-ensures  ensures
        :effects     effects
        :pure-decl?  (boolean (:pure merged-meta))
        :total-decl? (boolean (or (:total merged-meta) (:total-decl? merged-meta)))
        :invariants  (or (:invariants merged-meta) [])
        :bound       (:bound merged-meta)
        :domain      (:domain merged-meta)
        :hash        fhash
        :form        form}))))

(defn parse-top-def
  "Parse top-level `(def x init)` so workspace security laws never miss top-level side effects."
  [ns-name form ns-hash]
  (when (and (form-seq? form)
             (= 'def (first form))
             (>= (count form) 2)
             (symbol? (second form)))
    (let [name-sy (second form)
          init-e  (if (>= (count form) 3) (last form) nil)
          qname   (if ns-name (str ns-name "/" (name name-sy)) (name name-sy))
          fhash   (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str [ns-hash form])))]
      {:name      (name name-sy)
       :sym       name-sy
       :qname     qname
       :ns        ns-name
       :def-kind  :def
       :params    []
       :body      init-e
       :arities   [{:params [] :body init-e :pre [] :post []}]
       :requires  [] :ensures [] :base-requires [] :base-ensures []
       :effects   nil :invariants [] :bound nil :domain nil
       :hash      fhash
       :form      form})))

(defn extract-defs
  "Parse all top-level `defn`/`defn-` (and `:top-defs` for `def`) from Enchant source `src`."
  ([src] (extract-defs nil src))
  ([path src]
   (let [view     (if path (ec.anf/source-view path src) src)
         forms    (ec.edn/read-string-all view)
         ns-form  (first (filter #(and (form-seq? %) (= 'ns (first %))) forms))
         ns-name  (when ns-form (name (second ns-form)))
         ns-hash  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str ns-form)))
         defs     (vec (keep #(parse-defn ns-name % ns-hash) forms))
         top-defs (vec (keep #(parse-top-def ns-name % ns-hash) forms))]
     {:ns ns-name :ns-hash ns-hash :defs defs :top-defs top-defs :forms forms})))

;; ── 3. Pattern Destructuring & Local Extraction ─────────────────────────────

(defn- pattern-syms
  "Extract all local symbol names introduced by a destructuring pattern."
  [pat]
  (cond
    (symbol? pat)
    (if (= pat '&) #{} #{pat})

    (vector? pat)
    (reduce (fn [s p] (into s (pattern-syms p))) #{} pat)

    (map? pat)
    (let [from-keys (reduce (fn [s k] (conj s (symbol (name k)))) #{} (or (:keys pat) []))
          from-as   (if (symbol? (:as pat)) #{(:as pat)} #{})
          from-kv   (reduce-kv (fn [s k _]
                                 (if (contains? #{:keys :strs :syms :as :or} k)
                                   s
                                   (into s (pattern-syms k))))
                               #{}
                               pat)]
      (into (into from-keys from-as) from-kv))

    :else #{}))

(defn- expand-destructure [pat init-expr]
  (cond
    (symbol? pat)
    (if (= pat '&) [] [[pat init-expr]])

    (map? pat)
    (let [ks (or (:keys pat) [])
          as-sym (:as pat)
          pairs (mapv (fn [k]
                        [(symbol (name k)) (list 'get init-expr (keyword (name k)))])
                      ks)]
      (if as-sym (conj pairs [as-sym init-expr]) pairs))

    (vector? pat)
    (loop [i 0 rem pat acc []]
      (if (empty? rem)
        acc
        (let [p (first rem)]
          (if (= p '&)
            acc ;; stop positional indexing at variadic `&`
            (if (symbol? p)
              (recur (+ i 1) (rest rem) (conj acc [p (list 'nth init-expr i)]))
              (recur (+ i 1) (rest rem) acc))))))

    :else []))

;; ── 4. Symbolic Body Lowerer + Effect / Safety / Loop / Alloc Extractor ─────

(defn- record-fn-value-effect!
  "Analyze a function value `f-expr` passed as a callback to a higher-order op."
  [state f-expr locals lower-fn subst path]
  (cond
    (and (form-seq? f-expr) (= 'fn (first f-expr)))
    (lower-fn f-expr subst path locals)

    (keyword? f-expr)
    (swap! state update :reads-keys conj f-expr)

    (symbol? f-expr)
    (cond
      (contains? locals f-expr)
      (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj f-expr))))

      (contains? known-effect-ops f-expr)
      (swap! state update :effects conj (get known-effect-ops f-expr))

      (contains? pure-first-order-ops f-expr)
      nil

      :else
      (swap! state update :calls conj (str f-expr)))

    :else
    (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj :dynamic-fn-arg))))))

(defn- record-call-effects! [state op args locals lower-fn subst path]
  (cond
    (contains? dynamic-dispatch-ops op)
    (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj op))))

    (contains? locals op)
    (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj op))))

    (contains? known-effect-ops op)
    (swap! state update :effects conj (get known-effect-ops op))

    (and (contains? #{'keyword 'symbol} op)
         (pos? (count args))
         (not (or (string? (first args)) (keyword? (first args)))))
    (swap! state update :effects conj :runtime/atom-intern)

    ;; Higher-order stdlib ops: inspect callback argument soundly!
    (contains? higher-order-fn-arg-idx op)
    (let [fidx (get higher-order-fn-arg-idx op)]
      (if (< fidx (count args))
        (record-fn-value-effect! state (nth args fidx) locals lower-fn subst path)
        (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj op))))))

    ;; `sort` with 2 args takes a comparator fn as arg 0!
    (= op 'sort)
    (when (= 2 (count args))
      (record-fn-value-effect! state (first args) locals lower-fn subst path))

    (or (contains? pure-first-order-ops op) (keyword? op))
    nil

    (symbol? op)
    (swap! state update :calls conj (str op))

    :else
    (swap! state (fn [s] (-> s (assoc :closed? false) (update :open-sites conj :dynamic-callee))))))

(defn- collect-recur-transitions
  "Walk a lowered loop body collecting ALL `{:guard-path [...] :args [...]}`
   recur transitions across BOTH THEN and ELSE branches!"
  [expr path]
  (cond
    (not (form-seq? expr)) []
    (empty? expr) []
    :else
    (let [op (first expr)
          args (vec (rest expr))]
      (case op
        recur [{:guard-path path :args args}]
        if    (let [c (first args)
                    t (second args)
                    f (if (>= (count args) 3) (nth args 2) nil)]
                (into (collect-recur-transitions t (conj path c))
                      (collect-recur-transitions f (conj path (list 'not c)))))
        do    (vec (mapcat #(collect-recur-transitions % path) args))
        (vec (mapcat #(collect-recur-transitions % path) args))))))

(defn analyze-body
  "Symbolically lower `expr` under parameter `params`, returning:
     {:result-expr ... :safety-vcs [...] :effects #{...} :calls #{...}
      :closed? bool :open-sites [...] :reads-keys #{...} :writes-keys #{...}
      :alloc-sites N :loops [...]}"
  [params expr]
  (let [state (atom {:safety-vcs []
                     :effects #{}
                     :calls #{}
                     :closed? true
                     :open-sites []
                     :reads-keys #{}
                     :writes-keys #{}
                     :alloc-sites 0
                     :loops []
                     :loop-counter 0})
        param-set (reduce (fn [s p] (into s (pattern-syms p))) #{} params)]
    (letfn [(bind-shadow [subst syms]
              (reduce dissoc subst syms))
            (lower [e subst path locals]
              (cond
                (symbol? e)
                (get subst e e)

                ;; Map literals: lower EVERY key and value recursively!
                (map? e)
                (do
                  (swap! state update :alloc-sites inc)
                  (reduce-kv
                    (fn [acc k v]
                      (let [k2 (lower k subst path locals)
                            v2 (lower v subst path locals)]
                        (when (keyword? k2)
                          (swap! state update :writes-keys conj k2))
                        (list 'assoc acc k2 v2)))
                    {}
                    e))

                ;; Set literals: lower EVERY element recursively!
                (set? e)
                (do
                  (swap! state update :alloc-sites inc)
                  (set (map #(lower % subst path locals) e)))

                (vector? e)
                (do
                  (swap! state update :alloc-sites inc)
                  (mapv #(lower % subst path locals) e))

                (not (form-seq? e))
                e

                (empty? e)
                e

                :else
                (let [op (first e)
                      args (vec (rest e))]
                  (cond
                    (= op 'quote) e

                    (= op 'let)
                    (let [bvec (first args)
                          body (subvec args 1)]
                      (loop [i 0 s subst locs locals]
                        (if (>= i (count bvec))
                          (lower (if (= 1 (count body)) (first body) (apply list 'do body))
                                 s path locs)
                          (let [pat (nth bvec i)
                                raw-init (nth bvec (+ i 1))
                                l-init (lower raw-init s path locs)
                                ;; Prevent exponential AST blowup on repeated rebindings
                                safe-init (if (> (ast-size l-init 512) 512)
                                            (symbol (str "__let_opaque_" i))
                                            l-init)
                                bound-syms (pattern-syms pat)
                                s-clean (bind-shadow s bound-syms)
                                pairs (expand-destructure pat safe-init)
                                ;; Track destructured map key reads
                                _ (when (map? pat)
                                    (doseq [k (or (:keys pat) [])]
                                      (swap! state update :reads-keys conj (keyword (name k)))))
                                s2 (reduce (fn [m [sym ex]] (assoc m sym ex)) s-clean pairs)
                                locs2 (into locs bound-syms)]
                            (recur (+ i 2) s2 locs2)))))

                    (= op 'do)
                    (loop [rem args last-v nil]
                      (if (empty? rem)
                        last-v
                        (recur (rest rem) (lower (first rem) subst path locals))))

                    (= op 'if)
                    (let [c  (lower (first args) subst path locals)
                          t  (lower (second args) subst (conj path c) locals)
                          f  (if (>= (count args) 3)
                               (lower (nth args 2) subst (conj path (list 'not c)) locals)
                               nil)]
                      (list 'if c t f))

                    (= op 'if-not)
                    (let [c  (lower (first args) subst path locals)
                          t  (lower (second args) subst (conj path (list 'not c)) locals)
                          f  (if (>= (count args) 3)
                               (lower (nth args 2) subst (conj path c) locals)
                               nil)]
                      (list 'if c f t))

                    (= op 'when)
                    (let [c (lower (first args) subst path locals)
                          b (if (= 2 (count args)) (second args) (apply list 'do (subvec args 1)))
                          t (lower b subst (conj path c) locals)]
                      (list 'if c t nil))

                    (= op 'when-not)
                    (let [c (lower (first args) subst path locals)
                          b (if (= 2 (count args)) (second args) (apply list 'do (subvec args 1)))
                          t (lower b subst (conj path (list 'not c)) locals)]
                      (list 'if c nil t))

                    (contains? #{'if-let 'when-let 'when-some} op)
                    (let [bvec (first args)
                          pat  (first bvec)
                          init-e (lower (second bvec) subst path locals)
                          bound-syms (pattern-syms pat)
                          s2 (reduce (fn [m [sym ex]] (assoc m sym ex))
                                     (bind-shadow subst bound-syms)
                                     (expand-destructure pat init-e))
                          locs2 (into locals bound-syms)
                          cond-e (if (= op 'when-some) (list 'some? init-e) init-e)
                          then-b (if (= op 'if-let)
                                   (second args)
                                   (if (= 2 (count args)) (second args) (apply list 'do (subvec args 1))))
                          else-b (when (and (= op 'if-let) (>= (count args) 3)) (nth args 2))
                          t (lower then-b s2 (conj path cond-e) locs2)
                          f (if else-b (lower else-b subst (conj path (list 'not cond-e)) locals) nil)]
                      (list 'if cond-e t f))

                    (= op 'cond)
                    (if (empty? args)
                      nil
                      (let [test-e (first args)
                            then-e (second args)
                            rest-e (subvec args 2)]
                        (if (or (= test-e :else) (= test-e :default) (= test-e true))
                          (lower then-e subst path locals)
                          (lower (list 'if test-e then-e (apply list 'cond rest-e)) subst path locals))))

                    (= op 'case)
                    (let [scrut (lower (first args) subst path locals)
                          clauses (subvec args 1)]
                      (loop [rem clauses acc-path path]
                        (cond
                          (empty? rem) nil
                          (= 1 (count rem)) (lower (first rem) subst acc-path locals)
                          :else
                          (let [pat-val (first rem)
                                br-expr (second rem)
                                eq-cond (if (form-seq? pat-val)
                                          (apply list 'or (map #(list '= scrut %) pat-val))
                                          (list '= scrut pat-val))
                                t (lower br-expr subst (conj acc-path eq-cond) locals)
                                f (recur (subvec rem 2) (conj acc-path (list 'not eq-cond)))]
                            (list 'if eq-cond t f)))))

                    (= op 'try)
                    (do
                      (doseq [item args]
                        (cond
                          (and (form-seq? item) (= 'catch (first item)))
                          (let [csym (nth (vec item) 2 nil)
                                cbody (drop 3 item)
                                s2 (if (symbol? csym) (dissoc subst csym) subst)
                                l2 (if (symbol? csym) (conj locals csym) locals)]
                            (doseq [cb cbody] (lower cb s2 path l2)))

                          (and (form-seq? item) (= 'finally (first item)))
                          (doseq [fb (rest item)] (lower fb subst path locals))

                          :else
                          (lower item subst path locals)))
                      [:opaque-try])

                    (contains? #{'doseq 'for} op)
                    (let [bvec (first args)
                          body (subvec args 1)]
                      (loop [i 0 s subst locs locals]
                        (if (>= i (count bvec))
                          (do
                            (doseq [b body] (lower b s path locs))
                            [:opaque-seq])
                          (let [k (nth bvec i)
                                v (nth bvec (+ i 1))]
                            (if (keyword? k)
                              (do (lower v s path locs) (recur (+ i 2) s locs))
                              (let [_ (lower v s path locs)
                                    bs (pattern-syms k)]
                                (recur (+ i 2) (bind-shadow s bs) (into locs bs))))))))

                    (= op 'and)
                    (case (count args)
                      0 true
                      1 (lower (first args) subst path locals)
                      (let [a0 (lower (first args) subst path locals)
                            a1 (lower (apply list 'and (subvec args 1)) subst (conj path a0) locals)]
                        (list 'and a0 a1)))

                    (= op 'or)
                    (case (count args)
                      0 nil
                      1 (lower (first args) subst path locals)
                      (let [a0 (lower (first args) subst path locals)
                            a1 (lower (apply list 'or (subvec args 1)) subst (conj path (list 'not a0)) locals)]
                        (list 'or a0 a1)))

                    (= op 'assert)
                    (let [pred (lower (first args) subst path locals)]
                      ;; Lower optional message argument too!
                      (when (>= (count args) 2)
                        (lower (second args) subst (conj path (list 'not pred)) locals))
                      (swap! state update :safety-vcs conj
                             {:kind :assert :path path :claim pred :expr e})
                      nil)

                    (contains? #{'min 'max} op)
                    (let [cmp (if (= op 'min) '<= '>=)
                          largs (mapv #(lower % subst path locals) args)]
                      (reduce (fn [acc x] (list 'if (list cmp acc x) acc x))
                              (first largs)
                              (subvec largs 1)))

                    (= op 'abs)
                    (let [a (lower (first args) subst path locals)]
                      (list 'if (list '>= a 0) a (list '- 0 a)))

                    (= op 'loop)
                    ;; Sequential bindings + ALPHA-RENAMING (prevents param shadowing & vacuous UNSAT!)
                    (let [lid  (swap! state update :loop-counter inc)
                          lnum (:loop-counter lid)
                          bvec (first args)
                          lbody (if (= 2 (count args)) (second args) (apply list 'do (subvec args 1)))
                          [pairs rename-map body-subst body-locals]
                          (loop [i 0 s subst rmap {} bs subst locs locals acc []]
                            (if (>= i (count bvec))
                              [acc rmap bs locs]
                              (let [v-sym (nth bvec i)
                                    raw-init (nth bvec (+ i 1))
                                    l-init (lower raw-init s path locs)
                                    fresh (symbol (str (name v-sym) "__loop" lnum))
                                    ;; Subsequent loop bindings see prior loop vars via their fresh names
                                    s-next (assoc s v-sym l-init)
                                    bs-next (assoc (dissoc bs v-sym) v-sym fresh)
                                    locs-next (conj locs v-sym fresh)]
                                (recur (+ i 2) s-next (assoc rmap v-sym fresh)
                                       bs-next locs-next (conj acc [v-sym fresh l-init])))))
                          ;; Lower loop body with shadowed subst & EMPTY outer path (loop vars change on recur!)
                          lowered-body (lower lbody body-subst [] body-locals)
                          transitions  (collect-recur-transitions lowered-body [])]
                      (swap! state update :loops conj
                             {:bindings    pairs
                              :rename-map  rename-map
                              :body        lowered-body
                              :transitions transitions})
                      [:opaque-loop])

                    (= op 'fn)
                    ;; Handle `(fn [x] ...)`, `(fn name [x] ...)`, `(fn ([x] ...) ([x y] ...))`
                    (let [rest-fn (if (symbol? (first args)) (subvec args 1) args)
                          fn-name (when (symbol? (first args)) (first args))
                          clauses (if (vector? (first rest-fn))
                                    [[(first rest-fn) (subvec rest-fn 1)]]
                                    (mapv (fn [cl] [(first cl) (vec (rest cl))]) rest-fn))]
                      (doseq [[fp fb] clauses]
                        (let [bsyms (cond-> (reduce (fn [s p] (into s (pattern-syms p))) #{} fp)
                                      fn-name (conj fn-name))
                              s2 (bind-shadow subst bsyms)
                              l2 (into locals bsyms)]
                          ;; Do NOT inherit outer `path` into closure body (called later with arbitrary args!)
                          (doseq [b fb] (lower b s2 [] l2))))
                      [:opaque-fn])

                    :else
                    (do
                      (record-call-effects! state op args locals lower subst path)
                      (when (contains? alloc-ops op)
                        (swap! state update :alloc-sites inc))
                      ;; Lower arguments (skipping fn-literal arg already lowered by higher-order check)
                      (let [ho-idx (get higher-order-fn-arg-idx op)
                            largs  (vec (map-indexed
                                          (fn [idx a]
                                            (if (and (= idx ho-idx) (form-seq? a) (= 'fn (first a)))
                                              [:opaque-fn]
                                              (lower a subst path locals)))
                                          args))]
                        ;; Track map key reads & writes
                        (when (and (keyword? op) (= 1 (count largs)))
                          (swap! state update :reads-keys conj op))
                        (when (and (= op 'get) (>= (count largs) 2) (keyword? (second largs)))
                          (swap! state update :reads-keys conj (second largs)))
                        (when (and (= op 'assoc) (>= (count largs) 3))
                          (doseq [i (range 1 (count largs) 2)]
                            (when (keyword? (nth largs i))
                              (swap! state update :writes-keys conj (nth largs i)))))
                        ;; Emit automatic safety VCs
                        (when (and (= op '/) (= 1 (count largs)))
                          (swap! state update :safety-vcs conj
                                 {:kind :div-by-zero :path path :claim (list 'not= (first largs) 0) :expr e}))
                        (when (and (contains? #{'/ 'quot 'rem 'mod} op) (>= (count largs) 2))
                          (doseq [d (subvec largs 1)]
                            (swap! state update :safety-vcs conj
                                   {:kind :div-by-zero :path path :claim (list 'not= d 0) :expr e})))
                        (when (and (contains? #{'nth 'subvec} op) (>= (count largs) 2))
                          (swap! state update :safety-vcs conj
                                 {:kind :neg-index :path path :claim (list '>= (second largs) 0) :expr e}))
                        (when (and (= op 'subvec) (= 3 (count largs)))
                          (swap! state update :safety-vcs conj
                                 {:kind :invalid-slice :path path :claim (list '<= (second largs) (nth largs 2)) :expr e}))
                        (when (or (and (= op 'nth) (= 2 (count largs)))
                                  (and (= op 'subvec) (>= (count largs) 2)))
                          (let [coll (first largs)
                                bound (if (vector? coll) (count coll) (list 'count coll))]
                            (swap! state update :safety-vcs conj
                                   {:kind :upper-index :path path
                                    :claim (list (if (= op 'nth) '< '<=) (last largs) bound)
                                    :expr e})))
                        ;; Normalize 1-arg keyword-as-fn `(:k m)` -> `(get m :k)`
                        (if (and (keyword? op) (= 1 (count largs)))
                          (list 'get (first largs) op)
                          (apply list op largs))))))))]
      (let [res (lower expr {} [] param-set)]
        (assoc @state :result-expr res)))))

;; ── 5. Replay & Regression Synthesis ────────────────────────────────────────

(defn witness->args
  "Convert a solver witness map `{sym -> val}` into positional argument vector."
  [params witness]
  (mapv (fn [p]
          (if (symbol? p)
            (get witness p 0)
            {}))
        params))

(defn synthesize-replay [defn-info witness]
  (let [args (witness->args (:params defn-info) witness)
        call-form (apply list (:sym defn-info) args)
        ex-name (symbol (str "repro-" (:name defn-info)))]
    {:args args
     :call call-form
     :defexample (str "(ec.dev.check.test/defexample " ex-name "\n  "
                      (pr-str call-form) "\n  ;; expected safe result\n  :guard-me)")}))

;; ── 6. Loop Invariant Certification (ALL Loops, ALL Recur Transitions!) ─────

(defn- verify-loop-invariants [defn-info analysis]
  (let [invs  (:invariants defn-info)
        loops (:loops analysis)]
    (if (or (empty? invs) (empty? loops))
      []
      (vec
        (mapcat
          (fn [lp]
            (let [binds       (:bindings lp)   ;; [[orig-sym fresh-sym init-expr] ...]
                  rmap        (:rename-map lp)
                  transitions (:transitions lp)
                  init-eqs    (mapv (fn [[_ fresh init-e]] (list '= fresh init-e)) binds)
                  init-f      (apply list 'and (concat (:requires defn-info) init-eqs))
                  prime-map   (into {} (map (fn [[_ fresh _]]
                                              [fresh (symbol (str (name fresh) "_next"))])
                                            binds))]
              (if (empty? transitions)
                [{:kind :loop-invariant :modality :unknown :why "could not extract recur transitions from loop"}]
                (let [sym-trans
                      (mapv (fn [idx tr]
                              (if (= (count (:args tr)) (count binds))
                                (let [g-expr (if (empty? (:guard-path tr))
                                               true
                                               (apply list 'and (:guard-path tr)))
                                      step-eqs (mapv (fn [i]
                                                       (let [[_ fresh _] (nth binds i)
                                                             pv (get prime-map fresh)]
                                                         (list '= pv (nth (:args tr) i))))
                                                     (range (count binds)))]
                                  {:name  (keyword (str "recur-" idx))
                                   :guard g-expr
                                   :step  (apply list 'and step-eqs)})
                                nil))
                            (range (count transitions))
                            transitions)]
                  (if (some nil? sym-trans)
                    [{:kind :loop-invariant :modality :unknown :why "recur arity did not match loop bindings"}]
                    (mapv (fn [inv-e]
                            (let [inv-fresh (subst-expr inv-e rmap)
                                  res (model/prove-model-invariants
                                        {:state-vars   prime-map
                                         :parameters (vec (:params defn-info))
                                         :init-formula init-f
                                         :inv-formula  inv-fresh
                                         :transitions  sym-trans})]
                              (assoc res :kind :loop-invariant :invariant inv-e)))
                          invs))))))
          loops)))))

;; ── 7. Unified Escalator (`verify-defn`, `verify-source`, `verify-fn`) ──────

(defn- build-param-gen [params domain-map]
  (model/gen-tuple
    (mapv (fn [p]
            (if (symbol? p)
              (or (get domain-map p)
                  (get domain-map (keyword (name p)))
                  (model/gen-int -50 50))
              (model/gen-const {})))
          params)))

(defn combine-modalities
  "Honest modality lattice:
     - 0 obligations -> `:unchecked` (NEVER `:proven`!)
     - any `:refuted` -> `:refuted`
     - any `:error`   -> `:error`
     - all `:proven` (and at least 1) -> `:proven`
     - all `:proven`/`:proven-bounded` (and at least 1) -> `:proven-bounded`
     - any `:witnessed` -> `:witnessed`
     - otherwise `:unknown`"
  [checks]
  (let [active (filterv #(not= :unchecked (:modality %)) checks)]
    (cond
      (empty? active) :unchecked
      (some #(= :refuted (:modality %)) active) :refuted
      (some #(= :error (:modality %)) active) :error
      (every? #(= :proven (:modality %)) active) :proven
      (every? #(contains? #{:proven :proven-bounded} (:modality %)) active) :proven-bounded
      (some #(= :witnessed (:modality %)) active) :witnessed
      :else :unknown)))

(defn- verify-single-arity [defn-info arity-idx clause opts]
  (let [analysis (analyze-body (:params clause) (:body clause))
        reqs     (vec (concat (or (:base-requires defn-info) (:requires defn-info) [])
                              (or (:pre clause) [])))
        enss     (vec (concat (or (:base-ensures defn-info) (:ensures defn-info) [])
                              (or (:post clause) [])))
        live-fn  (:live-fn opts)
        dom-map  (or (:domain opts) (:domain defn-info) {})
        smt-opts (assoc opts :abstract-opaque-assumptions? true)
        ;; 1. Postcondition (`:ensures`) VCs
        ensure-checks
        (mapv
          (fn [ens]
            (let [claim (subst-expr ens {'% (:result-expr analysis)})
                  r (smt/prove reqs claim smt-opts)]
              (case (:modality r)
                :proven
                (assoc r :kind :ensures :arity arity-idx :spec ens)

                :refuted
                (let [rep (synthesize-replay (assoc defn-info :params (:params clause)) (:witness r))
                      live-ok (when live-fn
                                (try
                                  {:returned (apply live-fn (:args rep))}
                                  (catch e {:threw (str e)})))]
                  (assoc r :kind :ensures :arity arity-idx :spec ens :replay rep :live live-ok))

                ;; Escalate to native Veritas when SMT returns :unknown and we have a live fn
                (if (and live-fn (pos? (count (:params clause))))
                  (let [pgen (build-param-gen (:params clause) dom-map)
                        req-fn (:requires-fn opts)
                        ens-fn (:ensures-fn opts)]
                    (if ens-fn
                      (let [vr (model/forall pgen
                                 (fn [args]
                                   (if (and req-fn (not (apply req-fn args)))
                                     true
                                     (let [out (apply live-fn args)]
                                       (ens-fn args out))))
                                 opts)]
                        (assoc vr :kind :ensures :arity arity-idx :spec ens :escalated-from (:why r)))
                      (assoc r :kind :ensures :arity arity-idx :spec ens)))
                  (assoc r :kind :ensures :arity arity-idx :spec ens)))))
          enss)
        ;; 2. Automatic Safety / Totality VCs
        safety-checks
        (mapv
          (fn [vc]
            (let [assumps (into (vec reqs) (:path vc))
                  r (smt/prove assumps (:claim vc) smt-opts)]
              (if (= :refuted (:modality r))
                (assoc r :kind (:kind vc) :arity arity-idx :expr (:expr vc)
                         :replay (synthesize-replay (assoc defn-info :params (:params clause)) (:witness r)))
                (assoc r :kind (:kind vc) :arity arity-idx :expr (:expr vc)))))
          (:safety-vcs analysis))
        ;; 3. Loop Invariants (for ALL loops in this arity!)
        loop-checks (verify-loop-invariants (assoc defn-info :requires reqs :params (:params clause)) analysis)]
    {:analysis analysis
     :checks   (vec (concat ensure-checks safety-checks loop-checks))}))

(defn merge-analyses [analyses]
  (reduce
    (fn [acc a]
      {:effects     (into (:effects acc) (:effects a))
       :calls       (into (:calls acc) (:calls a))
       :closed?     (and (:closed? acc) (:closed? a))
       :open-sites  (into (:open-sites acc) (:open-sites a))
       :reads-keys  (into (:reads-keys acc) (:reads-keys a))
       :writes-keys (into (:writes-keys acc) (:writes-keys a))
       :alloc-sites (+ (:alloc-sites acc) (:alloc-sites a))
       :has-loops?  (or (:has-loops? acc) (pos? (count (:loops a))))})
    {:effects #{} :calls #{} :closed? true :open-sites []
     :reads-keys #{} :writes-keys #{} :alloc-sites 0 :has-loops? false}
    analyses))

(defn analyze-defn
  "Analyze ALL arity clauses of `defn-info` and return merged static facts."
  [defn-info]
  (let [arities (or (:arities defn-info)
                    [{:params (:params defn-info) :body (:body defn-info) :pre [] :post []}])]
    (merge-analyses (mapv #(analyze-body (:params %) (:body %)) arities))))

(defn verify-defn
  "Verify ALL arities, contracts, safety VCs, loop invariants, effects, and
   body-checked AARA bounds on `defn-info`."
  ([defn-info] (verify-defn defn-info {}))
  ([defn-info opts]
   (let [arities (or (:arities defn-info)
                     [{:params (:params defn-info) :body (:body defn-info)
                       :pre [] :post []}])
         dispatch (if (some :guarded? arities) (guarded-clauses arities) arities)
         arity-results (vec (map-indexed #(verify-single-arity defn-info %1 %2 opts) dispatch))
         merged-an     (merge-analyses (mapv :analysis arity-results))
         arity-checks  (vec (mapcat :checks arity-results))
         ;; 4. Effect / Purity Confinement across ALL arities (trusted kernel!)
         effect-checks
         (if (some? (:effects defn-info))
           (let [fn-id (:qname defn-info)
                 graph (or (:call-graph opts)
                           {fn-id {:calls (vec (:calls merged-an))
                                   :effects (:effects merged-an)
                                   :closed? (:closed? merged-an)
                                   :open-sites (:open-sites merged-an)}})
                 kres (kernel/check-effect-confinement
                        {:root fn-id :allowed (:effects defn-info) :graph graph})]
             [(if (:proved kres)
                {:kind :effects :modality :proven :engine :kernel-graph
                 :allowed (:effects defn-info) :observed (:effects kres)}
                {:kind :effects
                 :modality (if (contains? #{:open-dynamic-dispatch :unresolved-callee} (:reason kres))
                             :unknown
                             :refuted)
                 :engine :kernel-graph
                 :reason (:reason kres)
                 :detail (dissoc kres :proved :reason)})])
           [])
         ;; 5. Body-Checked AARA Linear Heap Bound (NOT self-attested!)
         bound-checks
         (if-let [b (:bound defn-info)]
           (let [static-alloc-bytes (* (:alloc-sites merged-an) 64)]
             (cond
               ;; Cannot prove a constant bound on a function with unbounded loops or opaque/recursive calls!
               (or (:has-loops? merged-an) (not (:closed? merged-an)) (pos? (count (:calls merged-an))))
               [{:kind :aara-bound :modality :unknown :engine :kernel-aara
                 :why "AARA static bound requires closed, non-looping body (or proven loop iteration cap)"}]

               (and (pos? (:alloc-sites merged-an)) (>= (or (:base b) 0) static-alloc-bytes))
               [{:kind :aara-bound :modality :unknown :reason :allocation-size-unproved}]

               ;; User-supplied :base must be at least the statically observed allocation sites!
               (< (or (:base b) 0) static-alloc-bytes)
               [{:kind :aara-bound :modality :refuted :engine :kernel-aara
                 :reason :aara-base-below-static-allocs
                 :static-alloc-bytes static-alloc-bytes
                 :claimed-base (:base b)}]

               :else
               (let [kres (kernel/check-aara-linear (assoc b :fn (:qname defn-info)))]
                 [(if (:proved kres)
                    (assoc kres :kind :aara-bound :modality :proven :engine :kernel-aara)
                    (assoc kres :kind :aara-bound :modality :refuted :engine :kernel-aara))])))
           [])
         incomplete (or (:total-decl? defn-info)
                        (and (some :guarded? arities)
                             (or (some :guarded? (map last (vals (group-by #(count (:params %)) arities))))
                                 (some #(not (every? symbol? (:params %))) arities))))
         all-checks (vec (concat arity-checks effect-checks bound-checks
                                 (when incomplete [{:kind :coverage-or-totality :modality :unknown}])))]
     {:semantics :integer-contract-model :compiler-proof-authority false
      :fn       (:qname defn-info)
      :name     (:name defn-info)
      :hash     (:hash defn-info)
      :modality (combine-modalities all-checks)
      :checks   all-checks
      :analysis merged-an})))

(defn verify-source
  "Verify every `defn` in Enchant source string `src` (plain `.ec` or literate `.ec.org`)."
  ([src] (verify-source nil src {}))
  ([path src] (verify-source path src {}))
  ([path src opts]
   (let [parsed  (extract-defs path src)
         defs    (:defs parsed)
         by-name (into {} (map (fn [x] [(:name x) (:qname x)]) defs))
         local-graph (reduce
                       (fn [g d]
                         (let [a (analyze-defn d)
                               resolved-calls (mapv #(get by-name % %) (:calls a))]
                           (assoc g (:qname d)
                                  {:calls resolved-calls
                                   :effects (:effects a)
                                   :closed? (:closed? a)
                                   :open-sites (:open-sites a)})))
                       {}
                       defs)
         eff-graph (or (:call-graph opts) local-graph)
         reports (mapv #(verify-defn % (assoc opts :call-graph eff-graph)) defs)]
     {:file     (or path "<source>")
      :ns       (:ns parsed)
      :defs     (count defs)
      :modality (combine-modalities reports)
      :reports  reports})))

(defn verify-fn
  "Verify a LIVE Enchant function `f` directly via `ec.fn/source`!
   Accepts optional contract overrides in `opts` (`:requires`, `:ensures`,
   `:effects`, `:invariants`, `:bound`, `:domain`)."
  ([f] (verify-fn f {}))
  ([f opts]
   (let [src (ec.fn/source f)]
     (if-not (string? src)
       {:modality :unknown :why "live function has no attached source (ec.fn/source returned nil)"}
       (let [parsed (extract-defs nil src)
             d0 (first (:defs parsed))]
         (if-not d0
           {:modality :unknown :why "could not parse defn from ec.fn/source"}
           (let [fmeta (or (meta f) {})
                 extra-reqs (vec (concat (or (:requires fmeta) []) (or (:requires opts) [])))
                 extra-enss (vec (concat (or (:ensures fmeta) []) (or (:ensures opts) [])))
                 d (-> d0
                       (update :requires #(vec (concat % extra-reqs)))
                       (update :ensures  #(vec (concat % extra-enss)))
                       (update :base-requires #(vec (concat % extra-reqs)))
                       (update :base-ensures  #(vec (concat % extra-enss)))
                       (update :invariants #(vec (concat % (or (:invariants fmeta) []) (or (:invariants opts) []))))
                       (assoc :effects (or (:effects opts) (:effects fmeta) (:effects d0))
                              :bound   (or (:bound opts) (:bound fmeta) (:bound d0))))]
             (verify-defn d (assoc opts :live-fn f)))))))))
