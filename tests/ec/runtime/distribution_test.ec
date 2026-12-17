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
(assert (= ["src"] (dist/sources :minimal {:install {:minimal ["src"]}})))
(assert (= ["src" "lib"] (dist/sources :full {:paths ["src" "lib"] :install {:minimal ["src"]}})))
(assert (= :refused (try (dist/sources :minimal {:install {:minimal ["src/../secrets"]}})
                         (catch _ :refused))))

(assert (= ["runtime/bootstrap" "packages/a/env.ec" "packages/a/src"
            "packages/b/env.ec" "packages/b/src"]
           (dist/layout :minimal {:minimal ["a"]} #(get manifests %))))
(let [paths (dist/layout :standard {:standard ["a" "b"]} #(get manifests %))]
  (assert (= 1 (count (filter #(= % "packages/b/env.ec") paths))))
  (assert (some #{"apps/editor/env.ec"} paths))
  (assert (some #{"packages/ui/assets"} paths))
  (assert (some #{"packages/logic/assets/lean"} paths)))
