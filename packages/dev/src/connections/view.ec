(ns dev.connections.view
  (:require [clojure.string :as str] [dev.connections.accounts :as accounts]
            [ui.components :as p] [dev.connections.components :as cx]))

(defn detail [s row]
  (let [saved (not= "absent" (:status row)) action (:confirm s) removing (= action :remove)
        prof (accounts/profile s)
        chatgpt? (= "chatgpt" (:id s))
        provider-label (if chatgpt? "ChatGPT" "Google")
        registered? (if chatgpt? true (:registered s))]
    (p/element :panel
      (p/element :spread
        (p/element :title (if prof (:title prof)
                            (get {"github" "GitHub" "openai" "OpenAI" "google" "Google · API key"} (:id s) (:id s))))
        (p/badge {:tone (if saved :success :neutral)} (if saved (:status row) "Not connected")))
      (p/element :meta (:url row))
      (p/element :prose
        (cond removing "Remove this credential? You may also need to revoke it with the provider."
              prof (str (:purpose prof) ". Sign in with " provider-label " in your browser.")
              (and (:work? s) (= "paused" (:status row))) "Replacing this key will resume access."
              (:work? s) "Only your personal key changes. Team keys stay as they are."
              :else "Enter a key in the private password dialog. Apps use the broker."))
      (if action
        (p/element :cluster
          (p/button {:tone (if removing :danger :accent) :weight :solid :on-click [:vault :apply action]}
                    (cond removing "Confirm removal"
                          (and prof (not (:work? s)) (not registered?))
                          (if chatgpt? "Enter OAuth client ID" "Choose desktop client JSON")
                          prof (str "Continue to " provider-label)
                          saved "Replace key"
                          :else "Enter key"))
          (p/button {:on-click [:vault :ask nil]} "Cancel"))
        (p/element :cluster
          (p/button {:tone :accent :weight :solid :on-click [:vault :ask :save]}
                    (if saved "Reconnect" (if prof (str "Sign in with " provider-label) "Add key")))
          (when saved (p/button {:on-click [:vault :ask :remove]} "Disconnect")))))))

(defn provider-row [s r]
  (let [id (:id r) google? (accounts/profile (assoc s :id id))
        saved (not= "absent" (:status r))]
    (cx/row (if (accounts/calendar? (assoc s :id id)) "calendar" id)
      (if google? (:title google?) (get {"github" "GitHub" "openai" "OpenAI" "google" "Google Gemini"} id id))
      (cond (= "paused" (:status r)) "Paused" saved "Saved in vault"
            google? (:purpose google?) :else (:url r))
      (and saved (not= "paused" (:status r)))
      (cond saved "Manage" google? "Sign in" :else "Add key")
      [:vault :select id])))

(defn service-list [s]
  (let [rows (:rows s) offset (or (:offset s) 0)
        priority (if (:work? s) ["google-calendar" "github" "openai"] ["chatgpt" "google" "github" "openai"])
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
  (let [row (accounts/selected s) detail? (and (:detail s) row)]
    (cx/shell (p/button {:weight :plain :on-click [:vault :refresh]} "Refresh")
      (if detail?
        (p/element :cluster (p/button {:weight :plain :on-click [:vault :home]} "‹ Connections"))
        (cx/intro "Connections" (if (:work? s)
          (if (ec.io.files/exists? "/etc/enchant/isolated") "Your private device vault" "Your personal Workstation vault")
          "Manage the accounts apps can use on this device.")))
      (when (:message s) (p/element :prose (:message s)))
      (if detail? (detail s row) (service-list s))
      (when (and detail? (seq (:grants row)))
          (apply p/element :panel
            (mapv (fn [g] (p/element :spread
                            (p/element :meta (str (:program g) " · " (str/join ", " (:ops g))))
                            (p/button {:on-click [:vault :revoke (:id g)]} "Revoke"))) (:grants row)))))))
