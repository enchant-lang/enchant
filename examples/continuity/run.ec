(ns continuity.run (:require [continuity.native :as desk] [ec.display.portable :as ui]))
(desk/start! (assoc (ui/parse-cli-args (ec.sys/argv)) :dir (ec.sys/env "CONTINUITY_ROOT")))
