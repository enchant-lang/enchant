;; babashka.fs drop-in compatibility shim over native Enchant `ec.io.files/*` + `ec.io.files/ls-stat`.
(ns babashka.fs
  (:require [clojure.string :as str]))

(defn path [& parts]
  (str/join "/" (remove #(or (nil? %) (= "" (str %))) (map str parts))))

(defn exists? [p] (ec.io.files/exists? (str p)))
(defn directory? [p] (ec.io.files/dir? (str p)))
(defn regular-file? [p] (and (ec.io.files/exists? (str p)) (not (ec.io.files/dir? (str p)))))

(defn file-name [p]
  (let [s (str p)
        parts (ec.str/split s "/")]
    (last (remove empty? parts))))

(defn parent [p]
  (let [s (str p)
        parts (vec (remove empty? (ec.str/split s "/")))]
    (when (> (count parts) 1)
      (let [prefix (if (str/starts-with? s "/") "/" "")]
        (str prefix (str/join "/" (subvec parts 0 (dec (count parts)))))))))

(defn extension [p]
  (let [nm (or (file-name p) "")
        parts (ec.str/split nm ".")]
    (when (> (count parts) 1)
      (last parts))))

(defn strip-ext [p]
  (let [s (str p)
        ext (extension s)]
    (if ext
      (subs s 0 (- (count s) (inc (count ext))))
      s)))

(defn- stat-map [p]
  (let [st (ec.io.files/stat (str p))]
    (cond
      (and (vector? st) (= :ok (first st)) (map? (second st))) (second st)
      (map? st) st
      :else nil)))

(defn size [p]
  (or (:size (stat-map p)) 0))

(defn last-modified-time [p]
  (:mtime (stat-map p)))

(defn list-dir [dir]
  (let [d (str dir)
        res (ec.io.files/ls-stat d)]
    (if (and (vector? res) (= :ok (first res)))
      (mapv #(path d (:name %)) (second res))
      [])))

(defn read-all-lines [p]
  (ec.io.files/read-lines (str p)))

(defn create-dirs [p]
  (ec.io.files/mkdir-p (str p))
  (str p))

(defn spit-bytes [p content]
  (ec.io.files/write (str p) content)
  (str p))
