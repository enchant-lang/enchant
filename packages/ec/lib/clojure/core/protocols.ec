;; Pure-Enchant `clojure.core.protocols` implementation.

(ns clojure.core.protocols)

(defprotocol Datafiable
  :extend-via-metadata true
  (datafy [o] "return a representation of o as data (default identity)"))

(defprotocol Navigable
  :extend-via-metadata true
  (nav [coll k v] "return (possibly transformed) v in the context of coll and k (default v)"))

(extend-protocol Datafiable
  nil
  (datafy [_] nil)
  Object
  (datafy [o] o))

(extend-protocol Navigable
  nil
  (nav [_ _ v] v)
  Object
  (nav [_ _ v] v))
