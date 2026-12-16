(ns compiler.image.audit
  "Live capability auditor and binary-bloat analyzer built on `ec.compiler.world/graph`
   and `compiler.image.shake`.

   Proves statically from the live world graph which host capabilities (disk I/O,
   process execution, networking, environment, FFI, dynamic eval) are transitively
   reachable from a set of entry roots, and produces exact call-graph witnesses
   when a capability leaks in."
  (:require [compiler.image.shake :as shake]))

(def default-capability-rules
  "Canonical capability taxonomy. Each capability maps to {:exact #{...} :prefixes [...]}.
   Callers may extend or override rules via `(audit graph roots {:rules ...})`."
  {:fs-write {:exact #{"spit" "ec.io.files/write" "ec.io.files/write-bytes"
                       "ec.io.files/append" "ec.io.files/mkdir-p" "ec.io.files/mkdir"
                       "ec.io.files/rm" "ec.io.files/rm-rf" "ec.io.files/rename"
                       "ec.io.files/copy" "File/write" "File/write!" "File/rm"
                       "File/rm!" "File/rm_rf" "File/rm_rf!" "File/mkdir_p"
                       "File/mkdir_p!" "ec.fd/open" "ec.fd/write" "ec.fd/fsync"
                       "ec.fd/truncate" "ec.fd/pwrite"
                       "ec.io.fd/write" "ec.io.fd/pwrite" "ec.io.fd/fsync"
                       "ec.io.fd/truncate" "ec.io.fd/fdatasync"}
              :prefixes ["ec.io.files/write" "ec.io.files/rm" "ec.io.files/mkdir"
                         "ec.fd/write" "ec.fd/pwrite" "ec.io.fd/write" "ec.io.fd/pwrite"]}
   :fs-read  {:exact #{"slurp" "ec.io.files/read" "ec.io.files/read-bytes"
                       "ec.io.files/exists?" "ec.io.files/ls" "ec.io.files/ls-stat"
                       "ec.io.files/stat" "ec.io.files/dir?" "ec.io.files/file?"
                       "File/read" "File/read!" "File/ls" "File/ls!"
                       "File/exists?" "File/stat" "File/stat!" "ec.fd/read" "ec.fd/pread"
                       "ec.io.fd/open" "ec.io.fd/read" "ec.io.fd/pread" "ec.io.fd/size"}
              :prefixes ["ec.io.files/read" "ec.io.files/ls" "ec.io.files/stat"
                         "ec.io.fd/read" "ec.io.fd/pread"]}
   :exec     {:exact #{"ec.sys/exec" "ec.sys/shell" "ec.sys/spawn" "ec.sys/cmd"
                       "System/cmd" "Port/open" "os/cmd"}
              :prefixes ["ec.sys/exec" "ec.sys/shell" "ec.sys/spawn"]}
   :net      {:exact #{}
              :prefixes ["ec.net/" "ec.http/" "gen_tcp/" "inet/" "ssl/"
                         "httpc/" "Req/" "Bandit/" "ThousandIsland/"]}
   :env      {:exact #{"ec.sys/env" "ec.sys/set-env!" "ec.sys/cwd" "ec.sys/exit"
                       "System/get_env" "System/put_env" "System/halt"}
              :prefixes ["ec.sys/env" "ec.sys/set-env"]}
   :ffi      {:exact #{}
              :prefixes ["ec.ffi/" "ec.dl/" "ec.vulkan/" "ec.cuda/"]}
   :eval     {:exact #{"eval" "load-file" "load-string" "ec.env/eval"
                       "ec.ns/reload" "ec.realm/fork"}
              :prefixes ["ec.realm/fork" "ec.env/eval"]}})

(defn- split-qualified [s]
  (let [idx (ec.str/index-of s "/")]
    (when (and (some? idx) (> idx 0) (< (+ idx 1) (ec.str/length s)))
      [(ec.str/slice s 0 idx) (ec.str/slice s (+ idx 1))])))

(defn- resolve-edge-sym
  "Resolve a raw edge symbol in the context of `def-ns` using graph aliases & refers."
  [graph def-ns sym]
  (let [pair (split-qualified sym)]
    (if (some? pair)
      (let [ns-part (nth pair 0)
            var-part (nth pair 1)
            resolved (get (get (:ns-aliases graph) def-ns) ns-part)]
        (if (some? resolved)
          (str resolved "/" var-part)
          sym))
      (let [ref-ns (get (get (:ns-refers graph) def-ns) sym)]
        (if (some? ref-ns)
          (str ref-ns "/" sym)
          sym)))))

(defn classify-symbol
  "Return the set of capability keywords matched by qualified or unqualified `sym`."
  ([sym] (classify-symbol default-capability-rules sym))
  ([rules sym]
   (reduce
     (fn [acc [cap {:keys [exact prefixes]}]]
       (if (or (contains? exact sym)
               (some #(ec.str/starts-with? sym %) prefixes))
         (conj acc cap)
         acc))
     #{}
     rules)))

(defn- format-node [graph node]
  (let [tag (first node)]
    (cond
      (= tag :fn)
      (let [fid (second node)
            uf (nth (:fns graph) fid)]
        (if (:name uf)
          (str (:def-ns uf) "/" (:name uf))
          (str "<anon-fn#" fid "@" (:def-ns uf) ">")))
      (= tag :var)
      (str (nth node 1) "/" (nth node 2))
      (= tag :global)
      (str "global:" (second node))
      (= tag :protocol)
      (str "protocol:" (second node))
      :else
      (str node))))

(defn- resolve-sym-target-fids [graph def-ns sym]
  (let [ns-vars (:ns-vars graph)
        pair (split-qualified sym)]
    (if (some? pair)
      (let [ns-part (nth pair 0)
            var-part (nth pair 1)
            resolved (or (get (get (:ns-aliases graph) def-ns) ns-part) ns-part)
            entry (get (get ns-vars resolved) var-part)]
        (if-let [fid (:fn-id entry)] [fid] []))
      (let [local-entry (get (get ns-vars def-ns) sym)
            ref-ns (get (get (:ns-refers graph) def-ns) sym)
            ref-entry (when ref-ns (get (get ns-vars ref-ns) sym))
            out []]
        (cond-> out
          (:fn-id local-entry) (conj (:fn-id local-entry))
          (:fn-id ref-entry) (conj (:fn-id ref-entry)))))))

(defn- build-bfs-parents
  "Compute shortest call-graph parent pointers from `roots` over `kept-fns`
   so every capability witness shows the exact root -> ... -> caller -> sink chain."
  [graph roots kept-fns]
  (let [fns (:fns graph)
        ns-vars (:ns-vars graph)
        root-fids (reduce
                    (fn [acc r]
                      (if-let [[ns v] (split-qualified r)]
                        (if-let [fid (:fn-id (get (get ns-vars ns) v))]
                          (conj acc fid)
                          acc)
                        acc))
                    []
                    roots)]
    (loop [queue (vec root-fids)
           idx 0
           parents (reduce (fn [m fid] (assoc m fid :root)) {} root-fids)]
      (if (>= idx (count queue))
        parents
        (let [fid (nth queue idx)
              uf (nth fns fid)
              dns (:def-ns uf)
              bag (:edges uf)
              direct-fids (or (:fns bag) [])
              sym-fids (mapcat #(resolve-sym-target-fids graph dns %) (or (:syms bag) []))
              var-fids (mapcat (fn [pair]
                                 (resolve-sym-target-fids graph dns (str (nth pair 0) "/" (nth pair 1))))
                               (or (:vars bag) []))
              nbrs (concat direct-fids sym-fids var-fids)
              [q2 p2] (reduce
                        (fn [[q p] nf]
                          (if (and (contains? kept-fns nf) (not (contains? p nf)))
                            [(conj q nf) (assoc p nf fid)]
                            [q p]))
                        [queue parents]
                        nbrs)]
          (recur q2 (+ idx 1) p2))))))

(defn- trace-witness
  "Reconstruct the shortest call chain from an entry root down to `start-node` -> `cap-sym`."
  [graph bfs-parents reasons start-node cap-sym]
  (if (= :fn (first start-node))
    (let [fid (second start-node)]
      (if (contains? bfs-parents fid)
        (loop [cur fid
               seen #{}
               chain [cap-sym]]
          (let [chain1 (cons (format-node graph [:fn cur]) chain)
                parent (get bfs-parents cur)]
            (if (or (nil? parent) (= parent :root) (contains? seen cur))
              (vec chain1)
              (recur parent (conj seen cur) chain1))))
        [(format-node graph start-node) cap-sym]))
    (let [r (get reasons start-node)]
      (if (and r (= :fn-var (first r)))
        (trace-witness graph bfs-parents reasons [:fn (second r)] cap-sym)
        [(format-node graph start-node) cap-sym]))))

(defn- collect-bag-syms [graph def-ns bag]
  (if (nil? bag)
    []
    (let [direct (mapv #(resolve-edge-sym graph def-ns %) (or (:syms bag) []))
          vars (mapv (fn [pair]
                       (resolve-edge-sym graph def-ns (str (nth pair 0) "/" (nth pair 1))))
                     (or (:vars bag) []))
          prims (or (:prims bag) [])]
      (into (into direct vars) prims))))

(defn- namespace-bloat [graph kept-fns kept-ns-vars]
  (let [fn-counts (reduce (fn [acc fid]
                            (let [ns (:def-ns (nth (:fns graph) fid))]
                              (assoc acc ns (+ 1 (get acc ns 0)))))
                          {}
                          kept-fns)
        var-counts (reduce (fn [acc [ns vs]]
                             (assoc acc ns (count vs)))
                           {}
                           kept-ns-vars)
        all-ns (into (set (keys fn-counts)) (keys var-counts))]
    (->> all-ns
         (map (fn [ns]
                {:ns ns
                 :fns (get fn-counts ns 0)
                 :vars (get var-counts ns 0)}))
         (sort-by (fn [row] [(- (:fns row)) (- (:vars row)) (:ns row)]))
         vec)))

(defn audit
  "Audit capabilities, reachable primitives, and namespace bloat for `roots` in `graph`.

   Options:
   - `:rules` custom capability rules map (defaults to `default-capability-rules`)
   - `:top-bloat` max namespaces in `:bloat` summary (default 10)"
  ([graph roots] (audit graph roots {}))
  ([graph roots opts]
   (let [rules (or (:rules opts) default-capability-rules)
         top-n (or (:top-bloat opts) 10)
         ex (shake/explain graph roots)
         reasons (:reasons ex)
         kept-fns (:fns ex)
         kept-ns-vars (:ns-vars ex)
         bfs-parents (build-bfs-parents graph roots kept-fns)
         fns (:fns graph)
         ns-vars (:ns-vars graph)
         ;; Scan all reachable functions for capability edges and reachable Value::Prims
         acc0 {:capabilities {} :witnesses {} :prims #{}}
         acc1 (reduce
                (fn [acc fid]
                  (let [uf (nth fns fid)
                        dns (:def-ns uf)
                        bag (:edges uf)
                        syms (collect-bag-syms graph dns bag)
                        acc-p (if (seq (:prims bag))
                                (assoc acc :prims (into (:prims acc) (:prims bag)))
                                acc)]
                    (reduce
                      (fn [a sym]
                        (let [caps (classify-symbol rules sym)]
                          (if (empty? caps)
                            a
                            (reduce
                              (fn [a2 cap]
                                (let [cur-syms (get (:capabilities a2) cap #{})
                                      cur-wits (get (:witnesses a2) cap [])
                                      a3 (assoc a2 :capabilities
                                                (assoc (:capabilities a2) cap (conj cur-syms sym)))]
                                  (if (< (count cur-wits) 8)
                                    (assoc a3 :witnesses
                                           (assoc (:witnesses a3) cap
                                                  (conj cur-wits
                                                        (trace-witness graph bfs-parents reasons [:fn fid] sym))))
                                    a3)))
                              a
                              caps))))
                      acc-p
                      syms)))
                acc0
                kept-fns)
         ;; Also scan reachable ns-var entries (captures, direct Value::Prim bindings, etc.)
         acc2 (reduce
                (fn [acc [ns vs]]
                  (reduce
                    (fn [a vname]
                      (let [entry (get (get ns-vars ns) vname)
                            bag (:edges entry)
                            p-direct (:prim entry)
                            syms (cond-> (collect-bag-syms graph ns bag)
                                   (some? p-direct) (conj p-direct))
                            a-p (cond-> a
                                  (some? p-direct) (assoc :prims (conj (:prims a) p-direct))
                                  (seq (:prims bag)) (assoc :prims (into (:prims a) (:prims bag))))]
                        (reduce
                          (fn [a2 sym]
                            (let [caps (classify-symbol rules sym)]
                              (if (empty? caps)
                                a2
                                (reduce
                                  (fn [a3 cap]
                                    (let [cur-syms (get (:capabilities a3) cap #{})
                                          cur-wits (get (:witnesses a3) cap [])
                                          a4 (assoc a3 :capabilities
                                                    (assoc (:capabilities a3) cap (conj cur-syms sym)))]
                                      (if (< (count cur-wits) 8)
                                        (assoc a4 :witnesses
                                               (assoc (:witnesses a4) cap
                                                      (conj cur-wits
                                                            (trace-witness graph bfs-parents reasons [:var ns vname] sym))))
                                        a4)))
                                  a2
                                  caps))))
                          a-p
                          syms)))
                    acc
                    vs))
                acc1
                kept-ns-vars)
         bloat (namespace-bloat graph kept-fns kept-ns-vars)]
     {:roots (vec roots)
      :capabilities (:capabilities acc2)
      :capability-set (set (keys (:capabilities acc2)))
      :witnesses (:witnesses acc2)
      :prims (:prims acc2)
      :bloat (vec (take top-n bloat))
      :stats {:total-fns (count fns)
              :kept-fns (count kept-fns)
              :pruned-fns (- (count fns) (count kept-fns))
              :kept-namespaces (count kept-ns-vars)}})))

(defn check-policy
  "Fail-closed capability policy check against `roots`.

   Policy map supports:
   - `:allow` — set of permitted capability keywords (any other reachable capability fails)
   - `:deny`  — set of explicitly forbidden capability keywords
   - `:rules` — optional custom capability taxonomy"
  ([graph roots policy]
   (let [report (audit graph roots policy)
         found (:capability-set report)
         allow (:allow policy)
         deny (or (:deny policy) #{})
         violations (->> found
                         (filter (fn [cap]
                                   (or (contains? deny cap)
                                       (and (some? allow) (not (contains? allow cap))))))
                         (mapv (fn [cap]
                                 {:capability cap
                                  :symbols (get (:capabilities report) cap)
                                  :witnesses (get (:witnesses report) cap)})))]
     (assoc report
       :ok? (empty? violations)
       :violations violations))))

(defn audit-live
  "Audit capabilities for `roots` directly against the live runtime world."
  ([roots] (audit-live roots {}))
  ([roots opts] (audit (ec.compiler.world/graph) roots opts)))

(defn check-policy-live
  "Run a fail-closed capability policy check directly against the live runtime world."
  [roots policy]
  (check-policy (ec.compiler.world/graph) roots policy))
