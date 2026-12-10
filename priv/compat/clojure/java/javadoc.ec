;; Pure-Enchant `clojure.java.javadoc` stub.

(ns clojure.java.javadoc)

(def *local-javadocs* (atom (list)))
(def *remote-javadocs* (atom {}))

(defn add-local-javadoc [path]
  (println path)
  nil)

(defn add-remote-javadoc [package-prefix url]
  (println package-prefix url)
  nil)

(defn javadoc [_class-or-object]
  nil)
