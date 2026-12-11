;; Native projection of an owned editor region. Its value and commit term come
;; from the same Loom model consumed by the browser's registered driver.
(ns ec.ui.region
  (:require [ec.ui.layout :as layout]))

(defn project [tree drafts]
  (cond
    (layout/element? tree)
    (let [attrs (layout/attrs-of tree) spec (:live/region attrs)]
      (if (= "loom/editable" (:kind spec))
        (let [m (:model spec) id (:id spec) multiline? (= "prose" (:as m))
              value (get-in drafts [id :value] (:value m))]
          (if (:send m)
            [(if multiline? :textarea :input)
             {:id id :key id :data-part "edit-runs" :role "textbox"
              :aria-label (get-in tree [2 1 :aria-label]) :value value :rows 1
              :syntax :plain :region-mode (:as m)
              :on-input [:region/input id (:send m) (:value m) (:max m)]}]
            [:span {:id id :key id :data-part "edit-runs"} value]))
        (into [(first tree) attrs] (map #(project % drafts) (layout/children-of tree)))))
    (or (seq? tree) (vector? tree)) (mapv #(project % drafts) tree)
    :else tree))
