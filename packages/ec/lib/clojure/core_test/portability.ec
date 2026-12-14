;; Enchant-native portability layer for jank-lang/clojure-test-suite.

(ns ^:native clojure.core-test.portability
  (:require [clojure.test :as t]))

(defmacro when-var-exists [var-sym & body]
  (if (resolve var-sym)
    `(do ~@body)
    nil))

(defn string-encoding [] :utf8)

(defn big-int? [n]
  (ec.val/big-int? n))

(defn lazy-seq? [x]
  (ec.val/lazy-seq? x))

(defn sleep [ms]
  (ec.system.process/sleep ms))

(defn temp-filename []
  (str "/tmp/enchant_cts_" (ec.core.time/monotonic) ".tmp"))

(defn delete-file [path]
  (when (ec.io.files/exists? path)
    (ec.io.files/rm path))
  true)

(defmacro with-temp-file [[sym] & body]
  `(let [~sym (clojure.core-test.portability/temp-filename)]
     (try
       ~@body
       (finally
         (clojure.core-test.portability/delete-file ~sym)))))

(defn string-reader [s]
  {:type :string-reader :content (str s)})

(defmacro thrown? [& body]
  `(try
     (do ~@body false)
     (catch _e true)))

(defmacro thrown-with-msg? [re & body]
  `(try
     (do ~@body false)
     (catch e#
       (boolean (re-find ~re (str (or (ex-message e#) e#)))))))
