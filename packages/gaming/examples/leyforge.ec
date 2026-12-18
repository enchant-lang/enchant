(ec.sys/add-load-path "packages/gaming/src")

(ns gaming.examples.leyforge
  "Launch LEYFORGE: The Arcane Automaton — Cel-Shaded Fantasy Factorio powered by `gaming`!

   Usage:
     ./bin/ec run packages/gaming/examples/leyforge.ec
     ENCHANT_HOST=0.0.0.0 ENCHANT_PORT=4088 ./bin/ec run packages/gaming/examples/leyforge.ec"
  (:require [gaming.leyforge.web :as lweb]))

(let [host (or (ec.sys/env "ENCHANT_HOST") "127.0.0.1")
      port (if-let [p (ec.sys/env "ENCHANT_PORT")] (ec.edn/read-string p) 4088)]
  (lweb/serve! {:host host :port port :block? true}))
