(ns dev.perf-smells
  "Pure-Enchant performance anti-pattern recognizer, live VM bytecode bailout
   auditor, and span-preserving source auto-converter.

   Combines:
   1. Live VM diagnostics (`ec.compiler.world/vm-audit`) to catch functions
      silently falling back from Tier-0 bytecode / Tier-1.5 JIT to the AST walker.
   2. Declarative pattern recognition & span-preserving auto-conversion for
      real algorithmic cliffs (per-node constant set/map allocations -> inline
      `case`, double O(N) list `count`+`nth` guards, missing `identical?`
      short-circuits, and O(N^2) linear reverse scans over atom tables)."
  (:require [dev.migrate :as mig]
            [rewrite :as rw]))

(defn- const-scalar? [x]
  (or (keyword? x) (int? x) (string? x) (boolean? x)))

(defn- const-set-literal? [x]
  (and (set? x) (pos? (count x)) (<= (count x) 5) (every? const-scalar? x)))

(defn- const-map-literal? [x]
  (and (map? x) (pos? (count x)) (<= (count x) 4)
       (every? (fn [[k v]] (and (const-scalar? k) (const-scalar? v))) x)))

(defn- sort-scalars [xs]
  (vec (sort-by pr-str xs)))

(defn- rewrite-const-set-contains
  "`(contains? #{:a :b} x)` -> `(case x (:a :b) true false)`"
  [form]
  (when (and (list? form) (= 3 (count form)) (= 'contains? (first form)))
    (let [s (second form)
          x (nth form 2)]
      (when (const-set-literal? s)
        {:rule :const-set-contains->case
         :severity :auto-fix
         :reason "Per-call set lookup on constant literal set; inline `case` avoids hashing & compiles to direct register compares."
         :from form
         :to (list 'case x (apply list (sort-scalars s)) true false)}))))

(defn- rewrite-const-map-get
  "`(get {:a 1 :b 2} x)` / `(get {:a 1 :b 2} x default)` -> `(case x :a 1 :b 2 default)`"
  [form]
  (when (and (list? form) (or (= 3 (count form)) (= 4 (count form))) (= 'get (first form)))
    (let [m (second form)
          x (nth form 2)
          d (if (= 4 (count form)) (nth form 3) nil)]
      (when (const-map-literal? m)
        (let [ks (sort-scalars (keys m))
              clauses (mapcat (fn [k] [k (get m k)]) ks)]
          {:rule :const-map-get->case
           :severity :auto-fix
           :reason "Per-call map allocation/lookup on constant literal map; inline `case` compiles directly to zero-alloc register jumps."
           :from form
           :to (apply list (concat ['case x] clauses [d]))})))))

(defn- rewrite-double-list-nth
  "Advise when `(< i (count xs))` precedes `(nth xs i)` on a linked list (2-arg `nth` is inline `Op::Nth`)."
  [form]
  (when-let [b (rw/match* '(when (< ?i (count ?xs)) (nth ?xs ?i)) form {})]
    {:rule :double-list-nth-guard
     :severity :advisory
     :reason "Calling `(count xs)` before `(nth xs i)` walks linked lists in O(N); track length or guard with a cached flag."
     :from form
     :to nil}))

(defn- rewrite-eq-without-identical
  "Detect `(cond (= a b) true ...)` missing an O(1) `(identical? a b)` short-circuit."
  [form]
  (when (and (list? form) (>= (count form) 5) (= 'cond (first form)))
    (let [test1 (second form)
          val1 (nth form 2)]
      (when (and (= true val1)
                 (list? test1) (= 3 (count test1)) (= '= (first test1))
                 (symbol? (second test1)) (symbol? (nth test1 2)))
        (let [a (second test1)
              b (nth test1 2)]
          {:rule :eq-without-identical
           :severity :advisory
           :reason "Short-circuit `(identical? a b)` before deep structural `(= a b)` to exploit DAG sharing in O(1)."
           :from test1
           :to (list 'or (list 'identical? a b) test1)})))))

(defn- detect-linear-reverse-scan
  "Detect O(N) linear reverse scans over an atom map (`(some (fn [[id stored]] (when (= entry stored) id)) @table)`)."
  [form]
  (when (and (list? form) (= 3 (count form)) (= 'some (first form)))
    (let [f (second form)
          coll (nth form 2)]
      (when (and (list? f) (= 'fn (first f))
                 (list? coll) (= 'deref (first coll)))
        {:rule :linear-reverse-scan
         :severity :advisory
         :reason "Linear O(N) scan over dereferenced table; maintain an O(1) reverse map alongside the forward map."
         :from form
         :to nil}))))

(defn- detect-repeated-ctx-scan
  "Detect repeated `(some pred (:ctx env))` scans that can be cached as a 1-bit flag on `env`."
  [form]
  (when (and (list? form) (= 3 (count form)) (= 'some (first form)))
    (let [coll (nth form 2)]
      (when (and (list? coll) (= 2 (count coll)) (= :ctx (first coll)))
        {:rule :repeated-ctx-scan
         :severity :advisory
         :reason "Scanning `(:ctx env)` with `some` is O(|ctx|) per call; propagate a cached boolean flag on `env` when extending context."
         :from form
         :to nil}))))

(defn- rewrite-get-in-literal
  "`(get-in m [:k1 expr])` -> `(get (:k1 m) expr)` and
   `(get-in m [:k1 expr :k2])` -> `(:k2 (get (:k1 m) expr))` (avoids per-call vector allocation & `reduce`)."
  [form]
  (when (and (list? form) (= 3 (count form)) (= 'get-in (first form)))
    (let [m (second form)
          path (nth form 2)]
      (when (and (vector? path) (keyword? (first path)))
        (cond
          (= 2 (count path))
          (let [k1 (first path) k2 (second path)]
            {:rule :get-in-literal-path
             :severity :auto-fix
             :reason "Inline 2-step `get-in` avoids allocating a path vector and looping in `reduce`."
             :from form
             :to (if (keyword? k2) (list k2 (list k1 m)) (list 'get (list k1 m) k2))})

          (and (= 3 (count path)) (keyword? (nth path 2)))
          (let [k1 (first path) k2 (second path) k3 (nth path 2)]
            {:rule :get-in-literal-path
             :severity :auto-fix
             :reason "Inline 3-step `get-in` avoids allocating a path vector and looping in `reduce`."
             :from form
             :to (list k3 (if (keyword? k2) (list k2 (list k1 m)) (list 'get (list k1 m) k2)))})

          :else nil)))))

(defn- detect-local-atom-in-loop
  "Detect a private local `(atom {})` / `(atom [])` mutated inside a hot `loop`
   or recursive helper where a plain loop accumulator avoids CAS/deref overhead."
  [form]
  (when (and (list? form) (>= (count form) 3) (= 'let (first form)) (vector? (second form)))
    (let [bs (second form)
          has-local-atom?
          (loop [i 1]
            (cond
              (>= i (count bs)) false
              (and (list? (nth bs i)) (= 'atom (first (nth bs i)))) true
              :else (recur (+ i 2))))]
      (when (and has-local-atom?
                 (some #(and (list? %) (= 'loop (first %))) (drop 2 form)))
        {:rule :local-atom-in-loop
         :severity :advisory
         :reason "Private local `(atom ...)` mutated inside `loop`; thread an immutable loop accumulator instead to eliminate per-step atom/CAS overhead."
         :from form
         :to nil}))))

(def perf-detectors
  "Ordered list of performance pattern recognizers and auto-converters."
  [rewrite-const-set-contains
   rewrite-const-map-get
   rewrite-get-in-literal
   rewrite-double-list-nth
   rewrite-eq-without-identical
   detect-linear-reverse-scan
   detect-repeated-ctx-scan
   detect-local-atom-in-loop])

(defn match-form
  "Return the first matching performance finding for `form`, or nil."
  [form]
  (some (fn [f] (f form)) perf-detectors))

(defn scan-source
  "Scan Enchant source text `src` for performance anti-patterns, returning a vector
   of findings `{:rule :severity :span [start end] :reason :from :to}`."
  [src]
  (let [spans (mig/all-spans src)]
    (reduce
      (fn [acc [start end]]
        (let [slice (String/slice src start (- end start))
              form (try (read-string slice) (catch Exception _ nil))]
          (if-let [hit (when form (match-form form))]
            (conj acc (assoc hit :span [start end] :snippet slice))
            acc)))
      []
      spans)))

(defn auto-convert-source
  "Apply all safe `:auto-fix` performance conversions to `src` while preserving
   surrounding comments and formatting. Re-parses the result to guarantee valid syntax.
   Returns `{:source new-src :changed N :applied [...] :advisories [...]}`."
  [src]
  (let [spans (vec (reverse (mig/all-spans src)))
        step
        (fn [acc [start end]]
          (let [cur (:source acc)
                overlaps? (some (fn [[s e]] (and (< start e) (< s end))) (:regions acc))]
            (if overlaps?
              acc
              (let [slice (String/slice cur start (- end start))
                    form (try (read-string slice) (catch Exception _ nil))
                    hit (when form (match-form form))]
                (cond
                  (nil? hit) acc
                  (and (= :auto-fix (:severity hit)) (some? (:to hit)))
                  (let [rep (pr-str (:to hit))
                        total-len (String/length cur)
                        next-src (str (String/slice cur 0 start)
                                      rep
                                      (String/slice cur end (- total-len end)))]
                    {:source next-src
                     :changed (+ 1 (:changed acc))
                     :regions (conj (:regions acc) [start end])
                     :applied (conj (:applied acc)
                                    {:rule (:rule hit) :from slice :to rep})
                     :advisories (:advisories acc)})
                  :else
                  (assoc acc :advisories
                         (conj (:advisories acc)
                               {:rule (:rule hit) :snippet slice :reason (:reason hit)})))))))
        out (reduce step {:source src :changed 0 :regions [] :applied [] :advisories []} spans)]
    ;; Fail closed: verify the converted source still reads cleanly!
    (when (pos? (:changed out))
      (doall (mig/read-forms (:source out))))
    (dissoc out :regions)))

(defn auto-convert-file!
  "Auto-convert safe performance anti-patterns in `path`, writing only when changed."
  [path]
  (let [src (File/read! path)
        res (auto-convert-source src)]
    (when (pos? (:changed res))
      (ec.io.files/write path (:source res)))
    (dissoc res :source)))

(defn audit-vm
  "Audit live Tier-0 bytecode compilation coverage for namespaces matching `prefix`
   (default \"\" = entire loaded world). Surfaces every function stuck on the AST
   tree-walker along with its exact compiler bailout reason."
  ([] (audit-vm ""))
  ([prefix]
   (let [raw (ec.compiler.world/vm-audit prefix)
         total (:total raw)
         compiled (:compiled raw)
         pct (if (pos? total) (/ (* 100.0 compiled) total) 100.0)]
     (assoc raw :coverage-pct pct))))
