(ns ecinit.protocol
  (:require [ec.io.framing.lines :as lines]))

(defn run-dir [] (or (ec.sys/env "ECINIT_RUN_DIR") "/run/ecinit"))
(defn socket [] (str (run-dir) "/ctl.sock"))
(defn read-request! [fd] (:ok (lines/read-value! fd 240)))
(defn reply! [fd response] (lines/write-value! fd response))
