;; ec/api/main.ec — the `ec api` entry point (see ec.api.cli/USAGE).
(ns ^:native ec.api.main (:require [ec.api.cli :as cli]))
(let [args (vec (ec.sys/argv))]
  (if (contains? #{["settings" "--demo"] ["settings" "--demo" "--managed"]} args)
    (do (require '[ec.api.demo :as demo])
        (demo/terminal (if (= 3 (count args)) :managed :personal)))
    (if (contains? #{["settings"] ["settings" "--station"]} args)
      (do (require '[ec.api.settings :as settings])
          (settings/open! (or (= "--station" (second args)) (ec.io.fs/exists? "/etc/enchant/isolated"))))
      (cli/main args))))
