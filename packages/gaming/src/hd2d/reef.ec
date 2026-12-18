(ns gaming.hd2d.reef
  "Axial hex scenes with a rooted signal network. Cell zero is the source.")

(defn adjacent?
  "Are two axial coordinates one hex apart?"
  [a b]
  (let [x (- (first a) (first b))
        y (- (last a) (last b))]
    (= 1 (max (abs x) (abs y) (abs (+ x y))))))

(defn scene
  "Project axial cells and index undirected edges once for drawing and traversal."
  [cells]
  (let [ids (range (count cells))]
    {:points (mapv (fn [[x y]] [(+ x (* 0.5 y)) (* 0.866 y)]) cells)
     :edges (vec (for [a ids b ids
                       :when (and (< a b) (adjacent? (nth cells a) (nth cells b)))]
                   [a b]))}))

(defn network
  "Flood occupied sites from zero. Return lit sites, potential growth and live edges."
  [{:keys [edges]} board]
  (loop [lit #{0}]
    (let [near (set (mapcat (fn [[a b]]
                              (cond (contains? lit a) [b]
                                    (contains? lit b) [a]
                                    :else [])) edges))
          free? #(neg? (nth board %))
          more (into lit (remove free? near))]
      (if (= more lit)
        {:lit (vec (sort lit))
         :open (vec (sort (filter free? near)))
         :links (filterv (fn [[a b]] (and (contains? lit a) (contains? lit b))) edges)}
        (recur more)))))
