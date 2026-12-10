;; Minimal Enchant-native `clojure.pprint` compatibility stub.

(ns clojure.pprint)

(defn pprint [x]
  (println (pr-str x))
  nil)

(defn write [x & _opts]
  (pr-str x))
