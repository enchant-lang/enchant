(ns logic.kernel.realm
  "Frontier #7a: Living Proof Realm with Resumable Smalltalk/CL Conditions,
   E-Graph Restart Bridges, Certified JIT Reduction, and Live PGO Telemetry.

   Unlike Lean 4's batch checker — where a missing lemma, budget exhaustion, or
   stuck conversion aborts the whole declaration and forces a full restart —
   `logic.kernel.realm` runs proof checking inside `ec.core.conditions/with-restarts`:
     - `:supply-lemma`       admit a missing lemma live in frame & resume!
     - `:grant-fuel`         extend reduction fuel dynamically & resume!
     - `:bridge-with-egraph` invoke proof-producing E-Graph saturation & resume!
     - `:supply-proof`       replace a failing proof witness in place & resume!"
  (:require [compiler.jit :as jit]
            [ec.core.conditions :as conds]
            [logic.kernel.conversion :as c]
            [logic.kernel.egraph :as eg]
            [logic.kernel.jit-reduce :as jr]
            [logic.kernel.typing :as typing]))

(defn open-realm
  "Create a living proof realm holding a live `:env`, persistent `:egraph`,
   `:history` of admitted judgments & restarts, and `:pgo` telemetry."
  ([] (open-realm {:defs {} :arithmetic #{} :ctx []}))
  ([base-env]
   {:env (atom (merge {:defs {} :arithmetic #{} :ctx []} base-env))
    :egraph (eg/make-egraph)
    :history (atom [])
    :restarts-invoked (atom 0)}))

(defn admit-const!
  "Admit a verified declaration directly into the living proof realm."
  [realm name decl]
  (swap! (:env realm) assoc-in [:defs name] decl)
  (swap! (:history realm) conj {:op :admit :name name :kind (:kind decl)})
  name)

(defn freeze-realm!
  "Promote the realm's admitted library to TAG_IMMORTAL zero-RC memory and
   compile eligible transparent definitions to native x86-64 JIT reducers."
  [realm]
  (swap! (:env realm) (fn [e] (jr/freeze-env (jr/compile-env e))))
  {:frozen? (jr/frozen-env? @(:env realm))
   :jit-reducers (vec (keys (:jit-reducers @(:env realm))))})

(defn- fresh-judgment-env [env limit]
  (let [inferred (atom {})]
    (assoc env
           :fuel (atom limit)
           :comparisons (atom 0)
           :comparison-limit (max 65536 (* 128 limit))
           :instances (or (:instances env) (atom {}))
           :caches [inferred (atom {}) (atom {}) (atom {}) (atom {}) (atom {}) (atom 0)]
           :ctx []
           :scope [[] inferred false 0 0]
           :infer typing/infer)))

(defn check-resumable!
  "Check theorem `[name goal proof]` inside the living proof realm with
   resumable Smalltalk/CL restarts on `:unknown-constant`, `:reduction-budget`,
   and `:conclusion` (conversion gap). Never destroys the live realm state."
  ([realm name goal proof] (check-resumable! realm name goal proof 10000))
  ([realm name goal proof initial-fuel]
   (loop [cur-goal goal cur-proof proof limit initial-fuel attempt 1]
     (let [env (fresh-judgment-env @(:env realm) limit)
           outcome
           (try
             (typing/universe env [] cur-goal)
             (let [inferred (typing/infer env [] cur-proof)]
               (if (c/equal? env cur-goal inferred)
                 {:ok? true :inferred inferred :steps (- limit @(:fuel env))}
                 {:ok? false :reason :conclusion :expected cur-goal :got inferred}))
             (catch Exception e
               (let [d (or (ex-data e) {})]
                 {:ok? false :reason (or (:reason d) :error) :data d :message (str e)})))]
       (if (:ok? outcome)
         (do
           (admit-const! realm name {:kind :thm :params [] :us [] :type cur-goal})
           {:status :checked
            :name name
            :attempts attempt
            :steps (:steps outcome)
            :restarts-invoked @(:restarts-invoked realm)
            :jit-stats (jit/live-stats)})
         (let [reason (:reason outcome)
               decision
               (conds/with-restarts
                 {:supply-lemma
                  (fn [lemma-name lemma-decl]
                    (swap! (:restarts-invoked realm) inc)
                    (admit-const! realm lemma-name lemma-decl)
                    [:retry cur-goal cur-proof limit])

                  :grant-fuel
                  (fn [new-limit]
                    (swap! (:restarts-invoked realm) inc)
                    [:retry cur-goal cur-proof new-limit])

                  :bridge-with-egraph
                  (fn [rules]
                    (swap! (:restarts-invoked realm) inc)
                    (let [g (:egraph realm)
                          id1 (eg/add-term! g (:expected outcome))
                          id2 (eg/add-term! g (:got outcome))
                          sat (eg/saturate! g rules 8 1024 #(eg/equiv? g id1 id2))]
                      (if (eg/equiv? g id1 id2)
                        [:egraph-bridged (eg/explain g id1 id2) sat]
                        [:abort outcome])))

                  :supply-proof
                  (fn [new-proof]
                    (swap! (:restarts-invoked realm) inc)
                    [:retry cur-goal new-proof limit])

                  :abort
                  (fn [] [:abort outcome])}
                 #(conds/signal-condition
                    (assoc outcome :type (keyword "proof" (clojure.core/name reason))
                                   :theorem name
                                   :attempt attempt
                                   :limit limit)))]
           (case (nth decision 0)
             :retry (recur (nth decision 1) (nth decision 2) (nth decision 3) (inc attempt))
             :egraph-bridged
             (do
               (admit-const! realm name {:kind :thm :params [] :us [] :type cur-goal})
               {:status :checked-via-egraph
                :name name
                :attempts attempt
                :egraph-proof (nth decision 1)
                :egraph-stats (nth decision 2)
                :restarts-invoked @(:restarts-invoked realm)})
             {:status :unverified :name name :outcome outcome})))))))
