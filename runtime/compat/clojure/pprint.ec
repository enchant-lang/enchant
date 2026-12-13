;; Pure-Enchant `clojure.pprint` implementation.
;; Provides pretty printing, tabular printing, and basic `cl-format`.

(ns ^:native clojure.pprint
  (:require [clojure.string :as s]))

(def ^:dynamic *print-pretty* true)
(def ^:dynamic *print-right-margin* 72)
(def ^:dynamic *print-miser-width* 40)
(def ^:dynamic *print-suppress-namespaces* nil)

(defn- spaces [n]
  (apply str (repeat (max 0 n) " ")))

(defn- format-pretty [x indent right-margin]
  (let [flat (pr-str x)]
    (if (or (<= (+ indent (ec.str/length flat)) right-margin)
            (not (coll? x))
            (empty? x))
      flat
      (cond
        (vector? x)
        (let [inner-indent (inc indent)
              parts (mapv #(format-pretty % inner-indent right-margin) x)]
          (str "[" (s/join (str "\n" (spaces inner-indent)) parts) "]"))

        (set? x)
        (let [inner-indent (+ indent 2)
              parts (mapv #(format-pretty % inner-indent right-margin) (seq x))]
          (str "#{" (s/join (str "\n" (spaces inner-indent)) parts) "}"))

        (map? x)
        (let [inner-indent (inc indent)
              parts (mapv (fn [[k v]]
                            (let [ks (pr-str k)
                                  vs (format-pretty v (+ inner-indent (ec.str/length ks) 1) right-margin)]
                              (str ks " " vs)))
                          (seq x))]
          (str "{" (s/join (str ",\n" (spaces inner-indent)) parts) "}"))

        (sequential? x)
        (let [inner-indent (inc indent)
              parts (mapv #(format-pretty % inner-indent right-margin) (seq x))]
          (str "(" (s/join (str "\n" (spaces inner-indent)) parts) ")"))

        :else flat))))

(defn pprint
  "Pretty-print object x to stdout (or optional writer)."
  ([x]
   (println (if *print-pretty*
              (format-pretty x 0 (or *print-right-margin* 72))
              (pr-str x)))
   nil)
  ([x _writer]
   (pprint x)))

(defn write
  "Write an object subject to the current bindings of the printer control variables."
  [x & opts]
  (let [m (if (even? (count opts)) (apply hash-map opts) {})
        pretty? (if (contains? m :pretty) (:pretty m) *print-pretty*)
        margin (or (:right-margin m) *print-right-margin* 72)
        out (if pretty? (format-pretty x 0 margin) (pr-str x))]
    (if (nil? (:stream m))
      out
      (do (print out) nil))))

(defn print-table
  "Prints a collection of maps in a textual table."
  ([rows] (print-table (keys (first rows)) rows))
  ([ks rows]
   (when (seq rows)
     (let [ks (vec ks)
           widths (mapv (fn [k]
                          (apply max
                                 (ec.str/length (str k))
                                 (map #(ec.str/length (str (get % k))) rows)))
                        ks)
           pad (fn [s w] (str s (spaces (- w (ec.str/length s)))))
           fmt-row (fn [cells]
                     (str "| " (s/join " | " (mapv pad cells widths)) " |"))
           sep (str "|-" (s/join "-+-" (mapv #(apply str (repeat % "-")) widths)) "-|")]
       (println)
       (println (fmt-row (mapv str ks)))
       (println sep)
       (doseq [r rows]
         (println (fmt-row (mapv #(str (get r %)) ks))))))))

(defn cl-format
  "Portable subset of Common Lisp format (~a, ~s, ~d, ~f, ~%, ~~, ~&)."
  [writer fmt & args]
  (let [cps (ec.str/graphemes (str fmt))
        n (count cps)
        result
        (loop [i 0 a-idx 0 out []]
          (if (>= i n)
            (apply str out)
            (let [c (nth cps i)]
              (if (and (= c "~") (< (inc i) n))
                (let [d (s/lower-case (nth cps (inc i)))]
                  (case d
                    "a" (recur (+ i 2) (inc a-idx) (conj out (str (nth args a-idx nil))))
                    "s" (recur (+ i 2) (inc a-idx) (conj out (pr-str (nth args a-idx nil))))
                    "d" (recur (+ i 2) (inc a-idx) (conj out (str (long (or (nth args a-idx 0) 0)))))
                    "f" (recur (+ i 2) (inc a-idx) (conj out (str (double (or (nth args a-idx 0.0) 0.0)))))
                    "%" (recur (+ i 2) a-idx (conj out "\n"))
                    "&" (recur (+ i 2) a-idx (conj out (if (or (empty? out) (= "\n" (peek out))) "" "\n")))
                    "~" (recur (+ i 2) a-idx (conj out "~"))
                    (recur (+ i 2) a-idx (conj out c (nth cps (inc i))))))
                (recur (inc i) a-idx (conj out c))))))]
    (if (nil? writer)
      result
      (do (print result) nil))))

(defmacro pp
  "A convenience macro that pretty prints the last thing output."
  []
  `(pprint *1))
