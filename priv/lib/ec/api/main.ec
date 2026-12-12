;; ec/api/main.ec — the `ec api` entry point (see ec.api.cli/USAGE).
(ns ec.api.main (:require [ec.api.cli :as cli]))
(cli/main (ec.sys/argv))
