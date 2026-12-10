;; Enchant-native adapter for `sci.core`, routing SCI tests directly into
;; Enchant's native evaluator (`ec.sys/eval-string`).

(ns sci.core)

(defn eval-string
  ([code] (ec.sys/eval-string (str code)))
  ([code _opts] (ec.sys/eval-string (str code))))

(defn init [opts]
  (or opts {}))

(defn eval-string* [_ctx code]
  (ec.sys/eval-string (str code)))

(defn eval-form [_ctx form]
  (eval form))
