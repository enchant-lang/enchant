(ns dev.connections.permissions
  "Display and revoke the grants attached to a selected service."
  (:require [gateway :as broker]))

(defn for-service [grants service]
  (mapv #(select-keys % [:id :program :ops])
        (filter #(and service (= service (:service %))) grants)))

(defn revoke! [row id]
  (when (some #(= id (:id %)) (:grants row))
    (broker/revoke! id)
    true))

(defn revoke-all! [row]
  (doseq [grant (:grants row)] (broker/revoke! (:id grant))))
