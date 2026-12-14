(ns ec.datom.join-test (:require [datom.change.dbsp :as j]))

(defn patch [rows changes]
  (reduce (fn [m [id row]] (if row (assoc m id row) (dissoc m id))) rows changes))

(defn oracle [left right]
  (reduce (fn [m [id l]]
            (if-let [r (get right (:fk l))] (assoc m id [l r]) m)) {} left))

(defn changes [i]
  (let [id (mod i 13) k (mod (+ i (quot i 13)) 5)]
    [(if (= 0 (mod i 4)) {} {id (when (pos? (mod i 7)) {:id id :fk k})})
     (if (= 0 (mod i 3)) {} {k (when (pos? (mod i 11)) {:key k :v i})})]))

(defn exercise [n]
  (let [jn (j/create-join [] [] :id :key :fk :key)]
    (loop [i 0 left {} right {} state @(:state jn) visits 0 emitted 0]
      (if (= n i) [visits emitted]
        (let [[dl dr] (changes i)
              l (patch left dl) r (patch right dr)
              result (j/join-step jn state dl dr)
              next (:state result) expected (oracle l r)
              old (set (vals (:joined state))) new (set (vals expected))
              edits (concat (map (fn [x] [-1 x]) (remove #(contains? new %) old))
                            (map (fn [x] [1 x]) (remove #(contains? old %) new)))]
          (assert (= expected (:joined next)))
          (assert (= (frequencies edits) (frequencies (:delta result))))
          (assert (every? seq (vals (:l-by-k next))))
          (recur (inc i) l r next (+ visits (:visited result)) (+ emitted (count edits))))))))

(let [jn (j/create-join [{:id 1 :fk :a}] [{:key :a}] :id :key :fk :key)]
  (assert (= {} (j/apply-join-left-deltas! jn [1] {}))))
(println "512 ticks, visited rows and signed outputs" (exercise 512))
