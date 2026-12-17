(ns ^:native rig.mesh.agent
  "Frontier 3B: Self-Correcting Durable Agents over Certified Beliefs & Provenance.

   Combines:
     - `rig.mesh.process` (fenced, idempotent durable agent plans + outbox)
     - `datom.change.dbsp.certified` (proof-carrying belief verification before
       committing any plan step or dispatching external actions)
     - `datom.change.dbsp.provenance` (counterexample retraction on
       `:discover/tier :observation` invalidating dependent `:quotient` entries)

   Whenever a supporting observation is retracted/contradicted, a belief
   certificate expires (`now >= valid-until`), or a lease is handed off,
   `reconcile-beliefs!` transitions ONLY the causally affected agent plans to
   `:needs-replan` and cancels their pending outbox obligations — leaving
   unaffected plans and Tier-3 strategies untouched."
  (:require [datom :as d]
            [datom.change.dbsp.certified :as cert]
            [datom.change.dbsp.provenance :as prov]
            [datom.lease :as lease]
            [rig.mesh.process :as proc]))

(def schema
  "Combined schema for self-correcting agents: durable processes, leases/expiry,
   and causal discovery provenance."
  (let [base (into (vec proc/full-schema) prov/schema)
        seen (atom #{})]
    (reduce (fn [acc attr]
              (if (contains? @seen (:db/ident attr))
                acc
                (do (swap! seen conj (:db/ident attr)) (conj acc attr))))
            []
            base)))

(defn commit-belief-step!
  "Commit a durable agent plan step ONLY if its proof-carrying belief `belief-cert`
   independently verifies against `(d/db conn)` at `now`.

   - Fails closed with `{:kind :belief-invalid :reasons [...]}` without emitting
     any outbox obligation if the belief is expired, `:unknown`, retracted,
     tampered, or fenced.
   - Persists the belief certificate inside `:proc/state` (`:belief-cert`) so
     `reconcile-beliefs!` can later auto-invalidate this plan if any supporting
     fact is retracted or expires before the outbox fires."
  ([conn agent-id command-id belief-cert action-spec]
   (commit-belief-step! conn agent-id command-id belief-cert action-spec {}))
  ([conn agent-id command-id belief-cert action-spec opts]
   (let [now (if (int? (:now opts)) (:now opts) (ec.core.time/unix-now :millisecond))
         db0 (d/db conn)
         ver (cert/verify-certificate belief-cert db0 now)]
     (when-not (:valid? ver)
       (throw (ex-info (str "Agent plan step refused: belief certificate invalid (" (pr-str (:reasons ver)) ")")
                       {:kind :belief-invalid
                        :agent-id agent-id
                        :command-id command-id
                        :reasons (:reasons ver)
                        :missing-datoms (:missing-datoms ver)})))
     (proc/step!
       conn agent-id command-id
       {:action action-spec :cert-digest (:cert-digest belief-cert)}
       (fn [prior _payload ctx]
         (let [prior-st (or (:state prior) {:history []})]
           {:type :agent-plan
            :state {:stage :planned
                    :action action-spec
                    :belief-cert belief-cert
                    :history (conj (vec (:history prior-st)) {:cmd (:command-id ctx) :at (:now ctx)})}
            :status :waiting
            :wait (when (int? (:valid-until belief-cert))
                    {:key "belief-validity" :deadline-at (:valid-until belief-cert)})
            :result {:planned true :cert-digest (:cert-digest belief-cert)}
            :obligations [{:id (or (:obligation-id action-spec) (str (:command-id ctx) "/act"))
                           :kind (or (:kind action-spec) :agent-action)
                           :payload (:payload action-spec)}]}))
       (assoc opts :now now)))))

(defn- invalidate-pending-obligations! [conn agent-id reasons now opts]
  (let [pending (proc/list-obligations (d/db conn) {:proc-id agent-id :status :pending})]
    (mapv (fn [ob]
            (proc/settle-obligation! conn (:id ob) :failed
                                     {:cancelled-by :belief-invalidation :reasons reasons}
                                     (assoc opts :now now)))
          pending)))

(defn reconcile-beliefs!
  "Inspect all active/waiting `:agent-plan` durable processes in `conn` at `now`.
   For every plan whose stored `:belief-cert` no longer verifies (due to a
   counterexample retraction, supporting fact change, `:valid-until <= now`
   expiry, or lease fence), atomically transition ONLY that plan to
   `:stage :needs-replan` and cancel its pending outbox obligations.

   Unaffected agent plans and Tier-3 strategies remain completely untouched.
   Returns `{:checked n :invalidated [{:agent-id ... :reasons [...] :cancelled-obligations n} ...]}`."
  ([conn now] (reconcile-beliefs! conn now {}))
  ([conn now opts]
   (let [db0 (d/db conn)
         eids (d/eids-by db0 :proc/type :agent-plan)
         plans (keep (fn [eid]
                       (let [pid (:proc/id (d/pull db0 [:proc/id] eid))]
                         (when pid
                           (let [p (proc/read-process db0 pid)]
                             (when (and p
                                        (contains? #{:active :waiting} (:status p))
                                        (= :planned (:stage (:state p)))
                                        (map? (:belief-cert (:state p))))
                               p)))))
                     eids)
         invalidated
         (reduce
           (fn [acc p]
             (let [bc (:belief-cert (:state p))
                   ver (cert/verify-certificate bc (d/db conn) now)]
               (if (:valid? ver)
                 acc
                 (let [reasons (:reasons ver)
                       cmd-id (str (:id p) "/replan/" (:seq p) "/" (ec.io.crypto/hex-encode
                                                                     (ec.io.crypto/sha256 (pr-str reasons))
                                                                     :lower))
                       _ (proc/step!
                           conn (:id p) cmd-id
                           {:event :belief-invalidated :reasons reasons :at now}
                           (fn [prior _payload _ctx]
                             {:type :agent-plan
                              :state (assoc (:state prior)
                                            :stage :needs-replan
                                            :invalidation-reasons reasons
                                            :invalidated-at now)
                              :status :active
                              :result {:needs-replan true :reasons reasons}})
                           (assoc opts :now now))
                       cancelled (invalidate-pending-obligations! conn (:id p) reasons now opts)]
                   (conj acc {:agent-id (:id p)
                              :reasons reasons
                              :cancelled-obligations (count cancelled)})))))
           []
           plans)]
     {:checked (count plans)
      :invalidated invalidated})))

(defn dispatch-verified-actions!
  "Dispatch pending agent outbox obligations ONLY if the owning agent's stored
   `:belief-cert` STILL verifies right before external execution (TOCTOU guard!).
   If the belief went stale or was retracted between plan commit and dispatch,
   cancels the obligation and transitions the agent to `:needs-replan` instead
   of firing a stale external effect."
  ([conn worker-id exec-fn now]
   (dispatch-verified-actions! conn worker-id exec-fn now {}))
  ([conn worker-id exec-fn now opts]
   (let [reconciled (reconcile-beliefs! conn now opts)
         dispatched (proc/dispatch-pending! conn worker-id exec-fn (assoc opts :now now))]
     {:reconciled (:invalidated reconciled)
      :dispatched dispatched})))
