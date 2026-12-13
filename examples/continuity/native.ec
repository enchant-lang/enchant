(ns continuity.native
  (:require [clojure.string :as str] [ec.data.history :as img] [ec.data.history.owner :as owner] [ec.dev.live.realm.revision :as rev]
            [ec.runtime.service :as service] [ec.runtime.cluster.sync :as sync] [ui.render.portable :as portable]
            [ui.components :as p] [ui.patterns.activity :as time] [enchant.review :as review] [continuity.studio :as studio]))

(def correct-price "(defn price [cents] cents)")
(def faulty-price "(defn price [cents] (+ cents 1))")

(defn release [price modern?]
  (let [field (if modern? ":gross-cents" ":total")
        value (if modern? "(:cents order)" "order")
        reply (if modern? "{:charge amount}" "amount")
        files [["price.ec" price]
               ["valid.ec" (str "(defn valid [s] (and (int? (" field " s)) (>= (" field " s) 0)))")]
               ["migrate.ec" (str "(defn migrate [s] {" field " (get s :gross-cents (get s :total 0))})")]
               ["restore.ec" "(defn restore [s] {:total (:gross-cents s)})"]
               ["decode.ec" "(defn decode [protocol order] (if (= protocol 1) {:cents order} order))"]
               ["encode.ec" "(defn encode [protocol reply] (if (= protocol 1) (:charge reply) reply))"]
               ["recover-order.ec" "(defn recover-order [s receipt] (let [r (:reply receipt)] {:gross-cents (+ (:gross-cents s) (if (map? r) (:charge r) r))}))"]
               ["handle.ec" (str "(defn handle [s order] (let [amount (price " value ")] {:state {"
                                  field " (+ (" field " s) amount)} :reply " reply "}))")]]]
    (rev/prepare files [[:valid [(if modern? {:gross-cents 0} {:total 0})] true]])))

(defn boot!
  "Open the desk. Seed once, keeping the wrong order, original lease and pending job."
  ([] (boot! nil))
  ([dir]
   (let [svc (service/open! dir)]
     (try
       (when-not (get-in (img/current-world (service/image svc)) [:desk/seed :complete])
         (let [a (release correct-price false)
               b (release faulty-price true)
               ensure! (fn [r] (when (= false (:ok r)) (throw (str "desk setup refused " r))))]
           (ensure! (service/publish! svc :desk :open nil a {:initial-state {:total 0} :schema 1 :protocol 1}))
           (ensure! (service/acquire! svc :desk :counter))
           (ensure! (service/acquire! svc :desk :retained-price :price))
           (ensure! (service/enqueue! svc :desk :invoice :price [1500]))
           (ensure! (service/request! svc :desk "first" 900 :counter))
           (ensure! (service/publish! svc :desk :upgrade (:id a) b {:schema 2 :protocol 2 :migration {:backward :restore :samples [{:total 0}]}}))
           (ensure! (service/request! svc :desk "disputed" {:cents 1500} nil [:desk "first"]))
           (ensure! (owner/change! (:writer svc) nil
                      (fn [_] [[[:add :pricing :rule (:id b)] [:add :desk/seed :complete true]] nil])))))
       svc
       (catch e (service/close! svc) (throw e))))))

(defn- selection [im] (get-in (img/current-world im) [[:service :desk] :value]))
(defn- cents [r] (if (map? r) (:charge r) r))

(defn- reconcile-rule! [svc candidate]
  (owner/change! (:writer svc) nil
    (fn [im]
      (if (= (:id candidate) (get-in (img/world-at im (img/latest-tx im) 12) [:pricing :rule]))
        [nil :known]
        [[[:add :pricing :rule (:id candidate)] [:add [:revision (:id candidate)] :value
                   (or (get-in (img/current-world im) [[:revision (:id candidate)] :value]) candidate)]]
         :corrected [10 20]]))))

(defn- price-test [im order-id]
  (let [observed (service/inspect-receipt im :desk order-id)
        before (:state (:service observed))
        amount (get-in observed [:receipt :input :cents])
        result {:state {:gross-cents (+ (:gross-cents before) amount)} :reply {:charge amount}}
        witness (service/capture-example im :desk order-id result)]
    (when-not (:ok witness) (throw "receipt ancestry incomplete"))
    (:canary witness)))

(defn- verify-price [candidate examples]
  (rev/prepare (:files candidate) (into (:examples candidate) examples)))

(defn- repair [svc state]
  (verify-price (release (:draft state) true) [(price-test (service/image svc) "disputed")]))

(defn- seek [svc state value]
  (let [basis (if (int? value) value (first (ec.str/parse-int (str value))))]
    (when-not (and (int? basis) (<= 0 basis (img/latest-tx (service/image svc)))) (throw "Unknown transaction"))
    (assoc state :basis basis)))

(defn- money [n]
  (let [v (abs n) frac (rem v 100)]
    (str (when (neg? n) "−") "$" (quot v 100) "." (when (< frac 10) "0") frac)))

(defn- order-amount [receipt]
  (let [input (:input receipt)] (if (map? input) (:cents input) input)))

(defn- open-draft [svc state suggested?]
  (let [im (service/image svc)
        r (:revision (service/inspect-receipt im :desk (:order state)))]
    (assoc state :draft (if suggested? correct-price (second (first (:files r))))
           :expected (select-keys (selection im) [:revision :activation])
           :editor-open (not suggested?) :trial nil :published nil :corrected nil :message nil)))

(defn- replay-draft [svc state]
  (let [trial (service/replay (service/image svc) :desk (:order state)
                              (release (:draft state) true) {:protocol 2})]
    (assoc state :trial trial :editor-open (not (:ok trial)) :message (when-not (:ok trial) (str "Replay failed — " (:error trial))))))

(defn- publish-repair! [svc expected candidate]
  (service/publish! svc :desk [:repair expected (:id candidate)] expected candidate
                    {:protocol 2 :schema 2 :rebuild-from-receipts {:entry :recover-order :seed {:gross-cents 0}}}))

(defn- rule-charge [im basis day amount]
  (let [world (img/world-at im basis day)
        rule (get-in world [:pricing :rule])]
    (rev/invoke (get-in world [[:revision rule] :value]) :price [amount])))

(defn- checkpoint [im tx label]
  (let [w (img/as-of im tx) active (get-in w [[:service :desk] :value])]
    {:tx tx :label label :total (get-in active [:state :gross-cents])
     :price (second (first (get-in w [[:revision (:revision active)] :value :files])))
     :invoice (get-in w [[:job :desk :invoice] :value :status])}))

(defn- run-experiment [im source extra-test]
  (let [basis (:tx (first (filter (fn [entry] (some #{[:add :desk/seed :complete true]} (:datoms entry))) (:tx-log im))))
        fork (service/fork-at im basis)]
    (try
      (let [start (service/image fork)
            archived (service/replay start :desk "disputed")
            candidate (release source true)
            replay (service/replay start :desk "disputed" candidate {:protocol 2})
            _ (when-not (and (:ok archived) (:ok replay)) (throw "The archived runtime is unavailable."))
            tests (cond-> [(price-test start "disputed")] extra-test (conj extra-test))
            prepared (try {:revision (verify-price candidate tests)}
                          (catch e (if (str/includes? (str e) "candidate failed") {:rejection (str e)} (throw e))))
            published (when-let [r (:revision prepared)]
                        (publish-repair! fork (select-keys (selection start) [:revision :activation]) r))
            _ (when (and published (not (:ok published))) (throw (pr-str published)))
            corrected (when published (reconcile-rule! fork (:revision prepared)))
            _ (when (and corrected (not (:ok corrected))) (throw (pr-str corrected)))
            amount (order-amount (:receipt (service/inspect-receipt start :desk "disputed")))
            probe 3000
            next-order (service/request! fork :desk "rehearsal-order" {:cents probe})
            invoice (service/drain! fork :desk :invoice)
            _ (when-not (and (:ok next-order) (= :done (:status invoice))) (throw "Branch execution did not finish."))
            after (service/image fork)
            old (service/replay after :desk "disputed")
            _ (when-not (:ok old) (throw (pr-str old)))
            head (img/latest-tx after)]
        {:accepted (boolean published) :rejection (:rejection prepared) :basis basis :head head
         :test-count (count tests) :probe probe
         :probe-candidate (when extra-test (cents (:reply (rev/invoke candidate :handle (second extra-test)))))
         :failure-input (when (:rejection prepared) (if (= amount (cents (:reply replay))) probe amount))
         :missed-test (when (and published (not= probe (cents (:reply next-order)))) (price-test after "rehearsal-order"))
         :recorded-input amount :recorded (cents (:reply archived)) :candidate (cents (:reply replay))
         :new-charge (cents (:reply next-order)) :receipt-charge (cents (:reply old))
         :invoice-charge (:result invoice) :invoice-revision (:revision invoice)
         :activation (:tx published) :new-tx (:tx next-order)
         :frames (vec (keep identity [(checkpoint after basis "Fork opened")
                       (when published (checkpoint after (:tx published) "Code activated"))
                       (when published (checkpoint after (dec (:tx next-order)) "History corrected"))
                       (checkpoint after (:tx next-order) "Order served")
                       (checkpoint after head "Invoice finished")]))
         :days (mapv (fn [day] [day (rule-charge after basis day amount)
                                    (rule-charge after head day amount)]) [9 12 20])})
      (finally (service/close! fork)))))

(defn event [svc state [op arg value]]
  (try
    (case op
      :studio/reset (dissoc state :experiment :studio-test :studio-step :studio-source :studio-edit :message)
      :studio/repair (assoc state :studio-source correct-price :studio-step 0 :studio-edit false :message nil
                            :experiment (run-experiment (service/image svc) correct-price (:studio-test state)))
      :studio/capture (if-let [test (get-in state [:experiment :missed-test])]
                        (assoc state :studio-step 0 :studio-test test :message nil
                          :experiment (run-experiment (service/image svc) (or (:studio-source state) studio/flat-price) test))
                        state)
      :studio/source (assoc state :studio-source (if (map? arg) (or (:value arg) (get arg "value")) arg) :experiment nil :message nil)
      :studio/step (assoc state :studio-step arg)
      :studio/edit (update state :studio-edit not)
      :studio/run (let [source (or (:studio-source state) studio/flat-price)]
                    (assoc state :studio-step 0 :experiment (run-experiment (service/image svc) source (:studio-test state)) :message nil))
      :desk/select (assoc state :journal-open false :order arg :draft nil :trial nil :code-open false :message nil
                          :page (if (= :history (:page state)) :history :review))
      :desk/page (assoc state :page arg :message nil)
      :desk/at-receipt (assoc (seek svc state arg) :page :history :message nil)
      :desk/rule-history (assoc state :page :history :basis nil :day 12 :message nil)
      :desk/editor (assoc state :editor-open true :trial nil :message nil)
      :desk/journal (update state :journal-open not)
      :desk/discard (assoc state :draft nil :trial nil :message nil)
      :desk/seek (seek svc state (or value arg))
      :desk/history (assoc state :page :history)
      :desk/code (update state :code-open not)
      :desk/now (assoc state :basis nil)
      :desk/day (assoc state :day arg)
      :desk/fork (open-draft svc state false)
      :desk/preview (replay-draft svc (open-draft svc state true))
      :desk/edit (assoc state :draft (if (map? arg) (or (:value arg) (get arg "value")) arg)
                        :trial nil :published nil :corrected nil :message "Draft saved. Replay it to compare the charge.")
      :desk/try (replay-draft svc state)
      :desk/correct (let [candidate (repair svc state)
                          res (reconcile-rule! svc candidate)]
                      (assoc state :corrected (:ok res) :message (if (:ok res) "Correction recorded for days 10–19." (str (:error res)))))
      :desk/publish
      (let [candidate (repair svc state)
            res (publish-repair! svc (:expected state) candidate)]
        (assoc state :published (:ok res) :message (if (:ok res) "Revision published. New orders now use this pricing rule." (str "Publication refused " (:error res)))))
      :desk/order (let [id (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 8))
                        res (service/request! svc :desk id {:cents 1500})]
                    (assoc state :message (if (:ok res) (str "Test order charged " (money (cents (:reply res))) ". Its receipt is in the journal.") (str "Order failed — " (:error res)))))
      :desk/retire
      (let [old (:revision (:receipt (service/inspect-receipt (service/image svc) :desk "first")))
            _ (service/release! svc :desk :retained-price)
            _ (service/release! svc :desk :counter)
            result (service/retire! svc :desk old)]
        (assoc state :message (if (:ok result) "Old live code retired. Receipts remain replayable."
                                (str "Retirement waiting for " (pr-str (:pins result))))))
      :desk/drain (let [res (service/drain! svc :desk :invoice)]
                    (assoc state :message (if (int? (:result res)) (str "Invoice completed for " (money (:result res)) ".") (str "Invoice result — " (pr-str res)))))
      state)
    (catch e (assoc state :message (str e)))))

(defn- action [id label weight]
  (p/button {:key id :on-click [id] :tone (if (= weight :solid) :accent :neutral) :weight weight} label))

(defn- receipt-name [r]
  (case (:id r) "first" "Opening order" "disputed" "Disputed order" "Order"))

(defn- receipt-detail [r]
  (let [delta (- (cents (:reply r)) (order-amount r))]
    (str "Entry " (:tx r) " · " (cond (pos? delta) (str (money delta) " over")
                                       (neg? delta) (str (money (abs delta)) " under")
                                       :else "Charged as ordered"))))

(defn- receipt-journal [world state]
  (let [receipts (reverse (sort-by :tx (keep (fn [[key rec]]
                     (when (and (vector? key) (= :receipt (first key)) (= :desk (second key)))
                       (:value rec))) world)))]
    (p/element :review-journal {:data-open (str (boolean (:journal-open state)))}
      (p/element :review-journal-toggle {:key :journal :type "button" :aria-expanded (str (boolean (:journal-open state)))
                                         :aria-controls "receipt-list" :on-click [:desk/journal]}
        (p/element :text "Choose receipt") (p/element :code (if (:journal-open state) "Close ↑" (str (count receipts) " ↓"))))
      (p/element :review-journal-heading (p/element :review-label (str (count receipts) (if (= 1 (count receipts)) " receipt" " receipts")))
      (p/element :title "Order journal"))
      (if (seq receipts)
        (apply p/element :review-journal-list {:id "receipt-list"}
          (mapv (fn [r] (review/journal-row (str "receipt-" (:id r)) (= (:id r) (:order state))
                            [:desk/select (:id r)] (receipt-name r) (receipt-detail r) (money (cents (:reply r))))) receipts))
        (p/element :prose "No receipts had been recorded at this entry.")))))

(defn- pricing-code [source]
  (apply p/element :stack
    (mapv (fn [[path code]] (p/element :group (p/element :review-label path)
                                               (p/element :review-code code))) source)))

(defn- receipt-review [world state r]
  (let [amount (order-amount r) charged (cents (:reply r)) delta (- charged amount)]
    (p/element :review-card {:key :receipt-review}
      (p/element :review-label (str (receipt-name r) "  /  Entry " (:tx r)))
      (p/element :title (cond (= delta 1) "A one-cent overcharge" (zero? delta) "The charge matches"
                              (pos? delta) (str "Overcharged by " (money delta)) :else (str "Undercharged by " (money (abs delta)))))
      (review/metrics [["Order amount" (money amount)] ["Recorded charge" (money charged)]])
      (p/element :prose (if (zero? delta)
        "The recorded charge equals the amount on the order. Inspect the pricing code or try a different rule."
        "Try charging the order amount exactly. A private replay shows what the same order would have cost."))
      (p/element :cluster
        (action :desk/preview "Preview corrected charge" :solid)
        (action :desk/fork "Edit pricing code" :plain))
      (p/divider)
      (p/element :group (p/element :review-label "Rule used on this receipt")
        (p/element :review-code (second (first (get-in world [[:revision (:revision r)] :value :files]))))
        (p/element :cluster
          (action :desk/code (if (:code-open state) "Hide source files" "Inspect source files") :plain)
          (p/button {:weight :plain :on-click [:desk/at-receipt (:tx r)]} "See this point in time")))
      (when (:code-open state) (pricing-code (get-in world [[:revision (:revision r)] :value :files]))))))

(defn- draft-review [state r]
  (let [trial (:trial state) ok (:ok trial)
        ready (and ok (= (order-amount r) (cents (:reply trial))))]
    (p/element :review-card {:key :private-replay}
      (p/element :review-label (str "Private replay  /  " (receipt-name r)))
      (p/element :title (if ok "Compare the charges" "Edit the pricing rule"))
      (when ok (review/metrics [["Recorded charge" (money (cents (:recorded trial)))]
                                ["With your rule" (money (cents (:reply trial)))]]))
      (when ok (p/element :prose (if ready "The replay matches the order amount. The original receipt stays in the journal."
                                          "The replay still differs from the order amount. Edit the rule and replay again.")))
      (when (and ok (not (:editor-open state))) (p/element :cluster (action :desk/editor "Edit draft code" :plain)))
      (when (:editor-open state)
        (p/element :group
          (p/element :review-label "Pricing function · price.ec")
          (p/editable {:id "pricing-source" :label "Pricing function" :as :prose :value (:draft state) :on-save [:desk/edit]})
          (p/element :hint "Tap outside the code to save, or press Ctrl+Enter. Then replay the order.")
          (p/element :cluster (action :desk/try "Replay this order" :solid))))
      (when ready
        (p/element :group
          (p/element :heading "Apply this rule")
          (p/element :prose "Publishing sets the price for new orders. Recording a correction changes which rule applies to days 10–19 in history.")
          (p/element :cluster
            (if (:published state) (p/badge {:tone :success} "Published") (action :desk/publish "Publish for future orders" :solid))
            (if (:corrected state) (action :desk/rule-history "See correction in history" :plain) (action :desk/correct "Record for days 10–19" :plain)))))
      (p/element :cluster (action :desk/discard "Back to receipt" :plain)))))

(defn- journal-moment [entry]
  (let [keys (mapv second (:datoms entry))
        ids (keep (fn [k] (when (vector? k) k)) keys)
        find-id (fn [kind] (first (filter (fn [k] (= kind (first k))) ids)))
        receipt (find-id :receipt) activation (find-id :activation)
        job (find-id :job) client (find-id :client)]
    {:label (cond receipt (str "Recorded " (receipt-name {:id (nth receipt 2) :tx (:tx entry)}))
                  activation (case (nth activation 2) :open "Opened the order desk" :upgrade "Updated the pricing code" "Published a revision")
                  (some #{:pricing} keys) "Recorded an effective pricing rule"
                  job "Updated the queued invoice" client "Updated a retained service handle"
                  :else "Updated the service")
     :by (str "Entry " (:tx entry)) :when "Order desk"}))

(defn- history-review [im state basis r]
  (let [day (:day state)
        id (get-in (img/world-at im basis day) [:pricing :rule])
        files (get-in (img/as-of im basis) [[:revision id] :value :files])
        price (second (first files))]
    (p/element :review-card
      (p/element :review-label "Recorded history")
      (p/element :title "What was known when?")
      (p/element :prose "Move the slider to a recorded change. Then pick a day to see which pricing rule applied.")
      (time/scrubber {:id "recorded" :moments (mapv journal-moment (:tx-log im)) :show-hints? false
                      :at basis :to (fn [n] [:desk/seek n]) :on-input [:desk/seek [:from :value]]
                      :close (if (:basis state) [:desk/now] [:desk/page :review])})
      (p/element :review-label "Effective day")
      (p/segmented {:key :day :value day :options [[9 "Day 9"] [12 "Day 12"] [20 "Day 20"]]
                    :on-pick (fn [n] [:desk/day n])})
      (p/element :heading (str "Pricing on day " day))
      (p/element :prose (cond (= price correct-price) "Charge the order amount."
                              (= price faulty-price) "Add one cent to the order amount."
                              id "A custom pricing rule was recorded." :else "No pricing rule had been recorded for this day."))
      (when price (p/element :review-code price))
      (if r
        (p/element :group (p/element :review-label (str (receipt-name r) " · Linked receipts"))
          (time/timeline {:label "Linked receipts"
            :events (mapv (fn [e] {:what (receipt-name (:receipt e)) :to (money (cents (get-in e [:receipt :reply])))
                                    :when (str "Entry " (get-in e [:receipt :tx]))})
                          (:events (service/ancestry im :desk (:order state))))}))
        (p/element :hint "The selected order had no receipt at this entry.")))))

(defn- service-tools []
  (p/element :review-card
    (p/element :review-label "Live service")
    (p/element :title "Operate the desk")
    (p/element :group (p/element :heading "Place a test order")
      (p/element :prose "Send a $15.00 order through the published rule and add its receipt to the journal.")
      (p/element :cluster (action :desk/order "Place $15.00 order" :solid)))
    (p/divider)
    (p/element :group (p/element :heading "Finish the earlier invoice")
      (p/element :prose "Run the queued invoice with the pricing revision it originally captured.")
      (p/element :cluster (action :desk/drain "Finish queued invoice" :plain)))
    (p/divider)
    (p/element :group (p/element :heading "Retire the old code")
      (p/element :prose "Release the old service handles. Retirement waits for the invoice to finish and keeps past receipts replayable.")
      (p/element :cluster (action :desk/retire "Retire old revision" :plain)))))

(defn view [svc state]
  (let [im (service/image svc) page (or (:page state) :studio)
        basis (if (= page :history) (or (:basis state) (img/latest-tx im)) (img/latest-tx im))
        world (img/as-of im basis) r (get-in world [[:receipt :desk (:order state)] :value])]
    (if (= page :studio)
      (let [{:keys [receipt revision service]} (service/inspect-receipt im :desk "disputed")
            then (img/as-of im (:basis receipt))
            invoice (get-in then [[:job :desk :invoice] :value])]
        (studio/view state {:input (order-amount receipt) :recorded (cents (:reply receipt)) :tx (:tx receipt)
                            :source (second (first (:files revision))) :correct correct-price
                            :ledger (get-in service [:state :gross-cents]) :schema (:schema service)
                            :invoice (first (:args invoice)) :invoice-revision (:revision invoice)} money))
      (p/element :review-page {:key :desk}
      (p/element :review-width
        (p/element :review-head (p/element :review-brand "Continuity")
          (p/button {:key :studio :weight :plain :on-click [:desk/page :studio]} "Replay studio"))
        (p/element :review-intro
          (p/element :display "Order desk")
          (p/element :prose "Follow a charge from its receipt to the code that priced it."))
        (p/element :review-nav {:aria-label "Order desk views"}
          (review/tab :review "Order review" (= page :review) [:desk/page :review])
          (review/tab :history "Time travel" (= page :history) [:desk/page :history])
          (review/tab :tools "Service tools" (= page :tools) [:desk/page :tools]))
        (p/element :review-columns
          (receipt-journal world state)
          (p/element :group
            (when (seq (:message state)) (p/element :review-status {:role "status"} (:message state)))
            (case page
              :tools (service-tools)
              :history (history-review im state basis r)
              (if (:draft state) (draft-review state r) (receipt-review world state r))))))))))

(defn app-spec [svc]
  {:id :continuity :title "Continuity · Replay studio" :theme :ledger :ns 'continuity.native
   :state {:page :studio :order "disputed" :day 12 :basis nil}
   :on-document-open (fn [s] (assoc s :page :studio :message nil))
   :view (fn [s] (view svc s))
   :on-event (fn [s ev] (event svc s ev))})

(defn start! [opts]
  (let [svc (boot! (:dir opts))]
    (try (assoc (portable/run! (app-spec svc)
                  (assoc opts :new-view (fn [] (app-spec svc)) :observe (:image (:writer svc)) :http (fn [request]
                                      (when (and (= "POST" (:method request)) (= "/history" (:path request)))
                                        (sync/serve-history (service/image svc) (:body request)))))) :service svc)
         (catch e (service/close! svc) (throw e)))))
