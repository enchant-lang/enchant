(ns ^:native ui.render.engine.diff (:require [live.diff :as live]))

;; The sequential DOM syscall transport places a key at its current index.
;; Live's batch transport reconciles a set of anchored moves together.
(defn- attrs [node]
  (when (and (vector? node) (map? (get node 1))) (get node 1)))

(defn- node-key [node]
  (let [a (attrs node)] (or (:data-key a) (get a "data-key") (live/node-key node))))

(declare diff-at)

(defn- sibling-ids [children]
  ;; Keys survive moves. Anonymous siblings retain their relative order.
  (loop [cs (seq children) ordinal 0 ids []]
    (if (empty? cs) ids
      (if-let [k (node-key (first cs))]
        (recur (next cs) ordinal (conj ids [:key (str k)]))
        (recur (next cs) (inc ordinal) (conj ids [:slot ordinal]))))))

(defn- place [order from to id]
  (let [rest (if (nil? from) order
               (into (subvec order 0 from) (subvec order (inc from))))]
    (into (conj (subvec rest 0 to) id) (subvec rest to))))

(defn- reconcile [path old-cs new-cs]
  (let [old-ids (sibling-ids old-cs) ids (sibling-ids new-cs)
        old (reduce (fn [m i] (assoc m (nth old-ids i) (nth old-cs i))) {} (range (count old-ids)))
        wanted (reduce (fn [m id] (assoc m id true)) {} ids)
        removed (reduce (fn [ops i]
                          (let [[kind k :as id] (nth old-ids i)]
                            (cond (contains? wanted id) ops
                                  (= kind :key) (conj ops [:remove path k])
                                  :else (conj ops [:replace (conj path i) ""]))))
                        [] (reverse (range (count old-ids))))]
    (loop [i 0 order (vec (filter #(contains? wanted %) old-ids)) ops removed]
      (if (= i (count ids)) ops
        (let [[kind k :as id] (nth ids i) child (nth new-cs i)
              at (get order i)]
          (cond
            (= id at) (recur (inc i) order (into ops (diff-at (conj path i) (get old id) child)))
            (not (contains? old id))
            (recur (inc i) (place order nil i id) (conj ops [:insert path i (if (= kind :key) k "") child]))
            :else
            (let [pos (loop [j i] (if (= id (nth order j)) j (recur (inc j))))]
              (if (= kind :key)
                (recur i (place order pos i id) (conj ops [:move path k i]))
                ;; The next anonymous sibling is behind one or more keyed nodes.
                (recur i (place order i pos at) (conj ops [:move path (second at) pos]))))))))))

(defn- diff-children [path old-cs new-cs]
  ;; A singleton text child can be empty (the HTML parser then emits no
  ;; text node). Address its owning element so both shapes have one path.
  (if (and (= 1 (count old-cs) (count new-cs))
           (not (vector? (first old-cs))) (not (vector? (first new-cs))))
    (if (= (first old-cs) (first new-cs)) [] [[:text path (str (first new-cs))]])
    (reconcile path old-cs new-cs)))

(defn- extract-json-str [raw key]
  (let [needle (str "\"" key "\"")
        parts  (ec.str/split (str (or raw "")) needle)]
    (when (> (count parts) 1)
      (let [after (ec.str/trim (second parts))]
        (when (ec.str/starts-with? after ":")
          (let [v (ec.str/trim (ec.str/subs after 1 (count after)))]
            (when (ec.str/starts-with? v "\"")
              (first (ec.str/split (ec.str/subs v 1 (count v)) "\"")))))))))

(defn- region-id [raw]
  (let [spec (try (ec.data.codec.json/decode raw) (catch _ nil))]
    (if (map? spec)
      {:kind (get spec "kind") :id (get spec "id")}
      {:kind (extract-json-str raw "kind") :id (extract-json-str raw "id")})))

(defn diff-at [path old-node new-node]
  (let [a (attrs old-node) b (attrs new-node)
        old-region (or (:data-live-region a) (get a "data-live-region"))
        new-region (or (:data-live-region b) (get b "data-live-region"))]
    (cond
      (= old-node new-node) []
      (not= (node-key old-node) (node-key new-node)) [[:replace path new-node]]
      (and old-region new-region (= (first old-node) (first new-node))
           (live/same-region? (region-id old-region)
                              (region-id new-region)))
      ;; The registered driver owns every descendant of this node.
      (live/diff path [(first old-node) a] [(first new-node) b] diff-children)
      (or old-region new-region) [[:replace path new-node]]
      (and (:ec/memo a) (= (:ec/memo a) (:ec/memo b)) (= (first old-node) (first new-node))) []
      :else (live/diff path old-node new-node diff-children))))

(defn diff
  "Compute minimal keyed DOM patch ops transforming Hiccup `old-tree` into `new-tree`."
  [old-tree new-tree]
  (diff-at [] old-tree new-tree))

(defn wire-ops [ops render-html]
  (mapv (fn [op]
          (case (first op)
            :replace (assoc op 2 (render-html (nth op 2)))
            :insert (assoc op 4 (render-html (nth op 4)))
            op)) ops))
