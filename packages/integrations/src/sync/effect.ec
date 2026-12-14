(ns ^:native integrations.sync.effect
  "Durable single-dispatch POST commands. Only the trusted host can reconcile."
  (:require [gateway.client :as api] [integrations.preview :as access]
            [datom :as d] [datom.conn :as conn] [datom.store :as store]))

(defn status [db key]
  (when-let [e (d/lookup-ref db [:effect/key key])]
    (:effect/status (d/entity db e))))

(defn reconcile!
  "Record a definitive provider decision after independent verification.
   Even a confirmed rejection never makes the old intent dispatchable."
  [ledger key outcome]
  (conn/serialized! ledger
    (fn []
      (let [current (status (d/db ledger) key)]
        (cond
          (not (contains? #{:confirmed :rejected} outcome)) {:error :invalid-outcome}
          (= outcome current) {:status current}
          (not= :uncertain current) {:error :decision-conflict}
          :else
          (do (d/transact! ledger [{:db/id -1 :effect/key key :effect/status outcome}])
              (store/sync! (:store ledger))
              {:status outcome}))))))

(defn dispatch!
  "Host supplies the reviewed revision. No retries and no read-cache writes."
  [ledger host request expected]
  (let [plan (access/prepare host request)
        op (get-in plan [:spec :write])
        binding (get-in host [:accounts (:account request)])
        session (:session binding) scope (:broker-scope binding)
        key (access/intent-key plan)]
    (cond
      (:error plan) plan
      (not (and key (identical? ledger (:conn session))
                (= (:generation session) (:generation binding))
                (string? scope) (seq scope))) {:error :unbound-command}
      :else
      (let [spent (access/apply! ledger plan expected :app :run)]
        (if (:error spent) spent
          (try
            (let [wire (cond-> (assoc (:wire plan) :expected-scope scope)
                         (:idempotent? op) (assoc :headers {"idempotency-key" key}))
                  r (api/call (:service session) wire)]
              (if (and (api/ok? r) (true? ((:confirm op) (:body r) key)))
                (reconcile! ledger key :confirmed)
                {:status :uncertain}))
            (catch e {:status :uncertain})))))))
