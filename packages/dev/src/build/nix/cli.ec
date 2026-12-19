(ns dev.build.nix.cli (:require [dev.build.nix :as nix]))
(let [[op target & more] (ec.sys/argv)]
  (when-not target
    (throw "Expected ec nix compile FILE | host FILE | drv FILE | fleet FILE [--verify|--host NAME|--drvs] | build INSTALLABLE"))
  (case op
    "compile" (do (when (seq more) (throw "Unexpected extra arguments")) (println (nix/compile-file target)))
    "host" (do (when (seq more) (throw "Unexpected extra arguments")) (println (nix/compile-host target)))
    "drv" (do (when (seq more) (throw "Unexpected extra arguments")) (println (nix/compile-drv target)))
    "fleet"
    (let [[flag arg] more]
      (cond
        (or (nil? flag) (= flag "--verify"))
        (let [res (nix/verify-fleet-file target)]
          (println (str "OK fleet=" (:fleet res)
                        " hosts=" (pr-str (:hosts res))
                        " derivations=" (pr-str (:derivations res)))))
        (= flag "--host")
        (do (when-not arg (throw "Expected --host NAME"))
            (println (nix/compile-fleet-host target arg)))
        (= flag "--drvs")
        (println (nix/compile-fleet-drvs target))
        :else (throw "Expected --verify, --host NAME, or --drvs")))
    "build" (do (when (seq more) (throw "Unexpected extra arguments"))
                (doseq [path (nix/build! target {})] (println path)))
    (throw "Expected compile, host, drv, fleet, or build")))
