;; Preserve the ecctl API while sharing the compiler with ec nix.
(ns ecinit.nix (:require [ec.dev.nix.data :as data]))
(def parse data/parse)
(def emit data/emit)
