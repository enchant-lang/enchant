(ns ec.data.paged-ranges-test (:require [ec.data.durable :as d]
                                       [ec.data.range-directory :as directory]))

(defn fresh [] (str (ec.sys/tmp-dir) "/paged-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn k [i] (str "shared-prefix-longer-than-twenty/" (+ i 10000)))
(def pad (apply str (repeat 1024 "a")))
(defn v [i] (str pad i))
(defn check-order! [h expected backwards?]
  (let [pos (atom 0)
        keys (vec (sort (keys expected)))
        ordered (if backwards? (vec (reverse keys)) keys)]
    (d/visit h nil nil backwards?
      (fn [key value]
        (let [id (nth ordered @pos)]
          (assert (= (k id) (ec.data.bytes/to-string key)))
          (assert (= (v (get expected id)) (ec.data.bytes/to-string value)))
          (swap! pos inc)
          true)))
    (assert (= (count expected) @pos))))

(defn check-seeks! [h]
  ;; Each point lookup checks the complete path once, even on repeat.
  (let [depth (inc (:dir-height (:snap @(:state h))))
        reads (atom 0)
        read-node directory/node]
    (with-redefs [directory/node (fn [snap ref level limit]
                                   (swap! reads inc)
                                   (read-node snap ref level limit))]
      (doseq [id [1000 1650 1650 10999]]
        (reset! reads 0)
        (assert (= (v id) (d/get h (k id))))
        (assert (= depth @reads)))))
  (doseq [back? [true false] left? [true false] right? [true false]]
    (let [ids (range (if left? 1649 1650) (if right? 1653 1652))
          found (atom [])]
      (d/visit h [(k 1649) left?] [(k 1652) right?] back?
        (fn [key _] (swap! found conj (ec.data.bytes/to-string key)) true))
      (assert (= (mapv k (if back? (reverse ids) ids)) @found)))))

;; Start from a flat ECR1 directory. Upgrade it without rewriting its values.
;; Then force multiple directory splits, front inserts, interior gaps and
;; compactions while comparing both traversal directions to a separate map.
(let [dir (fresh) values (atom {})]
  (try
    (let [flat (d/open dir {:layout :ranges})]
      (try
        (doseq [batch (range 10)]
          (let [ids (mapv #(+ 1000 (* batch 1000) %) (range 1000))]
            (d/commit! flat (mapv (fn [i] [:put (k i) (v i)]) ids) false)
            (swap! values into (mapv (fn [i] [i i]) ids))))
        (d/checkpoint! flat)
        (assert (= :ranges (:layout (d/stats flat))))
        (finally (d/close flat))))
    (let [h (d/open dir {:layout :paged-ranges})]
      (try
        (assert (< (:written (d/checkpoint! h)) 16384))
        (assert (= :paged-ranges (:layout (d/stats h))))
        (assert (zero? (:reclaimable-bytes (d/stats h))))
        (assert (= 10000 (:entries (d/verify-ranges! h))))
        (check-seeks! h)
        (doseq [turn (range 10)]
          (let [front (range (- 900 (* turn 100)) (- 1000 (* turn 100)))
                touched (mapv #(mod (+ (* turn 97) (* 811 %)) 11000) (range 21))
                edits (mapv (fn [i] [i (when (or (< i 1000) (odd? (+ i turn))) (+ i (* turn 11111)))])
                            (concat front touched))]
            (d/commit! h (mapv (fn [[i value]] (if value [:put (k i) (v value)] [:delete (k i)])) edits))
            (swap! values (fn [m] (reduce (fn [m [i value]] (if value (assoc m i value) (dissoc m i))) m edits)))
            (d/checkpoint! h)
            (doseq [id touched] (assert (= (when-let [x (get @values id)] (v x)) (d/get h (k id)))))))
        (check-order! h @values false)
        (d/compact-ranges! h)
        (assert (zero? (:reclaimable-bytes (d/stats h))))
        (finally (d/close h))))
    (let [h (d/open dir)]
      (try
        (assert (= :paged-ranges (:layout (d/stats h))))
        (check-order! h @values true)
        (d/commit! h (mapv (fn [id] [:delete (k id)]) (keys @values)))
        (assert (zero? (:entries (d/checkpoint! h))))
        (assert (empty? (d/range h nil nil)))
        (d/put! h "again" "ok")
        (d/checkpoint! h)
        (assert (= "ok" (d/get h "again")))
        (finally (d/close h))))
    (finally (ec.io.files/rm-rf dir))))
