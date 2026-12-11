;; Shared projection from Loom controls into browser markup and event attributes.
(ns ^:native ec.ui.web (:require [ec.surface :as surface] [ec.ui.layout :as layout] [ec.ui.keymap :as km]))

(defn- norm-web-tag [tag]
  (case tag
    :row    :div
    :stack  :div
    :box    :div
    :scroll :div
    :text   :span
    :badge  :span
    tag))

(defn- normalize-web-node [node]
  (cond
    (nil? node) nil
    (= node false) nil
    (or (string? node) (number? node)) (str node)
    (layout/element? node)
    (let [node (layout/portable-node node)
          raw-tag (first node)
          attrs   (layout/attrs-of node)
          kids    (layout/children-of node)
          tag     (norm-web-tag raw-tag)
          k-str     (when-let [k (or (:key attrs) (:id attrs))]
                      (if (keyword? k) (name k) (str k)))
          base-look (let [l (:look attrs)]
                      (cond
                        (and (= raw-tag :row) (nil? l)) [:row]
                        (and (= raw-tag :stack) (nil? l)) [:stack]
                        (and (= raw-tag :scroll) (nil? l)) [:stack {:grow true}]
                        :else l))
          a1        (-> (dissoc attrs :key :paint :flow :dir :surface :tone :ink :line :border
                                :gap :pad :grow :align :justify :width :w :height :h
                                :max-w :scroll :on-click :on-input :on-keydown.enter :value)
                        (cond->
                          base-look (assoc :look base-look)
                          (:live/region attrs) (dissoc :live/region)
                          (:live/region attrs) (assoc :data-live-region (ec.json/encode (:live/region attrs)))
                          k-str (assoc :data-key k-str :id (or (:id attrs) (str "ec-" k-str)))
                          (= raw-tag :scroll) (assoc :data-ec-scroll "1")
                          (:on-click attrs) (assoc :data-ev-click (pr-str (:on-click attrs)))
                          (:on-input attrs) (assoc :data-ev-input (pr-str (:on-input attrs)))
                          (:on-keydown.enter attrs) (assoc :data-ev-enter (pr-str (:on-keydown.enter attrs)))
                          (and (= tag :input) (contains? attrs :value)) (assoc :value (str (:value attrs)))))
          kids'     (if (and (= tag :textarea) (contains? attrs :value))
                      [(str (:value attrs))]
                      (vec (keep normalize-web-node kids)))]
      (into [tag a1] kids'))
    :else (str node)))

(defn compile-tree [tree]
  (surface/compile-tree (normalize-web-node tree)))

(defn shortcuts
  "Keyboard actions the browser sends to the shared application reducer.
   The browser owns field editing, focus traversal and window lifetime."
  []
  (into {} (for [ctx [:global :palette]]
             [ctx (into {} (for [[chord action] (get (km/list-bindings) ctx)
                                 :when (not (contains? #{:app/quit :focus/next :focus/prev} action))]
                             [chord (pr-str (if (vector? action) action [action]))]))])))
