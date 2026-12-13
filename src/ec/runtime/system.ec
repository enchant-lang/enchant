(ns ec.runtime.system)
(defn unique-id
  ([] (ec.sys/unique-id))
  ([_opts] (ec.sys/unique-id)))
(def ^:private __local_node (ec.str/to-keyword "enchant_native@local"))
(defn node ([] __local_node) ([_x] __local_node))
(defn nodes ([] (list)) ([_t] (list)))
(defn memory
  ([] {:total (memory :total)})
  ([_item]
   (try
     (let [line (ec.str/trim (ec.io.fs/read "/proc/self/statm"))
           parts (ec.str/split line " ")
           pages (ec.data.convert/parse-integer (second parts))]
       (* pages 4096))
     (catch _ 0))))
