(ns core.datafy-test
  (:require [clojure.core.protocols :as p]
            [clojure.datafy :as datafy]
            [dev.test :as t]))

;; 1. Defaults & identity semantics
(t/assert-eq! "nil datafies to nil" (datafy/datafy nil) nil)
(t/assert-eq! "int datafies to self" (datafy/datafy 42) 42)
(let [m {:a 1 :b 2}]
  (t/assert-eq! "plain map returns identical" (identical? m (datafy/datafy m)) true)
  (t/assert-eq! "default nav returns v" (datafy/nav m :a 1) 1))

;; 2. Atom (IDeref) datafication -> [deref-val] with ::obj / ::class metadata
(let [a (atom {:count 7})
      d (datafy/datafy a)]
  (t/assert-eq! "atom datafies to 1-vec" d [{:count 7}])
  (t/assert-eq! "atom ::obj metadata" (identical? a (:clojure.datafy/obj (meta d))) true)
  (t/assert-eq! "atom ::class metadata present" (some? (:clojure.datafy/class (meta d))) true))

;; 3. ExceptionInfo (ex-info) datafication -> Throwable->map shape
(let [inner (ex-info "root cause" {:code 503})
      outer (ex-info "top failure" {:op :sync} inner)
      d (datafy/datafy outer)]
  (t/assert-eq! "ex-info root cause" (:cause d) "root cause")
  (t/assert-eq! "ex-info outer data" (:data d) {:op :sync})
  (t/assert-eq! "ex-info via chain length" (count (:via d)) 2)
  (t/assert-eq! "ex-info via[0]" (:message (first (:via d))) "top failure")
  (t/assert-eq! "ex-info via[1]" (:message (second (:via d))) "root cause")
  (t/assert-eq! "ex-info ::obj metadata" (identical? outer (:clojure.datafy/obj (meta d))) true))

;; 4. Clojure 1.10+ :extend-via-metadata for Datafiable and Navigable
(let [store {:users {1 {:name "Alice"} 2 {:name "Bob"}}}
      order (with-meta {:id :ord-1 :user-id 1}
              {'clojure.core.protocols/datafy
               (fn [o]
                 (with-meta {:id (:id o) :user (:user-id o) :datafied? true}
                   {'clojure.core.protocols/nav
                    (fn [_coll k v]
                      (if (= k :user)
                        (get-in store [:users v])
                        v))}))})
      df (datafy/datafy order)]
  (t/assert-eq! "meta datafy applied" (:datafied? df) true)
  (t/assert-eq! "meta datafy attaches ::obj" (identical? order (:clojure.datafy/obj (meta df))) true)
  (t/assert-eq! "meta nav resolves foreign key" (datafy/nav df :user (:user df)) {:name "Alice"})
  (t/assert-eq! "meta nav passthrough" (datafy/nav df :id (:id df)) :ord-1)
  ;; Direct protocol call also honors metadata extension
  (t/assert-eq! "direct p/datafy honors meta" (:datafied? (p/datafy order)) true)
  (t/assert-eq! "direct p/nav honors meta" (p/nav df :user (:user df)) {:name "Alice"}))

;; 5. Custom Navigable via metadata preserves existing metadata alongside ::obj
(let [raw (with-meta {:ref 42}
            {'clojure.core.protocols/datafy
             (fn [x]
               (with-meta (assoc x :extra :ok)
                 {:custom/tag :preserved
                  'clojure.core.protocols/nav (fn [_ k v] (if (= k :ref) (* v 2) v))}))})
      d (datafy/datafy raw)]
  (t/assert-eq! "preserves custom metadata" (:custom/tag (meta d)) :preserved)
  (t/assert-eq! "preserves nav metadata" (datafy/nav d :ref 42) 84)
  (t/assert-eq! "attaches ::obj" (:clojure.datafy/obj (meta d)) raw))

(println "ALL CLOJURE.DATAFY CONFORMANCE TESTS PASSED")
