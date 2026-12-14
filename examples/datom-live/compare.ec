(ns example.compare
  (:require [clojure.string :as str]))

;; Nix supplies the VM. Legacy source is generated from the same two
;; examples in nix/datom-comparison.nix. No provider accounts are used.
(let [sdk (ec.sys/env "DATOM_FJALL_SDK")]
  (when-not (and (string? sdk) (str/starts-with? sdk "/nix/store/"))
    (throw (ex-info "Set DATOM_FJALL_SDK to a trusted pre-cutover SDK store path" {})))
  (println "Building the paired Datom benchmark on a remote KVM builder.")
  (let [[log code] (ec.sys/cmd "nix" ["build" "-j0" "--impure" "--no-link" "--print-out-paths"
                                      "-f" "nix/datom-comparison.nix" "--argstr" "sdk" sdk]
                               {:stderr_to_stdout true})]
    (when-not (zero? code)
      (println log)
      (throw (ex-info "Datom comparison failed" {:exit code})))
    (let [path (first (str/split log #"\n"))]
      (println "Results in" path)
      (println (ec.io.files/read (str path "/measurements"))))))
