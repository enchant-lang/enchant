(ns example.transducers)
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn measure [label f g]
  (let [sample (f)]
    (assert (= sample (g)))
    (println label :pairs-us
      (mapv (fn [i]
              (let [flip (odd? i) first-run (if flip g f) last-run (if flip f g)
                    start (now) a (first-run) mid (now) b (last-run) end (now)]
                (assert (= sample a b))
                (if flip [(- end mid) (- mid start)] [(- mid start) (- end mid)])))
            (range 5)))))


;; Compute how much signed 32-bit headroom a device would need for
;; arbitrary scheduling. The host already validated all slot addresses.
(defn magnitude [n] (if (neg? n) (- n) n))
(defn amount [row] (magnitude (nth row 2)))
(defn old-check [room jobs]
  (<= (reduce + 0 (map amount (reduce into [] (mapv :edits jobs)))) room))

(defn partition-check [room jobs]
  (let [cost (fn [job] (reduce + 0 (map amount (:edits job))))
        spend (fn [left n] (if (> n left) (reduced -1) (- left n)))]
    (<= 0 (transduce (map cost) (completing spend) room jobs))))

;; 10 is already in the largest accumulator. A later cancellation
;; cannot make an earlier overflow safe under every scheduling order.
(def room (- 2147483647 10))
(def changes (mapv (fn [i] [i (mod i 8) (- (mod i 17) 8)]) (range 4096)))
(defn partitions [data]
  (mapv (fn [part] {:edits (vec part)}) (partition-all 512 data)))

(println "Each pair is [flat vector, partition transducer] in microseconds.")
(doseq [[label data] [[:fits changes] [:overflow (assoc changes 0 [0 0 2147483647])]]]
  (let [jobs (partitions data)]
    (assert (= (= :fits label) (partition-check room jobs)))
    (measure label #(old-check room jobs) #(partition-check room jobs))))

;; Separate the cost of changing the algorithm from using a transducer.
;; Both versions below already know that each map has unique keys.
(println "Each pair is [filtered sequence, filtering transducer] in microseconds.")
(let [left (zipmap (range 24) (range 24))
      right (zipmap (range 8 32) (range 24))
      common? (fn [k] (contains? left k))]
  (measure :join-keys
    #(into (vec (keys left)) (remove common? (keys right)))
    #(into (vec (keys left)) (remove common?) (keys right))))
