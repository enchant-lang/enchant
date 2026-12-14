(ns ui.edit.internal.mapping
  "Shared call validation and position mapping for both document schemas."
  (:require [clojure.re]))

(defn identifier? [id]
  (and (string? id) (<= 1 (count (unicode/characters_to_list id)) 128) (some? (re-matches #"[A-Za-z0-9_./:-]+" id))))
(defn- fields? [m ks] (and (map? m) (= (set (keys m)) (set ks))))
(defn json-data? [v depth]
  (and (< depth 16)
       (or (nil? v) (boolean? v) (string? v) (and (int? v) (<= -9007199254740991 v 9007199254740991))
           (and (vector? v) (<= (count v) 512) (every? #(json-data? % (inc depth)) v))
           (and (map? v) (<= (count v) 64)
                (every? (fn [[k x]] (and (keyword? k) (json-data? x (inc depth)))) v)))))
(defn call? [call]
  (and (fields? call [:id :function :version :args]) (identifier? (:id call))
       (identifier? (:function call)) (int? (:version call)) (pos? (:version call))
       (map? (:args call)) (json-data? (:args call) 0)))
(defn map-point [point mapping delete?]
  (reduce
    (fn [p m]
      (let [id (:block p) at (:offset p) right? (not= "left" (:affinity p))]
        (cond
          (and delete? (= "delete" (:kind m)) (some #{id} (:ids m)))
          (assoc p :deleted true)
          (and (= "range" (:kind m)) (some #{id} (:blocks m)))
          (cond
            (and (= id (:first m)) (or (< at (:from m)) (and (= at (:from m)) (not right?)))) p
            (and (= id (:last m)) (>= at (:to m)))
            (assoc p :block (get-in m [:end :block]) :offset (+ (get-in m [:end :offset]) (- at (:to m))))
            :else (assoc p :block (get-in m [:end :block]) :offset (get-in m [:end :offset])))
          (and (= "replace" (:kind m)) (= id (:block m)))
          (assoc p :offset
            (cond (< at (:from m)) at
                  (> at (:to m)) (+ at (- (:inserted m) (- (:to m) (:from m))))
                  (and (= at (:to m)) (not= (:from m) (:to m))) (+ (:from m) (:inserted m))
                  :else (+ (:from m) (if right? (:inserted m) 0))))
          (and (= "split" (:kind m)) (= id (:block m))
               (or (> at (:at m)) (and (= at (:at m)) right?)))
          (assoc p :block (:new m) :offset (- at (:at m)))
          (and (= "join" (:kind m)) (= id (:right m)))
          (assoc p :block (:left m) :offset (+ (:at m) at))
          :else p))) point mapping))
(defn map-selection [selection mapping delete?]
  (when selection (assoc selection :anchor (map-point (:anchor selection) mapping delete?)
                                  :head (map-point (:head selection) mapping delete?))))

(defn proposal? [p]
  (and (map? p) (= #{:id :basis :digest :op} (set (keys p))) (identifier? (:id p))
       (int? (:basis p)) (<= 0 (:basis p)) (string? (:digest p)) (map? (:op p))))

(defn text-change [points before after id]
  (let [a (points before) b (points after) an (count a) bn (count b)
        start (loop [i 0] (if (and (< i an) (< i bn) (= (nth a i) (nth b i))) (recur (inc i)) i))
        suffix (loop [n 0]
                 (if (and (< n (- an start)) (< n (- bn start))
                          (= (nth a (- an n 1)) (nth b (- bn n 1)))) (recur (inc n)) n))]
    {:kind "replace" :block id :from start :to (- an suffix) :inserted (- bn start suffix)}))
