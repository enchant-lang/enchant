(ns examples.hello)

(defn fib [n]
  (loop [i n a 0 b 1]
    (if (< i 1) a
      (recur (- i 1) b (+ a b)))))

(println "Hello from Enchant (.ec)! fib(30) =" (fib 30))
