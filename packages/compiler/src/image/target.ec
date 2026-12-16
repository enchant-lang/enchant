(ns compiler.image.target
  "Cross-target `.ecimg` synthesis & pure-Enchant fallback verification (Frontier 5).

   Combines `ec.compiler.world/graph`, `compiler.image.audit` (capability gating),
   and the ephemeral `prim-fallbacks` registry to synthesize target-specific image
   plans (e.g. `:wasm-browser`, `:pure-edge`), automatically downgrading unavailable
   `Value::Prim` handles to their portable pure-Enchant implementations and proving
   equivalence in an isolated forked realm."
  (:require [compiler.image.audit :as audit]
            [compiler.image.shake :as shake]))

(def target-profiles
  "Built-in target capability and primitive profiles."
  {:native-full
   {:name :native-full
    :available-prims :all
    :policy {}}

   :wasm-browser
   {:name :wasm-browser
    :available-prims #{"nil?" "some?" "not" "=" "not=" "+" "-" "*" "quot" "rem"
                       "<" ">" "<=" ">=" "inc" "dec" "bit-and" "bit-or" "bit-xor"
                       "bit-shift-left" "bit-shift-right" "compare"
                       "get" "assoc" "conj" "count" "first" "second" "rest" "nth"
                       "str" "string?" "vector?" "map?" "keyword?" "empty?"
                       "ec.str/length" "ec.str/starts-with?" "ec.str/ends-with?"
                       "meta" "with-meta" "vec" "into" "reverse" "reduce"
                       "mapv" "filterv" "keep" "some" "every?" "group-by"
                       "ec.html/escape" "ec.html/render"}
    :policy {:deny #{:fs-write :fs-read :exec :net :ffi :env}}}

   :pure-edge
   {:name :pure-edge
    :available-prims #{"nil?" "some?" "not" "=" "not=" "+" "-" "*" "quot" "rem"
                       "<" ">" "<=" ">=" "inc" "dec" "bit-and" "bit-or" "bit-xor"
                       "bit-shift-left" "bit-shift-right" "compare"
                       "get" "assoc" "conj" "count" "first" "rest" "nth"
                       "str" "string?" "vector?" "map?" "keyword?" "empty?"
                       "ec.str/length" "ec.str/starts-with?" "ec.str/ends-with?"
                       "meta" "with-meta"}
    :policy {:allow #{}}}})

(defn resolve-profile [profile-or-key]
  (if (keyword? profile-or-key)
    (or (get target-profiles profile-or-key)
        (throw (ex-info (str "unknown target profile: " profile-or-key)
                        {:profile profile-or-key :known (keys target-profiles)})))
    profile-or-key))

(defn- prim-supported? [available prim-name]
  (or (= available :all)
      (contains? available prim-name)))

(defn- kept-prim-bindings
  "Find every kept `[ns var-name prim-name]` binding across both shaken `ns-vars`
   and shaken root `globals`."
  [graph shaken]
  (let [ns-vars (:ns-vars graph)
        globals (:globals graph)
        from-ns (reduce
                  (fn [acc [ns vs]]
                    (reduce
                      (fn [a vname]
                        (let [entry (get (get ns-vars ns) vname)
                              pname (:prim entry)]
                          (if (some? pname)
                            (conj a {:ns ns :var vname :fq (str ns "/" vname) :prim pname})
                            a)))
                      acc
                      vs))
                  []
                  (:ns-vars shaken))
        seen (set (map :fq from-ns))]
    (reduce
      (fn [acc gsym]
        (let [bag (get globals gsym)
              pnames (:prims bag)]
          (if (and (= 1 (count pnames)) (not (contains? seen (str "core/" gsym))))
            (conj acc {:ns "core" :var gsym :fq (str "core/" gsym) :prim (first pnames)})
            acc)))
      from-ns
      (:globals shaken))))

(defn synthesize
  "Synthesize a target-specific image plan for `roots` in `graph`.

   1. Audits capabilities against `(:policy profile)` (fail-closed).
   2. Classifies every reachable `Value::Prim` into `:retained-prims`,
      `:downgraded-prims` (using registered pure-Enchant fallbacks), or
      `:missing-prims` (fail-closed if a target lacks a prim with no fallback).
   3. Returns a deterministic build manifest ready for image emission or
      isolated forked-realm verification."
  ([graph roots profile-or-key]
   (let [profile (resolve-profile profile-or-key)
         policy (or (:policy profile) {})
         available (or (:available-prims profile) :all)
         audited (audit/check-policy graph roots policy)]
     (if-not (:ok? audited)
       {:status :rejected
        :target (:name profile)
        :reason :capability-violation
        :violations (:violations audited)
        :capabilities (:capabilities audited)
        :stats (:stats audited)}
       (let [shaken (shake/shake graph roots)
             bindings (kept-prim-bindings graph shaken)
             all-prims (into (or (:prims audited) #{}) (map :prim bindings))
             fallbacks (prim-fallbacks)
             classified (reduce
                          (fn [acc pname]
                            (cond
                              (prim-supported? available pname)
                              (update acc :retained conj pname)

                              (contains? fallbacks pname)
                              (update acc :downgraded conj pname)

                              :else
                              (update acc :missing conj pname)))
                          {:retained #{} :downgraded #{} :missing #{}}
                          all-prims)
             downgrade-vars (filterv #(contains? (:downgraded classified) (:prim %)) bindings)]
         (if (seq (:missing classified))
           {:status :rejected
            :target (:name profile)
            :reason :missing-prim-fallback
            :missing-prims (:missing classified)
            :retained-prims (:retained classified)
            :downgraded-prims (:downgraded classified)
            :stats (:stats audited)}
           {:status :ok
            :target (:name profile)
            :roots (vec roots)
            :capabilities (:capability-set audited)
            :retained-prims (:retained classified)
            :downgraded-prims (:downgraded classified)
            :downgrade-vars downgrade-vars
            :bloat (:bloat audited)
            :stats (:stats audited)}))))))

(defn synthesize-live
  "Synthesize a target-specific image plan directly from the live runtime world."
  [roots profile-or-key]
  (synthesize (ec.compiler.world/graph) roots profile-or-key))

(defn verify-in-fork!
  "Verify a synthesized target plan by downgrading every unsupported `Value::Prim`
   to its registered pure-Enchant fallback inside an isolated child realm and
   comparing `(probe-fn)` output against the native host realm."
  [roots profile-or-key probe-fn]
  (let [plan (synthesize-live roots profile-or-key)]
    (if (not= :ok (:status plan))
      plan
      (let [native-result (probe-fn)
            downgrades (:downgrade-vars plan)
            target-result
            (ec.realm/run-isolated
              {:fresh? false :reap? true}
              (fn []
                ;; Replace each unsupported Value::Prim var in the child realm with its pure fallback.
                (let [orig-ns (core/symbol (str (BeamLisp.Env/current_ns)))]
                  (doseq [b downgrades]
                    (when-let [pure-fn (prim-fallbacks (:prim b))]
                      (let [ns-sym (core/symbol (:ns b))
                            v-sym (core/symbol (:var b))]
                        (eval (list 'do
                                    (list 'in-ns (list 'quote ns-sym))
                                    (list 'def v-sym pure-fn)
                                    (list 'in-ns (list 'quote orig-ns))))))))
                (probe-fn)))]
        (assoc plan
          :verified? (= native-result target-result)
          :native-result native-result
          :target-result target-result
          :downgraded-var-count (count downgrades))))))
