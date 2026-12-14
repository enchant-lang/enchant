(ns ui.edit.internal.persistence
  "Datom lookup and denial decoding common to both editor storage schemas."
  (:require [datom] [bl.json :as json]))

(defn entity [database id]
  (first (first (datom/q '[:find ?e :in $ ?id :where [?e :editable/id ?id]] database id))))

(defn refusal [outcome]
  (when (= :denied (:status outcome))
    (try (json/decode (:why outcome) {:keys :keyword})
         (catch _ {:reason "edit-denied"}))))
