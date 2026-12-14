;; Enchant-native stub for `clojure.test-helper` used by upstream Clojure tests.

(ns ^:native clojure.test-helper)

(defn platform-newlines [s]
  (str s))

(defn temp-ns [& _imports]
  (let [ns-sym (gensym "temp-ns-")]
    (in-ns ns-sym)
    ns-sym))

(defmacro eval-in-temp-ns [& forms]
  `(let [prev# (ec.env/current-ns)]
     (try
       (clojure.test-helper/temp-ns)
       (do ~@forms)
       (finally
         (in-ns prev#)))))

(defn exception
  ([] (ex-info "exception" {}))
  ([msg] (ex-info (str msg) {})))

(defmacro should-not-reflect [& body]
  `(do ~@body))

(defmacro with-err-print-writer [& body]
  `(do ~@body))

(defmacro with-var-roots [root-map & body]
  `(ec.core/with-redefs-fn ~root-map (fn [] ~@body)))
