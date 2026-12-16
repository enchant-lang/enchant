;; Run the shared shopping list on a surface: see shopping.ec.
;;
;;   ec run examples/split/run.ec                               in this terminal
;;   ec run examples/split/run.ec -- --target web --port 4040   every tab is a seat
(ns split-example.run
  (:require [ui.render.portable :as portable] [ui.render.session :as live]
            [ui.split :as split] [shopping]))

(when-not (live/current-session)
  (split/run! shopping/shopping (portable/parse-cli-args (ec.sys/argv))))
