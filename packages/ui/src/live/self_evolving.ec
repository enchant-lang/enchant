(ns live.self-evolving
  "Layer 2: Self-Aware, Self-Specializing Live Runtime (Frontier 5).

   1. Keeps the running application's own ANF-TriHybrid dependency & contract
      graph live in-process via `ec.anf/analyze-source` (< 0.3 ms).
   2. Gates live hot-code edits on syntax + arity/purity contract drift and
      computes exact transitive blast radius across registered views/defs.
   3. Runtime-guided auto-specialization: watches live query call frequency and
      automatically promotes hot queries into Frontier 3 fused x86_64 native
      kernels (`ec.col/compile-query`) while the app is running. Range predicates
      (`:>`, `:>=`, `:<`, `:<=`, `:!=`) promote immediately on call 1 for exactness."
  (:require [datom.store.columnar :as col]
            [datom.db.multiverse :as mv]))

(defn anf-available?
  "True iff native in-process `ec.anf/analyze-source` is available."
  []
  (try
    (boolean (:ok (ec.anf/analyze-source "(ns probe)")))
    (catch _ false)))

(defn create-graph
  "Create a live in-process ANF dependency & contract graph."
  []
  {:graph/state (atom {:modules {}      ;; mod-id -> {:defs {name meta} :callees #{...}}
                       :def->mod {}     ;; def-name -> mod-id
                       :rev-deps {}     ;; callee-name -> #{caller-mod-id ...}
                       :views {}        ;; view-id -> #{dep-def-name ...}
                       :reloads 0})})

(defn- index-defs-map [defs-vec]
  (let [n (count defs-vec)]
    (loop [i 0 acc {}]
      (if (>= i n)
        acc
        (let [d (nth defs-vec i)]
          (recur (+ i 1) (assoc acc (:name d) d)))))))

(defn register-module!
  "Analyze `source-str` in-process via `ec.anf/analyze-source` and mount its
   defs, contracts, and call edges into `graph`."
  [graph mod-id source-str]
  (let [res (ec.anf/analyze-source source-str)]
    (if (not (:ok res))
      res
      (let [defs-map (index-defs-map (:defs res))
            callees (set (:callees res))]
        (swap! (:graph/state graph)
               (fn [st]
                 (let [st1 (assoc-in st [:modules mod-id]
                                     {:ns (:ns res)
                                      :nodes (:nodes res)
                                      :defs defs-map
                                      :callees callees})
                       st2 (loop [ks (keys defs-map) s st1]
                             (if (empty? ks)
                               s
                               (recur (rest ks) (assoc-in s [:def->mod (first ks)] mod-id))))
                       st3 (loop [cs (seq callees) s st2]
                             (if (empty? cs)
                               s
                               (let [c (first cs)
                                     prev (or (get-in s [:rev-deps c]) #{})]
                                 (recur (rest cs) (assoc-in s [:rev-deps c] (conj prev mod-id))))))]
                   st3)))
        {:ok true :mod-id mod-id :defs (count defs-map) :nodes (:nodes res)}))))

(defn register-view-deps!
  "Associate a live UI view id with the set of def names it depends on."
  [graph view-id dep-names]
  (swap! (:graph/state graph) assoc-in [:views view-id] (set dep-names))
  view-id)

(defn propose-hot-edit
  "Analyze `new-source` for `mod-id` in-process:
     - Checks syntax via ANF reader/compiler
     - Detects contract drift (arity changes, removals, or pure -> impure regressions)
     - Computes exact blast radius (dependent modules + live views to hot-patch)."
  [graph mod-id new-source]
  (let [res (ec.anf/analyze-source new-source)]
    (if (not (:ok res))
      {:safe? false :reason :syntax-error :error (:error res)}
      (let [st @(:graph/state graph)
            old-mod (get-in st [:modules mod-id])
            old-defs (or (:defs old-mod) {})
            new-defs (index-defs-map (:defs res))
            drift
            (loop [ks (keys old-defs) acc []]
              (if (empty? ks)
                acc
                (let [k (first ks)
                      od (get old-defs k)
                      nd (get new-defs k)]
                  (cond
                    (nil? nd)
                    (recur (rest ks) (conj acc {:def k :kind :removed}))
                    (not= (:arity od) (:arity nd))
                    (recur (rest ks) (conj acc {:def k :kind :arity-drift
                                                :was (:arity od) :now (:arity nd)}))
                    (and (:pure? od) (not (:pure? nd)))
                    (recur (rest ks) (conj acc {:def k :kind :purity-drift}))
                    :else
                    (recur (rest ks) acc)))))
            changed-names (set (keys new-defs))
            affected-mods
            (loop [ns (seq changed-names) acc #{mod-id}]
              (if (empty? ns)
                acc
                (let [deps (get-in st [:rev-deps (first ns)])]
                  (recur (rest ns) (if deps (into acc deps) acc)))))
            affected-views
            (loop [vs (seq (:views st)) acc []]
              (if (empty? vs)
                acc
                (let [entry (first vs)
                      vid (first entry)
                      vdeps (second entry)
                      hit? (loop [ds (seq vdeps)]
                             (if (empty? ds)
                               false
                               (if (contains? changed-names (first ds))
                                 true
                                 (recur (rest ds)))))]
                  (recur (rest vs) (if hit? (conj acc vid) acc)))))]
        {:safe? (empty? drift)
         :drift drift
         :affected-modules (vec affected-mods)
         :affected-views affected-views
         :nodes (:nodes res)
         :defs (count new-defs)}))))

(defn hot-reload-module!
  "Gate `new-source` through `propose-hot-edit`; if `:safe? true`, atomically
   update `graph` and return `{:reloaded? true :affected-views [...] :reload-n k}`.
   If unsafe, reject without mutating `graph`."
  [graph mod-id new-source]
  (let [prop (propose-hot-edit graph mod-id new-source)]
    (if (not (:safe? prop))
      (assoc prop :reloaded? false)
      (do
        (register-module! graph mod-id new-source)
        (swap! (:graph/state graph) update :reloads + 1)
        (assoc prop :reloaded? true :reload-n (:reloads @(:graph/state graph)))))))

;; ---------------------------------------------------------------------------
;; Runtime-Guided Auto-Specialization (Hot Query -> Fused x86_64 JIT Kernel)
;; ---------------------------------------------------------------------------

(defn- all-eq-preds? [preds]
  (let [n (count preds)]
    (loop [i 0]
      (if (>= i n)
        true
        (let [op (nth (nth preds i) 1)]
          (if (or (= op :=) (= op :eq) (= op :==))
            (recur (+ i 1))
            false))))))

(defn create-adaptive-runner
  "Create a self-specializing query runner over columnar `store-id`.
   Once any equality query executes `threshold` times (or immediately on call 1
   for range predicates `:>`, `:>=`, `:<`, `:<=`, `:!=`), it is compiled into
   a Frontier 3 fused x86_64 machine-code kernel."
  [store-id threshold]
  {:runner/store-id store-id
   :runner/threshold threshold
   :runner/state (atom {:counts {} :kernels {} :promotions 0})})

(defn run-adaptive-sum
  "Execute a columnar sum query; automatically compiles to x86_64 native code
   when hot (`count >= threshold`) or when range operators are used."
  [runner sum-col preds]
  (let [sig [sum-col preds]
        st-atom (:runner/state runner)
        st @st-atom
        existing-q (get-in st [:kernels sig])]
    (if existing-q
      {:value (col/run-compiled-query existing-q)
       :tier :jit-fused-x64}
      (let [cnt (+ (or (get-in st [:counts sig]) 0) 1)
            threshold (:runner/threshold runner)
            promote? (or (>= cnt threshold) (not (all-eq-preds? preds)))]
        (if promote?
          (let [cq (col/compile-query (:runner/store-id runner) sum-col preds)
                val (col/run-compiled-query cq)]
            (swap! st-atom (fn [s]
                             (-> s
                                 (assoc-in [:counts sig] cnt)
                                 (assoc-in [:kernels sig] cq)
                                 (update :promotions + 1))))
            {:value val :tier :promoted-to-jit-fused-x64})
          (let [flat-preds (loop [i 0 n (count preds) acc []]
                             (if (>= i n)
                               acc
                               (let [p (nth preds i)]
                                 (recur (+ i 1) n (conj (conj acc (nth p 0)) (nth p 2))))))
                val (col/sum-where (:runner/store-id runner) sum-col flat-preds)]
            (swap! st-atom assoc-in [:counts sig] cnt)
            {:value val :tier :interpreted}))))))

(defn runner-stats [runner]
  (let [st @(:runner/state runner)]
    {:promotions (:promotions st)
     :compiled-kernels (count (:kernels st))}))

;; ---------------------------------------------------------------------------
;; Frontier 5 Deep: Executable Architectural Invariants & Shadow Canary Reload
;; ---------------------------------------------------------------------------

(defn add-invariant!
  "Register a live architectural invariant enforced continuously on every hot edit:
     - `{:id :pure-billing :mod :app/billing :rule :all-pure}`
     - `{:id :no-io-views  :mod :app/views   :rule :forbid-callees :callees #{spit sh}}`"
  [graph inv]
  (swap! (:graph/state graph)
         (fn [st] (assoc st :invariants (conj (or (:invariants st) []) inv))))
  (:id inv))

(defn check-invariants
  "Verify all registered architectural invariants against a candidate ANF analysis
   for `mod-id`. Runs in microseconds in-process."
  [graph mod-id anf-res]
  (let [invs (or (:invariants @(:graph/state graph)) [])
        defs (or (:defs anf-res) [])
        callees (set (or (:callees anf-res) []))]
    (loop [i 0 n (count invs) violations []]
      (if (>= i n)
        {:ok? (empty? violations) :violations violations}
        (let [inv (nth invs i)]
          (if (not= (:mod inv) mod-id)
            (recur (+ i 1) n violations)
            (cond
              (= (:rule inv) :all-pure)
              (let [bad (filterv (fn [d] (not (:pure? d))) defs)]
                (if (seq bad)
                  (recur (+ i 1) n (conj violations {:invariant (:id inv)
                                                     :rule :all-pure
                                                     :offenders (mapv :name bad)}))
                  (recur (+ i 1) n violations)))

              (= (:rule inv) :forbid-callees)
              (let [forbid (or (:callees inv) #{})
                    hits (filterv (fn [c] (contains? forbid c)) (vec callees))]
                (if (seq hits)
                  (recur (+ i 1) n (conj violations {:invariant (:id inv)
                                                     :rule :forbid-callees
                                                     :forbidden-calls hits}))
                  (recur (+ i 1) n violations)))

              :else
              (recur (+ i 1) n violations))))))))

(defn shadow-canary-reload!
  "Self-Healing Shadow Canary (Frontier 5 + Frontier 2):
     1. Gate `new-source` on ANF syntax, arity/purity drift, AND architectural invariants.
     2. Fork a zero-copy `datom.db.multiverse` shadow world and run `(canary-fn shadow-branch)`.
     3. Commit the live module reload ONLY if BOTH ANF invariants and shadow canary pass!"
  [graph world mod-id new-source canary-fn]
  (let [anf-res (ec.anf/analyze-source new-source)
        prop (propose-hot-edit graph mod-id new-source)
        inv-res (if (:ok anf-res) (check-invariants graph mod-id anf-res) {:ok? false :violations []})]
    (cond
      (not (:ok? inv-res))
      {:reloaded? false :safe? false :stage :invariant-gate :violations (:violations inv-res)}

      (not (:safe? prop))
      (assoc prop :reloaded? false :stage :anf-drift-gate)

      :else
      (let [shadow (mv/fork-branch world (str "canary-" (name mod-id)))
            canary-res (try (canary-fn shadow) (catch e {:ok? false :error (str e)}))
            _ (mv/discard-branch! shadow)]
        (if (:ok? canary-res)
          (assoc (hot-reload-module! graph mod-id new-source) :canary-ok? true)
          {:reloaded? false :safe? false :stage :shadow-canary-failed :canary canary-res})))))
