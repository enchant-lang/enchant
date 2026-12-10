;; babashka.fs drop-in compatibility shim over native Enchant `ec.fs/*` + `ec.fs/ls-stat`.
(ns babashka.fs
  (:require [clojure.string :as str]))

(defn path [& parts]
  (str/join "/" (remove #(or (nil? %) (= "" (str %))) (map str parts))))

(defn exists? [p] (ec.fs/exists? (str p)))
(defn directory? [p] (ec.fs/dir? (str p)))
(defn regular-file? [p] (and (ec.fs/exists? (str p)) (not (ec.fs/dir? (str p)))))

(defn file-name [p]
  (let [s (str p)
        parts (str/split s "/")]
    (last (remove empty? parts))))

(defn parent [p]
  (let [s (str p)
        parts (vec (remove empty? (str/split s "/")))]
    (when (> (count parts) 1)
      (let [prefix (if (str/starts-with? s "/") "/" "")]
        (str prefix (str/join "/" (subvec parts 0 (dec (count parts)))))))))

(defn extension [p]
  (let [nm (or (file-name p) "")
        parts (str/split nm ".")]
    (when (> (count parts) 1)
      (last parts))))

(defn strip-ext [p]
  (let [s (str p)
        ext (extension s)]
    (if ext
      (subs s 0 (- (count s) (inc (count ext))))
      s)))

(defn size [p]
  (let [st (ec.fs/stat (str p))]
    (if (map? st) (:size st) 0)))

(defn last-modified-time [p]
  (let [st (ec.fs/stat (str p))]
    (when (map? st) (:mtime st))))

(defn list-dir [dir]
  (let [d (str dir)
        res (ec.fs/ls-stat d)]
    (if (and (vector? res) (= :ok (first res)))
      (mapv #(path d (:name %)) (second res))
      [])))

(defn read-all-lines [p]
  (ec.fs/read-lines (str p)))

(defn create-dirs [p]
  (ec.fs/mkdir-p (str p))
  (str p))

(defn spit-bytes [p content]
  (ec.fs/write (str p) content)
  (str p))
