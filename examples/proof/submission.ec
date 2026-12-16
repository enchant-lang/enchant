(ns example.proof.submission (:require [logic.kernel :as kernel] [logic.lean.coverage :as coverage]))

(let [[plan policy limit & opts] (ec.sys/argv)
      census? (= "--census" (first opts))
      args (if census? (drop 2 opts) opts)
      jobs? (= "--jobs" (first args))
      eligible? (= "--eligible" (first args))
      compiled? (or eligible? (= "--compiled" (first args)))
      width (if compiled? 3 2)
      items (cond jobs? (drop 3 args) compiled? (rest args) :else args)
      _ (when-not (and (seq items) (zero? (mod (count items) width)) (or census? (not jobs?)))
          (throw "Supply plan policy limit [--census listing] then module/export pairs, --compiled or --eligible triples, or --jobs owners roots index export ... with a census"))
      axioms (kernel/policy-names policy)
      pairs (mapv vec (partition width items))
      input (if jobs?
              (coverage/job-submission plan (second opts) (parse-long (second args)) (parse-long (nth args 2))
                                       (mapv (fn [[i path]] [(parse-long i) path]) pairs)
                                       (parse-long limit) axioms)
              (let [base (coverage/submission plan pairs (parse-long limit) axioms (when eligible? :eligible))]
                (if census? (coverage/with-census base (second opts)) base)))]
  (println (ec.data.json/encode input)))
