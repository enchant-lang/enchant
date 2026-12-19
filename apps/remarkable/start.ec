;; AppLoad entry point for Enchant Paper on reMarkable tablets.
;; Calls `remarkable.app/run-tablet!` directly (never `remarkable.main` web server)
;; and records startup/error diagnostics in `<root>/enchant.log`.
(ns remarkable-start
  (:require [remarkable.app :as tablet-app]))

(let [root (or (ec.sys/env "EC_RM_ROOT") "/home/root/xovi/exthome/appload/enchant")
      log! (fn [msg]
             (try
               (ec.io.files/append (str root "/enchant.log")
                                   (str "[" (ec.core.time/unix-now :second) "] " msg "\n"))
               (catch _ nil)))]
  (try
    (log! (str "starting tablet app | QTFB_KEY=" (or (ec.sys/env "QTFB_KEY") "unset")
               " | backend=" (or (ec.sys/env "EC_RM_BACKEND") "auto")))
    (tablet-app/run-tablet! {:root root
                             :apps-dir (or (ec.sys/env "EC_RM_APPS") (str root "/notebooks"))
                             :data-dir (or (ec.sys/env "EC_RM_DATA") (str root "/data"))})
    (catch e
      (log! (str "FATAL: " e))
      (throw e))))
