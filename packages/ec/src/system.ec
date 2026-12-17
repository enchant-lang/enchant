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

(defn ^:ec.image/runtime-root ephemeral-atom
  "Create an atom whose live value is omitted (serialized as `nil`) when
   snapshotting an `.ecimg` image, preserving deduplicated cell identity so
   lazily materialized native resources rehydrate cleanly on first use."
  ([] (ephemeral-atom nil))
  ([init] (with-meta (atom init) {:ec.image/ephemeral true})))

(defn ^:ec.image/runtime-root lazy-resource
  "Create an `.ecimg`-safe lazily materialized native resource tagged with
   `tag` and backed by an ephemeral atom cell. On first `materialize!` (and
   again after cold `.ecimg` boot), `(ctor)` constructs the underlying native
   handle once while preserving shared cell identity across functions."
  [tag ctor]
  {:__ec_type tag
   :cell (ephemeral-atom nil)
   :ctor ctor})

(defn ^:ec.image/runtime-root materialize!
  "Return the materialized native handle for a `lazy-resource` map `r`,
   calling its `:ctor` (or fallback `fallback-ctor`) lazily on first access.
   Passes non-lazy raw handles through unchanged."
  ([r] (materialize! r nil))
  ([r fallback-ctor]
   (if (and (map? r) (some? (:cell r)))
     (let [c (:cell r)
           ctor (or (:ctor r) fallback-ctor)]
       (or @c (swap! c (fn [cur] (or cur (when ctor (ctor)))))))
     r)))

(defn ^:ec.image/runtime-root materialized?
  "True when `lazy-resource` map `r` currently holds a materialized handle."
  [r]
  (boolean (and (map? r) (some? (:cell r)) (some? @(:cell r)))))

(defn ^:ec.image/runtime-root release-resource!
  "Release a materialized `lazy-resource` handle back to `nil` so it can be
   re-materialized lazily on next access. Calls optional `(cleanup-fn handle)`
   when a handle was present."
  ([r] (release-resource! r nil))
  ([r cleanup-fn]
   (when (and (map? r) (some? (:cell r)))
     (let [c (:cell r)
           prev @c]
       (reset! c nil)
       (when (and (some? prev) (fn? cleanup-fn))
         (cleanup-fn prev))))
   :ok))
