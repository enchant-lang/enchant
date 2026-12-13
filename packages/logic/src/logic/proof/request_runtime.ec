(ns logic.proof.request-runtime
 (:require [logic.proof.request :as request] [logic.proof.request-answer :as answer]
           [logic.proof.backend :as backend] [logic.proof.data-graph :as graph]
           [logic.proof.retained-composition :as composition] [logic.proof.request-evidence :as evidence] [effect]))

(defn with-handler
 "Handle the explicit :oracle/:request method with [portable-request fallback]."
 ([handler action] (effect/with-methods :oracle {:request handler} action))
 ([handler dependencies action] (effect/with-methods :oracle {:request handler} dependencies action)))

(defn- execute-with
 ([original invoke] (execute-with original invoke answer/recheck :request))
 ([original invoke recheck method]
 (let [fresh (request/check! original) borrower (ec.system.process/self)
       lease (atom {:active true :used false}) returned (atom nil)
       fallback
       (fn []
        (when-not (and (= borrower (ec.system.process/self)) (:active @lease) (not (:used @lease)))
         (throw (ex-info "formal request fallback is expired, foreign-process or already used" {:kind :fallback-lease})))
        (swap! lease assoc :used true)
        (let [response (invoke fresh)]
         (reset! returned response)
         response))]
  (try
   (let [response (effect/call :oracle method [fresh fallback] fallback)
         checked (recheck fresh response)
         matching (and (some? @returned)
                       (= (graph/bytes (graph/encode @returned)) (graph/bytes (graph/encode response))))]
    (assoc checked :response response
     :local-delegation {:scope :provided-fallback :attempts (if (:used @lease) 1 0)
                        :status (cond matching :matching-response @returned :returned-different-response
                                      (:used @lease) :attempted :else :not-invoked)}))
   (finally (swap! lease assoc :active false))))))

(defn execute
 "Ask through the named formal effect. A fresh owner is acquired only if its
  local fallback is called. The fallback is same-process, single-use and
  expires when this call returns; it is never portable request data.
  Pure response rechecking has its own fresh scope/account. owner-ms applies
  to the native owner operation, not arbitrary handler code or this recheck."
 [original]
 (execute-with original
  (fn [fresh]
   (backend/with-session (:adapter fresh)
    (fn [session]
     (answer/from-managed fresh (backend/graph-question! session (:subject fresh) (:policy fresh))))))))

(defn- context-error! [message]
 (throw (ex-info (str "formal retained request: " message) {:kind :retained-request-context})))

(defn with-evidence-handler
 "Handle :oracle/:request-evidence with the same local fallback lifetime.
  Return an original-request-bound data bundle, never a checking result."
 ([handler action] (effect/with-methods :oracle {:request-evidence handler} action))
 ([handler dependencies action] (effect/with-methods :oracle {:request-evidence handler} dependencies action)))

(defn execute-evidence
 "Execute a portable request through an explicit evidence effect. A handler
  may supply a certificate or existing answer without opening a native owner.
  The caller's proof allowance is normalized before the handler runs."
 ([original] (execute-evidence original {}))
 ([original options]
  (let [checking (evidence/settings options)]
   (execute-with original
    (fn [fresh]
     (backend/with-session (:adapter fresh)
      (fn [session]
       (evidence/propose fresh
        {:answer (answer/from-managed fresh (backend/graph-question! session (:subject fresh) (:policy fresh)))}))))
    (fn [fresh response] (evidence/recheck fresh response (:limits checking)))
    :request-evidence))))

(defn compare-evidence
 "Compare both adapters through the same evidence interface. Report agreement
  separately from proof, point validity and actual native execution custody."
 ([original] (compare-evidence original {}))
 ([original options]
  (let [r (request/check! original)
        z3 (execute-evidence (request/for-backend r :z3) options)
        oxiz (execute-evidence (request/for-backend r :oxiz) options)
        status (fn [result]
                 (when (= :reported-native (get-in result [:answer-check :source :kind]))
                  (get-in result [:answer-check :source :status])))
        left (status z3) right (status oxiz)
        decisive (and (contains? #{:sat :unsat} left) (contains? #{:sat :unsat} right))]
   {:subject-reference (request/subject-reference r) :policy-reference (graph/of (:policy r))
    :z3 z3 :oxiz oxiz :reported-status-agreement (and decisive (= left right))
    :reported-status-disagreement (and decisive (not= left right))
    :conclusion-agreement (= (:conclusion z3) (:conclusion oxiz))
    :checked-native-execution false :compiler-proof-authority false})))
(defn- same-data? [a b] (= (graph/bytes (graph/encode a)) (graph/bytes (graph/encode b))))
(defn with-context-request
 "Freeze a complete portable request from a live native owner, then call
  body with [request execute]. execute is local, same-process and single-use;
  it expires when body returns. Each execution has its own shorter fallback
  lease. The frozen portable request can separately execute on a fresh owner.
  Existing owner acquisition is not claimed to be free of native exchanges."
 ([session caller body] (with-context-request session caller {} body))
 ([session caller options body]
  (when-not (and (= :map (rt/kind-kind options)) (or (nil? (meta options)) (= {} (meta options)))
                 (every? #{:policy :adapter} (keys options)))
   (context-error! "closed request options required"))
  (when (contains? options :adapter) (request/adapter (:adapter options)))
  (let [actual (backend/context-configuration session) captured (:context actual)
        declared (composition/prepare caller (graph/encode (:assertions captured))
                   (:generation captured) (:revision captured))
        fresh (request/prepare (composition/question declared)
                {:policy (get options :policy {}) :adapter (merge (:adapter actual) (:adapter options))})
        _ (when-not (same-data? (:adapter actual) (:adapter fresh))
            (context-error! "requested adapter differs from the actual owner"))
        ;; Calls that use the client's timeout mirror get a local copy of the
        ;; actual settings. The owner remains authoritative for every exchange.
        owned (merge session (:adapter actual) {:identity (:identity actual)})
        borrower (ec.system.process/self) lease (atom {:active true :used false})
        before! (fn []
                  (let [now (backend/context-configuration owned) context (:context now)]
                   (when-not (and (= (:owner captured) (:owner context))
                                   (= (:generation captured) (:generation context))
                                   (= (:revision captured) (:revision context))
                                   (same-data? (:adapter actual) (:adapter now))
                                   (same-data? (:identity actual) (:identity now)))
                    (context-error! "actual owner context or configuration changed before execution"))))
        after! (fn []
                 ;; This actual-owner guard can still read a retired worker's
                 ;; unchanged question; no restart or retry follows a refusal.
                 (when-not (backend/context-matches? owned captured)
                  (context-error! "actual owner context changed during execution")))
        execute (fn []
                  (when-not (and (= borrower (ec.system.process/self)) (:active @lease) (not (:used @lease)))
                   (throw (ex-info "formal retained execution is expired, foreign-process or already used"
                                   {:kind :retained-request-lease})))
                  (swap! lease assoc :used true)
                  (before!)
                  (let [result (execute-with fresh
                                (fn [r]
                                 (before!)
                                 (let [raw (backend/graph-question! owned caller (:policy r) captured)]
                                  (after!)
                                  (answer/from-retained r declared raw))))]
                   (after!) result))]
   (try (body fresh execute)
    (finally (swap! lease assoc :active false))))))

(defn compare
 "Preserve the complete subject/policy while changing the requested adapter.
  Status agreement, fresh point replay and execution provenance stay separate."
 [original]
 (let [fresh (request/check! original) z3-request (request/for-backend fresh :z3)
       oxiz-request (request/for-backend fresh :oxiz)
       z3 (execute z3-request) oxiz (execute oxiz-request)
       reported (fn [result]
                  (when (= :reported-native (get-in result [:source :kind])) (get-in result [:source :status])))
       left (reported z3) right (reported oxiz)
       decisive (and (contains? #{:sat :unsat} left) (contains? #{:sat :unsat} right))]
  {:subject-reference (request/subject-reference fresh) :policy-reference (graph/of (:policy fresh))
   :z3 z3 :oxiz oxiz :authority :none :compiler-proof-authority false
   :reported-status-agreement (and decisive (= left right))
   :reported-status-disagreement (and decisive (not= left right))
   :point-replay [(get-in z3 [:point-check :validation :status]) (get-in oxiz [:point-check :validation :status])]}))
