;; Print the source packages to ship. Package manifests are data.
(ns distribution (:require [dev.build.distribution :as dist]))

(defn package-data [id]
  (assert (re-matches #"[a-z][a-z0-9-]*" id) (str "Invalid package name " id))
  (read-string (ec.io.files/read (str "packages/" id "/env.ec"))))

(let [profiles (:distributions (read-string (ec.io.files/read "env.ec")))
      profile (keyword (or (first (ec.sys/argv)) "standard"))]
  (if (= "--layout" (second (ec.sys/argv)))
    (doseq [path (dist/layout profile profiles package-data)] (println path))
    (doseq [id (dist/packages profile profiles package-data)]
      (if (= "--sources" (second (ec.sys/argv)))
        (doseq [path (dist/sources profile (package-data id))]
          (println (str id " " path)))
        (println id)))))
