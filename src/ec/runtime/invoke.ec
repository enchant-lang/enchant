(ns ec.runtime.invoke)
(defn exported? [m f _arity]
  (let [ms (name m)
        clean (if (ec.str/starts-with? ms "Elixir.") (ec.str/subs ms 7) ms)]
    (ec.ns/has-var? clean (name f))))

(defn capture [module function arity]
  (fn [& args]
    (when-not (= arity (count args))
      (throw (ex-info "Unexpected number of arguments" {:expected arity :actual (count args)})))
    (ec.runtime.invoke/apply module function args)))
