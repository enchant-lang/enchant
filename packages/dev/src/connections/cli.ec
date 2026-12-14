;; Desktop entry point for ec api settings.
(ns ^:native dev.connections.cli (:require [gateway.cli :as cli]))
(let [args (vec (ec.sys/argv))]
  (if (contains? #{["settings" "--demo"] ["settings" "--demo" "--managed"]} args)
    (do (require '[dev.connections.demo :as demo])
        (demo/terminal (if (= 3 (count args)) :managed :personal)))
    (if (contains? #{["settings"] ["settings" "--station"]} args)
      (do (require '[dev.connections :as settings])
          (settings/open! (or (= "--station" (second args)) (ec.io.files/exists? "/etc/enchant/isolated"))))
      (cli/main args))))
