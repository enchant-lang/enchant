(ns ^:native ec.display.repl-client
  (:require [ec.dev.repl.remote :as remote]))

(defn eval!
  ([code] (eval! 7888 code))
  ([port code] (eval! "127.0.0.1" port code))
  ([host port code] (remote/request host port (str code))))
