;; Print the source packages to ship. Package manifests are data.
(ns distribution (:require [dev.build.distribution :as dist]))

(defn package-data [id]
  (assert (re-matches #"[a-z][a-z0-9-]*" id) (str "Invalid package name " id))
  (read-string (ec.io.files/read (str "packages/" id "/env.ec"))))

(let [profiles (:distributions (read-string (ec.io.files/read "env.ec")))
      profile (keyword (or (first (ec.sys/argv)) "standard"))]
  (doseq [id (dist/packages profile profiles package-data)]
    (println id)))
