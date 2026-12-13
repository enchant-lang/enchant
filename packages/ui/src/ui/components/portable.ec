;; Compatibility entry points for portable applications.
(ns ui.components.portable
  (:require [ui.components :as p]
            [ui.catalog :as part]
            [ui.patterns :as motif]))

(defn bar [& args] (apply p/element :bar args))
(defn panel [& args] (apply p/element :workspace-pane args))
(defn card [& args] (apply p/element :card args))
(defn stack [& args] (apply p/element :stack args))
(defn cluster [& args] (apply p/element :cluster args))
(defn spread [& args] (apply p/element :spread args))
(defn scroll-pane [& args] (apply p/element :scroll-pane args))
(defn divider [& args] (apply p/divider args))
(defn icon [opts] (motif/icon opts))
(defn disclosure [opts] (p/fold-toggle opts))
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
(defn badge [& args] (apply p/badge args))
(defn kbd [& body] (apply p/element :kbd body))
(defn check [opts] (p/check opts))
(defn segmented [opts] (p/segmented opts))
(defn progress [opts] (p/meter opts))
(defn code-block [opts code] (p/code-block opts code))
