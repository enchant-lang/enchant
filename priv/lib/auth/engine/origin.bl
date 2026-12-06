; auth/engine/origin.bl — origin-scoped datalog evaluation.
;
; ── Why this file exists (the one genuinely new evaluation rule) ─────
;
; datom's engine evaluates datalog over a STORED database whose facts have
; no notion of "which block asserted me". Biscuit's security rests on
; exactly that notion: a fact's ORIGIN — the block that produced it —
; determines which rules may see it. This file adds origin to the fact and
; the trust filter to the scan, preserving datom's unification semantics
; while indexing facts by [predicate-name arity] for O(bucket) matching.
;
; This is the deliberate answer to the "origin seam" fork in PLAN-041:
; origin-scoping lives HERE, in auth, not as a hook inside datom's engine.
; The evidence for that choice: datom's resolver (`eval-pattern`,
; `pattern-scan-once`) is bound to a persistent store and an index planner;
; Biscuit facts are a small, ephemeral, in-memory set rebuilt per
; authorization. Forcing them through the store resolver would mean
; materialising a datom db per request (absurd, and an atom hazard on every
; symbol) or an invasive hook on datom's hot path for a feature only auth
; uses.
;
; ── Block scoping, precisely (from the spec) ─────────────────────────
;
; Each fact carries an ORIGIN: the id of the block that defined it, or a
; dedicated id for authorizer facts. By default a rule/check/policy trusts
; facts whose origin is in its TRUSTED SET, which is:
;   - the authority block (id 0), always
;   - the authorizer, always
;   - the block the rule itself lives in, always
; A block CANNOT see facts from OTHER attenuation blocks by default. This
; is what makes attenuation monotonic: an appended block can add checks
; that consume authority/authorizer facts, but cannot introduce a fact
; that some other block's rule would pick up to manufacture a right.
;
; `trusting` scope annotations widen the trusted set (to `previous`, or to
; a specific third-party public key); those are represented as an explicit
; trusted-origin set on a rule and honoured here, defaulting to the base
; set when absent.

(ns auth.engine.origin
  (:require [datom.query.engine :as dq]
            [auth.biscuit.datalog :as dl]))

;; ── ids ─────────────────────────────────────────────────────────────

(def AUTHORITY 0)
;; The authorizer's facts get an id distinct from any block. Block ids are
;; 0..N for the token's blocks, so a large sentinel keeps the authorizer
;; separate without colliding with a real block.
(def AUTHORIZER 1000000)

(defn base-trust
  "The origins a rule in `block-id` trusts by default: authority, the
   authorizer, and its own block. Every scan starts from this set; a
   `trusting` annotation only ADDS to it."
  [block-id]
  #{AUTHORITY AUTHORIZER block-id})

;; ── the fact set ────────────────────────────────────────────────────
;;
;; A fact is `{:tuple ["right" "file1" "read"] :origin <block-id>}`. The
;; tuple is the datom-shaped flat vector `dl/predicate->tuple` produces;
;; origin is the block that asserted it.
;;
;; Callers may pass either a plain vector of facts OR an indexed fact store
;; built by `index-facts` (`{:facts [...] :by-pred {[name arity] [fact ...]}}`).
;; Indexed stores avoid scanning unrelated predicates during authorization
;; checks and policy evaluation, while preserving full compatibility with
;; plain-vector callers.

(defn fact
  "A fact tuple tagged with its origin block id."
  [tuple origin]
  {:tuple tuple :origin origin})

(defn indexed?
  "Whether `facts` is a pre-indexed fact store."
  [facts]
  (and (map? facts) (contains? facts :by-pred)))

(defn add-facts
  "Append `more` facts to an indexed fact store, returning an updated indexed
   fact store. O(count more) — leaves existing predicate buckets untouched."
  [indexed more]
  (if (empty? more)
    indexed
    (let [by-pred (reduce (fn [m f]
                            (let [t (:tuple f)
                                  k [(nth t 0) (count t)]]
                              (assoc m k (conj (or (get m k) []) f))))
                          (:by-pred indexed)
                          more)]
      {:facts (into (:facts indexed) more)
       :by-pred by-pred})))

(defn index-facts
  "Index a vector of origin-tagged facts by `[predicate-name arity]` for
   O(bucket) lookup in `eval-body` and `query-matches?`. Idempotent."
  [facts]
  (if (indexed? facts)
    facts
    (add-facts {:facts [] :by-pred {}} facts)))

(defn raw-facts
  "The underlying vector of facts from either a vector or an indexed store."
  [facts]
  (if (indexed? facts) (:facts facts) facts))

;; ── unification against a fact ──────────────────────────────────────

(defn var->sym
  "A Biscuit variable index as a datom query variable symbol.

   datom's `unify-term` treats a symbol whose name starts with `?` as a
   variable; we synthesise `?v<N>` so variable slots become datom
   variables and everything else is a constant. The mapping is total and
   collision-free because N is the wire's own unique slot id."
  [n]
  (symbol (str "?v" n)))

(defn- compile-pattern
  "Pre-compile a decoded predicate `{:name :terms}` once per body step so
   variable symbols are allocated once rather than per candidate fact."
  [pred]
  (let [pattern (dl/predicate->tuple pred)
        arity (count pattern)
        pred-name (nth pattern 0)
        slots (loop [i 1 acc []]
                (if (>= i arity)
                  acc
                  (let [term (nth pattern i)]
                    (cond
                      (and (map? term) (contains? term :var))
                        (recur (+ i 1) (conj acc [:var (var->sym (:var term))]))
                      (and (symbol? term) (= "_" (name term)))
                        (recur (+ i 1) (conj acc [:blank nil]))
                      (and (symbol? term) (String/starts_with? (name term) "?"))
                        (recur (+ i 1) (conj acc [:var term]))
                      :else
                        (recur (+ i 1) (conj acc [:const term]))))))]
    {:name pred-name :arity arity :slots slots}))

(defn- unify-compiled
  "Extend `bindings` so compiled predicate `compiled` matches `tuple`, or nil.
   Assumes `tuple` already matched `(:name compiled)` and `(:arity compiled)`."
  [bindings slots tuple]
  (let [n (count slots)]
    (loop [i 0 b bindings]
      (if (>= i n)
        b
        (let [slot (nth slots i)
              kind (nth slot 0)
              val (nth tuple (+ i 1))]
          (cond
            (= kind :var)
              (let [sym (nth slot 1)]
                (if (contains? b sym)
                  (if (= (get b sym) val)
                    (recur (+ i 1) b)
                    nil)
                  (recur (+ i 1) (assoc b sym val))))
            (= kind :const)
              (if (= (nth slot 1) val)
                (recur (+ i 1) b)
                nil)
            :else
              (recur (+ i 1) b)))))))

;; ── evaluating a rule body ──────────────────────────────────────────

(defn- candidates-for
  "Trusted facts matching `compiled`'s predicate name and arity."
  [facts trusted compiled]
  (let [pred-name (:name compiled)
        arity (:arity compiled)]
    (if (and (indexed? facts) (string? pred-name))
      (let [bucket (get (:by-pred facts) [pred-name arity])]
        (if (empty? bucket)
          []
          (filterv (fn [f] (contains? trusted (:origin f))) bucket)))
      (filterv (fn [f]
                 (and (contains? trusted (:origin f))
                      (let [t (:tuple f)]
                        (and (= (count t) arity)
                             (= (nth t 0) pred-name)))))
               (raw-facts facts)))))

(defn eval-body
  "All binding sets satisfying a rule `body` (a vector of predicates) over
   `facts` visible under `trusted`.

   A fold over the body: start with one empty binding, and for each
   predicate expand every surviving binding by every matching trusted fact.
   When `facts` is indexed (`index-facts`), each predicate looks up only its
   `[name arity]` bucket instead of scanning every fact. Expressions are
   applied by the caller (`auth.engine.expr`) after the predicates bind the
   variables they read."
  [facts trusted body]
  (if (empty? body)
    [{}]
    (loop [idx 0
           binding-sets [{}]]
      (if (or (>= idx (count body)) (empty? binding-sets))
        binding-sets
        (let [compiled (compile-pattern (nth body idx))
              cands (candidates-for facts trusted compiled)
              slots (:slots compiled)
              next-bindings
                (if (empty? cands)
                  []
                  (reduce (fn [acc b]
                            (reduce (fn [acc2 f]
                                      (let [ext (unify-compiled b slots (:tuple f))]
                                        (if (nil? ext) acc2 (conj acc2 ext))))
                                    acc
                                    cands))
                          []
                          binding-sets))]
          (recur (+ idx 1) next-bindings))))))

;; ── rule application (fact generation) ──────────────────────────────

(defn rule-trust
  "The trusted-origin set for `rule` in `block-id`.

   The base set (authority + authorizer + own block) is widened by any
   explicit `:trusted` origins the rule carries from a `trusting`
   annotation. Absent an annotation, only the base set is trusted — the
   default that makes attenuation safe."
  [rule block-id]
  (let [base (base-trust block-id)]
    (if (contains? rule :trusted)
      (reduce (fn [s o] (conj s o)) base (:trusted rule))
      base)))

(defn- instantiate
  "The head predicate as a ground fact tuple under `bindings`.

   Each head term that is a variable is replaced by its bound value; a
   constant stays. A safe rule (spec requirement) has every head variable
   bound by the body, so a well-formed rule never leaves a variable in the
   generated fact — but an unbound head variable, if it occurs, surfaces
   as the unresolved marker rather than silently vanishing."
  [head bindings]
  (into [(:name head)]
        (mapv (fn [term]
                (if (and (map? term) (contains? term :var))
                  (let [v (get bindings (var->sym (:var term)))]
                    (if (nil? v) {:unbound (:var term)} v))
                  term))
              (:terms head))))

(defn apply-rule
  "The facts a `rule` generates, each tagged with `block-id` as origin.

   For every binding that satisfies the body, instantiate the head by
   substituting bound variables — producing a new fact. A rule's generated
   facts take the rule's OWN block as origin (per spec), which is what
   keeps a generated right from silently escaping its block's scope.

   `expr-ok?` is a predicate the caller supplies to apply the rule's
   expressions to a binding; a binding that fails an expression generates
   no fact. Defaulting it to always-true lets rules with no expressions
   work unchanged."
  [facts rule block-id expr-ok?]
  (let [trusted (rule-trust rule block-id)
        bindings (eval-body facts trusted (:body rule))
        head (:head rule)]
    (reduce (fn [acc b]
              (if (expr-ok? b)
                (conj acc (fact (instantiate head b) block-id))
                acc))
            []
            bindings)))

;; ── saturation ──────────────────────────────────────────────────────

(defn saturate
  "Repeatedly apply `rules` to `facts` until no new fact appears.

   Datalog is monotone: applying rules only ADDS facts, and a finite fact
   universe means the fixpoint is reached in finitely many rounds. Each
   round runs every rule over the CURRENT facts and unions the results;
   when a round adds nothing, the set is saturated. `rule-block` maps a
   rule to its block id (its origin and scope); `expr-eval` applies its
   expressions.

   Returns the same representation it was given (indexed store or plain
   vector). When `rules` is empty, returns `facts` immediately with zero
   work."
  [facts rules rule-block expr-eval]
  (if (empty? rules)
    facts
    (let [want-indexed? (indexed? facts)
          idx0 (index-facts facts)
          seen0 (reduce (fn [s f] (conj s [(:tuple f) (:origin f)]))
                        #{}
                        (:facts idx0))]
      (loop [current idx0
             seen seen0]
        (let [generated (reduce (fn [acc r]
                                  (into acc (apply-rule current r (rule-block r)
                                                        (fn [b] (expr-eval r b)))))
                                []
                                rules)
              step (reduce (fn [st f]
                             (let [k [(:tuple f) (:origin f)]]
                               (if (contains? (:seen st) k)
                                 st
                                 {:seen (conj (:seen st) k)
                                  :novel (conj (:novel st) f)})))
                           {:seen seen :novel []}
                           generated)
              novel (:novel step)]
          (if (empty? novel)
            (if want-indexed? current (:facts current))
            (recur (add-facts current novel) (:seen step))))))))

;; ── querying (checks and policies) ──────────────────────────────────

(defn query-matches?
  "Whether `rule` (used as a query — its body only) produces ANY binding
   over `facts`, honouring the rule's scope and `expr-eval`.

   A check passes when its query matches; a policy fires when its query
   matches. Both reduce to 'does this rule body have a satisfying binding',
   which is this predicate. Expressions filter bindings before the answer
   is taken, short-circuiting on the first satisfying binding."
  [facts rule block-id expr-eval]
  (let [trusted (rule-trust rule block-id)
        bindings (eval-body facts trusted (:body rule))]
    (if (empty? bindings)
      false
      (if (empty? (:exprs rule))
        true
        (loop [i 0]
          (if (>= i (count bindings))
            false
            (if (expr-eval rule (nth bindings i))
              true
              (recur (+ i 1)))))))))
