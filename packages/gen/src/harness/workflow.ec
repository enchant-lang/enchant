(ns gen.harness.workflow
  "A run is one leased queue job. Each settled turn appends one Datom fact."
  (:require [datom :as d] [datom.conn :as dc] [datom.queue :as q]
            [ec.core.conditions :as conditions] [ec.system.concurrent.replay :as replay]
            [ec.system.realm.image :as image] [logic :as logic]))

(def transitions
  [[:plan :planned :build] [:build :built :gate] [:gate :passed :verify]
   [:gate :object :objection] [:verify :object :objection] [:verify :verified :awaiting-approval]
   [:objection :revise :build] [:objection :abandon :rejected]
   [:awaiting-approval :revise :build] [:awaiting-approval :abandon :rejected]
   [:awaiting-approval :approve :publish] [:publish :unknown :reconciling]
   [:reconciling :unknown :reconciling]
   [:reconciling :absent :publish] [:reconciling :confirmed :published]
   [:publish :confirmed :published]])

(defn routes
  "Query a phase, or a concrete decision with its remaining round limit."
  ([from] (routes from nil))
  ([from event]
   (let [phase (if (map? from) (:status from) from)
         edges (if (and (map? from) (>= (:rounds from) (or (:max-rounds from) 3)))
                 (remove #(= :revise (second %)) transitions) transitions)]
     (vec (logic/run* (count transitions)
            (fn [q] (logic/fresh1
                      (fn [next]
                        (let [pattern (if event [phase event q] [phase q next])]
                          (logic/disj* (map #(logic/=== pattern %) edges)))))))))))

(defn- advance [s {:keys [event facts t after]}]
  (when-not (= after (:basis s)) (throw "Discontinuous decision history"))
  (let [phase (case event :failed :failed :halt :halted
                (or (first (routes s event)) (throw "Invalid workflow transition")))
        base (if (= event :revise)
               (-> s (update :rounds inc)
                   (dissoc :digest :patch-artifact :diff-entries :gate-report :verdict :approval))
               s)]
    (assoc (merge base facts) :status phase :basis t)))

(defn- job [db id] (d/entity db [:job/id (str "gen.harness/" id)]))

(defn history
  "Return ordered events at this basis. A turn never stores an executable continuation."
  [db id]
  (when-let [j (job db id)]
    (mapv #(assoc (:value %) :t (:t %))
          (filter :added (d/changes db (:db/id j) :job/result)))))

(defn view
  "Replay decisions at a live, as-of or speculative database without running any worker."
  [db id]
  (when-let [j (job db id)]
    (replay/replay-schedule (:job/payload j) (history db id) advance)))

(defn watch!
  "Keep a latest-value view of a started run. Register before reading and
   keep the newest basis when initialization and notification overlap."
  [c id]
  (let [e (:db/id (job (d/db c) id)) state (atom nil)
        refresh (fn [_] (let [s (view (d/db c) id)]
                          (swap! state #(if (> (:basis % 0) (:basis s 0)) % s))))]
    (when-not e (throw "Unknown loop"))
    (let [pid (d/watch c [e :job/result '_] refresh)]
      (try (refresh nil) {:state state :close! #(d/unwatch pid)}
           (catch e (d/unwatch pid) (throw e))))))

(defn- now [] (ec.core.time/system-time :millisecond))

(defn- open! [c {:keys [loop-id goal] :as opts}]
  (when-not (and (string? loop-id) (seq loop-id)) (throw "Expected a loop ID"))
  (when-not (every? #(contains? (d/schema c) (:db/ident %)) q/schema)
    (d/install-schema! c q/schema))
  (dc/serialized! c
    (fn []
      (let [fields [:goal :contract :checks :loop-budget :publish-target :max-rounds]
            spec (select-keys opts fields)
            before (job (d/db c) loop-id)]
        (if before
          (when-not (= spec (select-keys (:job/payload before) (keys spec)))
            (throw "Run parameters changed. Use a new loop ID."))
          (do
            (when-not goal (throw "A new run requires a goal"))
            (d/transact! c [{:db/id -1 :job/id (str "gen.harness/" loop-id)
                             :job/state :queued :job/attempts 0
                             :job/payload (merge {:loop loop-id :rounds 1 :status :plan
                                                  :tokens 0 :objections [] :publish-target "release"} spec)}])))))))

(defn- change [j s event facts]
  (let [entry {:event event :facts facts :after (:basis s)}
        phase (:status (advance s entry))
        state (case phase
                (:awaiting-approval :objection) :held
                :published :done
                (:rejected :failed :halted) :failed
                :queued)]
    [[:db/add (:db/id j) :job/result entry] [:db/add (:db/id j) :job/state state]]))

(defn- decision [c question action answer preview?]
  (dc/serialized! c
    (fn []
      (let [db (d/db c) id (:loop question) j (job db id) s (view db id)
            grant (merge (select-keys answer [:approver])
                         {:digest (:digest s) :target (:publish-target s)})]
        (cond
          (or (not= question s) (not= :held (:job/state j))) {:error :stale-decision}
          (not (some #{action} (routes s))) {:error :invalid-choice}
          (and (= action :approve)
               (or (not (and (string? (:approver grant)) (seq (:approver grant))))
                   (not= grant (merge grant (select-keys answer [:digest :target])))))
          {:error :approval-mismatch}
          :else
          (let [facts (case action
                        :approve {:approval grant}
                        :revise (if (:objection answer)
                                  {:objections (conj (:objections s) answer)} {})
                        {})
                tx (change j s action facts)
                report (if preview? (d/with c tx) (d/transact! c tx))]
            (view (:db-after report) id)))))))

(defn preview
  "Speculate on a decision at its exact basis. Does no I/O on the candidate."
  [c question action answer] (decision c question action answer true))

(defn answer!
  "Record one choice. An old or duplicate question cannot schedule more work."
  [c question action answer] (decision c question action answer false))

(defn restarts
  "Rebuild the recorded choices for a condition handler or workspace card."
  [c question]
  (into {:inspect (fn [_] question)}
        (map (fn [k] [k #(answer! c question k %)]) (routes question))))

(defn restart!
  "Signal a decision. A handler supplies one answer map."
  [c question]
  (conditions/with-restarts (restarts c question)
    #(conditions/signal-condition {:type :harness/decision :question question})))

(defn- issue [s from evidence]
  [:object {:tokens (:tokens evidence) :extra-steps (:extra-steps evidence)
            :objections (conj (:objections s)
                         (assoc evidence :from from :round (:rounds s) :digest (:digest s)))}])

(defn passed? [r]
  (and (true? (:ok r)) (not (:error r)) (not (:skipped r))
       (not (contains? #{:skipped :failed :unconfigured} (:status r)))))

(defn confirmed? [digest r]
  (and (some? digest) (passed? r) (= digest (get r :digest digest))
       (if (some? (:released r)) (= digest (:released r)) (boolean (:receipt r)))))

(defn- checks [s opts]
  (let [required (or (:checks s) [:smell :gate :test])
        spec (select-keys s [:loop :contract :digest :patch-artifact :diff-entries :constraints])
        report (if-let [gate (:gate-fn opts)]
                 (gate (assoc spec :checks required))
                 {:ok true :checks (mapv #(assoc ((:gate-check-fn opts) % spec) :check %) required)})
        ok (and (passed? report) (seq required)
                (= required (mapv :check (:checks report)))
                (every? passed? (:checks report)))
        result (assoc report :ok (boolean ok) :digest (:digest s))]
    (if ok [:passed {:gate-report result}]
      (issue s :deterministic-gate result))))

(defn- deliver [c j s opts]
  (let [key (image/hash-source (pr-str [(:digest s) (get-in s [:approval :target])]))
        intent (if (and (= :reconciling (:status s)) (= :absent (get-in j [:job/effects key :state])))
                 {:status :absent} (q/begin-effect! c now j key))
        lookup? (= :reconcile (:status intent))
        adapter (if lookup? (:reconcile-fn opts) (:publish-fn opts))
        req (assoc (select-keys s [:loop :digest :approval :patch-artifact])
                   :target (get-in s [:approval :target]) :effect-id (:effect-id intent))]
    (case (:status intent)
      :absent [:absent {}]
      :complete [:confirmed {:publish-result (get-in intent [:effect :receipt])}]
      :refused [:halt {:halt :stale-attempt}]
      (let [r (try (when (and adapter (= lookup? (= :reconciling (:status s)))) (adapter req))
                   (catch _ nil))
            confirmed (confirmed? (:digest s) r)
            absent (and lookup? (= :absent (:outcome r)) (not confirmed))]
        (cond
          confirmed
          (do (q/record-effect! c now j key :complete r)
              [:confirmed {:publish-result r}])
          absent
          (do (q/reconcile-effect! c now j key :absent r) [:absent {}])
          :else [:unknown {:effect-id (:effect-id intent)}])))))

(defn- perform [c j s opts]
  (let [base {:loop-id (:loop s) :goal (:goal s) :round (:rounds s) :contract (:contract s)}]
    (case (:status s)
      :plan (let [p (if-let [f (:planner-fn opts)] (f base) {:plan (:goal s)})]
              (if (and (some? (:plan p)) (not (:error p))) [:planned (select-keys p [:plan :tokens :constraints :extra-steps])]
                [:failed {:error (or (:error p) :missing-plan) :tokens (:tokens p)}]))
      :build (let [r ((:builder-fn opts) (merge base (select-keys s [:plan :objections :constraints])))
                   patch (:patch r)]
               (if (or (:error r) (nil? patch)) [:failed {:error (or (:error r) :missing-patch) :tokens (:tokens r)}]
                 (let [digest (image/hash-source (if (string? patch) patch (pr-str patch)))]
                   [:built {:digest digest :diff-entries (:diff-entries r) :tokens (:tokens r) :extra-steps (:extra-steps r)
                            :patch-artifact {:artifact/content patch :artifact/digest digest
                                             :artifact/ref (or (:artifact-ref r) digest)}}])))
      :gate (checks s opts)
      :verify (let [v ((:verifier-fn opts)
                       (merge base (select-keys s [:digest :patch-artifact :gate-report :constraints])))]
                (if (passed? (assoc v :ok (:approved v)))
                  [:verified (assoc (select-keys v [:tokens :extra-steps]) :verdict
                                    (assoc (select-keys v [:approved :notes :author]) :digest (:digest s)))]
                  (issue s :verifier (select-keys v [:objection :notes :tokens :extra-steps]))))
      (:publish :reconciling) (deliver c j s opts))))

(defn- claim! [c before ttl]
  (dc/serialized! c
    (fn []
      (let [db (d/db c) j (d/entity db (:db/id before))]
        (when (= (:job/result j) (:job/result before))
          (when-let [tx (q/claim-tx j (now) ttl)]
            (d/entity (:db-after (d/transact! c tx)) (:db/id j))))))))

(defn- turn! [c j s opts]
  (let [budget (:loop-budget s) steps (+ (:job/attempts j) (:extra-steps s 0))
        [event facts] (if (and (> steps (get budget :max-total-steps steps))
                               (not= :reconciling (:status s)))
                        (if (and (= :publish (:status s)) (some #(contains? #{:intent :complete} (:state %)) (vals (:job/effects j))))
                          [:unknown {:reason :missing-receipt}] [:halt {:halt :loop-budget-exceeded}])
                        (try (perform c j s opts)
                             (catch e (if (contains? #{:publish :reconciling} (:status s))
                                        [:unknown {:reason :missing-receipt}]
                                        [:failed {:error (str e)}]))))
        charge (or (:tokens facts) 0) added (or (:extra-steps facts) 0)
        valid? (every? #(and (int? %) (<= 0 %)) [charge added])
        more (if valid? added 0) tokens (+ (:tokens s) (if valid? charge 0))
        [kind info] (cond
                      (not valid?) [:failed {:error :invalid-usage}]
                      (or (> tokens (get budget :max-total-tokens tokens))
                          (and (pos? more) (> (+ steps more) (get budget :max-total-steps (+ steps more)))))
                      [:halt {:halt :loop-budget-exceeded}]
                      :else [event facts])
        tx (change j s kind (assoc info :tokens tokens :steps (+ steps more) :extra-steps (+ (:extra-steps s 0) more)))
        r (q/commit-attempt! c now j tx)]
    (if (= :committed (:status r)) kind :stale-attempt)))

(defn- available? [phase opts]
  (case phase
    :build (:builder-fn opts)
    :gate (or (:gate-check-fn opts) (:gate-fn opts))
    :verify (:verifier-fn opts)
    :publish (:publish-fn opts)
    :reconciling (:reconcile-fn opts)
    :plan true
    false))

(defn run!
  "Start or resume by loop ID. Workers run outside the writer. Missing adapters
   leave the current phase available for a later call. Approval is explicit."
  [c {:keys [loop-id approve-fn pause-on-objection? lease-ms] :as opts}]
  (when-not (and (int? (or lease-ms 30000)) (pos? (or lease-ms 30000)))
    (throw "Expected a positive lease duration"))
  (open! c opts)
  (loop []
    (let [db (d/db c) before (job db loop-id) s (view db loop-id) phase (:status s)]
      (cond
        (and (= phase :objection) (not pause-on-objection?))
        (let [r (answer! c s (if (some #{:revise} (routes s)) :revise :abandon) {})]
          (if (:error r) r (recur)))
        (and (= phase :awaiting-approval) approve-fn)
        (let [a (approve-fn s)]
          (if-not (true? (:approved a)) s
            (let [r (answer! c s :approve a)]
              (if (:error r) (assoc r :status :denied) (recur)))))
        (contains? #{:done :failed :held} (:job/state before)) s
        (not (available? phase opts)) (assoc s :missing phase)
        :else
        (if-let [j (claim! c before (or lease-ms 30000))]
          (case (turn! c j s opts)
            :stale-attempt {:status :halted :halt :stale-attempt}
            :unknown (view (d/db c) loop-id)
            (recur))
          (assoc s :busy true))))))
