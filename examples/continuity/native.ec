(ns continuity.native
  (:require [ec.image :as img] [ec.image-owner :as owner] [ec.revision :as rev]
            [ec.live-service :as service] [ec.sync :as sync] [ec.ui.portable :as portable]
            [loom.parts :as p] [loom.motif.time :as time]))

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

(defn- repair [svc state]
  (let [im (service/image svc)
        candidate (release (:draft state) true)
        observed (service/inspect-receipt im :desk "disputed")
        before (:state (:service observed))
        order (:input (:receipt observed))
        amount (:cents order)
        result {:state {:gross-cents (+ (:gross-cents before) amount)} :reply {:charge amount}}
        witness (service/capture-example im :desk "disputed" result)]
    (when-not (:ok witness) (throw "receipt ancestry incomplete"))
    (rev/prepare (:files candidate) (conj (:examples candidate) (:canary witness)))))

(defn- seek [svc state value]
  (let [basis (if (int? value) value (first (ec.str/parse-int (str value))))]
    (when-not (and (int? basis) (<= 0 basis (img/latest-tx (service/image svc)))) (throw "Unknown transaction"))
    (assoc state :basis basis)))

(defn event [svc state [op arg value]]
  (try
    (case op
      :desk/select (assoc state :order arg :draft nil :trial nil :message "")
      :desk/seek (seek svc state (or value arg))
      :desk/history (update state :history-open not)
      :desk/code (update state :code-open not)
      :desk/now (assoc state :basis nil)
      :desk/day (assoc state :day arg)
      :desk/fork (let [im (service/image svc)
                       r (:revision (service/inspect-receipt im :desk (:order state)))]
                   (assoc state :draft (second (first (:files r))) :expected (select-keys (selection im) [:revision :activation])
                          :trial nil :message "Editing a private pricing revision"))
      :desk/edit (assoc state :draft (if (map? arg) (or (:value arg) (get arg "value")) arg) :trial nil :message "Draft changed")
      :desk/try (let [candidate (release (:draft state) true)
                      trial (service/replay (service/image svc) :desk (:order state) candidate {:protocol 2})]
                  (assoc state :trial trial :message "Candidate ran against the recorded input"))
      :desk/correct (let [candidate (repair svc state)
                          res (reconcile-rule! svc candidate)]
                      (assoc state :message (if (:ok res) "Correction recorded for days 10–19" (str (:error res)))))
      :desk/publish
      (let [candidate (repair svc state)
            res (service/publish! svc :desk [:repair (:expected state) (:id candidate)]
                                  (:expected state) candidate {:protocol 2 :schema 2
                                     :rebuild-from-receipts {:entry :recover-order :seed {:gross-cents 0}}})]
        (assoc state :message (if (:ok res) "Revision published" (str "Publication refused " (:error res)))))
      :desk/order (let [id (ec.crypto/hex-encode (ec.crypto/rand-bytes 8))
                        res (service/request! svc :desk id {:cents 1500})]
                    (assoc state :message (str "Order " id " returned " (:reply res))))
      :desk/retire
      (let [old (:revision (:receipt (service/inspect-receipt (service/image svc) :desk "first")))
            _ (service/release! svc :desk :retained-price)
            _ (service/release! svc :desk :counter)
            result (service/retire! svc :desk old)]
        (assoc state :message (if (:ok result) "Old live code retired. Receipts remain replayable."
                                (str "Retirement waiting for " (pr-str (:pins result))))))
      :desk/drain (let [res (service/drain! svc :desk :invoice)]
                    (assoc state :message (str "Original invoice returned " (:result res))))
      state)
    (catch e (assoc state :message (str e)))))

(defn- action [id label] (p/toolbar-action {:key id :on-click [id]} label))

(defn view [svc state]
  (let [im (service/image svc)
        basis (or (:basis state) (img/latest-tx im))
        world (img/as-of im basis)
        day (:day state)
        rule (get-in (img/world-at im basis day) [:pricing :rule])
        observed (get-in world [[:receipt :desk (:order state)] :value])
        receipts (sort-by :tx (keep (fn [[key rec]]
                                      (when (and (vector? key) (= :receipt (first key)) (= :desk (second key)))
                                        (:value rec))) world))
        source (get-in world [[:revision (:revision observed)] :value :files])
        moments (mapv (fn [e] {:label (str "Transaction " (:tx e))}) (:tx-log im))]
    (p/element :workspace {:key :desk}
      (p/element :bar
        (p/heading-text 1 "Continuity order desk")
        (p/element :cluster (action :desk/order "Take order") (action :desk/drain "Finish queued invoice")
                    (action :desk/retire "Retire old revision")))
      (p/element :workspace-pane
        (apply p/element :cluster
          (mapv (fn [r] (p/toolbar-action {:key (str "receipt-" (:id r)) :on-click [:desk/select (:id r)]
                                           :aria-pressed (= (:id r) (:order state))}
                                          (str "Order " (:id r)))) receipts))
        (p/heading-text 2 (str "Order " (:order state)))
        (p/element :prose (if observed (str "Charged " (cents (:reply observed)) " cents")
                             "Order had not been recorded"))
        (when observed (p/element :prose (str "Transaction " (:tx observed) " · serving revision " (subs (:revision observed) 0 12) " · input " (pr-str (:input observed)))))
        (p/element :prose (if rule (str "Effective pricing revision " (subs rule 0 12)) "No pricing rule recorded"))
        (when observed
          (p/element :cluster (action :desk/fork "Fork receipt")
            (action :desk/code (if (:code-open state) "Hide code" "Serving code"))))
        (action :desk/history (if (:history-open state) "Hide history" "Transaction history"))
        (when (:history-open state)
          (p/element :workspace-pane
            (time/scrubber {:id "recorded" :moments moments :at basis :to (fn [n] [:desk/seek n])
                            :on-input [:desk/seek [:from :value]] :close [:desk/now]})
            (p/segmented {:key :day :value day :options [[9 "Day 9"] [12 "Sale day 12"] [20 "Day 20"]]
                          :on-pick (fn [n] [:desk/day n])})))
        (when (and observed (:history-open state))
          (time/timeline
            {:label "Request ancestry"
             :events (mapv (fn [e] {:what (str "Order " (second (:eid e)))
                                     :to (str (cents (get-in e [:receipt :reply])) " cents")
                                     :when (str "Transaction " (get-in e [:receipt :tx]))})
                           (:events (service/ancestry im :desk (:order state))))}))
        (when (and observed (:code-open state))
          (apply p/element :workspace-pane
            (mapv (fn [[path code]] (p/element :document-paragraph (str path "  " code))) source))))
      (when (:draft state)
        (p/element :workspace-pane {:key :draft}
          (p/editable {:id "pricing-source" :label "Pricing function" :as :prose
                       :value (:draft state) :on-save [:desk/edit]})
          (action :desk/try "Replay order")
          (when (:trial state)
            (p/element :cluster
              (time/before-after {:from "receipt" :to "candidate"
                                  :things [{:title "Charge" :changes [{:label "Cents"
                                            :before (str (cents (:recorded (:trial state))))
                                            :after (str (cents (:reply (:trial state))))}]}]})
              (action :desk/correct "Record effective rule")
              (action :desk/publish "Publish revision")))))
      (p/element :prose (:message state)))))

(defn app-spec [svc]
  {:id :continuity :title "Continuity" :ns 'continuity.native
   :state {:order "disputed" :day 12 :basis nil}
   :view (fn [s] (view svc s))
   :on-event (fn [s ev] (event svc s ev))})

(defn start! [opts]
  (let [svc (boot! (:dir opts))]
    (try (assoc (portable/run! (app-spec svc)
                  (assoc opts :new-view (fn [] (app-spec svc)) :observe (:image (:writer svc)) :http (fn [request]
                                      (when (and (= "POST" (:method request)) (= "/history" (:path request)))
                                        (sync/serve-history (service/image svc) (:body request)))))) :service svc)
         (catch e (service/close! svc) (throw e)))))
