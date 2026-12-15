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
  "Ask which events are available or which phase an event reaches."
  ([phase] (routes phase nil))
  ([phase event]
   (vec (logic/run* (count transitions)
          (fn [q] (logic/fresh1
                    (fn [next]
                      (let [pattern (if event [phase event q] [phase q next])]
                        (logic/disj* (map #(logic/=== pattern %) transitions))))))))))

(defn- advance [s {:keys [event facts t after]}]
  (when-not (= after (:basis s)) (throw "Discontinuous decision history"))
  (let [phase (case event :failed :failed :halt :halted
                (or (first (routes (:status s) event)) (throw "Invalid workflow transition")))
        base (if (= event :revise)
               (-> s (update :rounds inc)
                   (dissoc :digest :patch-artifact :gate-report :verdict :approval))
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
                                                  :tokens 0 :objections []} spec)}])))))))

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
                         {:digest (:digest s) :target (or (:publish-target s) "release")})]
        (cond
          (or (not= question s) (not= :held (:job/state j))) {:error :stale-decision}
          (not (some #{action} (routes (:status s)))) {:error :invalid-choice}
          (and (= action :approve)
               (or (not (and (string? (:approver grant)) (seq (:approver grant))))
                   (not= grant (merge grant (select-keys answer [:digest :target])))))
          {:error :approval-mismatch}
          :else
          (let [revise? (= action :revise)
                event (if (and revise? (>= (:rounds s) (or (:max-rounds s) 3))) :abandon action)
                facts (case event
                        :approve {:approval grant}
                        :revise (if (:objection answer)
                                  {:objections (conj (:objections s) answer)} {})
                        {})
                tx (change j s event facts)
                report (if preview? (d/with c tx) (d/transact! c tx))]
            (view (:db-after report) id)))))))

(defn preview
  "Speculate on a decision at its exact basis. Does no I/O on the candidate."
  [c question action answer] (decision c question action answer true))

(defn answer!
  "Record one choice. An old or duplicate question cannot schedule more work."
  [c question action answer] (decision c question action answer false))

(defn restart!
  "Expose only the recorded decision's choices. A handler supplies one answer map."
  [c question]
  (conditions/with-restarts
    (into {:inspect (fn [_] question)}
          (map (fn [k] [k (fn [answer] (answer! c question k answer))])
               (routes (:status question))))
    (fn [] (conditions/signal-condition {:type :harness/decision :question question}))))

(defn- issue [s from evidence]
  [:object {:tokens (:tokens evidence)
            :objections (conj (:objections s)
                         (assoc evidence :from from :round (:rounds s) :digest (:digest s)))}])

(defn- checks [s opts]
  (let [required (or (:checks s) [:smell :gate :test])
        spec (select-keys s [:loop :contract :digest :patch-artifact :diff-entries])
        report (if-let [gate (:gate-fn opts)]
                 (gate (assoc spec :checks required))
                 {:ok true :checks (mapv #(assoc ((:gate-check-fn opts) % spec) :check %) required)})
        ok (and (true? (:ok report)) (seq required)
                (= required (mapv :check (:checks report)))
                (every? #(and (true? (:ok %)) (not (:skipped %)) (not= :skipped (:status %)))
                        (:checks report)))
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
            confirmed (and (true? (:ok r)) (or (:receipt r) (= (:digest s) (:released r))))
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
              (if (some? (:plan p)) [:planned (select-keys p [:plan :tokens :constraints])]
                [:failed {:error :missing-plan :tokens (:tokens p)}]))
      :build (let [r ((:builder-fn opts) (merge base (select-keys s [:plan :objections :constraints])))
                   patch (:patch r)]
               (if (or (:error r) (nil? patch)) [:failed {:error (or (:error r) :missing-patch) :tokens (:tokens r)}]
                 (let [digest (image/hash-source (if (string? patch) patch (pr-str patch)))]
                   [:built {:digest digest :diff-entries (:diff-entries r) :tokens (:tokens r)
                            :patch-artifact {:artifact/content patch :artifact/digest digest
                                             :artifact/ref digest}}])))
      :gate (checks s opts)
      :verify (let [v ((:verifier-fn opts)
                       (merge base (select-keys s [:digest :patch-artifact :gate-report :constraints])))]
                (if (and (true? (:approved v)) (not (:error v)))
                  [:verified {:verdict (assoc (select-keys v [:approved :notes]) :digest (:digest s)) :tokens (:tokens v)}]
                  (issue s :verifier (select-keys v [:objection :notes :tokens]))))
      (:publish :reconciling) (deliver c j s opts))))

(defn- claim! [c before ttl]
  (dc/serialized! c
    (fn []
      (let [db (d/db c) j (d/entity db (:db/id before))]
        (when (= (:job/result j) (:job/result before))
          (when-let [tx (q/claim-tx j (now) ttl)]
            (d/entity (:db-after (d/transact! c tx)) (:db/id j))))))))

(defn- turn! [c j s opts]
  (let [budget (:loop-budget s)
        [event facts] (if (and (> (:job/attempts j) (get budget :max-total-steps (:job/attempts j)))
                               (not= :reconciling (:status s)))
                        [:halt {:halt :loop-budget-exceeded}]
                        (try (perform c j s opts)
                             (catch e (if (contains? #{:publish :reconciling} (:status s))
                                        [:unknown {:reason :missing-receipt}]
                                        [:failed {:error (str e)}]))))
        charge (or (:tokens facts) 0)
        tokens (+ (:tokens s) (if (and (int? charge) (pos? charge)) charge 0))
        [kind info] (cond
                      (not (and (int? charge) (<= 0 charge))) [:failed {:error :invalid-usage}]
                      (> tokens (get budget :max-total-tokens tokens))
                      [:halt {:halt :loop-budget-exceeded}]
                      :else [event facts])
        tx (change j s kind (assoc info :tokens tokens :steps (:job/attempts j)))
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
        (let [r (answer! c s :revise {})] (if (:error r) r (recur)))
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
