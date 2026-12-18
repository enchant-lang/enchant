(ns scene.picture
  "2D vector canvas scene graph primitives: group, rect, circle, and path.")
(defn group "Group child vector primitives under transform/style opts." [opts children] {:node :group :opts opts :children (vec children)})
(defn rect "Draw a 2D rectangle primitive." [opts] {:node :rect :opts opts})
(defn circle "Draw a 2D circle primitive." [opts] {:node :circle :opts opts})
(defn path "Draw a 2D vector path primitive." [opts] {:node :path :opts opts})
