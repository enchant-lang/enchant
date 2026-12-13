;; cheshire.core drop-in compatibility shim over native zero-dep `ec.data.codec.json/*`.
(ns ^:native cheshire.core)

(defn generate-string
  "Encode an Enchant value as JSON string."
  ([obj] (ec.data.codec.json/encode obj))
  ([obj _opts] (ec.data.codec.json/encode obj)))

(defn- keywordize-keys-deep [v]
  (cond
    (map? v)
    (reduce (fn [acc [k mv]]
              (assoc acc (if (string? k) (keyword k) k) (keywordize-keys-deep mv)))
            {}
            v)
    (vector? v) (mapv keywordize-keys-deep v)
    :else v))

(defn parse-string
  "Decode a JSON string. When `key-fn` is `true`, converts string map keys to keywords."
  ([s] (ec.data.codec.json/decode (str s)))
  ([s key-fn]
   (let [v (ec.data.codec.json/decode (str s))]
     (cond
       (true? key-fn) (keywordize-keys-deep v)
       (fn? key-fn) (if (map? v)
                      (reduce (fn [acc [k mv]] (assoc acc (key-fn k) mv)) {} v)
                      v)
       :else v))))
