(ns connected-apps.run
  (:require [ui.render.portable :as ui] [ui.render.session :as live] [settings :as settings]))

(when-not (live/current-session)
  (ui/run! (settings/spec) (settings/options (ui/parse-cli-args (ec.sys/argv)))))
