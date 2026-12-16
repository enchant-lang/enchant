(ns example.proof.questions
  (:require [logic :refer [query answer forall exists the between list-of explain]]))

(defn square [x] (* x x))
(defn involution [domain f]
  (forall [x domain] (= (f (f x)) x)))

;; Recover the right triangle with perimeter 120 and shortest side 20.
(println (answer
  (query [?a ?b ?c]
    (in ?a [20])
    (in ?b (between ?a 50))
    (in ?c (between ?b 80))
    (= 120 (+ ?a ?b ?c))
    (= (+ (square ?a) (square ?b)) (square ?c)))))

(println (answer (query [?x] (in ?x (between -10 10)) (= (square ?x) 25))))
(println (the [x (between -10 10)] (and (pos? x) (= (square x) 25))))
(println (explain (forall [x (between 0 5)]
                    (exists [y (between 0 5)] (= (+ x y) 5)))))
(println (explain (involution ['() '(1 2) '(3 4 5)] reverse)))
(println (explain (involution [nil '() '(1 2)] reverse)))
(println (explain (involution (list-of int?) reverse)))
