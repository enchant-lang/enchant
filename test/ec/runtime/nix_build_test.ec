(ns ec.runtime.nix-build-test (:require [ec.dev.nix :as nix]))
(def base ["--extra-experimental-features" "nix-command flakes" "build" "--no-link" "--print-out-paths"])
(assert (= (conj base ".#enchant") (nix/build-args ".#enchant" {})))
(assert (= (conj base "--offline" "--file" "guest dir" "kernel")
           (nix/build-args "kernel" {:file "guest dir" :offline true})))
(assert (= "--impure" (try (nix/build-args "--impure" {}) nil
                            (catch e (:target (ex-data e))))))
