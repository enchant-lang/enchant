;; Enchant-native adapter for `sci.core`, routing SCI tests directly into
;; Enchant's native evaluator (`ec.sys/eval-string`).

(ns ^:native sci.core)

(defn eval-string
  ([code] (eval-string code {}))
  ([code _opts]
   (let [prev (ec.env/current-ns)]
     (try
       (in-ns 'user)
       (ec.sys/eval-string (str code))
       (finally
         (in-ns (symbol prev)))))))

(defn init [opts]
  (or opts {}))

(defn eval-string* [_ctx code]
  (eval-string code))

(defn eval-form [_ctx form]
  (eval form))
