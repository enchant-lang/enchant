(ns bench.engineering-followups.run-index-retirement (:require [bl.json :as json]))
(println (str "RUNTIME_META " (json/encode
 {:source-root (BeamLisp/cwd)
  :revision (String/trim (elem (System/cmd "git" (list "rev-parse" "HEAD")) 0))
  :tracked-dirty? (not= "" (String/trim (elem (System/cmd "git" (list "status" "--porcelain" "--untracked-files=no")) 0)))
  :compiler-key (BeamLisp.AOTCache/compiler_key)
  :erts (ec.data.bytes/from-iolist (ec.system/info :version))
  :elixir (System/version) :schedulers (ec.system/info :schedulers_online)})))
(BeamLisp.Loader/with_ambient_dirs (list (BeamLisp/cwd))
 (fn []
  (BeamLisp.Loader/ensure_loaded "bench.engineering-followups.index-retirement")
  (BeamLisp.Ns.Rt/invoke
    (BeamLisp.Env/fetch! "bench.engineering-followups.index-retirement" "run") (list))))
