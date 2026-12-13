(ns ec.dev.build.nix.cli (:require [ec.dev.build.nix :as nix]))
(let [[op target & more] (ec.sys/argv)]
  (when (or (not target) (seq more)) (throw "Expected ec nix compile FILE | host FILE | build INSTALLABLE"))
  (case op
    "compile" (println (nix/compile-file target))
    "host" (println (nix/compile-host target))
    "build" (doseq [path (nix/build! target {})] (println path))
    (throw "Expected compile, host or build")))
