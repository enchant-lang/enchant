(ns ec.workspace.review-test
  (:require [datom :as d] [datom.queue :as q] [datom.store.ec :as store]
            [ec.core.conditions :as conditions] [ec.core.time.clock :as clock] [ec.system.concurrent.simulation :as sim]
            [dev.review :as review] [dev.review.internal :as model] [system.step :as step]
            [dev.workspace :as workspace] [ui.render :as ui]))

(defn- check [expected actual]
  (when-not (= expected actual)
    (throw (ex-info "Unexpected review result" {:expected expected :actual actual}))))

;; Explore the actual relation, including revisions and recovery.
(let [reach (fn [without]
              (step/reachable-states (remove #(= without (second %)) model/transitions)
                (fn [edge _] (last edge)) (fn [edge s] (= s (first edge))) :prepare))]
  (assert (contains? (reach nil) :published))
  (doseq [required [:prepared :passed :verified :approve :confirmed]]
    (assert (not (contains? (reach required) :published))))
  (doseq [[from event to] model/transitions]
    (check [to] (model/routes {:status from} event))))

(defn- request [id]
  {:id id :goal "one reviewed change" :target "release" :proposal "sample" :checks [:build :test]})

(def workers
  {:prepare (fn [{:keys [proposal]}] {:candidate proposal :tokens 6})
   :check (fn [k _] {:ok true :summary (name k) :tokens 1})
   :verify (fn [ctx]
             (assert (not (contains? ctx :proposal)))
             (assert (not (contains? ctx :events)))
             {:ok true :tokens 4})})

;; A workspace may rehydrate restarts at any time. The review owns no UI state.
(defn- restarts [c question]
  (into {:inspect (fn [_] question)}
        (map (fn [k] [k #(review/answer! c question (assoc % :choice k))]) (:choices question))))

(def approval {:choice :approve :by "reviewer"})

(let [c (d/connect) builds (atom 0)
      host (assoc workers :prepare (fn [_] (swap! builds inc) {:candidate "sample"}))
      req (request "manual")]
  (try
    (check nil (review/view (d/db c) "manual"))
    (doseq [bad [(assoc req :approve (fn [_] true)) (assoc req :proposal {:f (fn [x] x)})
                 (assoc req :max-rounds 0) (assoc req :checks [])]]
      (check :refused (try (review/run! c bad host) :accepted (catch _ :refused))))
    (let [s (review/run! c req (dissoc host :check))
          latest (atom nil)
          pid (d/watch c [(:entity s) :job/result '_] (fn [_] (reset! latest (review/view (d/db c) "manual"))))]
      (try
        (check :check (:missing s))
        (check :verify (:missing (review/run! c req (dissoc host :verify))))
        (let [pause (review/run! c req host)]
          (check :awaiting-approval (:status pause))
          (check 1 @builds)
          (loop [n 500]
            (when (and (pos? n) (not= pause @latest)) (ec.os/poll [] 4) (recur (dec n))))
          (check pause @latest))
        (finally (d/unwatch pid)))
      (check 0 (count (d/subscribers c))))
    (let [r (review/run! c (assoc (request "over") :max-tokens 10) workers)]
      (check [:halted :token-limit 12] [(:status r) (:halt r) (:tokens r)]))
    (let [n (atom 0) r (review/run! c (assoc (request "short") :max-steps 1)
                          (assoc workers :check (fn [_ _] (swap! n inc) {:ok true})))]
      (check [:halted 0] [(:status r) @n]))
    (doseq [[id k] [["skip" :check] ["skip-verifier" :verify]]]
      (let [r (review/run! c (assoc (request id) :max-rounds 1)
                            (assoc workers k (fn [& _] {:ok true :status :skipped})))]
        (check [:objection [:abandon]] [(:status r) (:choices r)])
        (check :invalid-choice (:error (review/answer! c r approval)))
        (check :rejected (:status (review/answer! c r {:choice :abandon})))))
    (doseq [k [:check :verify]]
      (let [q (review/run! c (request (name k))
                          (assoc workers k (fn [& _] {:ok true :digest "another candidate"})))]
        (check :objection (:status q))
        (check k (get-in q [:objection :from]))))
    (let [req (request "revise") r (review/run! c req
              (assoc workers :verify (fn [_] {:ok false :objection "counterexample" :tokens 5})))]
      (check [:objection 13] [(:status r) (:tokens r)])
      (check :missing-proposal (:error (review/answer! c r {:choice :revise})))
      (check :prepare (:status (review/answer! c r {:choice :revise :proposal "fixed"})))
      (let [s (review/run! c {:id "revise"} workers)]
        (check [2 "fixed" nil] [(:round s) (:candidate s) (:objection s)])
        (check "counterexample" (get-in s [:events 2 :facts :objection :evidence :objection]))
        (check :stale-decision (:error (review/answer! c r {:choice :abandon})))))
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
      host (assoc workers :prepare (fn [_] (swap! builds inc) {:candidate "one"})
                          :publish (fn [req] (swap! writes conj (:effect-id req)) (throw "lost reply")))
      run #(review/run! % (request id) host)]
  (try
    (let [a (open) pending (try (run a) (finally (d/close! a)))
          c (open)]
      (try
        (check pending (run c))
        (check :awaiting-approval (:status pending))
        (doseq [invalid [{:digest "other"} {:target "other"} {:by ""} {:by "  "}]]
          (check :approval-mismatch (:error (review/answer! c pending (merge approval invalid)))))
        (let [choice (assoc approval :digest (:digest pending))
              prediction (review/preview c pending choice)]
          (check :publish (:status prediction))
          (check pending (review/view (d/db c) id))
          (check prediction
            (conditions/with-condition-handler
              (fn [_ _] [:invoke :approve choice])
              #(conditions/with-restarts (restarts c pending)
                 (fn [] (conditions/signal-condition {:type :review/decision :question pending})))))
          (check :stale-decision (:error (review/answer! c pending choice))))
        (check :reconciling (:status (run c)))
        (check :lookup (:missing (run c)))
        (check :reconciling (:status (review/run! c {:id id} (assoc host :lookup (fn [_] nil)))))
        (check pending (review/view (d/as-of (d/db c) (:basis pending)) id))
        (finally (d/close! c))))
    (let [c (open)]
      (try
        (let [r (review/run! c {:id id} (assoc host :lookup
                          (fn [req] (swap! answers conj (:effect-id req)) {:ok true :receipt "provider"})))]
          (check :published (:status r))
          (check "provider" (get-in r [:publish-result :receipt]))
          (check r (run c))
          (check 1 @builds)
          (check 1 (count @writes))
          (check @writes @answers)
          (check [:prepared :passed :verified :approve :unknown :unknown :confirmed]
                 (mapv :event (:events r))))
        (finally (d/close! c))))
    (finally (ec.io.files/rm-rf dir) (ec.io.files/rm-rf (str dir ".blobs")))))

;; A missing receipt requires a lookup before resubmission. Hold the same effect ID.
(let [c (d/connect) events (atom [])
      req (assoc (request "once") :max-rounds 1)
      host (assoc workers :publish (fn [r]
                            (swap! events conj [:send (:effect-id r)])
                            (if (= 1 (count @events)) {:ok true} {:ok true :released (:digest r)})))]
  (try
    (let [q (review/run! c req host)]
      (check #{:approve :abandon} (set (:choices q)))
      (check :invalid-choice (:error (review/answer! c q {:choice :revise :proposal "no"})))
      (check :publish (:status (review/answer! c q approval))))
    (check :reconciling (:status (review/run! c req host)))
    (check :reconciling (:status (review/run! c req host)))
    (check 1 (count @events))
    (doseq [bad [{:outcome :absent :receipt "contradiction"} {:outcome :absent :error :offline}
                 {:outcome :absent :digest "other"}]]
      (check :reconciling (:status (review/run! c req (assoc host :lookup (fn [_] bad))))))
    (check 1 (count @events))
    (let [lookup (fn [req] (swap! events conj [:lookup (:effect-id req)]) {:outcome :absent})]
      (check :published (:status (review/run! c req (assoc host :lookup lookup))))
      (check [:send :lookup :send] (mapv first @events))
      (check 1 (count (set (map second @events)))))
    (doseq [r [{:ok false :receipt "r"} {:ok true :error :offline :receipt "r"}
               {:ok true :released "other"} {:ok true :receipt "r" :digest "other"}]]
      (check false (boolean (model/confirmed? "here" r))))
    (finally (d/close! c))))

;; A receipt arrives at lease expiry. Only the new attempt may settle it.
(let [c (d/connect) v (clock/virtual 60) sends (atom 0)
      host (assoc workers :clock v
             :publish (fn [_] (swap! sends inc) (clock/advance! v 30000) {:ok true :receipt "late"})
             :lookup (fn [_] {:ok true :receipt "recovered"}))
      resume #(review/run! c {:id "expires"} host)]
  (try
    (let [q (review/run! c (request "expires") host)
          ready (review/answer! c q approval)
          stale (resume)]
      (check :publish (:status ready))
      (check :stale-attempt (:error stale))
      (check ready (dissoc stale :error))
      (check ready (review/view (d/db c) "expires"))
      (check :reconciling (:status (resume)))
      (let [done (resume)]
        (check :published (:status done))
        (check "recovered" (get-in done [:publish-result :receipt]))
        (check 1 @sends)))
    (finally (d/close! c))))

;; Rebuild the same choices in Enchant's workspace. A timeout only inspects.
(let [app (ui/mount! {:host "127.0.0.1" :port 0 :intents-only? true :view (fn [_] [:div "Review"])})
      c (d/connect)]
  (try
    (let [q (review/run! c (request "card") workers)
          card-id (:token q)
          show (fn []
                 (workspace/run-with-ui-restarts! app :review/decision (restarts c q) :inspect 0
                   #(conditions/signal-condition
                      {:type :review/decision :id card-id
                       :arg {:by "reviewer" :digest (:digest q) :target (:target q)}})))]
      (check q (show))
      (check q (review/view (d/db c) "card"))
      (workspace/resolve-ui-restart! app card-id :approve)
      (check :publish (:status (show)))
      (let [card (get-in (:world (ui/snapshot app)) [:ws/card card-id])]
        (check [:resolved :approve] [(:status card) (:choice card)])
        (check (conj (set (:choices q)) :inspect) (set (:options card))))
      (check :stale-decision (:error (show))))
    (finally (ui/stop! app) (d/close! c))))
