(ns compiler.image.shake
  "Pure-Enchant reachability tree-shaker for `.ecimg` world snapshots.

   Takes an extracted world-dependency graph (functions, bytecode/AST edges,
   namespace vars, globals, aliases, refers, protocols, multimethods, atom
   cells, captured environments, and boxed closures) plus entry roots, and
   computes the exact transitive closure of items to retain.

   Runs at image-build time using only core host primitives (so it also works
   in minimal bootstrap runtimes) and is cleanly shaken out of the output image.")

(defn- add-nested-set [m k v]
  (let [cur (get m k)]
    (assoc m k (conj (if (nil? cur) #{} cur) v))))

(defn- record-reason [st key reason]
  (if (:explain? st)
    (let [rs (:reasons st)]
      (if (contains? rs key)
        st
        (assoc st :reasons (assoc rs key reason))))
    st))

(defn split-qualified
  "Split a qualified `ns/name` string into `[ns name]`, or nil if unqualified."
  [s]
  (let [idx (ec.str/index-of s "/")]
    (when (and (some? idx) (> idx 0) (< (+ idx 1) (ec.str/length s)))
      [(ec.str/slice s 0 idx) (ec.str/slice s (+ idx 1))])))

(defn- push-bag [st def-ns bag]
  (if (nil? bag)
    st
    (assoc st :work-bags (cons [def-ns bag] (:work-bags st)))))

(defn- mark-ns-var [st graph ns sym reason]
  (let [ns-map (get (:ns-vars graph) ns)]
    (if (and (some? ns-map) (contains? ns-map sym))
      (let [kept (get (:kept-ns-vars st) ns)]
        (if (and (some? kept) (contains? kept sym))
          st
          (let [entry (get ns-map sym)
                st1 (assoc st :kept-ns-vars (add-nested-set (:kept-ns-vars st) ns sym))
                st2 (record-reason st1 [:var ns sym] reason)]
            (push-bag st2 ns (:edges entry)))))
      st)))

(defn- mark-fn [st graph fid reason]
  (let [fns (:fns graph)]
    (if (and (< fid (count fns)) (not (contains? (:kept-fns st) fid)))
      (let [st1 (assoc st
                  :kept-fns (conj (:kept-fns st) fid)
                  :work-fns (cons fid (:work-fns st)))
            st2 (record-reason st1 [:fn fid] reason)
            uf (nth fns fid)
            nm (:name uf)
            dns (:def-ns uf)]
        ;; Keep the defining namespace's var entry (and trace its value/captures)
        ;; for every surviving named function so runtime reflection (`exported?`,
        ;; `ec.ns/peek`, `resolve`, `sdk_callable!`) agrees with direct bytecode calls.
        (if (some? nm)
          (let [entry (get (get (:ns-vars graph) dns) nm)]
            (if (and (some? entry) (= (:fn-id entry) fid))
              (mark-ns-var st2 graph dns nm [:fn-var fid])
              st2))
          st2))
      st)))

(defn- mark-global [st graph sym reason]
  (if (and (contains? (:globals graph) sym)
           (not (contains? (:kept-globals st) sym)))
    (let [st1 (assoc st :kept-globals (conj (:kept-globals st) sym))
          st2 (record-reason st1 [:global sym] reason)]
      (push-bag st2 "core" (get (:globals graph) sym)))
    st))

(defn- mark-protocol [st graph sym reason]
  (if (and (contains? (:protocols graph) sym)
           (not (contains? (:kept-protocols st) sym)))
    (let [st1 (assoc st :kept-protocols (conj (:kept-protocols st) sym))
          st2 (record-reason st1 [:protocol sym] reason)]
      (push-bag st2 "core" (get (:protocols graph) sym)))
    st))

(defn- mark-protocol-methods [st graph pname reason]
  (let [ms (get (:protocol-methods graph) pname)]
    (if (nil? ms)
      st
      (let [n (count ms)]
        (loop [i 0 cur st]
          (if (< i n)
            (recur (+ i 1) (mark-protocol cur graph (nth ms i) reason))
            cur))))))

(defn- core-ns? [ns]
  (or (= ns "core") (= ns "clojure.core") (= ns "ec.core")))

(defn- trace-symbol [st graph def-ns sym]
  (let [pair (split-qualified sym)]
    (if (some? pair)
      (let [ns-part (nth pair 0)
            var-part (nth pair 1)
            resolved (get (get (:ns-aliases graph) def-ns) ns-part)
            st0 (if (some? resolved)
                  (assoc st :kept-ns-aliases (add-nested-set (:kept-ns-aliases st) def-ns ns-part))
                  st)
            target-ns (if (some? resolved) resolved ns-part)
            fq (str target-ns "/" var-part)
            why [:ref def-ns sym]
            st1 (mark-ns-var st0 graph target-ns var-part why)
            st2 (if (core-ns? target-ns) (mark-global st1 graph var-part why) st1)
            st3 (mark-protocol st2 graph fq why)
            st4 (mark-protocol st3 graph var-part why)]
        (mark-protocol-methods st4 graph fq why))
      ;; Unqualified symbol: check def-ns -> ns-refers -> protocol-methods -> globals -> protocols
      (let [why [:ref def-ns sym]
            fq-local (str def-ns "/" sym)
            st1 (mark-ns-var st graph def-ns sym why)
            st2 (mark-protocol st1 graph fq-local why)
            ref-ns (get (get (:ns-refers graph) def-ns) sym)
            st3 (if (some? ref-ns)
                  (let [fq-ref (str ref-ns "/" sym)
                        r1 (assoc st2 :kept-ns-refers (add-nested-set (:kept-ns-refers st2) def-ns sym))
                        r2 (mark-ns-var r1 graph ref-ns sym why)
                        r3 (mark-protocol r2 graph fq-ref why)]
                    (mark-protocol-methods r3 graph fq-ref why))
                  st2)
            st4 (mark-protocol-methods st3 graph sym why)
            st5 (mark-protocol-methods st4 graph fq-local why)
            st6 (mark-global st5 graph sym why)]
        (mark-protocol st6 graph sym why)))))

(defn- trace-vec [xs f st]
  (if (nil? xs)
    st
    (let [n (count xs)]
      (loop [i 0 cur st]
        (if (< i n)
          (recur (+ i 1) (f cur (nth xs i)))
          cur)))))

(defn- trace-bag [st graph def-ns bag]
  (if (nil? bag)
    st
    (let [;; Native `:eduction` dispatch resolves these two callees by name at runtime.
          st0 (if (:eduction? bag)
                (let [e1 (mark-ns-var st graph "ec.core.lazy" "eduction-seq" [:eduction def-ns])]
                  (mark-ns-var e1 graph "ec.core.lazy" "eduction-reduce" [:eduction def-ns]))
                st)
          st1 (trace-vec (:fns bag)
                         (fn [s fid] (mark-fn s graph fid [:edge def-ns]))
                         st0)
          st2 (trace-vec (:cells bag)
                         (fn [s cid]
                           (if (contains? (:seen-cells s) cid)
                             s
                             (push-bag (assoc s :seen-cells (conj (:seen-cells s) cid))
                                       def-ns
                                       (nth (:cells graph) cid))))
                         st1)
          st3 (trace-vec (:envs bag)
                         (fn [s eid]
                           (if (contains? (:seen-envs s) eid)
                             s
                             (push-bag (assoc s :seen-envs (conj (:seen-envs s) eid))
                                       def-ns
                                       (nth (:envs graph) eid))))
                         st2)
          st4 (trace-vec (:boxed bag)
                         (fn [s bid]
                           (if (contains? (:seen-boxed s) bid)
                             s
                             (let [b (nth (:boxed graph) bid)]
                               (push-bag (assoc s :seen-boxed (conj (:seen-boxed s) bid))
                                         (:def-ns b)
                                         (:edges b)))))
                         st3)
          st5 (trace-vec (:syms bag)
                         (fn [s sym] (trace-symbol s graph def-ns sym))
                         st4)
          st6 (trace-vec (:vars bag)
                         (fn [s pair] (trace-symbol s graph (nth pair 0) (nth pair 1)))
                         st5)]
      ;; Constant-folded protocol method values (`:__ec_proto` metadata) preserve
      ;; their protocol dispatch tables without colliding with quoted data symbols.
      (trace-vec (:const-syms bag)
                 (fn [s sym]
                   (mark-protocol s graph sym [:const-sym def-ns sym]))
                 st6))))

(defn- meta-marked-vars [graph marker-key]
  (let [ns-vars (:ns-vars graph)]
    (reduce (fn [acc ns-entry]
              (let [ns (first ns-entry)
                    vars (second ns-entry)]
                (reduce (fn [inner var-entry]
                          (let [sym (first var-entry)
                                entry (second var-entry)
                                m (:meta entry)]
                            (if (and (some? m) (get m marker-key))
                              (conj inner [ns sym])
                              inner)))
                        acc
                        (seq vars))))
            []
            (seq ns-vars))))

(defn- mark-root [st graph root]
  (let [pair (split-qualified root)]
    (if (some? pair)
      (let [ns (nth pair 0)
            nm (nth pair 1)
            st1 (mark-ns-var st graph ns nm [:root root])]
        (if (core-ns? ns)
          (mark-global st1 graph nm [:root root])
          st1))
      (mark-global st graph root [:root root]))))

(defn- drain-work [st0 graph]
  (let [fns (:fns graph)]
    (loop [st st0]
      (let [wb (:work-bags st)]
        (if (some? (seq wb))
          (let [item (first wb)
                st-pop (assoc st :work-bags (rest wb))]
            (recur (trace-bag st-pop graph (nth item 0) (nth item 1))))
          (let [wf (:work-fns st)]
            (if (some? (seq wf))
              (let [fid (first wf)
                    uf (nth fns fid)
                    st-pop (assoc st :work-fns (rest wf))]
                (recur (trace-bag st-pop graph (:def-ns uf) (:edges uf))))
              st)))))))

(defn shake
  "Compute the reachable subset of `graph` from `roots`.

   Optional `opts`:
   - `:runtime-roots`: explicit vector of qualified root names; when omitted,
     discovers all vars annotated with `^:ec.image/runtime-root` (falling back
     to `[\"ec.system/boot!\"]` for synthetic graphs without metadata markers).
   - `:tx-fn-roots?` (default `true`): when `datom.tx` is reachable, also retain
     all vars annotated with `^:datom/tx-fn` (e.g. declared via `datom/deftx`)
     so quoted-symbol transaction functions survive tree-shaking.
   - `:explain?` (default `false`): record `:reasons` explaining why each kept
     item survived."
  ([graph roots] (shake graph roots nil))
  ([graph roots opts]
   (let [explain? (if (and (some? opts) (:explain? opts)) true false)
         explicit-rt? (and (some? opts) (contains? opts :runtime-roots))
         tx-fn-roots? (if (and (some? opts) (contains? opts :tx-fn-roots?))
                        (if (:tx-fn-roots? opts) true false)
                        true)
         init {:kept-fns #{}
               :kept-ns-vars {}
               :kept-globals #{}
               :kept-protocols #{}
               :kept-ns-aliases {}
               :kept-ns-refers {}
               :seen-cells #{}
               :seen-envs #{}
               :seen-boxed #{}
               :work-fns (list)
               :work-bags (list)
               :explain? explain?
               :reasons {}}
         st0 (trace-vec roots (fn [s r] (mark-root s graph r)) init)
         st1 (if explicit-rt?
               (trace-vec (:runtime-roots opts) (fn [s r] (mark-root s graph r)) st0)
               (let [meta-rts (meta-marked-vars graph :ec.image/runtime-root)]
                 (if (pos? (count meta-rts))
                   (trace-vec meta-rts
                              (fn [s pair]
                                (let [ns (nth pair 0)
                                      nm (nth pair 1)
                                      why [:runtime-root ns nm]
                                      s1 (mark-ns-var s graph ns nm why)]
                                  (if (core-ns? ns)
                                    (mark-global s1 graph nm why)
                                    s1)))
                              st0)
                   (mark-root st0 graph "ec.system/boot!"))))
         done1 (drain-work st1 graph)
         done (if (and tx-fn-roots? (contains? (:kept-ns-vars done1) "datom.tx"))
                (let [tx-vars (meta-marked-vars graph :datom/tx-fn)
                      st-tx (trace-vec tx-vars
                                       (fn [s pair]
                                         (let [ns (nth pair 0)
                                               nm (nth pair 1)]
                                           (mark-ns-var s graph ns nm [:tx-fn ns nm])))
                                       done1)]
                  (drain-work st-tx graph))
                done1)
         res {:fns (:kept-fns done)
              :ns-vars (:kept-ns-vars done)
              :globals (:kept-globals done)
              :protocols (:kept-protocols done)
              :ns-aliases (:kept-ns-aliases done)
              :ns-refers (:kept-ns-refers done)}]
     (if explain?
       (assoc res :reasons (:reasons done))
       res))))

(defn explain
  "Run `shake` with `:explain? true`, returning `:reasons` alongside the keep sets."
  [graph roots]
  (shake graph roots {:explain? true}))

(defn live-shake
  "Shake the currently running runtime's world graph (`ec.compiler.world/graph`)
   from `roots` without serializing an image."
  ([roots] (shake (ec.compiler.world/graph) roots nil))
  ([roots opts] (shake (ec.compiler.world/graph) roots opts)))

(defn why
  "Return the provenance reason why `target` (e.g. `\"ns/var\"`, `[:var \"ns\" \"var\"]`,
   `[:fn fid]`, or `[:protocol \"m\"]`) survived shaking `graph` from `roots`,
   or `nil` if pruned."
  [graph roots target]
  (let [res (explain graph roots)
        reasons (:reasons res)
        key (if (vector? target)
              target
              (let [pair (split-qualified (str target))]
                (if (some? pair)
                  [:var (nth pair 0) (nth pair 1)]
                  [:global (str target)])))]
    (get reasons key)))

(defn stats
  "Summarize before/after retention counts when shaking `graph` from `roots`."
  [graph roots]
  (let [res (shake graph roots)
        total-fns (count (:fns graph))
        kept-fns (count (:fns res))]
    {:total-fns total-fns
     :kept-fns kept-fns
     :pruned-fns (- total-fns kept-fns)
     :kept-ns-count (count (:ns-vars res))
     :kept-protocols (count (:protocols res))}))
