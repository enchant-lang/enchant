;; Fixture installation for the terminal and the Loom Settings app.
(ns ^:native workbench.settings.demo
  (:require [integrations.preview :as access]
            [datom :as d]
            [veritas :as v]
            [clojure.string :as str]))

(def catalog
  {"calendar.free" {:provider "Calendar" :revision "1" :effect :read
                    :title "Check free time" :field "Calendar"
                    :description "Daybook wants to find a free hour tomorrow. It can see availability only."
                    :limit "Event titles, guests and notes stay private. It cannot change events."
                    :resource (v/one-of "My calendar" "Family calendar")
                    :result (v/one-of "Free from 2 to 3 pm" "No free hour tomorrow")}
   "github.count" {:provider "GitHub" :revision "1" :effect :read
                   :title "Count open issues" :field "Repository"
                   :description "Release Notes wants the open issue count for one repository."
                   :limit "Code, issue text and other repositories stay private. It cannot post or edit."
                   :resource (v/one-of "studio/atlas" "studio/harbor")
                   :result (v/one-of "7 open issues" "3 open issues")}})

(def examples
  [{:app "Daybook" :operation "calendar.free" :account "Sam" :work "Studio" :connected? true}
   {:app "Release Notes" :operation "github.count" :account "Sam" :work "Studio" :connected? false}
   {:app "Trail Guide" :operation "weather.forecast" :account "Sam" :work "Studio" :connected? false}])

(defn fixture [mode example]
  (let [managed (= mode :managed)
        op (:operation example)
        spec (get catalog op)
        account (if managed (:work example) (:account example))
        resources (if spec (access/choices (:resource spec)) ["Local forecast"])]
    {:host {:mode mode :space (if managed "Ora Hub" "This device")
            :user "Sam" :app (:app example) :catalog catalog
            :accounts {account {:provider (:provider spec) :generation 1
                                :connected? (or managed (:connected? example))}}}
     :request {:account account :operation op :resource (first resources)}
     :resources resources}))

(defn answer [req]
  (let [spec (get catalog (:operation req))]
    (get (zipmap (access/choices (:resource spec)) (access/choices (:result spec)))
         (:resource req))))

(def labels
  {:link "Simulate sign-in" :once "Allow once" :allow "Always allow" :deny "Decline"
   :review "Review again" :ask "Request access" :cancel "Withdraw request"
   :approve "Simulate admin approval" :decline "Simulate admin refusal"
   :revoke "Revoke access" :run "Try the app" :request-provider "Request service"
   :withdraw "Withdraw request"})

(defn buttons [mode status]
  ;; An unsupported service can only create a local suggestion in the demo.
  (case status
    :missing-operation [{:action :request-provider :target :requested :role :owner
                         :label (:request-provider labels)}]
    :requested [{:action :withdraw :target :missing-operation :role :owner
                 :label (:withdraw labels)}]
    (vec (for [role [:owner :provider :app :admin]
             [action target] (access/transitions mode status role)]
         {:action action :target target :role role :label (get labels action)}))))

(defn card [mode example]
  (let [{:keys [host request resources]} (fixture mode example)
        p (access/prepare host request)
        spec (:spec p)]
    (merge (select-keys spec [:title :provider :field :description :limit])
           {:app (:app host) :operation (:operation request) :account (:account request)
            :initial (or (:initial p) (:error p))
            :resources resources})))

(defn terminal [mode]
  (let [{:keys [host request]} (fixture mode (first examples))
        p (access/prepare host request)
        ledger (access/open-ledger)]
    (println "Enchant  /  Connected apps  /  " (:space host))
    (println "Offline demo. All decisions vanish on exit.")
    (println (get-in p [:spec :description]) (:resource request) "·" (:account request))
    (println (get-in p [:spec :limit]))
    (loop []
      (let [v (access/view (d/db ledger) p)
            options (buttons mode (:status v))]
        (println "\nAccess ·" (name (:status v)))
        (doseq [b options] (println (name (:action b)) " — " (:label b)))
        (println "history — Show activity     quit — Close")
        (let [input (ec.io/read-line)
              cmd (when (string? input) (str/trim input))
              b (some #(when (= cmd (name (:action %))) %) options)]
          (cond
            (or (nil? cmd) (= cmd "quit") (= cmd "")) nil
            (= cmd "history") (do (println (pr-str (access/history (d/db ledger) p))) (recur))
            (nil? b) (do (println "Choose a listed action.") (recur))
            :else (do (println (pr-str
                        (if (= :run (:action b))
                          (access/run! ledger host request (:expected v) answer (ec.core.time/system-time :second))
                          (access/apply! ledger p (:expected v) (:role b) (:action b)))))
                      (recur))))))))
