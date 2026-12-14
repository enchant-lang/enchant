(ns distribution-test (:require [dev.build.distribution :as dist]))

(def manifests
  {"a" {:name "a" :paths ["src"] :deps {'b {:local/root "../b"}}}
   "b" {:name "b" :paths ["src"]}})
(assert (= ["a" "b"] (dist/packages :app {:app ["a" "a"]} #(get manifests %))))
(assert (= :refused
           (try (dist/packages :absent {} #(get manifests %))
                (catch _ :refused))))

(assert (= :cycle
           (try (dist/packages :app {:app ["a"]}
                  #(assoc (get manifests %) :deps {'a {:local/root "../a"}}))
                (catch _ :cycle))))
(assert (= ["ec"] (dist/sources :minimal {:install {:minimal ["ec"]}})))
(assert (= ["."] (dist/sources :full {:install {:minimal ["ec"]}})))
(assert (= :refused (try (dist/sources :minimal {:install {:minimal ["src/../secrets"]}})
                         (catch _ :refused))))
