;; gen.harness.loop — Canonical Separation-of-Duties Control Loop Orchestrator
;;
;; Composes `mesh`, `bus`, `cap`, `guard`, and `mesh-mcp` into a hard-gated
;; multi-agent lifecycle where no single agent grades its own homework or holds
;; publish credentials:
;;
;;   1. Planner   (:multiverse-plan)  — emits :plan + optional monotonic scope narrowing
;;   2. Builder   (:ecvm-sandbox)     — emits candidate patch -> Blackboard SHA-256 digest D
;;   3. Det. Gate (non-LLM)           — enforces write-scope contract + smell/gate/test checks
;;   4. Verifier  (:verify-only)      — clean-room review (spec + diff D + gate evidence only)
;;   5. Approval  (cap/approve!)      — binds approval grant to exact SHA-256 digest D
;;   6. Publisher (:publish-approved) — executes :publish/emit only if digest D is approved

(ns ^:native gen.harness.loop
  "Separation-of-duties Plan -> Build -> Gate -> Verify -> Approve -> Publish loop."
  (:require [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]
            [gen.harness.guard :as guard]
            [gen.harness.mesh-mcp :as mesh-mcp]))

(defn- merge-contract-monotonically
  "Allow planner to add extra deny/protected paths or lower limits, never relax
   the caller's baseline contract."
  [base extra]
  (if-not (map? extra)
    base
    (let [deny (vec (distinct (concat (or (:deny-paths base) [])
                                      (or (:deny-paths extra) []))))
          prot (vec (distinct (concat (or (:protected-paths base) [])
                                      (or (:protected-paths extra) []))))
          max-f (cond
                  (and (:max-files base) (:max-files extra)) (min (:max-files base) (:max-files extra))
                  :else (or (:max-files base) (:max-files extra)))
          max-d (cond
                  (and (:max-diff base) (:max-diff extra)) (min (:max-diff base) (:max-diff extra))
                  :else (or (:max-diff base) (:max-diff extra)))
          m (assoc base :deny-paths deny :protected-paths prot)
          m (if max-f (assoc m :max-files max-f) m)]
      (if max-d (assoc m :max-diff max-d) m))))

(defn- make-role-ctx [conn root-kp loop-id epoch task-ent contract extra-opts]
  (let [tid (:task/id task-ent)
        prof (:task/profile task-ent)
        root-tok (guard/mint-token (:private root-kp)
                                   {:loop loop-id
                                    :epoch epoch
                                    :profile prof
                                    :allow-paths (:allow-paths contract)
                                    :deny-paths (:deny-paths contract)})
        task-tok (guard/attenuate-token root-tok {:task tid :profile prof})
        runner-opts (merge extra-opts
                           {:task-id tid
                            :loop-id loop-id
                            :profile prof})
        runner (cap/make-runner conn runner-opts)
        mcp-srv (mesh-mcp/make-server conn
                                      (merge runner-opts
                                             {:root-pub (:public root-kp)
                                              :token task-tok
                                              :contract contract}))]
    {:conn conn
     :loop-id loop-id
     :task task-ent
     :runner runner
     :token task-tok
     :root-pub (:public root-kp)
     :mcp-server mcp-srv
     :contract contract}))

(defn- check-loop-guards [conn loop-id loop-budget]
  (cond
    (mesh/killed? conn loop-id)
    {:halted? true :halt :killed}

    (and (map? loop-budget)
         (not (:ok (guard/loop-budget-status conn loop-id loop-budget))))
    {:halted? true
     :halt :loop-budget-exceeded
     :details (guard/loop-budget-status conn loop-id loop-budget)}

    :else {:halted? false}))

(defn- run-plan-phase! [conn opts root-kp loop-id epoch base-contract runner-adapters]
  (let [goal (:goal opts)
        planner-t (mesh/spawn-task! conn {:loop loop-id
                                          :role :planner
                                          :profile :multiverse-plan
                                          :spec {:goal goal}})]
    (if (:error planner-t)
      {:status :failed :phase :plan :error planner-t}
      (let [p-chk (mesh/step-check! conn (:task/id planner-t) {:steps 1})]
        (if-not (:ok p-chk)
          {:status :halted :phase :plan :halt (:halt p-chk) :details (:details p-chk)}
          (let [p-ctx (assoc (make-role-ctx conn root-kp loop-id epoch planner-t base-contract runner-adapters)
                             :goal goal)
                p-out (if (fn? (:planner-fn opts))
                        ((:planner-fn opts) p-ctx)
                        {:plan {:goal goal :steps [:build :gate :verify :publish]}})
                _ (when (pos? (or (:tokens p-out) 0))
                    (mesh/step-check! conn (:task/id planner-t) {:tokens (:tokens p-out)}))
                contract (merge-contract-monotonically base-contract (:contract p-out))
                plan-art (bus/put-artifact! conn {:loop loop-id
                                                  :key "plan"
                                                  :author (:task/id planner-t)
                                                  :content (or (:plan p-out) {:goal goal})
                                                  :announce? false})]
            (bus/post! conn {:loop loop-id
                             :from (:task/id planner-t)
                             :to :builder
                             :kind :plan
                             :artifact-ref (:artifact/ref plan-art)
                             :body {:plan (or (:plan p-out) {:goal goal}) :contract contract}})
            (mesh/complete-task! conn (:task/id planner-t) {:plan-ref (:artifact/ref plan-art)})
            {:status :ok
             :planner-task planner-t
             :plan-artifact plan-art
             :contract contract}))))))

(defn- run-publish-phase! [conn opts root-kp loop-id epoch planner-id ver-id contract runner-adapters
                           round digest patch-art gate-res v-out]
  (let [target (or (:publish-target opts) "release")
        appr-out (if (fn? (:approve-fn opts))
                   ((:approve-fn opts) {:conn conn
                                        :loop loop-id
                                        :digest digest
                                        :target target
                                        :patch-artifact patch-art
                                        :gate-report gate-res
                                        :verdict v-out})
                   {:approved false :reason :manual-approval-required})]
    (if-not (:approved appr-out)
      {:status :awaiting-approval
       :loop loop-id
       :rounds round
       :digest digest
       :patch-artifact patch-art
       :gate-report gate-res
       :dag (mesh/dag conn loop-id)}
      (let [grant (cap/approve! conn {:loop loop-id
                                      :action :publish/emit
                                      :target (or (:target appr-out) target)
                                      :digest (or (:digest appr-out) digest)
                                      :approver (or (:approver appr-out) "operator")})
            pub-t (mesh/spawn-task! conn {:loop loop-id
                                          :parent planner-id
                                          :depends-on [ver-id]
                                          :role :publisher
                                          :profile :publish-approved
                                          :spec {:digest digest :target target}})
            pub-ctx (make-role-ctx conn root-kp loop-id epoch pub-t contract runner-adapters)
            pub-res (cap/invoke! (:runner pub-ctx)
                                 :publish/emit
                                 {:target target
                                  :digest digest
                                  :payload {:patch (:artifact/content patch-art)
                                            :artifact-ref (:artifact/ref patch-art)}})]
        (if (:ok pub-res)
          (do
            (mesh/complete-task! conn (:task/id pub-t) (:ok pub-res))
            {:status :published
             :loop loop-id
             :rounds round
             :digest digest
             :approval grant
             :publish-result (:ok pub-res)
             :gate-report gate-res
             :dag (mesh/dag conn loop-id)})
          (do
            (mesh/fail-task! conn (:task/id pub-t) pub-res)
            {:status :denied
             :loop loop-id
             :rounds round
             :digest digest
             :error pub-res
             :dag (mesh/dag conn loop-id)}))))))

(defn- run-verify-phase! [conn opts root-kp loop-id epoch planner-id builder-id contract runner-adapters
                          round digest patch-art gate-res]
  (let [ver-t (mesh/spawn-task! conn {:loop loop-id
                                      :parent planner-id
                                      :depends-on [builder-id]
                                      :role :verifier
                                      :profile :verify-only
                                      :spec {:digest digest :round round}})
        v-chk (mesh/step-check! conn (:task/id ver-t) {:steps 1})]
    (if-not (:ok v-chk)
      {:status :halted :loop loop-id :phase :verify :round round :halt (:halt v-chk)}
      ;; Clean-room isolation: verifier receives ONLY goal, contract, patch artifact,
      ;; digest, and deterministic gate report — NEVER builder's raw chat or history.
      (let [v-ctx (assoc (make-role-ctx conn root-kp loop-id epoch ver-t contract runner-adapters)
                         :goal (:goal opts)
                         :round round
                         :digest digest
                         :patch-artifact patch-art
                         :gate-report gate-res)
            v-out (if (fn? (:verifier-fn opts))
                    ((:verifier-fn opts) v-ctx)
                    {:approved true :notes "deterministic gate passed"})
            _ (when (pos? (or (:tokens v-out) 0))
                (mesh/step-check! conn (:task/id ver-t) {:tokens (:tokens v-out)}))]
        (if-not (:approved v-out)
          (let [obj (or (:objection v-out) (:notes v-out) "rejected")]
            (bus/post! conn {:loop loop-id
                             :from (:task/id ver-t)
                             :to :builder
                             :kind :objection
                             :artifact-ref (:artifact/ref patch-art)
                             :body {:round round :digest digest :objection obj}})
            (mesh/complete-task! conn (:task/id ver-t) {:approved false :digest digest})
            {:status :retry
             :objection {:round round :from :verifier :digest digest :objection obj}})
          (do
            (bus/post! conn {:loop loop-id
                             :from (:task/id ver-t)
                             :to :publisher
                             :kind :verdict
                             :artifact-ref (:artifact/ref patch-art)
                             :body {:approved true :digest digest :notes (or (:notes v-out) "verified")}})
            (mesh/complete-task! conn (:task/id ver-t) {:approved true :digest digest})
            (run-publish-phase! conn opts root-kp loop-id epoch planner-id (:task/id ver-t)
                                contract runner-adapters round digest patch-art gate-res v-out)))))))

(defn run-control-loop!
  "Run a full separation-of-duties control loop over Datom connection `conn`.

   `opts`:
     :loop-id         — loop id string (required)
     :goal            — task goal string or spec map (required)
     :contract        — write-scope contract {:allow-paths :deny-paths :protected-paths :max-files :max-diff}
     :max-concurrency — loop concurrency cap (default 4)
     :max-rounds      — max Build -> Gate -> Verify iterations (default 3)
     :loop-budget     — aggregate loop limits {:max-total-steps n :max-total-tokens n}
     :root-keypair    — optional Ed25519 keypair from `guard/keygen`
     :checks          — deterministic gate checks (default [:smell :gate :test])
     :planner-fn      — `(fn [ctx] {:plan ... :contract ... :tokens n})`
     :builder-fn      — `(fn [ctx] {:patch str-or-edn :diff-entries [...] :summary str :tokens n})`
     :gate-check-fn   — `(fn [check-kw spec] {:ok bool :summary str})`
     :verifier-fn     — `(fn [ctx] {:approved bool :notes str :objection ... :tokens n})`
     :approve-fn      — `(fn [ctx] {:approved bool :approver str :target str})`
     :publish-fn      — optional handler passed to `:publish-approved` runner (`:publish-fn`)
     :publish-target  — target string for `:publish/emit` (default \"release\")
     :ecvm-fn / :gateway-fn / :policy — optional runner adapters

   Returns `{:status :published | :awaiting-approval | :rejected | :denied | :halted | :failed ...}`."
  [conn opts]
  (let [loop-id (:loop-id opts)
        goal (:goal opts)
        base-contract (or (:contract opts) {})
        max-rounds (max 1 (or (:max-rounds opts) 3))
        loop-budget (:loop-budget opts)
        root-kp (or (:root-keypair opts) (guard/keygen))
        runner-adapters (select-keys opts [:policy :gateway-fn :ecvm-vm :ecvm-fn :publish-fn :audit-gateway?])
        lp (mesh/create-loop! conn loop-id {:max-concurrency (or (:max-concurrency opts) 4)})]
    (if (:error lp)
      {:status :failed :error lp}
      (let [epoch (:loop/epoch lp)
            plan-res (run-plan-phase! conn opts root-kp loop-id epoch base-contract runner-adapters)]
        (if (not= :ok (:status plan-res))
          plan-res
          (let [planner-id (:task/id (:planner-task plan-res))
                plan-art (:plan-artifact plan-res)
                contract (:contract plan-res)]
            (loop [round 1 objections []]
              (let [gchk (check-loop-guards conn loop-id loop-budget)]
                (cond
                  (:halted? gchk)
                  {:status :halted :loop loop-id :round round :halt (:halt gchk) :details (:details gchk)}

                  (> round max-rounds)
                  {:status :rejected
                   :loop loop-id
                   :rounds (dec round)
                   :reason :max-rounds-exceeded
                   :objections objections
                   :dag (mesh/dag conn loop-id)}

                  :else
                  (let [builder-t (mesh/spawn-task! conn {:loop loop-id
                                                          :parent planner-id
                                                          :role :builder
                                                          :profile :ecvm-sandbox
                                                          :spec {:goal goal :round round}})
                        b-chk (mesh/step-check! conn (:task/id builder-t) {:steps 1})]
                    (if-not (:ok b-chk)
                      {:status :halted :loop loop-id :phase :build :round round :halt (:halt b-chk)}
                      (let [b-ctx (assoc (make-role-ctx conn root-kp loop-id epoch builder-t contract runner-adapters)
                                         :goal goal
                                         :round round
                                         :plan (:artifact/content plan-art)
                                         :objections objections
                                         :steers (bus/steers conn loop-id))
                            b-out (try ((:builder-fn opts) b-ctx)
                                       (catch e {:error (str e)}))]
                        (if (:error b-out)
                          (do
                            (mesh/fail-task! conn (:task/id builder-t) (:error b-out))
                            {:status :failed :loop loop-id :phase :build :round round :error (:error b-out)})
                          (let [tok-chk (if (pos? (or (:tokens b-out) 0))
                                          (mesh/step-check! conn (:task/id builder-t) {:tokens (:tokens b-out)})
                                          {:ok true})]
                            (if-not (:ok tok-chk)
                              {:status :halted :loop loop-id :phase :build :round round :halt (:halt tok-chk)}
                              (let [patch-art (bus/put-artifact! conn {:loop loop-id
                                                                       :key "patch"
                                                                       :author (:task/id builder-t)
                                                                       :content (or (:patch b-out) "")
                                                                       :meta {:round round :summary (:summary b-out)}})
                                    digest (:artifact/digest patch-art)
                                    _ (mesh/complete-task! conn (:task/id builder-t)
                                                           {:digest digest :artifact-ref (:artifact/ref patch-art)})
                                    gate-res (guard/run-deterministic-gate!
                                              conn
                                              {:loop loop-id
                                               :digest digest
                                               :artifact-ref (:artifact/ref patch-art)
                                               :contract contract
                                               :diff-entries (or (:diff-entries b-out) [])
                                               :checks (or (:checks opts) [:smell :gate :test])
                                               :check-fn (:gate-check-fn opts)})]
                                (if-not (:ok gate-res)
                                  (recur (inc round)
                                         (conj objections {:round round
                                                           :from :deterministic-gate
                                                           :digest digest
                                                           :scope (:scope gate-res)
                                                           :checks (:checks gate-res)}))
                                  (let [v-res (run-verify-phase! conn opts root-kp loop-id epoch
                                                                 planner-id (:task/id builder-t)
                                                                 contract runner-adapters round
                                                                 digest patch-art gate-res)]
                                    (if (= :retry (:status v-res))
                                      (recur (inc round) (conj objections (:objection v-res)))
                                      v-res)))))))))))))))))))
