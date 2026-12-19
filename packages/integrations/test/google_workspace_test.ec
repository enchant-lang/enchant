(ns integrations.google-workspace-test
  (:require [integrations.providers.google.gmail :as gmail]
            [integrations.providers.google.docs :as docs]
            [integrations.providers.google.calendar :as gcal]))

(defn assert! [ok msg]
  (when-not ok (throw (ex-info (str "FAIL: " msg) {}))))

;; 1. Gmail draft-only encoding & payload
(let [payload (gmail/draft-payload {:to "funder@colmena.org"
                                    :cc "finance@p4h.org"
                                    :subject "Marrakech follow-up — Politics4Her"
                                    :body "Warm greetings from Marrakech."})
      raw (get-in payload ["message" "raw"])]
  (assert! (and (string? raw) (> (count raw) 20)) "Gmail draft raw base64url encoded")
  (assert! (not (re-find #"[+/=]" raw)) "Gmail draft raw uses url-safe base64 without padding"))

;; 2. Google Docs placeholder replacement descriptors
(let [reqs (docs/placeholder-requests {:funder_name "Colmena Fund"
                                       "impact_reach" "21,000+ young women"})]
  (assert! (= 2 (count reqs)) "Two replaceAllText requests generated")
  (assert! (= "{{funder_name}}" (get-in (first reqs) ["replaceAllText" "containsText" "text"]))
           "Placeholder token wrapped in double braces")
  (assert! (= "Colmena Fund" (get-in (first reqs) ["replaceAllText" "replaceText"]))
           "Replacement value preserved")
  (assert! (= "https://docs.googleapis.com/v1/documents/abc123:batchUpdate"
              (docs/batch-update-url "abc123"))
           "Docs batchUpdate URL matches v1 spec"))

;; 3. Google Calendar event payload & normalization
(let [payload (gcal/event-payload {:summary "Davos 2027 — Side Events"
                                   :location "Davos, Switzerland"
                                   :start "2027-01-18"
                                   :end "2027-01-22"
                                   :all-day? true
                                   :attendees ["yasmina@climatesirens.com"]})
      ev (gcal/event-map "acct-1" {"id" "ev-9"
                                   "summary" "Marrakech Colmena Brief"
                                   "start" {"dateTime" "2027-01-05T10:00:00Z"}
                                   "end" {"dateTime" "2027-01-05T11:00:00Z"}
                                   "status" "confirmed"})]
  (assert! (= "2027-01-18" (get-in payload ["start" "date"])) "All-day event uses date key")
  (assert! (= [{"email" "yasmina@climatesirens.com"}] (get payload "attendees")) "Attendees mapped")
  (assert! (= [:gcal "acct-1" "ev-9"] (:key ev)) "Calendar event composite key")
  (assert! (= "2027-01-05T10:00:00Z" (:start ev)) "Calendar event start parsed"))

(println "OK: google_workspace_test passed (gmail drafts, docs placeholders, calendar events)")
