(ns example.proof.coverage (:require [logic.lean.coverage :as coverage]))

(defn- load-json [path] (ec.data.json/decode (File/read! path)))

(defn- reconcile [args]
  (let [manifest (first args) mode (second args) path (nth args 2 nil)]
    (if (= manifest "--batches")
      (let [items (rest args)]
        (when-not (and (seq items) (zero? (mod (count items) 2)))
          (throw "Supply --batches followed by manifest and log pairs"))
        (coverage/series-report (mapv (fn [[file log]] [(load-json file) log]) (partition 2 items))))
      (let [log (cond
                  (and (= mode "--series") (= 3 (count args)))
                  (let [batches (load-json path)]
                    (when-not (vector? batches) (throw "Expected an ordered array of batch triples"))
                    batches)
                  (and (not= mode "--series") (= 2 (count args))) mode
                  :else (throw "Supply manifest and bundle log, manifest --series batches.json or --batches manifest log ..."))
            input (load-json manifest)
            plan (get input "plan") files (get input "exports")
            limit (get input "limit") axioms (get input "axioms")]
        (if (contains? input "census")
          (coverage/compiled-report plan files log limit axioms (get input "census"))
          (coverage/report plan files log limit axioms))))))

(println (ec.data.json/encode (reconcile (ec.sys/argv))))
