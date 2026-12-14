;; Workbench handles the interactive settings and demo views for ec api settings.
(ns ^:native workbench.commands.api (:require [gateway.cli :as cli]))
(let [args (vec (ec.sys/argv))]
  (if (contains? #{["settings" "--demo"] ["settings" "--demo" "--managed"]} args)
    (do (require '[workbench.settings.demo :as demo])
        (demo/terminal (if (= 3 (count args)) :managed :personal)))
    (if (contains? #{["settings"] ["settings" "--station"]} args)
      (do (require '[workbench.settings :as settings])
          (settings/open! (or (= "--station" (second args)) (ec.io.files/exists? "/etc/enchant/isolated"))))
      (cli/main args))))
