(ns logic.proof.data-graph)

;; An explicit public-data format. This does not change proof.identity v1,
;; term arena IDs, evaluator authority, or any solver's answer. Construction
;; visits the supplied tree; checking and storage use its unique structure.
(def profile :bl/public-data-graph-v1)
(def limits {:nodes 32768 :edges 262144 :depth 192 :scalar-bytes 8388608
             :bytes 8388608 :expanded-nodes 4000000 :expanded-scalar-bytes 67108864})
(defn- require! [ok why]
 (when-not ok (throw (ex-info (str "proof.data-graph: " why) {:kind :data-graph :profile profile}))))
(defn- clean! [x]
 (require! (or (nil? (meta x)) (= {} (meta x))) "metadata must be an explicit data field"))
(defn- plain-vector! [x]
 (clean! x) (require! (vector? x) "plain vector required") x)
(defn- encoded [x] (ec.data.bytes/term-encode x (list :deterministic (tuple :minor_version 2))))
(defn- sha [x] (Base/encode16 (crypto/hash :sha256 x) (list (tuple :case :lower))))
(defn- children [[kind payload]]
 (cond (= "map" kind) (vec (mapcat identity payload))
       (contains? #{"vector" "list" "set" "tuple"} kind) payload
       :else []))
(defn- wire-row [[kind payload]]
 (tuple kind (cond (= "map" kind) (to-list (map (fn [[k v]] (tuple k v)) payload))
                   (contains? #{"vector" "list" "set" "tuple"} kind) (to-list payload)
                   :else payload)))
(defn- wire [root rows]
 (encoded (tuple "bl/public-data-graph-v1" root (to-list (map wire-row rows)))))
(defn- node-info [row preceding]
 (let [[kind payload] row cs (children row) infos (mapv #(nth preceding %) cs)
       container? (contains? #{"map" "vector" "list" "set" "tuple"} kind)
       content (if container?
                 (if (= "map" kind)
                  (to-list (map (fn [[k v]] (tuple (:hash (nth preceding k)) (:hash (nth preceding v)))) payload))
                  (to-list (map :hash infos))) payload)
       height (if (seq infos) (inc (apply max (map :height infos))) 0)
       scalar (if container? 0 (ec.data.bytes/encoded-size payload))
       expanded (inc (reduce + 0 (map :expanded infos)))
       expanded-bytes (+ scalar (reduce + 0 (map :expanded-bytes infos)))]
  (require! (<= height (:depth limits)) "depth capacity")
  (require! (<= expanded (:expanded-nodes limits)) "expanded node capacity")
  (require! (<= expanded-bytes (:expanded-scalar-bytes limits)) "expanded scalar byte capacity")
  {:hash (sha (encoded (tuple "bl/public-data-node-v1" kind content)))
   :height height :scalar scalar :expanded expanded :expanded-bytes expanded-bytes}))
(def reserved-tuple-heads
 #{"symbol" "meta" "$blfn" "$remote" "$macro" "$protocol" "$transient" "bl_deftype" "bl_reify" "bl_vec"})
(defn- keyword-name! [payload]
 (require! (string? payload) "keyword name must be bytes")
 (require! (<= (ec.str/byte-size payload) 1020) "keyword name byte capacity")
 (require! (not (contains? #{"nil" "true" "false"} payload)) "nil and Boolean names are not keywords")
 (let [chars (unicode/characters_to_list payload :utf8)]
  (require! (and (ec.core.types/list? chars) (<= (ec.core.collections.seq/count chars) 255)) "invalid keyword name")))
(defn- float-bytes! [payload]
 (require! (and (string? payload) (= 10 (ec.str/byte-size payload))
                (= 131 (binary/at payload 0)) (= 70 (binary/at payload 1))) "canonical Float64 payload required")
 (let [bits (binary/decode_unsigned (binary/part payload 2 8))]
  (require! (not= 2047 (ec.core.numbers/bit-and 2047 (ec.core.numbers/shift-right bits 52))) "nonfinite runtime Float64 refused")))
(defn- row! [row index rows infos]
 (plain-vector! row) (require! (= 2 (count row)) "two-field node required")
 (let [[kind payload] row]
  (clean! kind) (clean! payload)
  (require! (and (string? kind) (<= (ec.str/byte-size kind) 7) (contains? #{"nil" "bool" "int" "float64" "binary" "keyword" "symbol"
                                                         "vector" "list" "set" "tuple" "map"} kind)) "unknown node kind")
  (cond
   (= "nil" kind) (require! (nil? payload) "nil payload required")
   (= "bool" kind) (require! (ec.core.types/boolean? payload) "Boolean payload required")
   (= "int" kind) (require! (int? payload) "integer payload required")
   (= "float64" kind) (float-bytes! payload)
   (= "keyword" kind) (keyword-name! payload)
   (contains? #{"binary" "symbol"} kind) (require! (string? payload) "byte payload required")
   :else
    (do
     (plain-vector! payload)
     (require! (<= (count payload) (:edges limits)) "node edge capacity")
     (when (= "map" kind)
      (doseq [pair payload]
       (plain-vector! pair) (require! (= 2 (count pair)) "map entry must contain two references")))
     (doseq [child (children row)]
      (clean! child)
      (require! (and (int? child) (<= 0 child) (< child index)) "children must precede their parent"))
     (when (contains? #{"set" "map"} kind)
      (let [keys (if (= "map" kind) (mapv first payload) payload)
            hashes (mapv #(:hash (nth infos %)) keys)]
       (require! (and (= hashes (vec (sort hashes))) (= (count hashes) (count (distinct hashes))))
                 "set elements and map keys must have unique canonical content order")))
     ;; No row may reconstruct one of the runtime's reserved representations.
     (when (and (= "tuple" kind) (seq payload))
      (let [[head name] (nth rows (first payload))]
       (require! (not (and (= "keyword" head) (contains? reserved-tuple-heads name))) "reserved runtime tuple refused")))
     (when (= "map" kind)
      (doseq [[key _] payload]
       (require! (not= ["keyword" "__struct__"] (nth rows key)) "runtime struct maps refused")))))))
(defn check!
 "Validate canonical structure and all unique/expanded budgets before decoding.
  Unknown keyword names remain data here; decode! only admits existing atoms."
 [graph]
 (clean! graph)
 (require! (and (= :map (rt/kind-kind graph))
                (= 4 (ec.core.collections.map/size graph))
                (every? #(ec.core.collections.map/has-key? % graph) [:formal/data-graph :profile :root :nodes])
                (int? (:formal/data-graph graph)) (= 1 (:formal/data-graph graph))
                (= profile (:profile graph))) "closed versioned graph required")
 (let [rows (plain-vector! (:nodes graph)) root (:root graph) n (count rows)
       infos (atom []) seen (atom {}) edges (atom 0) scalar (atom 0)]
  (clean! root)
  (require! (and (pos? n) (<= n (:nodes limits)) (int? root) (= root (dec n))) "dense rooted graph required")
  (doseq [index (range n)]
   (let [row (nth rows index)]
    (row! row index rows @infos)
    (swap! edges + (count (children row)))
    (require! (<= @edges (:edges limits)) "unique edge capacity")
    (when-not (contains? #{"map" "vector" "list" "set" "tuple"} (first row))
     (require! (<= (+ @scalar (ec.data.bytes/encoded-size (second row))) (:scalar-bytes limits)) "unique scalar byte capacity"))
    (let [info (node-info row @infos) order [(:height info) (:hash info)]]
     (swap! scalar + (:scalar info))
     (require! (<= @scalar (:scalar-bytes limits)) "unique scalar byte capacity")
     (require! (not (contains? @seen (:hash info))) "duplicate content or digest collision")
     (when (pos? index)
      (let [previous (peek @infos)]
       (require! (neg? (compare [(:height previous) (:hash previous)] order)) "canonical node order required")))
     (swap! seen assoc (:hash info) index)
     (swap! infos conj info))))
  (let [reachable (loop [pending [root] reached #{}]
                   (if (empty? pending) reached
                    (let [id (peek pending) tail (pop pending)]
                     (if (contains? reached id) (recur tail reached)
                      (recur (into tail (children (nth rows id))) (conj reached id))))))
        bytes (wire root rows) final (nth @infos root)]
   (require! (= n (count reachable)) "unreachable nodes refused")
   (require! (<= (ec.str/byte-size bytes) (:bytes limits)) "encoded byte capacity")
   {:status :checked-data-graph :profile profile :nodes n :edges @edges :scalar-bytes @scalar
    :expanded-nodes (:expanded final) :expanded-scalar-bytes (:expanded-bytes final)
    :depth (:height final) :bytes (ec.str/byte-size bytes)
    :reference {:profile profile :sha256 (sha bytes)} :compiler-proof-authority false})))
(defn encode
 "Canonicalize public data using exact tagged structure. Initial conversion is
  a bounded tree walk; it is not an O(unique nodes) scan of an arbitrary term."
 [data]
 (let [rows (atom []) infos (atom []) interned (atom {}) digests (atom {})
       visits (atom 0) raw-bytes (atom 0) unique-bytes (atom 0) edges (atom 0)]
  (letfn [(intern [row]
           (let [key (encoded (wire-row row))]
            (if-let [old (get @interned key)] old
             (let [id (count @rows) info (node-info row @infos)]
              (require! (< id (:nodes limits)) "unique node capacity")
              (swap! unique-bytes + (:scalar info))
              (swap! edges + (count (children row)))
              (require! (<= @unique-bytes (:scalar-bytes limits)) "unique scalar byte capacity")
              (require! (<= @edges (:edges limits)) "unique edge capacity")
              ;; Exact descriptor bytes own interning. A digest never merges
              ;; unequal descriptors, even under a hypothetical SHA collision.
              (require! (not (contains? @digests (:hash info))) "node digest collision")
              (swap! digests assoc (:hash info) key)
              (swap! interned assoc key id)
              (swap! rows conj row) (swap! infos conj info) id))))
          (walk [x depth]
           (swap! visits inc)
           (require! (and (<= @visits (:expanded-nodes limits)) (<= depth (:depth limits))) "input walk capacity")
           (clean! x)
           (let [kind (rt/kind-kind x)
                 _ (require! (contains? #{:nil :bool :int :float :text :atom :symbol :vector :list :set :tuple :map} kind)
                             "value is not portable public data")
                 row
                 (cond
                  (= :nil kind) ["nil" nil]
                  (= :bool kind) ["bool" x]
                  (= :int kind) ["int" x]
                  (= :float kind) ["float64" (encoded x)]
                  (= :text kind) ["binary" x]
                  (= :atom kind) ["keyword" (ec.data.codec/atom-to-string x :utf8)]
                  (= :symbol kind)
                   (do (require! (and (ec.core.types/tuple? x) (= 2 (ec.core.collections.tuple/size x)) (string? (ec.core.collections.tuple/element-at-1 2 x)))
                                 "plain symbol datum required") ["symbol" (ec.core.collections.tuple/element-at-1 2 x)])
                  :else
                   (let [items (if (= :tuple kind) (ec.core.collections.tuple/to-list x) x)]
                    (require! (<= (count items) (:edges limits)) "input edge capacity")
                    (cond
                     (= :map kind)
                      (do (require! (not (contains? x :__struct__)) "runtime struct maps refused")
                       ["map" (vec (sort-by (fn [[k _]] (:hash (nth @infos k)))
                                    (mapv (fn [[k v]] [(walk k (inc depth)) (walk v (inc depth))]) x)))])
                     (= :set kind)
                      ["set" (vec (sort-by #(:hash (nth @infos %)) (mapv #(walk % (inc depth)) items)))]
                     :else [(case kind :tuple "tuple" :vector "vector" :list "list") (mapv #(walk % (inc depth)) items)])))]
            (when (empty? (children row))
             (swap! raw-bytes + (if (contains? #{"map" "vector" "list" "set" "tuple"} (first row)) 0
                                  (ec.data.bytes/encoded-size (second row))))
             (require! (<= @raw-bytes (:expanded-scalar-bytes limits)) "input scalar byte capacity"))
            (intern row)))]
   (let [root (walk data 0)
         order (vec (sort-by (fn [id] (let [i (nth @infos id)] [(:height i) (:hash i)])) (range (count @rows))))
         ids (into {} (map-indexed (fn [i old] [old i]) order))
         rewrite (fn [[kind payload]]
                   [kind (cond (= "map" kind) (mapv (fn [[k v]] [(get ids k) (get ids v)]) payload)
                               (contains? #{"vector" "list" "set" "tuple"} kind) (mapv #(get ids %) payload)
                               :else payload)])
         graph {:formal/data-graph 1 :profile profile :root (get ids root) :nodes (mapv #(rewrite (nth @rows %)) order)}]
    (check! graph) graph))))
(defn reference [graph] (:reference (check! graph)))
(defn of [data] (reference (encode data)))
(defn bytes [graph] (check! graph) (wire (:root graph) (:nodes graph)))
(defn- reachable [rows roots]
 (loop [pending (vec roots) reached #{}]
  (if (empty? pending) reached
   (let [id (peek pending) tail (pop pending)]
    (if (contains? reached id) (recur tail reached)
     (recur (into tail (children (nth rows id))) (conj reached id)))))))
(defn decode-nodes!
 "Validate the complete graph, then materialize only the requested nodes and
  their dependencies. Unrelated keyword names remain bytes, never atoms."
 [graph roots]
 (check! graph)
 (plain-vector! roots)
 (require! (<= (count roots) (:nodes limits)) "materialization root capacity")
 (let [rows (:nodes graph) n (count rows)]
  (doseq [id roots]
   (clean! id) (require! (and (int? id) (<= 0 id) (< id n)) "materialization root reference"))
  (let [needed (reachable rows roots) values (atom [])]
   (doseq [id (range n)]
    (if-not (contains? needed id) (swap! values conj nil)
     (let [[kind payload] (nth rows id)
           cs (when (contains? #{"vector" "list" "set" "tuple"} kind) (mapv #(nth @values %) payload))
           x (cond
              (= "nil" kind) nil
              (= "bool" kind) payload
              (= "int" kind) payload
              (= "float64" kind) (BeamLisp.Env/decode_data_term! payload (list :safe))
              (= "binary" kind) payload
              (= "keyword" kind)
               (let [a (ec.data.codec/string-to-existing-atom payload :utf8)]
                (require! (keyword? a) "keyword must remain a keyword, not nil or Boolean") a)
              (= "symbol" kind) (symbol payload)
              (= "vector" kind) cs
              (= "list" kind) (to-list cs)
              (= "tuple" kind)
               (let [t (ec.core.collections.tuple/from-list (to-list cs))]
                (require! (= :tuple (rt/kind-kind t)) "tuple must remain plain runtime data") t)
              (= "set" kind) (let [s (set cs)] (require! (= (count s) (count cs)) "runtime set equality collapses graph elements") s)
              (= "map" kind)
               (let [m (into {} (mapv (fn [[k v]] [(nth @values k) (nth @values v)]) payload))]
                (require! (= :map (rt/kind-kind m)) "runtime map must remain plain data")
                (require! (= (count m) (count payload)) "runtime map equality collapses graph keys") m))]
      (swap! values conj x))))
   (mapv #(nth @values %) roots))))
(defn decode!
 "Decode bounded data without creating atoms, loading modules or invoking a
  described value. Runtime map/set cardinality must preserve exact keys."
 [graph]
 (first (decode-nodes! graph [(:root graph)])))

;; Composition consumes checked node tables, never decoded source trees.
;; Working storage obeys the same node/edge/scalar budgets as the final graph;
;; input inspection also has an explicit cumulative node budget.
(def composition-limits {:inputs 128 :inspected-nodes 4000000})
(defn- builder [] {:rows (atom []) :infos (atom []) :interned (atom {}) :digests (atom {})
                  :scalar (atom 0) :edges (atom 0) :inspected (atom 0) :inputs (atom 0)})
(defn- intern-node! [state row]
 (let [key (encoded (wire-row row))]
  (if-let [id (get @(:interned state) key)] id
   (let [id (count @(:rows state))]
    (require! (< id (:nodes limits)) "composition working node capacity")
    (row! row id @(:rows state) @(:infos state))
    (when-not (contains? #{"map" "vector" "list" "set" "tuple"} (first row))
     (require! (<= (+ @(:scalar state) (ec.data.bytes/encoded-size (second row))) (:scalar-bytes limits))
               "composition working scalar byte capacity"))
    (let [info (node-info row @(:infos state))]
     (swap! (:edges state) + (count (children row)))
     (require! (<= @(:edges state) (:edges limits)) "composition working edge capacity")
     (require! (not (contains? @(:digests state) (:hash info))) "composition digest collision")
     (swap! (:scalar state) + (:scalar info))
     (swap! (:digests state) assoc (:hash info) key)
     (swap! (:interned state) assoc key id)
     (swap! (:rows state) conj row) (swap! (:infos state) conj info) id)))))
(defn- rewrite-row [[kind payload] resolve]
 [kind (cond (= "map" kind) (mapv (fn [[k v]] [(resolve k) (resolve v)]) payload)
             (contains? #{"vector" "list" "set" "tuple"} kind) (mapv resolve payload)
             :else payload)])
(defn- import-nodes! [state graph roots]
 (swap! (:inputs state) inc)
 (require! (<= @(:inputs state) (:inputs composition-limits)) "composition input capacity")
 ;; Charge table size before validating its contents or following references.
 (require! (map? graph) "composition graph required")
 (let [rows (plain-vector! (:nodes graph))]
  (swap! (:inspected state) + (count rows))
  (require! (<= @(:inspected state) (:inspected-nodes composition-limits)) "composition inspection capacity")
  (check! graph)
  (plain-vector! roots)
  (require! (<= (count roots) (:edges limits)) "composition root capacity")
  (doseq [id roots]
   (require! (and (int? id) (<= 0 id) (< id (count rows))) "composition root reference"))
  (let [needed (reachable rows roots) ids (atom {})]
   (doseq [id (range (count rows))]
    (when (contains? needed id)
     (let [row (rewrite-row (nth rows id) #(get @ids %))]
      (swap! ids assoc id (intern-node! state row)))))
   (mapv #(get @ids %) roots))))
(defn- finish-builder [state root]
 (let [rows @(:rows state) infos @(:infos state) needed (reachable rows [root])
       order (vec (sort-by (fn [id] (let [i (nth infos id)] [(:height i) (:hash i)])) needed))
       ids (into {} (map-indexed (fn [i old] [old i]) order))
       result {:formal/data-graph 1 :profile profile :root (get ids root)
               :nodes (mapv #(rewrite-row (nth rows %) (fn [id] (get ids id))) order)}]
  (check! result) result))
(defn subgraph
 "Select one datum as its own canonical graph without materializing any value."
 [graph id]
 (let [state (builder) root (first (import-nodes! state graph [id]))]
  (finish-builder state root)))
(defn- sorted-map-row [state pairs]
 ["map" (vec (sort-by (fn [[k _]] (:hash (nth @(:infos state) k))) pairs))])
(defn assemble
 "Build a vector/list/set/tuple from graph fragments, or a map from pairs of
  key/value fragments. Exact canonical contents own sharing. No atom admission
  or raw-tree conversion occurs; working and inspection capacities apply."
 [kind fragments]
 (require! (and (string? kind) (<= (ec.str/byte-size kind) 7) (contains? #{"vector" "list" "set" "tuple" "map"} kind)) "composition container kind")
 (plain-vector! fragments)
 (require! (<= (* (if (= "map" kind) 2 1) (count fragments)) (:inputs composition-limits)) "composition input capacity")
 (let [state (builder)
       row (if (= "map" kind)
             (sorted-map-row state
              (mapv (fn [pair]
                       (plain-vector! pair) (require! (= 2 (count pair)) "composition map pair")
                       (mapv (fn [g] (first (import-nodes! state g [(:root g)]))) pair)) fragments))
             (let [ids (mapv (fn [g] (first (import-nodes! state g [(:root g)]))) fragments)]
              [kind (if (= "set" kind) (vec (sort-by #(:hash (nth @(:infos state) %)) ids)) ids)]))
       root (intern-node! state row)]
  (finish-builder state root)))
(defn concat-vectors
 "Concatenate shared vector data without decoding its elements."
 [graphs]
 (plain-vector! graphs)
 (require! (<= (count graphs) (:inputs composition-limits)) "composition input capacity")
 (let [state (builder)
       ids (vec (mapcat
             (fn [g]
              (check! g)
              (let [[kind items] (nth (:nodes g) (:root g))]
               (require! (= "vector" kind) "vector graph required")
               (import-nodes! state g items))) graphs))
       root (intern-node! state ["vector" ids])]
  (finish-builder state root)))
(defn patch-map
 "Replace/add exact map keys using graph fragments. Each entry is a pair of
  key and value graphs. Duplicate patch keys are refused. Unchanged contents
  retain sharing; final canonicalization prunes replaced unreachable data."
 [graph patches]
 (plain-vector! patches)
 (require! (<= (inc (* 2 (count patches))) (:inputs composition-limits)) "composition input capacity")
 (check! graph)
 (let [[kind entries] (nth (:nodes graph) (:root graph))]
  (require! (= "map" kind) "map graph required")
  (let [state (builder) roots (vec (mapcat identity entries))
        imported (import-nodes! state graph roots)
        pairs (mapv (fn [i] [(nth imported (* 2 i)) (nth imported (inc (* 2 i)))]) (range (count entries)))
        replacements (mapv (fn [pair]
                              (plain-vector! pair) (require! (= 2 (count pair)) "composition map pair")
                              (mapv (fn [g] (first (import-nodes! state g [(:root g)]))) pair)) patches)
        _ (require! (= (count replacements) (count (distinct (map first replacements)))) "duplicate patch keys")
        result (reduce (fn [m [k v]] (assoc m k v)) (into {} pairs) replacements)
        root (intern-node! state (sorted-map-row state (vec result)))]
   (finish-builder state root))))

(defn keyword-nodes
 "Find selected keyword-named fields in a checked map graph. Results are
  portable node IDs in this graph, not decoded values or trusted cached views."
 [data names]
 (check! data) (plain-vector! names)
 (require! (and (<= (count names) 128) (every? keyword? names)) "keyword field selector capacity")
 (let [rows (:nodes data) [kind entries] (nth rows (:root data))
       _ (require! (= "map" kind) "map graph required")
       wanted (into {} (mapv (fn [name] [(ec.data.codec/atom-to-string name :utf8) name]) names))]
  (into {} (keep (fn [[key value]]
                  (let [[tag name] (nth rows key)]
                   (when (and (= "keyword" tag) (contains? wanted name)) [(get wanted name) value]))) entries))))
