;; Project the same transaction log on the server and in the browser VM.
(ns ^:native ui.render.engine.projection
  (:require [ec.data.views :as dbsp] [ec.data.history :as img]))

(defn term-name [x]
  (let [s (str x)]
    (if (and (> (count s) 0) (= (ec.str/subs s 0 1) ":"))
      (ec.str/subs s 1 (count s))
      s)))

(defn- entity-matches-prefix? [e prefix]
  (cond
    (nil? prefix) false
    (= prefix :*) true
    :else (ec.str/starts-with? (term-name e) (term-name prefix))))

(defn- distinct-vec [xs]
  (first
    (reduce (fn [[acc seen] x]
              (if (contains? seen x)
                [acc seen]
                [(conj acc x) (assoc seen x true)]))
            [[] {}]
            xs)))

(defn step-dbsp-datoms
  "Step a compiled `ec.data.views` view incrementally for `datoms` against `prev-world`.
   Supports both attribute-level row datoms (`:dbsp-attr`, default `:row`) and
   general entity-attribute schemas (`:dbsp-entity-prefix`, e.g. `\"order/\"` or `:*`)."
  [view prev-world datoms dbsp-attr dbsp-entity-prefix]
  (if (nil? dbsp-entity-prefix)
    (let [target-attr (or dbsp-attr :row)]
      (reduce (fn [v d]
                (let [op   (first d)
                      attr (nth d 2)
                      val  (if (> (count d) 3) (nth d 3) nil)]
                  (if (= attr target-attr)
                    (first (dbsp/step-pipeline v val (if (= op :add) 1 -1)))
                    v)))
              view
              datoms))
    (let [touched (distinct-vec
                    (reduce (fn [acc d]
                              (let [e (nth d 1)]
                                (if (entity-matches-prefix? e dbsp-entity-prefix)
                                  (conj acc e)
                                  acc)))
                            []
                            datoms))]
      (if (empty? touched)
        view
        (let [next-world (img/apply-datoms prev-world datoms)]
          (reduce (fn [v e]
                    (let [old-ent (get prev-world e)
                          new-ent (get next-world e)
                          v1      (if (some? old-ent)
                                    (first (dbsp/step-pipeline v (assoc old-ent :db/id e) -1))
                                    v)]
                      (if (some? new-ent)
                        (first (dbsp/step-pipeline v1 (assoc new-ent :db/id e) 1))
                        v1)))
                  view
                  touched))))))

(defn view-as-of [plan image max-tx dbsp-attr dbsp-entity-prefix]
  (let [v0 (dbsp/compile-view plan)]
    (first
      (reduce (fn [[v w] entry]
                (if (or (nil? max-tx) (<= (:tx entry) max-tx))
                  (let [ds (:datoms entry)
                        v2 (step-dbsp-datoms v w ds dbsp-attr dbsp-entity-prefix)
                        w2 (img/apply-datoms w ds)]
                    [v2 w2])
                  [v w]))
              [v0 {}]
              (:tx-log image)))))
