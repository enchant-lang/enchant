(ns distribution-test (:require [dev.build.distribution :as dist]))

(def manifests
  {"a" {:name "a" :paths ["src"] :deps {'b {:local/root "../b"}}}
   "b" {:name "b" :paths ["src"] :deps {'a {:local/root "../a"}}}})
(assert (= ["a" "b"] (dist/packages :app {:app ["a" "a"]} #(get manifests %))))
(assert (= :refused
           (try (dist/packages :absent {} #(get manifests %))
                (catch _ :refused))))
