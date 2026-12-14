;; Entry point for non-interactive and server commands under ec api.
(ns ^:native gateway.main (:require [gateway.cli :as cli]))

(cli/main (vec (ec.sys/argv)))
