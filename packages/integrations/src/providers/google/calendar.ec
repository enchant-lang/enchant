(ns integrations.providers.google.calendar
  "Google Calendar API v3 connector: list events and create reviewed holds/events."
  (:require [integrations :as conn]))

(def descriptor
  {:service :google
   :id :gcal
   :base-url "https://www.googleapis.com/calendar/v3"
   :scopes ["https://www.googleapis.com/auth/calendar.events"]
   :resources
   {:events
    {:list   {:path "/calendars/{calendarId}/events" :method :get}
     :insert {:path "/calendars/{calendarId}/events" :method :post}}}})

(defn events-url
  ([calendar-id] (str (:base-url descriptor) "/calendars/" (or calendar-id "primary") "/events")))

(defn event-map
  "Normalize a Calendar v3 event JSON map into a clean Enchant map."
  [account-id ev]
  {:key [:gcal account-id (get ev "id")]
   :id (get ev "id")
   :summary (get ev "summary" "")
   :description (get ev "description" "")
   :location (get ev "location" "")
   :start (or (get-in ev ["start" "dateTime"]) (get-in ev ["start" "date"]))
   :end   (or (get-in ev ["end" "dateTime"])   (get-in ev ["end" "date"]))
   :status (get ev "status" "confirmed")
   :html-link (get ev "htmlLink")})

(defn event-payload
  "Build a Google Calendar v3 event insert payload from `{:summary :description :location :start :end :all-day?}`."
  [{:keys [summary description location start end all-day? attendees]}]
  (let [time-key (if all-day? "date" "dateTime")]
    (cond-> {"summary" (str (or summary ""))
             "start"   {time-key (str start)}
             "end"     {time-key (str (or end start))}}
      description (assoc "description" (str description))
      location    (assoc "location" (str location))
      (seq attendees) (assoc "attendees" (mapv (fn [email] {"email" (str email)}) attendees)))))

(defn list-events
  "List events from `calendar-id` (defaults to \"primary\"). → {:ok [event-map …]} | {:error …}."
  [c {:keys [calendar-id time-min time-max limit] :or {calendar-id "primary"}}]
  (let [r (conn/walk c (events-url calendar-id)
                     [["singleEvents" "true"]
                      ["orderBy" "startTime"]
                      ["timeMin" time-min]
                      ["timeMax" time-max]]
                     "items" "nextPageToken" {:limit limit})]
    (if (= :error (first (keys r)))
      r
      {:ok (mapv #(event-map (:account-id c) %) (to-list (get r :ok)))})))

(defn create-event!
  "Create a calendar event or deadline hold. → {:ok event-map} | {:error …}."
  [c calendar-id event-spec]
  (let [r (conn/post! c (events-url calendar-id) (event-payload event-spec))]
    (if (= :error (first (keys r)))
      r
      {:ok (event-map (:account-id c) (get r :ok))})))
