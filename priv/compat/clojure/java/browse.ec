;; Pure-Enchant `clojure.java.browse` stub.

(ns clojure.java.browse)

(defn browse-url [url]
  (throw (ex-info "browse-url is not supported in headless enchant-native" {:url url})))
