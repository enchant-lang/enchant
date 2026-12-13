(ns durable.large-directory (:require [ec.data.durable :as d]))
(defn ms [] (ec.lang.time/monotonic-time :millisecond))
(defn k [i] (str "p" (+ 100000000 i)))
(def n 16777216)
(def path (ec.sys/env "STORE_DIR"))
(def mid (quot n 2))
(defn sample [h]
  (dotimes [i 256]
    (let [id (mod (+ 1 (* 971717 i)) n)]
      (assert (= (k id) (d/get h (k id)))))))
(let [start (ms) h (d/open path) opened (ms)]
  (try
    (assert (= n (:keys (d/stats h)) (:pages (d/stats h))))
    (sample h)
    (println {:opened-ms (- opened start) :sample-ms (- (ms) opened)})
    (d/put! h (k mid) "changed")
    (let [t (ms) checkpoint (d/checkpoint! h)]
      (assert (< (:written checkpoint) 40000))
      (println {:one-key-ms (- (ms) t) :written (:written checkpoint)}))
    (d/commit! h [[:delete (k 0)] [:put "z" "end"]])
    (let [checkpoint (d/checkpoint! h)]
      (assert (= n (:entries checkpoint)))
      (assert (< (:written checkpoint) 90000))
      (println {:boundary-bytes (:written checkpoint)}))
    (finally (d/close h))))
(let [h (d/open path)]
  (try
    (assert (nil? (d/get h (k 0))))
    (assert (= "changed" (d/get h (k mid))))
    (assert (= "end" (d/get h "z")))
    (assert (= [[(k (dec n)) (k (dec n))] ["z" "end"]] (d/range h (k (dec n)) nil)))
    (sample h)
    (println :reopened :ok)
    (finally (d/close h))))

;; Odd stride gives distinct positions modulo 2^24. Check untouched neighbours
;; too, so a misplaced subtree cannot pass by returning only updated values.
(defn position [i] (mod (+ 71213 (* 7393913 i)) n))
(defn batch [round]
  (mapv (fn [j]
          (let [i (+ j (* 64 round))]
            [:put (k (position i)) (str "v" i)]))
        (range 64)))
(dotimes [round 4]
  (let [h (d/open path)]
    (try
      (d/commit! h (batch round))
      (let [start (ms) cp (d/checkpoint! h)]
        (assert (= n (:entries cp)))
        (assert (< (:written cp) (* 64 40000)))
        (println {:spread round :written (:written cp) :elapsed-ms (- (ms) start)}))
      (finally (d/close h)))))
(let [h (d/open path)]
  (try
    (dotimes [i 256]
      (let [id (position i)]
        (assert (= [[(k (dec id)) (k (dec id))] [(k id) (str "v" i)] [(k (inc id)) (k (inc id))]]
                   (d/range h (k (dec id)) (k (+ 2 id)))))))
    (println :spread-reopened :ok)
    (finally (d/close h))))
