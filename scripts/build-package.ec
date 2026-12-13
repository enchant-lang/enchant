;; Run from the checkout root with ./bin/ec run scripts/build-package.ec -- TARGET
(ns build-package (:require [ec.dev.nix :as nix]))
(let [targets (ec.sys/argv)]
  (doseq [target (if (seq targets) targets [".#enchant"])]
    (let [guest (get {"ecvm-kernel" "kernel" "ecvm-busybox" "busybox"} target)
          opts (if guest {:file "enchant-native/init/ecvm/guest"} {})]
      (doseq [path (nix/build! (or guest target) opts)] (println path)))))
