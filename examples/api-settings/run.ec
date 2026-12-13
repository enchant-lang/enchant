(ns connected-apps.run
  (:require [ec.ui.portable :as ui] [ec.ui.session :as live] [settings :as settings]))

(when-not (live/current-session)
  (ui/run! (settings/spec) (settings/options (ui/parse-cli-args (ec.sys/argv)))))
