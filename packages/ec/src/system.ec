(ns ec.system)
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
     (let [line (ec.str/trim (ec.io.files/read "/proc/self/statm"))
           parts (ec.str/split line " ")
           pages (ec.data.codec/parse-integer (second parts))]
       (* pages 4096))
     (catch _ 0))))

(def ^:private *boot-hooks* (atom {}))

(defn on-boot!
  "Register an idempotent zero-arg lifecycle hook `f` under `key` to run
   whenever a compiled `.ecimg` image or fresh isolated realm boots."
  [key f]
  (when (zero? (ec.realm/current-id))
    (swap! *boot-hooks* assoc key f))
  key)

(defn ^:ec.image/runtime-root boot!
  "Run all registered runtime boot hooks for the current image or realm."
  []
  (reduce (fn [_ entry] ((second entry)) nil) nil @*boot-hooks*)
  :ok)

(on-boot! :ec.table/restore-boot-tables ec.table/restore-boot-tables!)

(defn ephemeral-atom
  "Create an atom whose live value is omitted (serialized as `nil`) when
   snapshotting an `.ecimg` image, preserving deduplicated cell identity so
   lazily materialized native resources rehydrate cleanly on first use."
  ([] (ephemeral-atom nil))
  ([init] (with-meta (atom init) {:ec.image/ephemeral true})))
