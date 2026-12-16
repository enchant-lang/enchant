(ns example.proof.catalog (:require [logic.lean.content :as content]))

;; Compare dependency closures without treating any of them as checked.
(let [files (ec.sys/argv)
      _ (when (empty? files) (throw "Supply one or more Lean exports"))
      [index total] (reduce (fn [[prior n] path]
                              (let [incoming (content/catalog path)
                                    result (content/combine prior incoming)]
                                (println (ec.data.json/encode {:path path :declarations (count incoming)
                                                              :added (- (count result) (count prior))}))
                                [result (+ n (count incoming))]))
                            [{} 0] files)
      pairs (sort (map (fn [[name key]] (ec.data.json/encode [name key])) index))
      digest (ec.io.crypto/sha256 (string/join "\n" pairs))]
  (println (ec.data.json/encode {:status :indexed :schema content/catalog-schema :distinct (count index)
                                :repeated (- total (count index))
                                :content-sha256 (ec.io.crypto/hex-encode digest)
                                :compiler-proof-authority false})))
