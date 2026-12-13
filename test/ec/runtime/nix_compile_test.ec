(ns ec.runtime.nix-compile-test
  (:require [ec.dev.build.nix :as nix] [ec.dev.build.nix.host :as host] [clojure.string :as str]))

(assert (= "{\n  \"in\" = true;\n}" (nix/emit {:in true})))
(assert (= "\"\\${HOME}\"" (nix/emit "${HOME}")))
(assert (= "[ 42 false \"hello\" ]" (nix/emit [42 false "hello"])))
(assert (try (nix/emit '(println "never run")) false (catch _ true)))
(assert (seq (host/verify-host {:services {"web" {:after ["missing"]}}})))
(assert (empty? (host/verify-host {:services {"web" {:argv ["serve"]}}})))
(assert (str/includes? (host/emit-nixos-module {:hostname "example"} "example.ec") "hostName = \"example\";"))
(assert (= "[ (-1) 0 1 ]" (nix/emit [-1 0 1])))
