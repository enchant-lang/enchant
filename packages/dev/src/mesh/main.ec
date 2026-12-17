(ns ^:native dev.mesh.main
  (:require [dev.mesh :as mesh]))

(let [argv (vec (ec.sys/argv))
      parsed (mesh/parse-argv argv)
      res (try
            (mesh/execute argv)
            (catch e
              {:ok false
               :error (or (try (ex-message e) (catch _ nil)) (str e))
               :data (try (ex-data e) (catch _ nil))}))]
  (println (mesh/render-result res (:flags parsed)))
  (when-not (:ok res)
    (ec.sys/exit 1)))
