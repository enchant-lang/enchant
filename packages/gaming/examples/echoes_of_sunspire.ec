(ec.sys/add-load-path "packages/gaming/src")

(ns gaming.examples.echoes-of-sunspire
  "Launch 'Echoes of Sunspire' — Eidolon's flagship 5-level 3D Time-Cloning
   Diorama Puzzle-Action Game!

   Usage:
     ./bin/ec run packages/gaming/examples/echoes_of_sunspire.ec
     ENCHANT_HOST=0.0.0.0 ENCHANT_PORT=4088 ./bin/ec run packages/gaming/examples/echoes_of_sunspire.ec"
  (:require [gaming :as e]))

(let [host (or (ec.sys/env "ENCHANT_HOST") "127.0.0.1")
      port (if-let [p (ec.sys/env "ENCHANT_PORT")] (ec.edn/read-string p) 4088)]
  (e/serve! e/sunspire-campaign {:host host :port port :block? true}))
