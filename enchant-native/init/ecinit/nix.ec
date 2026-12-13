;; Preserve the ecctl API while sharing the compiler with ec nix.
(ns ecinit.nix (:require [ec.dev.build.nix.data :as data]))
(defn parse [text] (data/parse text))
(defn emit ([v] (data/emit v)) ([v indent] (data/emit v indent)))
