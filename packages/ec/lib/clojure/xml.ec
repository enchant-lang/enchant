;; Pure-Enchant `clojure.xml` minimal portable implementation.

(ns clojure.xml)

(defn emit-element [e]
  (if (string? e)
    (println e)
    (do
      (print (str "<" (name (:tag e))))
      (when (:attrs e)
        (doseq [[k v] (:attrs e)]
          (print (str " " (name k) "='" v "'"))))
      (if (:content e)
        (do
          (println ">")
          (doseq [c (:content e)]
            (emit-element c))
          (println (str "</" (name (:tag e)) ">")))
        (println "/>")))))

(defn emit [x]
  (println "<?xml version='1.0' encoding='UTF-8'?>")
  (emit-element x))
