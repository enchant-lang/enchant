(ns ecinit.client
  (:require [ecinit.protocol :as protocol] [ec.io.rpc :as rpc]))

(defn request! [req timeout-ms]
  (rpc/request! (protocol/socket) req timeout-ms))
