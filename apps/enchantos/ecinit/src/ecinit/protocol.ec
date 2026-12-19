(ns ecinit.protocol
  (:require [ec.io.framing.lines :as lines]))

(defonce user-mode? (atom false))

(defn set-user-mode! [v] (reset! user-mode? (boolean v)))

(defn run-dir []
  (if @user-mode?
    (str (or (ec.sys/env "XDG_RUNTIME_DIR") (str "/run/user/" (or (ec.sys/env "UID") "1000"))) "/ecinit")
    (or (ec.sys/env "ECINIT_RUN_DIR") "/run/ecinit")))

(defn socket [] (str (run-dir) "/ctl.sock"))
(defn read-request! [fd] (:ok (lines/read-value! fd 240)))
(defn reply! [fd response] (lines/write-value! fd response))
