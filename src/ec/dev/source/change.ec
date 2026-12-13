;; Portable splice algebra. Coordinates are Unicode code points.
(ns ec.dev.source.change)
(defn slice
  ([s start] (ec.str/subs s start (count s)))
  ([s start end] (ec.str/subs s start end)))

(defn apply-change
  "The text of `src` after `change`."
  [src change]
  (loop [cs (seq change) prev 0 acc ()]
    (if (empty? cs)
      (apply str (reverse (cons (slice src prev) acc)))
      (let [[f t x] (first cs)]
        (recur (rest cs) t (cons x (cons (slice src prev f) acc)))))))

(defn invert
  "The change that takes the result of `change` on `src` back to `src`."
  [src change]
  (loop [cs (seq change) d 0 acc []]
    (if (empty? cs)
      acc
      (let [[f t x] (first cs) nf (+ f d)]
        (recur (rest cs) (+ d (- (count x) (- t f)))
               (conj acc [nf (+ nf (count x)) (slice src f t)]))))))
