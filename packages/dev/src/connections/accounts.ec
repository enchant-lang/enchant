(ns dev.connections.accounts
  (:require [clojure.string :as str] [dev.connections.permissions :as permissions]
            [gateway :as broker] [gateway.enrollment.google :as google]
            [gateway.enrollment.chatgpt :as chatgpt] [gateway.catalog :as catalog]
            [gateway.station :as station]))

(def oauth-profiles
  (assoc google/profiles "chatgpt" chatgpt/profile))

(defn device-rows [ks]
  (let [connected (set (broker/connected ks))
        routes (:services (broker/services))
        grants (broker/grants)]
    (vec (for [id (distinct (concat ["chatgpt" "github" "openai" "google"] (sort (keys routes))))
               :let [r (get routes id)]
               :when (and (= [id] (:pool r)) (str/starts-with? (:upstream r) "https://")
                          (if (contains? oauth-profiles id)
                            (and (= :oauth2 (:auth r)) (= (get-in catalog/builtin [id :upstream]) (:upstream r)))
                            (or (= :bearer (:auth r)) (:header (:auth r)))))]
           {:id id :url (:upstream r)
            :status (if (contains? connected id) "saved" "absent")
            :grants (permissions/for-service grants id)}))))

(defn station-rows [rows grants]
  (when rows
    (mapv (fn [row]
            ;; The broker service "google" always means Calendar. Station's
            ;; separate "google" key belongs to Gemini.
            (let [service (case (:id row) "google-calendar" "google" "google" nil (:id row))]
              (assoc row :grants (permissions/for-service grants service))))
          rows)))

(defn snapshot [work? id message]
  (let [rows (if work? (station-rows (station/connections) (broker/grants)) (device-rows (broker/keys!)))]
    {:work? work?
     :registered (and (not work?) (boolean (google/registered (broker/keys!))))
     :chatgpt-registered (and (not work?) (boolean (chatgpt/registered (broker/keys!))))
     :rows rows :id (if (some #(= id (:id %)) rows) id (:id (first rows)))
     :message (if (and work? (nil? rows)) "Workstation vault unavailable. Check the service and its Settings upgrade." message)}))

(defn selected [s] (first (filter #(= (:id s) (:id %)) (:rows s))))
(defn calendar? [s] (= (:id s) (if (:work? s) "google-calendar" "google")))

(defn profile [s]
  (get oauth-profiles (if (:work? s) (when (calendar? s) "google") (:id s))))

(defn- prompt [options]
  (let [[value code] (ec.sys/cmd "zenity" options {})]
    (when (and (= code 0) (seq (str/trim value))) (str/trim value))))

(defn- sign-in! [ks service]
  (if (= "chatgpt" service)
    (case (chatgpt/login! ks)
      :saved "ChatGPT connected."
      :browser-unavailable "Could not open your browser."
      "Sign-in incomplete. Review the requested scope and try again.")
    (if (or (google/registered ks)
            (when-let [file (prompt ["--file-selection" "--title=Choose Google desktop client JSON"])]
              (google/register! ks file)))
      (case (google/login! ks service)
        :saved (str (get-in google/profiles [service :title]) " connected.")
        :browser-unavailable "Could not open your browser."
        "Sign-in incomplete. Review the requested scope and try again.")
      "Google needs a desktop client registration.")))

(defn save-key! [s row key]
    (if (seq key)
      (cond
        (or (> (count key) 8192) (re-find #"[\r\n]" key)) "Use a single line for your key."
        (:work? s) (if (station/change! row key) "Saved to your private vault." "Save failed. Refresh and retry.")
        :else (do (broker/connect! (broker/keys!) (:id row) key {:origin (:url row)})
                  "Key saved. Your provider will check it on first use."))
      "No changes made."))

(defn save! [s row]
  (if (profile s)
    (if (:work? s) (station/sign-in! row) (sign-in! (broker/keys!) (:id s)))
    (save-key! s row (prompt ["--password" (str "--title=API key for " (:url row))]))))

(defn remove! [s row]
  (if (:work? s)
    (if (station/change! row nil)
      (do (permissions/revoke-all! row)
          "Removed from the vault. Revoke access at the provider too.")
      "Removal failed. Refresh and retry.")
    (do (permissions/revoke-all! row)
        (broker/disconnect! (broker/keys!) (:id row))
        "Removed from this device. Revoke access at the provider too.")))

(defn add-service! []
  (let [host (prompt ["--entry" "--title=Add a bearer API" "--text=HTTPS domain only, e.g. api.example.com"])]
    (when (and host (broker/add-bearer-service! host)) host)))
