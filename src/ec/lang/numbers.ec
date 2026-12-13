(ns ec.lang.numbers)
(defn round [x]
  (if (int? x) x (ec.lang.numbers/truncate (if (>= x 0) (+ x 0.5) (- x 0.5)))))
(defn abs [x] (if (< x 0) (- x) x))
(defn min [a b] (if (<= a b) a b))
(defn max [a b] (if (>= a b) a b))
(defn ceil [x]
  (let [t (ec.lang.numbers/truncate x)]
    (if (> x t) (inc t) t)))
(defn floor [x]
  (let [t (ec.lang.numbers/truncate x)]
    (if (< x t) (dec t) t)))
