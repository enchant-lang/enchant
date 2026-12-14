; linear.bl — emission linearity: the compiler never duplicates a subtree.
;
; ── The bug this names ───────────────────────────────────────────────────
;
; `self-apply` (the loop/fn scaffold) once emitted `let self = (fn [self]
; inner) in inner` — the compiled inner fn spliced TWICE. Every fn and every
; loop doubled its body in the IR; `for` (three scaffolds + a dead chunked
; branch) emitted its body ×24; nested `for`s compounded, ×24 per level.
; Three deep was 13 824 copies of the body and 20 s of `anf/validate-node!`;
; four deep never finished. A printflow screen with three nested `for`s took
; the app namespace from 45 s to 350 s to load. Nothing was WRONG — the code
; ran — it was merely exponential, and nobody could see it.
;
; ── The property ─────────────────────────────────────────────────────────
;
; A declared size recurrence can establish |emit(form)| ≤ k · |form| when
; child placement is affine, local overhead is bounded and recursive calls
; decrease the stated source measure. Structural recursion alone does not
; establish those premises. Macro expansion can also change the input measure.
;
; Three tiers, each a different formal engine, each checked by a suite:
;
;   1. STRUCTURAL (datalog over the compiler-as-codebase, tier: codebase +
;      system.ir). Over the compiler's OWN ANF: for every fn, every local
;      bound to a compiled node (`(compile-node …)`, `(compile-body …)`, a
;      `*-node` name) is USED AT MOST ONCE inside any constructor call. This
;      is an affine-use check — the same discipline linear types enforce —
;      run as a query over facts, so a future `(a/lett self outer inner)`
;      with `inner` twice is a failing fact, not a surprise.
;
;   2. DECLARED ARITHMETIC (portable typed questions). A positive bound has
;      a freshly checked certificate. Double placement has a constructed,
;      replayed counterexample. Optional native comparisons use the same
;      checked preparation plan on Z3 or OxiZ; their labels stay unchecked.
;
;   3. DYNAMIC (system.incr hashes, run on the emitted IR). The sentinel: a
;      post-compile pass hashes every subtree (alpha-normalized, :ann-free)
;      and reports any NON-TRIVIAL subtree whose hash occurs more than once
;      under a clause. It cannot be fooled by a new constructor or a macro
;      (the ×2 in `for` was MACRO-level, invisible to tier 1) and it is
;      cheap: one walk, one hash per node. This is what `lsp/diagnostics`
;      surfaces and what the boot build asserts over the whole toolchain.
;
; Tier 1 checks a recognized subset of compiler Source (coverage limits below);
; it is not an unconditional proof of the complete compiler. Tier 2 checks the
; declared recurrence under its premises; tier 3 measures the artefact. A regression in
; any of the three fails a test with the offending function named.

(ns system.linear
  (:require [logic.proof.term :as term] [logic.proof.query :as query] [logic.proof :as proof] [logic.proof.certificate :as certificate]
            [logic.proof.witness :as witness] [logic.proof.affine :as affine] [logic.proof.preparation :as preparation]
            [system.ir :as ir]
            [system.emission :as emission]
            [system.incr :as incr]
            [system.analyze :as analyze]
            [compiler :as c]
            [typed]))

; ════════════════════════════════════════════════════════════════════════
; TIER 3 — the dynamic sentinel: duplicate subtrees in emitted IR
; ════════════════════════════════════════════════════════════════════════

(defn- size
  "Node count of an ANF subtree (executable nodes only)."
  [n]
  (if (ir/node? n)
    (reduce (fn [acc c] (+ acc (size c))) 1 (ir/child-nodes n))
    0))

(def unpositioned-resolution emission/unpositioned-resolution)

(defn duplicates
  "Maximal duplicate emission witnesses. Pure detection lives separately from
   compiler/database/SMT proofs so diagnostics load only what they use."
  ([root] (emission/duplicates root))
  ([root min-size] (emission/duplicates root min-size)))

(defn linear?
  "Does the emitted tree under `root` contain no duplicated non-trivial
   subtree? The property tier 1 proves the compiler has and tier 3 measures."
  [root]
  (empty? (duplicates root)))

(defn blowup
  "The emission ratio of a source form: nodes emitted per source node. A
   linear compiler keeps this bounded by a small constant (≈ 40 for the
   heaviest scaffolds: a `for` is ~12 nodes of source and ~450 of IR);
   before the fix a 3-deep `for` measured in the thousands."
  [src ns]
  (let [node (c/compile (first (BeamLisp.Reader/read_string src)) (c/new-env ns))
        data (c/read-data src)
        src-size (fn src-size [f] (cond (or (list? f) (vector? f)) (reduce + 1 (map src-size f))
                                        (map? f) (reduce + 1 (map src-size (vals f)))
                                        :else 1))]
    {:src (src-size data) :emitted (size node)
     :ratio (quot (size node) (max 1 (src-size data)))
     :duplicates (duplicates node)}))

(defn- src-size [f]
  (cond (or (list? f) (vector? f)) (reduce + 1 (map src-size f))
        (map? f) (reduce + 1 (map src-size (vals f)))
        :else 1))

(defn ratios
  "Tier 3's MEASUREMENT, per fn: [{:fn :src :emitted :ratio}] for every defn
   in `src` — emitted IR nodes per source node. This is the bound itself
   (|emit| ≤ k·|src|) read off the artefact. Across the boot toolchain every
   fn measures ≤ 1; a scaffold that started splicing would show as a fn
   whose ratio jumped, and nested use would show it compounding. The
   synthetic `<top>` is not a defn and has no source form to measure against
   — the bound does not apply to it."
  [src]
  (let [forms (c/read-all-data src)
        sizes (into {} (keep (fn [d] (when (and (list? d) (contains? #{'defn 'defn-} (first d)))
                                       [(name (second d)) (src-size d)]))
                             forms))]
    (into []
      (map (fn [[nm b]]
             ; EVERY clause's emitted IR counts: the bound is over the whole
             ; defn, so a later arity that splices cannot hide behind the first
             (let [e (reduce + 0 (map (fn [c] (size (:body c))) (incr/clauses-of b)))
                   s (get sizes nm 1)]
               {:fn nm :src s :emitted e :ratio (quot e (max 1 s))}))
           (filter (fn [[nm _]] (not= analyze/top-name nm))
                   (analyze/fn-bodies src))))))

(defn over-ratio
  "The fns of `src` whose emitted/source ratio exceeds `k`. Empty ⇒ the bound
   holds with constant k over this source."
  [src k]
  (into [] (filter (fn [r] (> (:ratio r) k)) (ratios src))))

(defn check-source
  "Tier 3 over every defn in `src`: [{:fn name :duplicates […]}] for the
   functions whose emitted body is NOT linear. Empty ⇒ linear."
  [src]
  (into []
    (mapcat (fn [[name d]]
              ; one entry per NON-LINEAR CLAUSE: a multi-clause fn is reported
              ; for the arity that pays, not judged on its first body alone
              (mapcat (fn [c]
                        (let [ds (duplicates (:body c))]
                          (when (seq ds) [{:fn name :duplicates ds}])))
                      (incr/clauses-of d)))
            (analyze/fn-bodies src))))

(defn diagnostics-bodies [bodies] (emission/diagnostics-bodies bodies))

(defn diagnostics
  "Emission-linearity diagnostics for source text. Prepared consumers use
   diagnostics-bodies to share their existing lowering pass."
  [src]
  (diagnostics-bodies (analyze/fn-bodies src)))

; ════════════════════════════════════════════════════════════════════════
; TIER 1 — the structural proof over the compiler's own source
; ════════════════════════════════════════════════════════════════════════
;
; The facts: in the compiler, a constructor is any `a/…` call (anf.bl's
; lit/var/remote/app/lett/iff/doo/casee/fnn/tryy/recv/tup/mapp/cons-cell/
; structt/clause) or a local helper that forwards to one (self-apply,
; nest-lets). A COMPILED CHILD is a local whose init is a call to compile-*
; or a helper returning a node. AFFINE USE: within one constructor
; expression (transitively through its argument lists), each compiled-child
; local is referenced at most once.
;
; Here the compiler's source is read as ANF via analyze/fn-bodies, so the
; check sees the real binding structure (a `let` chain) rather than text.

;; anf.bl's constructor vocabulary, by NAME: a constructor call is recognised
;; whether the compiler reaches it as `a/lett` (aliased), `anf/lett`, or a
;; direct remote into the Anf module — the check reads meaning, not spelling.
(def constructor-names
  #{"lit" "var" "global" "global-exact" "remote" "app" "lett" "iff" "doo" "casee" "fnn" "tryy"
    "recv" "tup" "mapp" "cons-cell" "structt" "clause"})

;; Constructors arrive either as canonical callable invocations or as actual
;; native remote calls. Read the shared call view; a native RT.invoke call is
;; not a second spelling of callable invocation. Namespace identity decides
;; whether the callee belongs to the constructor vocabulary.

(def ^:private constructor-ns
  "The beam-lisp namespaces the ANF constructors live in."
  #{"a" "anf"})

(def ^:private constructor-modules
  "The host-module atoms `a`/`anf` compile to when the prefix resolves as a
   module instead of a var (the DIRECT-remote shape)."
  #{:a :anf :Elixir.BeamLisp.Ns.Anf})

(defn- unqualified
  "`a/lett` → `lett`; a bare name is unchanged."
  [nm]
  (let [i (index-of nm "/")]
    (if (and i (>= i 0)) (subs nm (inc i)) nm)))

(defn- global-callee
  "The exact global callee of a canonical invocation, or nil."
  [n]
  (let [f (:callee (ir/call-site n))]
    (when (and (ir/node? f) (= :global (:op f))) f)))

(defn- callee-name
  "The unqualified name from the canonical call view or a native remote."
  [n]
  (if-let [f (global-callee n)]
    (unqualified (get-in f [:name]))
    (when (= :remote (:op n)) (str (:fun n)))))

(defn- constructor-call?
  "A call into anf.bl's constructors. An exact global must name `a`/`anf`;
   an actual native remote must target a constructor module."
  [n]
  (and (ir/node? n)
       (let [nm (callee-name n)]
         (and nm (contains? constructor-names nm)
              (if-let [f (global-callee n)]
                (or (contains? constructor-ns (get-in f [:ns]))
                    (let [full (get-in f [:name])]
                      (or (zero? (index-of full "a/")) (zero? (index-of full "anf/")))))
                (and (= :remote (:op n)) (contains? constructor-modules (:mod n))))))))

;; A `(a/var "x")` / `(a/lit v)` / `(a/global ns name)` is a LEAF: a
;; reference, not a compiled subtree. Placing the same leaf twice is how a
;; variable is READ twice (`declare_ns ns` then `in_ns ns`) — a use, never a
;; duplication of work. The affine rule is about children with CONTENT.
(defn- leaf-constructor?
  [n]
  (contains? #{"var" "lit" "global" "global-exact"} (callee-name n)))

(defn- compiled-init?
  "Conservatively recognize compiled-child producers through the same call
   view as constructor recognition: compile*, self-apply*, nest-lets*, or a
   non-leaf constructor. Naming conventions classify children, not authority."
  [init]
  (let [nm (callee-name init)]
    (or (and (constructor-call? init) (not (leaf-constructor? init)))
        (and nm (or (zero? (index-of nm "compile"))
                    (zero? (index-of nm "self-apply"))
                    (zero? (index-of nm "nest-lets")))))))

;; ── PLACEMENT COUNTING ──────────────────────────────────────────────────
;;
;; A compiled child is PLACED when it appears as an argument (at any depth of
;; the argument lists — a `(list …)` of clauses is still the constructor's
;; argument) of a constructor call. The count for a child is the number of
;; placements over the WHOLE constructed tree of one fn, where a let-bound
;; local whose init is itself a constructor call transmits the placements of
;; ITS arguments each time IT is placed. That is the fixpoint the old bug
;; needed to be caught: `inner-fn` was placed once inside `outer-fn`'s
;; `a/fnn`, and `outer-fn` AND `inner-fn` were both placed in the final
;; `a/lett` — two placements of `inner-fn` reaching the emitted tree.
;;
;; Names are the compiler's gensyms (`inner-fn_3`); the `params` a fn-body
;; carries are those same gensyms, so a parameter is matched by identity
;; and its ORIGIN name (before the `_N`) decides whether it denotes a node.

(defn- origin
  "`inner-fn_3` → `inner-fn`: the source name behind a compiler gensym."
  [nm]
  (let [i (last-index-of nm "_")]
    (if (and i (pos? i)) (subs nm 0 i) nm)))

(defn- node-name?
  "Does a (source) name denote a compiled node, by the compiler's own
   convention? `*-node`, `*-fn`, `*-nodes`, and the bare nouns the compile-*
   helpers thread: inner, body, init, subj."
  [nm]
  (let [o (origin nm)]
    (or (some (fn [suffix] (and (>= (count o) (count suffix))
                                (= suffix (subs o (- (count o) (count suffix))))))
              ["-node" "-fn" "-nodes"])
        (contains? #{"inner" "body" "init" "subj"} o))))

(defn- var-refs
  "How many times :var `name` occurs under `n` (any depth, any position)."
  [n name]
  (if-not (ir/node? n) 0 (+ (if (and (= :var (:op n)) (= name (:name n))) 1 0)
       (reduce + 0 (map (fn [c] (var-refs c name)) (ir/child-nodes n))))))

(defn- direct-placements
  "{name → count} of every :var placed as an argument of constructor call
   `site` (through nested list/cons argument structure, not through nested
   constructor calls — those are their own sites)."
  [site]
  (let [acc (atom {})
        walk (fn walk [n]
               (when (ir/node? n)
                 (cond
                   (= :var (:op n)) (swap! acc update (:name n) (fn [c] (inc (or c 0))))
                   (constructor-call? n) nil        ; a nested site counts for itself
                   :else (doseq [ch (ir/child-nodes n)] (walk ch)))))]
    (doseq [a (ir/child-nodes site)] (walk a))
    (deref acc)))

(defn placements
  "Tier 1's fixpoint over one fn: {child-name → placements reaching the
   emitted tree}. `children` are the names that denote compiled nodes (params
   by convention + let-bound compiled inits). A let-bound CONSTRUCTOR local
   `l` with direct placements D(l) and itself placed P(l) times contributes
   P(l)·D(l)(c) to each child c. Actual compiler :if arms combine by
   maximum; emitted constructor arguments still add. This is a conservative
   bound within the recognized producer vocabulary, not complete coverage."
  [params body]
  (let [lets (atom {})            ; local → init node (constructor-built locals)
        children (atom (set (filter node-name? params)))
        ;; Constructor arguments are data for the emitted tree. Only an actual
        ;; :if in the compiler's executable ANF chooses one source branch.
        walk (fn walk [n in-init?]
               (if-not (ir/node? n) {}
                 (cond
                   (= :let (:op n))
                     (do (when (compiled-init? (:init n)) (swap! children conj (:name n)))
                         (when (constructor-call? (:init n)) (swap! lets assoc (:name n) (:init n)))
                         (merge-with + (walk (:init n) true) (walk (:body n) false)))
                   (= :if (:op n))
                     (merge-with + (walk (:test n) in-init?)
                       (merge-with max (walk (:then n) in-init?) (walk (:else n) in-init?)))
                   (constructor-call? n)
                     (reduce (fn [m ch] (merge-with + m (walk ch false)))
                       (if in-init? {} (direct-placements n)) (ir/child-nodes n))
                   :else (reduce (fn [m ch] (merge-with + m (walk ch in-init?)))
                           {} (ir/child-nodes n)))))
        top (walk body false)]
    ;; Branch maxima are componentwise upper bounds. Dependency propagation
    ;; deliberately forgets correlations, so it may over-report; it must not
    ;; turn an emitted a/iff's two constructor arguments into alternatives.
    ;; P(l) = top(l) + Σ_other D(other)(l)·P(other). The let chain is acyclic
    ;; (a local's init can only mention EARLIER locals), so P is a fixpoint
    ;; reached by iterating over the locals; each round is one pass, and
    ;; rounds ≤ chain depth. Direct placements are computed once per local.
    (let [ls (deref lets)
          dl (into {} (map (fn [[l init]] [l (direct-placements init)]) ls))
          step (fn [p]
                 (into {} (map (fn [[l _]]
                                 [l (+ (get top l 0)
                                       (reduce + 0 (map (fn [[other d]] (* (get d l 0) (get p other 0))) dl)))])
                               ls)))
          p (loop [p (into {} (map (fn [[l _]] [l (get top l 0)]) ls)) n 0]
              (let [p2 (step p)]
                (if (or (= p2 p) (> n 64)) p2 (recur p2 (inc n)))))
          total (reduce (fn [m [l d]]
                          (let [pl (get p l 0)]
                            (reduce (fn [m2 [c k]] (assoc m2 c (+ (get m2 c 0) (* pl k)))) m d)))
                        top dl)]
      (into {} (filter (fn [[c _]] (contains? (deref children) c)) total)))))

(defn affine-violations
  "Tier 1 over one fn: every compiled child placed MORE THAN ONCE in the
   tree the fn emits. [{:local :placements}]. The old `self-apply` is caught
   here: `inner-fn` placed twice (once via `outer-fn`, once directly)."
  [params body]
  (into [] (keep (fn [[c n]] (when (> n 1) {:local c :placements n})) (placements params body))))

;; ── THE RECOGNIZER'S OWN CENSUS ────────────────────────────────────
;
; `[]` means "no violation" ONLY if the recognizer actually saw the
; constructors. When a third shape appears — a new resolution mood, a renamed
; constructor — every check silently reports [] over a source full of `a/…`
; calls: green, and meaningless. So a call spelled like a constructor that the
; namespace gate REFUSES is counted as evidence, and an answer with misses but
; no recognized site is refused rather than returned (BUG-054).

(defn- call-census
  "{:sites :misses} over one ANF tree: `:sites` is how many calls the
   recognizer counted as constructors; `:misses` names the unqualified callees
   of calls it did NOT accept although they are spelled like a constructor —
   the gap that must never be silently empty."
  [n]
  (let [acc (atom {:sites 0 :misses []})
        walk (fn walk [x]
               (when (ir/node? x)
                 (let [nm (callee-name x)]
                   (when (and nm (contains? constructor-names nm))
                     (swap! acc (fn [a] (if (constructor-call? x)
                                         (update a :sites inc)
                                         (update a :misses conj nm))))))
                 (doseq [c (ir/child-nodes x)] (walk c))))]
    (walk n)
    (deref acc)))

(defn- bodies-census
  "{:sites n :misses [[fn-name constructor-name] …]} over a fn-bodies map.
   EVERY clause is walked, so a constructor the recognizer cannot read in a
   later arity is counted as a miss rather than silently absent."
  [bodies]
  (reduce (fn [a [name d]]
            (reduce (fn [acc b]
                      (let [c (call-census b)]
                        {:sites (+ (:sites acc) (:sites c))
                         :misses (into (:misses acc) (map (fn [nm] [name nm]) (:misses c)))}))
                    a (map :body (incr/clauses-of d))))
          {:sites 0 :misses []} (into [] bodies)))

(defn constructor-sites
  "How many constructor calls the recognizer counts in `src` — the census a
   vacuous [] cannot fake. A source written in `a/…` that yields 0 here is a
   recognizer miss, and `param-violations`/`check-compiler` say so loudly
   instead of returning [] (BUG-054)."
  [src]
  (:sites (bodies-census (analyze/fn-bodies src))))

(defn- refuse-vacuity!
  "Raise when the source calls constructors by name but the recognizer counted
   NONE: the answer can only be a vacuous []. Returns `bodies` so a caller can
   wrap a `let` with it."
  [bodies]
  (let [{:keys [sites misses]} (bodies-census bodies)]
    (when (and (seq misses) (zero? sites))
      (throw (ex-info (str "system.linear: the source calls "
                           (count misses) " call(s) spelled like an ANF constructor ("
                           (join ", " (map (fn [[f nm]] (str f "/" nm)) (take 5 misses)))
                           ") but not one constructor site was recognized — the prefix "
                           "resolved to a shape this recognizer does not read. Refusing "
                           "to report a vacuous [].")
                      {:misses misses :sites sites}))))
  bodies)

(defn param-violations
  "`affine-violations` over every defn in `src`, flattened with :fn. Raises
   rather than returning [] when the source calls constructors and none was
   recognized — see `refuse-vacuity!`."
  [src]
  (into []
    (mapcat (fn [[name d]]
              ; each clause is checked with ITS OWN bound params — a later
              ; arity's params are never read as the first clause's, and a
              ; violation there is reported with that arity's :fn
              (mapcat (fn [c]
                        (map (fn [v] (assoc v :fn name))
                             (affine-violations (:params c) (:body c))))
                      (incr/clauses-of d)))
            (refuse-vacuity! (analyze/fn-bodies src)))))

(defn check-compiler
  "Tier 1 over the compiler source: [{:fn :violations}] for every function
   that places a compiled child — a let-bound one or a parameter — more than
   once under the recognized producer/constructor vocabulary. Counts are
   conservative across compiler-source branches and transitive constructor
   locals. Empty is conditional on that vocabulary and naming convention;
   it does not certify complete compiler coverage. Tier 2 proves the arithmetic
   implication, tier 3 measures actual output. Raises on the wholly blind
   constructor census; see `refuse-vacuity!`."
  [compiler-src]
  (into []
    (mapcat (fn [[name d]]
              (mapcat (fn [c]
                        (let [v (affine-violations (:params c) (:body c))]
                          (when (seq v) [{:fn name :violations v}])))
                      (incr/clauses-of d)))
            (refuse-vacuity! (analyze/fn-bodies compiler-src)))))

; ════════════════════════════════════════════════════════════════════════
; TIER 2 — the declared constructor-size recurrence
; ════════════════════════════════════════════════════════════════════════
;
; This is arithmetic about declared child sizes and bounded local overhead.
; The compiler's recursive structure, macro expansion measure and complete
; producer/constructor coverage are separate premises. A refuted duplicated
; recurrence does not itself prove actual compiler blowup or exponential time.

(defn- size-parameters! [k n h placement]
 (when-not (and (int? k) (> k 0) (int? n) (<= 0 n 8) (int? h) (<= 0 h)
                (int? placement) (<= 0 placement))
  (throw (ex-info "system.linear: positive integer coefficient, arity 0..8, nonnegative integer overhead and placement required" {}))))
(defn- sum-terms [xs] (reduce term/add (term/int 0) xs))

(defn size-lemma
 "A complete portable question about a DECLARED constructor recurrence.
  Nonnegative child sizes obey emitted_i <= k * source_i; local overhead is
  between zero and h. Placement multiplies only the first child, when present.
  The question preserves the original factored bound and has no compiler authority."
 ([k n h] (size-lemma k n h 1))
 ([k n h placement]
  (size-parameters! k n h placement)
  (let [sources (mapv #(term/variable (str "linearity/size/" %) term/Int) (range n))
        emitted (mapv #(term/variable (str "linearity/emitted/" %) term/Int) (range n))
        overhead (term/variable "linearity/overhead" term/Int)
        assumptions (vec (concat (mapv #(term/ge % (term/int 0)) sources)
                           (mapv #(term/ge % (term/int 0)) emitted)
                           (mapv (fn [source child] (term/le child (term/mul (term/int k) source))) sources emitted)
                           [(term/ge overhead (term/int 0)) (term/le overhead (term/int h))]))
        output (term/add overhead (sum-terms (mapv (fn [i child]
                                                     (term/mul (term/int (if (= i 0) placement 1)) child))
                                                   (range n) emitted)))
        bound (term/mul (term/int k) (term/add (term/int 1) (sum-terms sources)))]
   (query/prove (term/le output bound)
    {:id :compiler/constructor-size :profile :bl/declared-constructor-size-v1
     :assumptions assumptions :observe {"output" output "bound" bound}
     :scope {:mode :unbounded :model :declared-size-recurrence :arity n :coefficient k
             :overhead-bound h :first-child-placement placement}
     :origin {:compiler-connection :conditional-not-mechanized
              :premises [:bounded-local-overhead :declared-recursion-measure :declared-child-placement]}}))))

(defn- sat-question [question counterexample?]
 (let [assertions (cond-> (:assertions question) counterexample? (conj (:counterexample question)))]
  (query/validate!
   (assoc question :mode :sat :claim nil :counterexample nil :assertions assertions
     :assumptions (mapv #(select-keys % [:label :origin]) assertions)))))
(defn- constructed [question bindings]
 (let [made (witness/prepare question bindings)]
  {:question question :production made
   :checking (if (= :ready (:status made)) (witness/check-data question (:packet made))
               {:status :rejected :reason :witness-construction-refused})}))
(defn- zeros [question]
 (into {} (mapv (fn [variable] [(:data variable) 0]) (term/variables (query/roots question)))))
(defn- native-comparison [options question]
 (when (:backend options)
  (let [plan (affine/prepare question (get options :preparation {}))]
   {:plan plan :result (preparation/execute options plan)})))

(defn- single-counterexample [question k n h]
 ;; If declared overhead exceeds k, saturated children exhibit a failure of
 ;; the SINGLE-placement bound. This is different from the duplicated-child
 ;; negative control. The actual packet must still pass independent replay.
 (when (> h k)
  (let [problem (sat-question question true)
        bindings (reduce (fn [out i]
                            (assoc out (str "linearity/size/" i) 1 (str "linearity/emitted/" i) k))
                          {"linearity/overhead" h} (range n))]
   (constructed problem bindings))))

(defn- linear-evidence [options question k n h]
 (let [produced (proof/produce question (get options :search {}))
       checking (certificate/check question (:certificate produced))
       feasible-question (sat-question question false)
       feasible (constructed feasible-question (zeros feasible-question))
       counterexample (single-counterexample question k n h)
       proved? (= :checked (:status checking))
       refuted? (= :checked-data-connection (get-in counterexample [:checking :status]))
       status (cond (and proved? refuted?) :error
                    refuted? :refuted
                    (and proved? (= :checked-data-connection (get-in feasible [:checking :status]))) :checked
                    (= :error (:status produced)) :error
                    (= :unsupported (:status produced)) :unsupported
                    :else :unknown)]
  {:status status :question question :certificate produced :checking checking
   :feasibility feasible :counterexample counterexample :native (native-comparison options question)}))

(defn prove-bound
 "Check arities 1..max-arity with portable positive certificates, feasible
  premises and constructed double-placement counterexamples. Optional :backend
  comparisons never decide :holds. True needs checked positive evidence; false
  needs a checked SINGLE-placement counterexample. Unknown, unsupported and
  errors retain nil with their explicit status. Negative controls stay separate.
  Theorem :search and :preparation search options have independent budgets.
  This is not a compiler preservation theorem."
 ([k h max-arity] (prove-bound {} k h max-arity))
 ([options k h max-arity]
  (when-not (and (map? options) (int? max-arity) (<= 1 max-arity 8))
   (throw (ex-info "system.linear: an options map and nonempty arity range 1..8 required" {})))
  (size-parameters! k max-arity h 1)
  (let [rows (mapv (fn [n]
                     (let [single (size-lemma k n h) doubled (size-lemma k n h 2)
                           counterexample-question (sat-question doubled true)
                           counterexample (constructed counterexample-question
                                            (assoc (zeros counterexample-question)
                                              "linearity/size/0" 2 "linearity/emitted/0" (* 2 k)))]
                      {:n n
                       :linear (linear-evidence options single k n h)
                       :duplicated {:question doubled :counterexample counterexample
                                    :native (native-comparison options doubled)}})) (range 1 (inc max-arity)))
        statuses (mapv #(get-in % [:linear :status]) rows)
        status (cond (some #(= :error %) statuses) :error
                     (some #(= :refuted %) statuses) :refuted
                     (every? #(= :checked %) statuses) :checked
                     (some #(= :unsupported %) statuses) :unsupported
                     :else :unknown)
        negative-controls (if (every? #(= :checked-data-connection (get-in % [:duplicated :counterexample :checking :status])) rows)
                            :checked :unknown)]
   {:status status :holds (case status :checked true :refuted false nil)
    :arities rows :claim-scope :declared-size-recurrence :negative-controls negative-controls
    :basis :portable-certificate-or-checked-counterexample :native-requested (boolean (:backend options))
    :compiler-connection :conditional-not-mechanized :compiler-proof-authority false})))
