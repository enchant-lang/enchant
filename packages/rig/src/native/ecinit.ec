;; rig.native.ecinit — An ecinit system description is a blueprint.
;;
;; ecinit's service map ({name {:argv .. :after [..] :memory-max .. :listen-ports ..}})
;; translates key for key: `after` is `:needs`, a service is a `:proc`.

(ns ^:native rig.native.ecinit
  "Translate an ecinit service map into a blueprint."
  (:require [clojure.string :as str]))

(defn- bytes-of [v]
  (cond
    (int? v) v
    (string? v) (let [s (str/trim v)
                      n (count s)
                      unit (when (> n 0) (str/upper-case (subs s (dec n))))
                      mult (get {"K" 1024 "M" 1048576 "G" 1073741824} unit)
                      digits (if mult (subs s 0 (dec n)) s)
                      parsed (try (Integer/parse digits 10) (catch _ nil))
                      num (cond (int? parsed) parsed
                                (and (tuple? parsed) (int? (elem parsed 0))) (elem parsed 0)
                                :else 0)]
                  (* num (or mult 1)))
    :else 0))

(defn- pick [m a b] (if (contains? m a) (get m a) (get m b)))

(defn blueprint
  "Blueprint for an ecinit config {:services {name spec}} (kebab keywords or
   the camelCase strings its Nix files use)."
  [config]
  (let [services (or (pick config :services "services") {})]
    (reduce (fn [bp nm]
              (let [s (get services nm)
                    k (keyword (if (keyword? nm) (name nm) (str nm)))
                    after (or (pick s :after "after") [])
                    mem (pick s :memory-max "memoryMax")
                    ports (or (pick s :listen-ports "listenPorts") [])
                    env (pick s :env "env")]
                (assoc bp k (cond-> {:kind :proc
                                     :argv (vec (pick s :argv "argv"))
                                     :needs (mapv (fn [a] (keyword (if (keyword? a) (name a) (str a)))) after)}
                              mem (assoc :memory (bytes-of mem))
                              (seq ports) (assoc :ports (vec ports))
                              env (assoc :env env)))))
            {}
            (keys services))))
