(ns ^:native gateway.enrollment.google-calendar
  "Calendar compatibility entry points for the shared Google desktop flow."
  (:require [gateway.enrollment.google :as google]))

(def scope (get-in google/profiles ["google" :scope]))
(def desktop-client google/desktop-client)
(def register! google/register!)
(def registered google/registered)
(defn configuration [client] (google/configuration "google" client))
(defn complete! [ks client result] (google/complete! ks "google" client result))
(defn login! [ks] (google/login! ks "google"))
