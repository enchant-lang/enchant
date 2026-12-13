(ns ec.dev.source.selection)
(defn map-pos
  "Where offset `pos` lands after `change`. `bias` (:left or :right) says
   which side of text inserted exactly at `pos` it stays on."
  ([change pos] (map-pos change pos :left))
  ([change pos bias]
   (loop [cs (seq change) d 0]
     (if (empty? cs)
       (+ pos d)
       (let [[f t x] (first cs) grow (- (count x) (- t f))]
         (cond
           (< pos f) (+ pos d)
           (and (= pos f) (= f t)) (if (= bias :right) (recur (rest cs) (+ d grow)) (+ pos d))
           (< pos t) (+ f d (if (= bias :right) (count x) 0))
           :else (recur (rest cs) (+ d grow))))))))

(defn map-span [change [a b]]
  (let [a2 (map-pos change a :left) b2 (map-pos change b :right)] [a2 (max a2 b2)]))

;; Offsets count Unicode code points. The native reader supplies numbered nodes [start end parent children].
;; This small projection uses only core forms available in enchant-browser.wasm.
(defn neighbor [xs id delta]
  (loop [i 0]
    (cond (>= i (count xs)) nil
          (= id (get xs i)) (get xs (+ i delta))
          :else (recur (inc i)))))
(defn walk [tree id direction]
  (let [node (get tree id) parent (get node 2)
        siblings (get (get tree parent) 3)
        target (case direction
                 0 (neighbor siblings id -1)
                 1 (first (get node 3))
                 2 parent
                 3 (neighbor siblings id 1)
                 nil)]
    (if (and target (> target 0)) target id)))

;; Direction codes are left, in, out, right in that order.
;; Return the node and its half-open source range in one VM call.
(defn step [tree id direction]
  (let [next-id (walk tree id direction) node (get tree next-id)]
    [next-id (get node 0) (get node 1)]))
