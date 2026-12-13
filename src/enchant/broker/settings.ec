(ns ^:native enchant.broker.settings
  (:require [enchant.broker :as broker] [ec.io.api.google :as google] [ec.io.api.catalog :as catalog] [enchant.broker.station :as station]
            [ui.render.portable :as ui] [clojure.string :as str]
            [ui.components :as p] [enchant.connections :as cx]))

(defn device-rows [ks]
  (let [connected (set (broker/connected ks))
        routes (:services (broker/services))
        grants (broker/grants)]
    (vec (for [id (distinct (concat ["github" "openai" "google"] (sort (keys routes))))
               :let [r (get routes id)]
               :when (and (= [id] (:pool r)) (str/starts-with? (:upstream r) "https://")
                          (if (contains? google/profiles id)
                            (and (= :oauth2 (:auth r)) (= (get-in catalog/builtin [id :upstream]) (:upstream r)))
                            (or (= :bearer (:auth r)) (:header (:auth r)))))]
           {:id id :url (:upstream r)
            :status (if (contains? connected id) "saved" "absent")
            :grants (mapv #(select-keys % [:id :program :ops])
                          (filter #(= id (:service %)) grants))}))))

(defn station-rows [rows grants]
  (when rows
    (mapv (fn [row]
            ;; The broker service "google" always means Calendar. Station's
            ;; separate "google" key belongs to Gemini.
            (let [service (case (:id row) "google-calendar" "google" "google" nil (:id row))]
              (assoc row :grants (mapv #(select-keys % [:id :program :ops])
                                        (filter #(and service (= service (:service %))) grants)))))
          rows)))

(defn snapshot [work? id message]
  (let [rows (if work? (station-rows (station/connections) (broker/grants)) (device-rows (broker/keys!)))]
    {:work? work? :registered (and (not work?) (boolean (google/registered (broker/keys!)))) :rows rows :id (if (some #(= id (:id %)) rows) id (:id (first rows)))
     :message (if (and work? (nil? rows)) "Workstation vault unavailable. Check the service and its Settings upgrade." message)}))

(defn selected [s] (first (filter #(= (:id s) (:id %)) (:rows s))))
(defn calendar? [s] (= (:id s) (if (:work? s) "google-calendar" "google")))

(defn- profile [s]
  (get google/profiles (if (:work? s) (when (calendar? s) "google") (:id s))))

(defn- prompt [options]
  (let [[value code] (ec.sys/cmd "zenity" options {})]
    (when (and (= code 0) (seq (str/trim value))) (str/trim value))))

(defn- sign-in! [ks service]
  (if (or (google/registered ks)
          (when-let [file (prompt ["--file-selection" "--title=Choose Google desktop client JSON"])]
            (google/register! ks file)))
    (case (google/login! ks service)
      :saved (str (get-in google/profiles [service :title]) " connected.")
      :browser-unavailable "Could not open your browser."
      "Sign-in incomplete. Review the requested scope and try again.")
    "Google needs a desktop client registration."))

(defn save-key! [s row key]
    (if (seq key)
      (cond
        (or (> (count key) 8192) (re-find #"[\r\n]" key)) "Use a single line for your key."
        (:work? s) (if (station/change! row key) "Saved to your private vault." "Save failed. Refresh and retry.")
        :else (do (broker/connect! (broker/keys!) (:id row) key {:origin (:url row)})
                  "Key saved. Your provider will check it on first use."))
      "No changes made."))

(defn- save! [s row]
  (if (profile s)
    (if (:work? s) (station/sign-in! row) (sign-in! (broker/keys!) (:id s)))
    (save-key! s row (prompt ["--password" (str "--title=API key for " (:url row))]))))

(defn- remove! [s row]
  (if (:work? s)
    (if (station/change! row nil)
      (do (doseq [g (:grants row)] (broker/revoke! (:id g)))
          "Removed from the vault. Revoke access at the provider too.")
      "Removal failed. Refresh and retry.")
    (do (doseq [g (:grants row)] (broker/revoke! (:id g)))
        (broker/disconnect! (broker/keys!) (:id row))
        "Removed from this device. Revoke access at the provider too.")))

(defn event [s ev]
  (let [[tag op arg] ev row (selected s) work? (:work? s) id (:id s)]
    (if (not= tag :vault) s
      (try
        (case op
          :home (assoc s :detail false :confirm nil)
          :select (assoc s :detail true :id arg :confirm nil :message nil)
          :more (assoc s :offset arg)
          :refresh (snapshot work? id nil)
          :ask (assoc s :confirm arg :message nil)
          :add (if work? s
                 (let [host (prompt ["--entry" "--title=Add a bearer API" "--text=HTTPS domain only, e.g. api.example.com"])]
                   (if (and host (broker/add-bearer-service! host))
                     (assoc (snapshot false host "Check the destination before adding a key.") :detail true)
                     (assoc s :message "Enter a new API domain without a path."))))
          :revoke (if (some #(= arg (:id %)) (:grants row))
                    (do (broker/revoke! arg) (assoc (snapshot work? id "App access revoked.") :detail true)) s)
          :apply (if (and row (= arg (:confirm s)) (contains? #{:save :remove} arg))
                   (snapshot work? id (if (= arg :remove) (remove! s row) (save! s row))) s)
          s)
        (catch e (assoc s :confirm nil :message "Could not complete the change. Check Zenity and vault access."))))))

(defn detail [s row]
  (let [saved (not= "absent" (:status row)) action (:confirm s) removing (= action :remove)]
    (p/element :panel
      (p/element :spread
        (p/element :title (if (profile s) (:title (profile s))
                            (get {"github" "GitHub" "openai" "OpenAI" "google" "Google · API key"} (:id s) (:id s))))
        (p/badge {:tone (if saved :success :neutral)} (if saved (:status row) "Not connected")))
      (p/element :meta (:url row))
      (p/element :prose
        (cond removing "Remove this credential? You may also need to revoke it with the provider."
              (profile s) (str (:purpose (profile s)) ". Sign in with Google in your browser.")
              (and (:work? s) (= "paused" (:status row))) "Replacing this key will resume access."
              (:work? s) "Only your personal key changes. Team keys stay as they are."
              :else "Enter a key in the private password dialog. Apps use the broker."))
      (if action
        (p/element :cluster
          (p/button {:tone (if removing :danger :accent) :weight :solid :on-click [:vault :apply action]}
                    (cond removing "Confirm removal" (and (profile s) (not (:work? s)) (not (:registered s))) "Choose desktop client JSON"
                          (profile s) "Continue to Google" saved "Replace key" :else "Enter key"))
          (p/button {:on-click [:vault :ask nil]} "Cancel"))
        (p/element :cluster
          (p/button {:tone :accent :weight :solid :on-click [:vault :ask :save]}
                    (if saved "Reconnect" (if (profile s) "Sign in with Google" "Add key")))
          (when saved (p/button {:on-click [:vault :ask :remove]} "Disconnect")))))))

(defn provider-row [s r]
  (let [id (:id r) google? (profile (assoc s :id id))
        saved (not= "absent" (:status r))]
    (cx/row (if (calendar? (assoc s :id id)) "calendar" id)
      (if google? (:title google?) (get {"github" "GitHub" "openai" "OpenAI" "google" "Google Gemini"} id id))
      (cond (= "paused" (:status r)) "Paused" saved "Saved in vault"
            google? (:purpose google?) :else (:url r))
      (and saved (not= "paused" (:status r)))
      (cond saved "Manage" google? "Sign in" :else "Add key")
      [:vault :select id])))

(defn service-list [s]
  (let [rows (:rows s) offset (or (:offset s) 0)
        priority (if (:work? s) ["google-calendar" "github" "openai"] ["google" "github" "openai"])
        by-id (into {} (map (fn [r] [(:id r) r]) rows))
        ordered (sort-by #(if (= "absent" (:status %)) 1 0)
                  (keep #(get by-id %) (distinct (concat priority (map :id rows)))))]
    (p/element :section
      (when (seq rows)
        (apply p/element :connection-list (mapv #(provider-row s %) (take 4 (drop offset ordered)))))
      (p/element :cluster
        (when (> (count rows) 4)
          (p/button {:weight :plain :on-click [:vault :more (if (< (+ offset 4) (count rows)) (+ offset 4) 0)]}
                    (if (< (+ offset 4) (count rows)) "More services" "First services")))
        (when-not (:work? s) (p/button {:weight :plain :on-click [:vault :add]} "Add service"))))))

(defn view [s]
  (let [row (selected s) detail? (and (:detail s) row)]
    (cx/shell (p/button {:weight :plain :on-click [:vault :refresh]} "Refresh")
      (if detail?
        (p/element :cluster (p/button {:weight :plain :on-click [:vault :home]} "‹ Connections"))
        (cx/intro "Connections" (if (:work? s)
          (if (ec.io.fs/exists? "/etc/enchant/isolated") "Your private device vault" "Your personal Workstation vault")
          "Manage the accounts apps can use on this device.")))
      (when (:message s) (p/element :prose (:message s)))
      (if detail? (detail s row) (service-list s))
      (when (and detail? (seq (:grants row)))
          (apply p/element :panel
            (mapv (fn [g] (p/element :spread
                            (p/element :meta (str (:program g) " · " (str/join ", " (:ops g))))
                            (p/button {:on-click [:vault :revoke (:id g)]} "Revoke"))) (:grants row)))))))

(defn spec [work?]
  {:id :vault-settings :ns 'enchant.broker.settings :title "Connections · Enchant" :theme (cx/checked-theme)
   :state (snapshot work? nil nil) :view (fn [s] (view s)) :on-event (fn [s ev] (event s ev))})

(defn- desktop-fonts! []
  (doseq [[variable family] [["ENCHANT_FONT_SANS" "sans"] ["ENCHANT_FONT_SANS_BOLD" "sans:bold"]
                             ["ENCHANT_FONT_MONO" "monospace"] ["ENCHANT_FONT_MONO_BOLD" "monospace:bold"]]]
    (when-not (ec.sys/env variable)
      (try
        (let [[path code] (ec.sys/cmd "fc-match" ["-f" "%{file}" family] {})]
          (when (and (= code 0) (seq path)) (ec.sys/set-env! variable path)))
        (catch e nil)))))

(defn open! [work?]
  (desktop-fonts!)
  (ui/run! (spec work?) {:target :gui :width 960 :height 740}))
