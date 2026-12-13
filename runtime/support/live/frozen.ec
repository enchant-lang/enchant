(ns live.frozen
  "Avenue 5: Frozen-World Partial Evaluation & Zero-RC Immortal Values.

   Portable across targets: uses native `ec.mem/freeze` (`TAG_IMMORTAL`, zero
   atomic RC) and `ec.mem/arena-reset!` on `enchant-native`, and degrades
   cleanly to `identity` / no-op on BEAM and browser JS/WASM."
  (:require [live.hiccup :as hiccup]))

(defn freeze-value
  "Recursively freeze an immutable value tree into `TAG_IMMORTAL` (zero atomic RC)."
  [v]
  (try
    (ec.mem/freeze v)
    (catch _ v)))

(defn immortal?
  "True iff `v` is tagged `TAG_IMMORTAL`."
  [v]
  (try
    (boolean (ec.mem/immortal? v))
    (catch _ false)))

(defn freeze-html
  "Partially evaluate a static Hiccup tree ONCE into an immortal pre-escaped
   `[:raw html-str]` node (zero re-rendering, zero atomic RC per request)."
  [hiccup]
  (let [html (hiccup/hiccup->html hiccup)]
    (freeze-value [:raw html])))

(defn with-request-arena
  "Execute `(f)` with a fresh thread-local request bump arena reset before & after."
  [f]
  (try (ec.mem/arena-reset!) (catch _ nil))
  (try
    (f)
    (finally
      (try (ec.mem/arena-reset!) (catch _ nil)))))
