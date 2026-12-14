;; clojure.instant — Pure-Enchant RFC-3339 instant reader & validator.
;; Core definitions are preloaded in runtime/bootstrap/compat/host.ec so `#inst "..."`
;; works out-of-the-box without requiring `clojure.instant` first; this file
;; satisfies explicit `(:require [clojure.instant ...])` / `(:use clojure.instant)`.
(ns clojure.instant)
