(ns ec.io.rpc
  "One EDN request and response per Unix connection."
  (:require [ec.io.net.unix :as unix] [ec.io.framing.lines :as lines]))

(defn request! [path request timeout-ms]
  (unix/with-connection path
    (fn [fd]
      (if (lines/write-value! fd request)
        (lines/read-value! fd timeout-ms)
        {:error :closed}))))
