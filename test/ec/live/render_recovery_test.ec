(ns ec.live.render-recovery-test
  (:require [datom :as d] [live.socket :as socket] [live.hiccup :as html]))
(doseq [binding [nil false]]
  (assert (not (String/contains? (html/hiccup->html [:button {:on-click binding} "Add"]) "data-ev-"))))

(defn view [_ _ locals]
  (if (= "boom" (:draft locals))
    (throw "private render error")
    [:p (str "Typed " (:draft locals))]))

(let [c (d/connect [])]
  (try
    (let [state (socket/mount {:shared c :locals {:draft "a"} :view view})
          broken (socket/handle-event state [:assign :draft "boom"] {})
          fixed (socket/handle-event broken [:assign :draft "b"] {})]
      (assert (= [:p "Typed a"] (:tree state)))
      (assert (= (:tree state) (:tree broken)))
      (assert (= :commit (:fault broken)))
      (assert (nil? (:fault fixed)))
      (assert (= [:p "Typed b"] (:tree fixed))))
    (finally (d/close! c))))
