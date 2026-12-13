;; Run from the checkout root with ./bin/ec run scripts/build-package.ec -- TARGET
(ns build-package (:require [ec.dev.build :as build]))
(let [targets (ec.sys/argv)]
  (doseq [target (if (seq targets) targets [:enchant])]
    (doseq [path (build/package! target)] (println path))))
