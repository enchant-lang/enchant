(ns ec.io.net.unix)

(defn with-connection [path f]
  (let [fd (ec.unix/try-connect path)]
    (if (and (integer? fd) (>= fd 0))
      (try (f fd) (finally (ec.unix/close fd)))
      {:error :unavailable})))
