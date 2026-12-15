(ns ec.gen.workflow-test
  (:require [datom :as d] [datom.queue :as q] [datom.store.ec :as store]
            [ec.core.conditions :as conditions] [ec.system.concurrent.simulation :as sim]
            [gen.harness.workflow :as work] [system.step :as step]))

(defn- check [expected actual]
  (when-not (= expected actual)
    (throw (ex-info "Unexpected workflow result" {:expected expected :actual actual}))))

;; Search the exact relation the driver interprets, including the back edges.
(let [reach (fn [without]
              (step/reachable-states (remove #(= without (second %)) work/transitions)
                (fn [edge _] (last edge)) (fn [edge s] (= s (first edge))) :plan))]
  (assert (contains? (reach nil) :published))
  (doseq [required [:planned :built :passed :verified :approve :confirmed]]
    (assert (not (contains? (reach required) :published))))
  (doseq [[from event to] work/transitions]
    (check [to] (work/routes from event))))

(defn- recipe [id]
  {:loop-id id :goal "one reviewed edit"
   :planner-fn (fn [_] {:plan :first :tokens 3})
   :builder-fn (fn [_] {:patch "sample" :tokens 6})
   :gate-check-fn (fn [k _] {:ok true :summary (name k)})
   :verifier-fn (fn [ctx]
                  (assert (not (contains? ctx :objections)))
                  (assert (not (contains? ctx :plan)))
                  {:approved true :tokens 4})})

(let [c (d/connect) builds (atom 0)
      opts (assoc (recipe "manual") :builder-fn (fn [_] (swap! builds inc) {:patch "sample"}))]
  (try
    (check :gate (:missing (work/run! c (dissoc opts :gate-check-fn))))
    (let [w (work/watch! c "manual")]
      (try
        (check :verify (:missing (work/run! c (dissoc opts :verifier-fn))))
        (let [pause (work/run! c opts)]
          (check :awaiting-approval (:status pause))
          (check 1 @builds)
          (loop [n 500]
            (when (and (pos? n) (not= pause @(:state w))) (ec.os/poll [] 4) (recur (dec n))))
          (check pause @(:state w)))
        (finally (check :ok ((:close! w))) (check :ok ((:close! w)))))
      (check 0 (count (d/subscribers c))))
    (let [r (work/run! c (assoc (recipe "over") :loop-budget {:max-total-tokens 10}))]
      (check [:halted :loop-budget-exceeded 13] [(:status r) (:halt r) (:tokens r)]))
    (let [n (atom 0) r (work/run! c (assoc (recipe "short") :loop-budget {:max-total-steps 1}
                                      :builder-fn (fn [_] (swap! n inc) {:patch "never"})))]
      (check [:halted 0] [(:status r) @n]))
    (let [r (work/run! c (assoc (recipe "skip") :pause-on-objection? true
                          :gate-check-fn (fn [_ _] {:ok true :status :skipped})))]
      (check :objection (:status r))
      (check :invalid-choice (:error (work/answer! c r :approve {:approver "a"}))))
    (let [opts (assoc (recipe "revise") :pause-on-objection? true
                 :verifier-fn (fn [_] {:approved false :objection "counterexample" :tokens 5}))
          r (work/run! c opts)]
      (check [:objection 14] [(:status r) (:tokens r)])
      (check :build (:status (work/answer! c r :revise {})))
      (let [s (work/run! c (recipe "revise"))]
        (check [2 "counterexample"] [(:rounds s) (get-in s [:objections 0 :objection])])
        (check :stale-decision (:error (work/answer! c r :abandon {})))))
    (finally (d/close! c))))

;; Two workers, one actual Datom connection, no sleep or real wall-clock race.
(let [c (d/connect q/schema) now (atom 0) clock (fn [] @now)
      read-job (fn [] (d/entity (d/db c) [:job/id "lease"]))
      claim (fn [] (d/transact! c (q/claim-tx (read-job) (clock) 10)) (read-job))]
  (try
    (d/transact! c [{:db/id -1 :job/id "lease" :job/state :queued :job/attempts 0}])
    (let [a (claim) start (q/begin-effect! c clock a :publish)
          _ (reset! now 10) b (claim)
          commit (fn [j] (q/commit-attempt! c clock j [[:db/add (:db/id j) :job/state :done]]))
          next (q/begin-effect! c clock b :publish)]
      (check [:submit :reconcile] [(:status start) (:status next)])
      (check (:effect-id start) (:effect-id next))
      (check :stale-attempt (:kind (commit a)))
      (check :stale-attempt (:kind (q/record-effect! c clock a :publish :complete {:receipt 1})))
      (check b (read-job))
      ;; Delay, drop or reorder messages using the native actor simulator.
      (let [world (fn [seed]
                    (sim/run-world seed {:worker []} [{:at 0 :to :driver :msg :go}]
                      (fn [actor seen msg context]
                        (if (= actor :driver)
                          {:state :started :emit [{:to :worker :msg a} {:to :worker :msg b}]}
                          {:state (if (q/owns-attempt? b msg (+ 10 (:now context)))
                                    (conj seen (:job/owner msg)) seen)}))
                      {:max-jitter 12 :drop-mod 5}))]
        (check true (:ok (sim/fuzz-seeds 48 world
                           #(every? #{(:job/owner b)} (get-in % [:states :worker]))))))
      (check :committed (:status (commit b)))
      (check :stale-attempt (:kind (commit b))))
    (finally (d/close! c))))

(let [dir (str (ec.sys/tmp-dir) "/work-" (ec.sys/pid) "-" (ec.sys/unique-id))
      id "resume" open (fn [] (d/connect-with (store/open dir)))
      builds (atom 0) writes (atom []) answers (atom [])
      opts (assoc (recipe id) :builder-fn (fn [_] (swap! builds inc) {:patch "one"})
                    :publish-fn (fn [req] (swap! writes conj (:effect-id req)) {:ok false :error :offline}))]
  (try
    (let [a (open) pending (try (work/run! a opts) (finally (d/close! a)))
          c (open)]
      (try
        (check pending (work/run! c opts))
        (check :awaiting-approval (:status pending))
        (check :approval-mismatch (:error (work/answer! c pending :approve {:approver "A" :digest "other"})))
        (check :approval-mismatch (:error (work/answer! c pending :approve {:approver "A" :target "other"})))
        (let [choice {:approver "A" :digest (:digest pending)}
              prediction (work/preview c pending :approve choice)]
          (check :publish (:status prediction))
          (check pending (work/view (d/db c) id))
          (check prediction
            (conditions/with-condition-handler
              (fn [_ _] [:invoke :approve choice]) (fn [] (work/restart! c pending))))
          (check :stale-decision (:error (work/answer! c pending :approve choice))))
        (check :reconciling (:status (work/run! c opts)))
        (check :reconciling (:status (work/run! c opts)))
        (check :reconciling (:status (work/run! c (assoc opts :reconcile-fn (fn [_] nil)))))
        (check pending (work/view (d/as-of (d/db c) (:basis pending)) id))
        (finally (d/close! c))))
    (let [c (open)]
      (try
        (let [r (work/run! c (assoc opts :reconcile-fn
                               (fn [req] (swap! answers conj (:effect-id req)) {:ok true :receipt "provider"})))]
          (check :published (:status r))
          (check "provider" (get-in r [:publish-result :receipt]))
          (check r (work/run! c opts))
          (check 1 @builds)
          (check 1 (count @writes))
          (check @writes @answers)
          (check [:planned :built :passed :verified :approve :unknown :unknown :confirmed]
                 (mapv :event (work/history (d/db c) id))))
        (finally (d/close! c))))
    (finally (ec.io.files/rm-rf dir) (ec.io.files/rm-rf (str dir ".blobs")))))
