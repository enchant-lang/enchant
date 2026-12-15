(ns dev.review
  "Review a candidate as data. The host supplies authority separately."
  (:require [datom :as d] [datom.conn :as dc] [datom.queue :as q]
            [dev.review.internal :as model] [dev.review.internal.edit :as edit]
            [datom.schema.identity :as identity] [ec.core.time.clock :as clock]
            [ec.system.concurrent.replay :as replay]))

(defn- job [db id]
  (when (contains? (d/schema db) :job/id)
    (d/entity db [:job/id (str "review/" id)])))

(defn view
  "Replay a review at any Datom basis, including as-of and speculative databases."
  [db id]
  (when-let [j (job db id)]
    (let [events (mapv #(assoc (:value %) :t (:t %))
                       (filter :added (d/changes db (:db/id j) :job/result)))
          s (replay/replay-schedule (:job/payload j) events model/advance)
          held (= :held (:job/state j))]
      (assoc s :events events :entity (:db/id j)
             :choices (if held (model/routes s nil) [])
             :token (when held (identity/digest [(:instance s) id (:basis s) (:digest s) (:target s)]))))))

(defn- positive? [n] (and (int? n) (pos? n)))

(defn- specification [{:keys [id file proposal root] :as request}]
  (let [fields [:id :goal :target :file :root :proposal :examples :checks :max-rounds :max-steps :max-tokens]
        spec (select-keys request fields)]
    (when-not (and (string? id) (seq id) (= spec request)
                   (every? positive? (vals (select-keys request [:max-rounds :max-steps :max-tokens]))))
      (throw "Expected a review ID, data fields and positive limits"))
    (identity/digest spec)
    (if file
      (let [project (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
            path (ec.io.files/expand-path file project) p (edit/proposal path proposal)]
        (when (or (not p) (contains? spec :target) (contains? spec :checks)) (throw "Expected a file and addressed proposal"))
        (assoc spec :root project :file path :target path :proposal p :checks [:examples]))
      spec)))

(defn- open! [c {:keys [id target proposal checks] :as spec}]
  (when-not (every? #(contains? (d/schema c) (:db/ident %)) q/schema)
    (d/install-schema! c q/schema))
  (dc/serialized! c
    (fn []
      (if-let [j (job (d/db c) id)]
        (when-not (= spec (select-keys (:job/payload j) (keys spec)))
          (throw "Review parameters changed. Use a new ID or answer with a revision."))
        (do
          (when-not (and (some? proposal) (string? target) (seq target)
                         (vector? checks) (seq checks) (every? keyword? checks))
            (throw "A new review needs a proposal and either a file or a target and checks"))
          (d/transact! c [{:db/id -1 :job/id (str "review/" id) :job/state :queued :job/attempts 0
                           :job/payload (assoc spec :instance (q/identity-token)
                                               :round 1 :tokens 0 :status :prepare)}]))))))

(defn- change [j s event facts]
  (let [entry {:event event :facts facts :after (:basis s)}
        phase (:status (model/advance s entry))
        state (case phase
                (:awaiting-approval :objection) :held
                :published :done
                (:rejected :failed :halted) :failed
                :queued)]
    [[:db/add (:db/id j) :job/result entry] [:db/add (:db/id j) :job/state state]]))

(defn- decision [c question {:keys [choice by proposal] :as answer} preview?]
  (dc/serialized! c
    (fn []
      (let [db (d/db c) id (:id question) j (job db id) s (view db id)
            grant {:by by :digest (:digest s) :target (:target s)}
            next (when (= choice :revise)
                   (if (:file s) (edit/proposal (:file s) proposal) proposal))]
        (cond
          (or (not s) (not= question s) (not= :held (:job/state j))) {:error :stale-decision}
          (not (some #{choice} (:choices s))) {:error :invalid-choice}
          (and (= choice :approve)
               (or (not (and (string? by) (re-find #"\S" by)))
                   (not= grant (merge grant (select-keys answer [:digest :target])))))
          {:error :approval-mismatch}
          (and (= choice :revise) (nil? next)) {:error :missing-proposal}
          :else
          (let [_ (identity/digest answer)
                facts (case choice :approve {:approval grant} :revise {:proposal next} {})
                tx (change j s choice (merge facts (select-keys answer [:by :reason])))
                report (if preview? (d/with c tx) (d/transact! c tx))]
            (view (:db-after report) id)))))))

(defn preview
  "Try an answer at this exact decision without committing or calling workers."
  [c question answer] (decision c question answer true))

(defn answer!
  "Commit one offered choice. Approval schedules publication for the next run."
  [c question answer] (decision c question answer false))

(defn- deliver [c j s workers]
  (let [now (:now workers) key (:digest s)
        intent (if (and (= :reconciling (:status s)) (= :absent (get-in j [:job/effects key :state])))
                 {:status :absent} (q/begin-effect! c now j key))
        lookup? (= :reconcile (:status intent))
        adapter (if lookup? (:lookup workers) (:publish workers))
        req (assoc (select-keys s [:id :digest :approval :candidate :root])
                   :target (get-in s [:approval :target]) :effect-id (:effect-id intent))]
    (case (:status intent)
      :absent [:absent {}]
      :complete [:confirmed {:publish-result (get-in intent [:effect :receipt])}]
      :refused [:halt {:halt :stale-attempt}]
      (let [r (try (when (and adapter (= lookup? (= :reconciling (:status s)))) (adapter req))
                   (catch _ nil))
            _ (identity/digest r)
            confirmed (model/confirmed? (:digest s) r)
            absent (and lookup? (= :absent (:outcome r)) (not (:error r))
                        (not (:receipt r)) (not (:released r)) (= key (get r :digest key)))]
        (cond
          (and (:file s) (:error r)) [:failed {:error (:error r)}]
          confirmed
          (do (q/record-effect! c now j key :complete r)
              [:confirmed {:publish-result r}])
          absent
          (do (q/reconcile-effect! c now j key :absent r) [:absent {}])
          :else [:unknown {:effect-id (:effect-id intent)}])))))

(defn- perform [c j s workers]
  (let [ctx (select-keys s [:id :goal :round :target :candidate :digest])
        object (fn [r] [:object {:tokens (:tokens r) :objection {:from (:status s) :evidence r}}])]
    (case (:status s)
      :prepare
      (let [r ((:prepare workers) (select-keys s [:id :goal :round :file :proposal :examples]))
            candidate (:candidate r)]
        (if (or (:error r) (false? (:ok r)) (nil? candidate)) (object r)
          [:prepared {:candidate candidate :digest (identity/digest candidate) :tokens (:tokens r)}]))
      :check
      (let [report (mapv #(assoc ((:check workers) % ctx) :check %) (:checks s))
            usage (mapv #(:tokens % 0) report)
            cost (if (every? #(and (int? %) (<= 0 %)) usage) (reduce + 0 usage) -1)]
        (if (every? #(model/passed? (:digest s) %) report) [:passed {:report report :tokens cost}]
          (object {:report report :tokens cost})))
      :verify
      (let [v ((:verify workers) (assoc ctx :report (:report s)))]
        (if (model/passed? (:digest s) v) [:verified {:verdict v :tokens (:tokens v)}] (object v)))
      (:publish :reconciling) (deliver c j s workers))))

(defn- claim! [c before now]
  (dc/serialized! c
    (fn []
      (let [db (d/db c) j (d/entity db (:db/id before))]
        (when (= (:job/result j) (:job/result before))
          (when-let [tx (q/claim-tx j (now) 30000)]
            (d/entity (:db-after (d/transact! c tx)) (:db/id j))))))))

(defn- turn! [c j s workers]
  (let [steps (:job/attempts j)
        [event facts] (if (and (> steps (:max-steps s steps)) (not= :reconciling (:status s)))
                        (if (and (= :publish (:status s)) (contains? #{:intent :complete} (get-in j [:job/effects (:digest s) :state])))
                          [:unknown {:reason :missing-receipt}] [:halt {:halt :step-limit}])
                        (try (let [outcome (perform c j s workers)]
                               (identity/digest outcome)
                               outcome)
                             (catch e (if (contains? #{:publish :reconciling} (:status s))
                                        [:unknown {:reason :missing-receipt}]
                                        [:failed {:error (str e)}]))))
        charge (or (:tokens facts) 0)
        valid? (and (int? charge) (<= 0 charge))
        tokens (+ (:tokens s) (if valid? charge 0))
        [kind info] (cond
                      (not valid?) [:failed {:error :invalid-usage}]
                      (> tokens (:max-tokens s tokens)) [:halt {:halt :token-limit}]
                      :else [event facts])
        tx (change j s kind (assoc info :tokens tokens :steps steps))
        r (q/commit-attempt! c (:now workers) j tx)]
    (if (= :committed (:status r)) kind :stale-attempt)))

(defn run!
  "Start with {:id id :file path :proposal p}, resume with {:id id}.
   For other targets pass trusted prepare, check, verify, publish and lookup
   functions separately. File reviews always use the built-in editor.
   An optional host :clock controls the lease from claim through settlement."
  ([c request] (run! c request {}))
  ([c {:keys [id] :as request} host]
   (open! c (specification request))
   (loop []
     (let [db (d/db c) before (job db id) s (view db id) phase (:status s)
           now (:now (or (:clock host) (clock/system)))
           workers (assoc (if (:file s) edit/workers host) :now now)
           worker (if (= phase :reconciling) :lookup phase)]
       (cond
         (contains? #{:done :failed :held} (:job/state before)) s
         (not (get workers worker)) (assoc s :missing worker)
         :else
         (if-let [j (claim! c before now)]
           (case (turn! c j s workers)
             :stale-attempt (assoc (view (d/db c) id) :error :stale-attempt)
             :unknown (view (d/db c) id)
             (recur))
           (assoc s :busy true)))))))
