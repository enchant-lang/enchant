;; The same paint derivation and role names as UI surfaces on other hosts.
(ns editor.internal.appearance (:require [ui.style.systems :as systems] [ui.style.color :as paint]
                               [clojure.string :as str]))
(def garden
  (-> systems/loom
      (assoc :id :garden :name "Garden" :mode :light :neutral {:hue 148 :chroma 0.009})
      (assoc-in [:tones :accent] {:hue 165 :chroma 0.13})))
(def themes (into [garden] systems/all))
(def choices (mapv #(vector (name (:id %)) (:name %) (name (:mode %))) themes))
(defn sheet []
  (apply str (for [sys themes mode [:light :dark]]
    (str "[data-theme=" (name (:id sys)) "][data-mode=" (name mode) "]{"
         (str/join ";" (map (fn [[k v]] (str k ":" v)) (paint/vars sys mode))) "}\n"))))
