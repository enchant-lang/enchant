(ns live.dev-pin-dimension-client
  "Pure Enchant browser client module for Dev Pin's Dimension tab.
   Compiled live on the fly via `ec.anf/compile-js` (flat SoA ANF -> ES Module)
   and dynamically imported by `dev_pin.js` at `/__loom-pin/dimension-client.mjs`.")

(defn readiness-score [immortal-ok anf-ok wire-ok diff-ok]
  (+ (+ (if immortal-ok 25 0) (if anf-ok 25 0))
     (+ (if wire-ok 25 0) (if diff-ok 25 0))))

(defn wire-savings-x [html-bytes wire-bytes]
  (if (> wire-bytes 0)
    (/ html-bytes wire-bytes)
    0))

(defn latency-tier [us]
  (if (< us 500)
    1
    (if (< us 2000)
      2
      3)))
