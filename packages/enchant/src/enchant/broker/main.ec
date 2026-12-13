;; ec/api/main.ec — the `ec api` entry point (see enchant.broker.cli/USAGE).
(ns ^:native enchant.broker.main (:require [enchant.broker.cli :as cli]))
(let [args (vec (ec.sys/argv))]
  (if (contains? #{["settings" "--demo"] ["settings" "--demo" "--managed"]} args)
    (do (require '[enchant.broker.demo :as demo])
        (demo/terminal (if (= 3 (count args)) :managed :personal)))
    (if (contains? #{["settings"] ["settings" "--station"]} args)
      (do (require '[enchant.broker.settings :as settings])
          (settings/open! (or (= "--station" (second args)) (ec.io.files/exists? "/etc/enchant/isolated"))))
      (cli/main args))))
