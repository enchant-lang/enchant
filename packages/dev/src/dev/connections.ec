(ns ^:native dev.connections
  "Manage device and Station connections from the REPL or ec api settings."
  (:require [dev.connections.accounts :as accounts]
            [dev.connections.permissions :as permissions]
            [dev.connections.view :as screen]
            [dev.connections.components :as cx]
            [ui.render.portable :as ui]))

(def device-rows accounts/device-rows)
(def station-rows accounts/station-rows)
(def snapshot accounts/snapshot)
(def selected accounts/selected)
(def calendar? accounts/calendar?)
(def save-key! accounts/save-key!)
(def detail screen/detail)
(def provider-row screen/provider-row)
(def service-list screen/service-list)
(def view screen/view)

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
                 (if-let [host (accounts/add-service!)]
                   (assoc (snapshot false host "Check the destination before adding a key.") :detail true)
                   (assoc s :message "Enter a new API domain without a path.")))
          :revoke (if (permissions/revoke! row arg)
                    (assoc (snapshot work? id "App access revoked.") :detail true) s)
          :apply (if (and row (= arg (:confirm s)) (contains? #{:save :remove} arg))
                   (snapshot work? id (if (= arg :remove) (accounts/remove! s row) (accounts/save! s row))) s)
          s)
        (catch e (assoc s :confirm nil :message "Could not complete the change. Check Zenity and vault access."))))))

(defn spec [work?]
  {:id :vault-settings :ns 'dev.connections :title "Connections · Enchant" :theme (cx/checked-theme)
   :state (snapshot work? nil nil) :view (fn [s] (view s)) :on-event (fn [s ev] (event s ev))})

(defn- desktop-fonts! []
  (doseq [[variable family] [["ENCHANT_FONT_SANS" "sans"] ["ENCHANT_FONT_SANS_BOLD" "sans:bold"]
                             ["ENCHANT_FONT_MONO" "monospace"] ["ENCHANT_FONT_MONO_BOLD" "monospace:bold"]]]
    (when-not (ec.sys/env variable)
      (try
        (let [[path code] (ec.sys/cmd "fc-match" ["-f" "%{file}" family] {})]
          (when (and (= code 0) (seq path)) (ec.sys/set-env! variable path)))
        (catch e nil)))))

(defn open!
  "Open Connections. Pass true for Station or false for this device."
  ([] (open! (ec.io.files/exists? "/etc/enchant/isolated")))
  ([work?]
   (desktop-fonts!)
   (ui/run! (spec work?) {:target :gui :width 960 :height 740})))
