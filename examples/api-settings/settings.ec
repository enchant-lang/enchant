(ns settings
  (:require [clojure.string] [integrations.preview :as access] [dev.connections.demo :as demo] [datom :as d]
            [dev.connections.components :as cx] [ui.components :as p]))

;; One demo process. Scope every Datom query to this viewer and workspace.
(defonce ledger (access/open-ledger))
(defn fresh []
  {:session (ec.sys/unique-id) :mode :personal :page :home :index 0
   :selected {} :decisions {} :activity {} :theme :loom})

(def statuses
  {:review "Needs review" :once "One use left" :spent "Used once" :allowed "Allowed"
   :pending "Awaiting approval" :revoked "Revoked" :denied "Declined"
   :disconnected "Sign in needed" :missing-operation "Service missing" :requested "Requested"})

(def messages
  {:once "Access ends after one attempt, even if the app fails."
   :allowed "This app can repeat this lookup until you revoke access."
   :pending "An Ora Hub administrator must approve this request. You can still withdraw it."
   :spent "The app needs fresh permission to run again."
   :revoked "Future calls are blocked. Data already shared cannot be recalled."
   :denied "This app has no access."
   :disconnected "Confirm your account with GitHub first. You decide what to share afterwards."
   :requested "We saved your suggestion in this preview."})

(def cards
  (into {} (for [m [:personal :managed]] [m (mapv #(demo/card m %) demo/examples)])))

(defn selection [s i]
  (get (:selected s) [(:mode s) i] 0))

(defn item [s i j]
  (let [k [(:mode s) i j] c (get-in cards [(:mode s) i])]
    (merge c {:id k :status (:initial c) :revision 0 :resource (get (:resources c) j)}
           (get (:decisions s) k))))

(defn current [s] (item s (:index s) (selection s (:index s))))

(defn allowed [s]
  (vec (for [[[m i j] decision] (:decisions s)
             :when (and (= m (:mode s)) (contains? #{:once :allowed} (:status decision)))]
         (item s i j))))

(defn decide [s c b]
  (let [[mode i j] (:id c)
        {:keys [host request]} (demo/fixture mode (nth demo/examples i))
        host (update host :space #(str % "/" (:session s)))
        request (assoc request :resource (:resource c))
        plan (access/prepare host request)
        expected [(:scope plan) (:revision c)]
        action (:action b)
        r (cond
            (= :missing-operation (:error plan)) {:status (:target b) :revision (inc (:revision c))}
            (= :run action) (access/run! ledger host request expected demo/answer (ec.core.time/system-time :second))
            :else (access/apply! ledger plan expected (:role b) action))
        state (if (:error plan) r (access/current (d/db ledger) plan))]
    (-> s
        (assoc-in [:decisions (:id c)] (assoc state :result (:ok r) :error (:error r)))
        (update-in [:activity mode]
          (fn [rows] (vec (take 50 (cons {:app (:app c) :resource (:resource c)
                                          :action (if (:error r) "Request refused" (:label b))
                                          :status (:status state)} rows))))))))

(defn event [s ev]
  (let [[tag op v x rev] ev c (current s)]
    (if (not= :settings tag) s
      (case op
        :workspace (assoc s :mode v :page :home :index 0)
        :page (assoc s :page v)
        :select (-> s (assoc :index v :page :detail) (assoc-in [:selected [(:mode s) v]] x))
        :reset (fresh)
        :demo-key (-> s (assoc :page :home) (assoc-in [:keys (:mode s)] v))
        :decide (if-let [b (some #(when (= (:action %) v) %)
                                  (demo/buttons (:mode s) (:status c)))]
                  (if (and (= x (:id c)) (= rev (:revision c))) (decide s c b) s) s)
        s))))

(defn choice [key label selected ev]
  (p/button {:key key :on-click ev :aria-pressed (str selected)
             :tone (if selected :accent :neutral) :weight (if selected :soft :plain)} label))

(defn actions [s c]
  (let [bs (demo/buttons (:mode s) (:status c))]
    (apply p/element :cluster
      (mapv (fn [b]
              (let [action (:action b)
                    primary (contains? #{:once :run :ask :link :review :request-provider} action)]
                (p/button {:key action :on-click [:settings :decide action (:id c) (:revision c)]
                           :tone (cond primary :accent (= action :revoke) :danger :else :neutral)
                           :weight (if primary :solid :soft)} (get {:link "Connect GitHub" :run "Try it now"} action (:label b)))))
            (sort-by #(if (= :run (:action %)) 0 1) bs)))))

(defn detail [s c]
  (let [[m i j] (:id c) status (:status c) known (:provider c)]
    (p/element :panel {:key :detail}
      (p/element :spread
        (cx/identity-row (get ["calendar" "github" "weather"] i) (:app c) (or known "Weather") false)
        (p/badge {:tone (cond (contains? #{:once :allowed} status) :success
                              (contains? #{:review :pending :disconnected} status) :warning
                              :else :neutral) :role "status"} (statuses status)))
      (p/element :group
        (p/element :title (or (:title c) "Weather isn’t available yet"))
        (p/element :prose (or (when (= 0 i) "Daybook can see when you’re free to meet tomorrow.") (:description c) "Trail Guide needs a local forecast. You can suggest adding a weather service.")))
      (when known
        (p/element :group
          (p/element :heading (str "Choose a " (clojure.string/lower-case (:field c))))
          (apply p/element :cluster
            (map-indexed (fn [n label] (choice label label (= n j) [:settings :select i n]))
                         (:resources c)))))
      (p/element :connection-note
        (p/element :heading "What stays private")
        (p/element :meta (or (:limit c) "Only the app and service names are included. No location is shared.")))
      (when-let [msg (or (messages status)
                         (when (= status :review)
                           (if (= m :managed) "Your team administrator reviews this request."
                             "You can change access anytime.")))]
        (p/element :meta msg))
      (when-let [result (:result c)]
        (p/element :card {:aria-live "polite"}
          (p/element :caption (str "Shared with " (:app c)))
          (p/element :heading result)))
      (when (:error c) (p/element :meta "Access changed. Review the current selection."))
      (actions s c))))

(defn permissions [grants]
  (if (empty? grants) (p/element :panel (p/element :prose "No apps have permission here."))
    (apply p/element :stack
      (mapv (fn [c]
              (let [[_ i j] (:id c)]
                (p/element :card {:key (pr-str (:id c))}
                  (p/element :spread
                    (p/element :heading (str (:app c) " · " (:title c)))
                    (p/button {:on-click [:settings :select i j]} "Manage"))
                  (p/element :meta (str (:account c) " · " (:resource c) " · " (statuses (:status c)))))))
            grants))))

(defn activity [rows]
  (if (empty? rows) (p/element :panel (p/element :prose "Your decisions and app uses will appear here."))
    (apply p/element :panel
      (mapv (fn [r]
              (p/element :spread
                (p/element :group (p/element :heading (:app r)) (p/element :meta (:resource r)))
                (p/element :meta (str (:action r) " · " (statuses (:status r))))))
            rows))))

(defn service [s i id label subtitle ready-label]
  (let [j (selection s i) c (item s i j) status (:status c)
        connected? (not (contains? #{:missing-operation :requested :disconnected} status))]
    (cx/row id label
      (cond (= :pending status) "Waiting for approval"
            (= :requested status) "Service requested"
            (= :spent status) "Permission used"
            (and (= 1 i) (= status :review)) "Release Notes wants issue counts"
            (= :denied status) "Access declined"
            (= :revoked status) "Access revoked"
            (contains? #{:allowed :once} status) (str (:app c) " has access")
            :else subtitle)
      (and connected? (not (contains? #{:review :pending :denied :revoked} status)))
      (cond (= status :review) "Review" (= status :disconnected) "Connect"
            (= status :missing-operation) "Suggest" :else ready-label)
      [:settings :select i j])))

(defn home [s]
  (let [work? (= :managed (:mode s)) key? (get-in s [:keys (:mode s)])]
    (p/element :stack
      (cx/intro "Connections" (if work? "Manage the services you use at Ora Hub." "Connect your accounts and choose what apps can see."))
      (p/element :section
        (p/element :heading "Apps and accounts")
        (p/element :connection-list
          (service s 0 "calendar" "Google Calendar" "Daybook wants to check free time" "Manage")
          (service s 1 "github" "GitHub" "Release Notes needs issue counts" "Manage")))
      (p/element :section
        (p/element :heading "Other services")
        (p/element :connection-list
          (cx/row "openai" "OpenAI" (if key? "Demo key saved" "Use your own API key") key?
                  (if key? "Manage" "Add key") [:settings :page :key])
          (service s 2 "weather" "Weather" "Trail Guide needs a forecast" "View")))
      (p/element :cluster
        (p/button {:weight :plain :on-click [:settings :page :allowed]}
          (str "App access (" (count (allowed s)) ")"))
        (p/button {:weight :plain :on-click [:settings :page :activity]} "History")))))

(defn key-panel [s]
  (let [saved (get-in s [:keys (:mode s)])]
    (p/element :panel
      (cx/identity-row "openai" "OpenAI" "api.openai.com" false)
      (p/element :title (if saved "Demo key saved" "Add an API key"))
      (p/element :prose (if saved "Removing the key stops future requests."
        "In Settings, a private window opens for your key. This preview uses a sample key."))
      (p/element :cluster
        (p/button {:tone (if saved :danger :accent) :weight :solid :on-click [:settings :demo-key (not saved)]}
          (if saved "Remove key" "Use sample key"))))))

(defn view [s]
  (let [m (:mode s) page (:page s)]
    (cx/shell (cx/switcher (= m :managed))
      (when (not= :home page)
        (p/element :cluster (p/button {:weight :plain :on-click [:settings :page :home]} "‹ Connections")))
      (case page
        :allowed (p/element :section (p/element :title "App access") (permissions (allowed s)))
        :activity (p/element :section (p/element :title "History") (activity (get-in s [:activity m])))
        :detail (detail s (current s))
        :key (key-panel s)
        (home s))
      (p/element :spread
        (p/element :hint "Preview · Sample accounts only")
        (p/button {:weight :plain :on-click [:settings :reset]} "Reset")))))

(defn spec []
  {:id :connected-apps :ns 'settings :title "Connected apps · Enchant" :theme (cx/checked-theme)
   :state (fresh) :view (fn [s] (view s)) :on-event (fn [s ev] (event s ev))})

(defn options [opts]
  (assoc opts :web-clicks #{:settings} :new-view (fn [] (spec))))
