;; Compatibility entry points for portable applications.
(ns ec.ui.parts
  (:require [loom.parts :as p]
            [loom.part :as part]
            [loom.motif :as motif]))

(defn bar [& args] (apply p/element :bar args))
(defn panel [& args] (apply p/element :workspace-pane args))
(defn card [& args] (apply p/element :card args))
(defn stack [& args] (apply p/element :stack args))
(defn cluster [& args] (apply p/element :cluster args))
(defn spread [& args] (apply p/element :spread args))
(defn scroll-pane [& args] (apply p/element :scroll-pane args))
(def divider p/divider)
(def icon motif/icon)
(def disclosure p/fold-toggle)
(defn button [& args]
  (let [opts (part/opts-of args)
        [tone weight] (case (:variant opts)
                        :primary [:accent :solid] :default [:accent :solid]
                        :destructive [:danger :solid] :secondary [:neutral :soft]
                        :ghost [:neutral :plain] :outline [:neutral :plain]
                        [(get opts :tone :neutral) (get opts :weight :soft)])
        facts (get opts :facts {})]
    (apply p/button (assoc (dissoc opts :variant :disabled?) :tone tone :weight weight
                             :facts (if (:disabled? opts) (assoc facts :disabled true) facts))
           (part/body-of args))))
(def badge p/badge)
(defn kbd [& body] (apply p/element :kbd body))
(def check p/check)
(def segmented p/segmented)
(def progress p/meter)
(def code-block p/code-block)
