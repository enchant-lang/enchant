(ns bench.initializer-connection)

(defn run []
  (let [started (ec.core.time/monotonic-time :microsecond)
        fixture (Path/join (BeamLisp/cwd) "tests/fixtures/initializer-cycle")]
    (BeamLisp.Loader/with_load_path fixture
      (fn [] (BeamLisp.Loader/ensure_loaded "initializer.connection")))
    (let [lookup (BeamLisp.Env/lookup (tuple "initializer.connection" "rows"))]
      (assert (= :ok (elem lookup 0)))
      (assert (= #{[73]} (elem lookup 1))))
    (println "INITIALIZER_CONNECTION_OK" (- (ec.core.time/monotonic-time :microsecond) started))))
(run)

