(ns ^:native ec.dev.check.verify.workspace
  (:require [datom.datalog :as dl]
            [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.contract :as contract]))

;; ============================================================================
;; ec.dev.check.verify.workspace — Datalog Interprocedural Workspace Graph,
;;                                 Architectural Laws & Durable Proof Ledger
;;
;; Soundness-hardened multi-file verification:
;;   - Hashes file `(ns ...)` headers into every def's `:hash` (alias swaps
;;     immediately invalidate stale verdicts!)
;;   - Indexes top-level `(def ...)` forms too (no hidden side effects!)
;;   - Resolves aliased calls to known effect ops (`[ec.sys :as sys] (sys/shell ...)`)
;;   - Strict Datalog `reaches?` (`reaches? ws f f` is true ONLY for real cycles!)
;;   - Preserves `:verdict/check-spec` so `recheck-stale!` re-runs the exact law
;;     and workspace-wide laws invalidate when new files are added!
;; ============================================================================

;; ── 1. Workspace Indexing & Incremental Delta Maintenance ───────────────────

(defn- resolve-callee [ns-aliases by-name-in-ns all-qnames raw-call]
  (cond
    (contains? all-qnames raw-call)
    raw-call

    (ec.str/contains? raw-call "/")
    (let [parts (ec.str/split raw-call "/")
          alias-s (first parts)
          fn-s    (second parts)
          target-ns (get ns-aliases alias-s alias-s)
          cand (str target-ns "/" fn-s)]
      cand)

    (contains? by-name-in-ns raw-call)
    (get by-name-in-ns raw-call)

    :else raw-call))

(defn- extract-ns-aliases [forms]
  (let [ns-form (first (filter #(and (or (list? %) (seq? %)) (= 'ns (first %))) forms))]
    (if-not ns-form
      {}
      (reduce
        (fn [acc clause]
          (if (and (or (list? clause) (seq? clause)) (= :require (first clause)))
            (reduce
              (fn [m spec]
                (if (and (vector? spec) (>= (count spec) 3))
                  (let [target (name (first spec))
                        idx (loop [i 1]
                              (cond
                                (>= i (- (count spec) 1)) -1
                                (= :as (nth spec i)) (+ i 1)
                                :else (recur (+ i 1))))]
                    (if (>= idx 0)
                      (assoc m (name (nth spec idx)) target)
                      m))
                  m))
              acc
              (rest clause))
            acc))
        {}
        (drop 2 ns-form)))))

(defn- index-file [path src]
  (let [parsed   (contract/extract-defs path src)
        aliases  (extract-ns-aliases (:forms parsed))
        all-d    (into (vec (:defs parsed)) (:top-defs parsed))
        defs     (mapv (fn [d]
                         (let [a (contract/analyze-defn d)]
                           (assoc d :analysis a :file path)))
                       all-d)]
    {:path    path
     :src     src
     :hash    (ec.io.crypto/hex-encode (ec.io.crypto/sha256 src))
     :ns      (:ns parsed)
     :ns-hash (:ns-hash parsed)
     :aliases aliases
     :defs    defs}))

(defn- build-datalog-closure
  "Compute exact strict transitive `reaches(caller, callee)` over integer-interned
   function IDs using `datom.datalog` semi-naive evaluation."
  [call-graph]
  (let [qnames  (vec (sort (keys call-graph)))
        id->qn  qnames
        qn->id  (zipmap qnames (range (count qnames)))
        edges   (vec
                  (for [caller qnames
                        :let [cid (get qn->id caller)]
                        callee (:calls (get call-graph caller))
                        :when (contains? qn->id callee)]
                    [cid (get qn->id callee)]))]
    (if (empty? edges)
      {:reaches-map (into {} (map (fn [q] [q #{}]) qnames))
       :edge-count  0}
      (let [v     dl/var-term
            edb   (dl/edb-relation 1 2 edges)
            rules [(dl/rule (dl/atom 2 [(v 0) (v 1)])
                            [(dl/atom-item (dl/atom 1 [(v 0) (v 1)]))])
                   (dl/rule (dl/atom 2 [(v 0) (v 2)])
                            [(dl/atom-item (dl/atom 1 [(v 0) (v 1)]))
                             (dl/atom-item (dl/atom 2 [(v 1) (v 2)]))])]
            rows  (dl/tuples (dl/eval rules [2] [edb] 2 2))
            rmap  (reduce (fn [m [a b]]
                            (update m (nth id->qn a) (fnil conj #{}) (nth id->qn b)))
                          (into {} (map (fn [q] [q #{}]) qnames))
                          rows)]
        {:reaches-map rmap :edge-count (count edges)}))))

(defn- rebuild-graph [files-map]
  (let [all-defs (vec (mapcat :defs (vals files-map)))
        all-qns  (set (map :qname all-defs))
        ;; Merge by-ns across multiple files sharing the same namespace!
        by-ns    (reduce (fn [m fentry]
                           (let [n (:ns fentry)
                                 entries (into {} (map (fn [d] [(:name d) (:qname d)]) (:defs fentry)))]
                             (update m n (fnil merge {}) entries)))
                         {}
                         (vals files-map))
        graph (reduce
                (fn [g fentry]
                  (let [aliases (:aliases fentry)
                        ns-map  (get by-ns (:ns fentry) {})]
                    (reduce
                      (fn [g2 d]
                        (let [a (:analysis d)
                              resolved (vec (distinct
                                              (map #(resolve-callee aliases ns-map all-qns %)
                                                   (:calls a))))
                              ;; Recognize aliased calls to known effect ops (e.g. `sys/shell` -> `ec.sys/shell`)!
                              aliased-effects (reduce (fn [es c]
                                                        (if-let [eff (get contract/known-effect-ops (symbol c))]
                                                          (conj es eff)
                                                          es))
                                                      (:effects a)
                                                      resolved)
                              non-eff-calls (filterv #(not (contains? contract/known-effect-ops (symbol %))) resolved)
                              known-calls   (filterv #(contains? all-qns %) non-eff-calls)
                              unknown-calls (filterv #(not (contains? all-qns %)) non-eff-calls)]
                          (assoc g2 (:qname d)
                                 {:qname         (:qname d)
                                  :name          (:name d)
                                  :ns            (:ns d)
                                  :file          (:file d)
                                  :hash          (:hash d)
                                  :defn          d
                                  :calls         known-calls
                                  :known-calls   known-calls
                                  :unknown-calls unknown-calls
                                  :effects       aliased-effects
                                  :reads-keys    (:reads-keys a)
                                  :writes-keys   (:writes-keys a)
                                  :closed?       (and (:closed? a) (empty? unknown-calls))
                                  :open-sites    (into (vec (:open-sites a)) unknown-calls)})))
                      g
                      (:defs fentry))))
                {}
                (vals files-map))
        dl-res (build-datalog-closure graph)
        reaches-map (:reaches-map dl-res)
        enriched (reduce-kv
                   (fn [m qn node]
                     (let [strict-reach (get reaches-map qn #{})
                           closure      (conj strict-reach qn)
                           tx-effs      (reduce (fn [es r]
                                                  (into es (get-in graph [r :effects] #{})))
                                                #{}
                                                closure)
                           tx-open      (vec (mapcat #(get-in graph [% :open-sites] []) closure))]
                       (assoc m qn (assoc node
                                          :reaches strict-reach
                                          :closure closure
                                          :transitive-effects tx-effs
                                          :transitive-closed? (empty? tx-open)
                                          :transitive-open-sites tx-open))))
                   {}
                   graph)]
    {:files      files-map
     :graph      enriched
     :edge-count (:edge-count dl-res)}))

(defn new-workspace
  "Create a workspace verification index from `{path -> src}`."
  ([] (new-workspace {}))
  ([path->src]
   (let [fmap (reduce-kv (fn [m p s] (assoc m p (index-file p s))) {} path->src)]
     (assoc (rebuild-graph fmap) :reindexed (count path->src)))))

(defn apply-delta
  "Incrementally update workspace with `{path -> new-src-or-nil}`.
   Unchanged files perform 0 re-parsing."
  [ws changed-files]
  (let [[next-files n-changed]
        (reduce-kv
          (fn [[fmap cnt] path new-src]
            (let [prev (get fmap path)]
              (cond
                (and prev (= (:src prev) new-src))
                [fmap cnt]

                (nil? new-src)
                (if prev [(dissoc fmap path) (+ cnt 1)] [fmap cnt])

                :else
                [(assoc fmap path (index-file path new-src)) (+ cnt 1)])))
          [(:files ws) 0]
          changed-files)]
    (if (= n-changed 0)
      (assoc ws :reindexed 0)
      (assoc (rebuild-graph next-files) :reindexed n-changed))))

;; ── 2. Whole-Program Architectural & Security Laws ──────────────────────────

(defn reaches?
  "True iff `caller-qn` strictly transitively calls `callee-qn` in workspace `ws`."
  [ws caller-qn callee-qn]
  (contains? (get-in ws [:graph caller-qn :reaches] #{}) callee-qn))

(defn check-effect-boundary
  "Verify via the trusted kernel that `root-qn` only transitively uses effects
   in `allowed-effects`."
  [ws root-qn allowed-effects]
  (let [kres (kernel/check-effect-confinement
               {:root root-qn :allowed allowed-effects :graph (:graph ws)})]
    (if (:proved kres)
      {:modality   :proven
       :engine     :datalog-kernel-graph
       :check-spec {:kind :effect-boundary :root root-qn :allowed allowed-effects}
       :root       root-qn
       :allowed    allowed-effects
       :observed   (:effects kres)
       :visited    (:visited kres)}
      {:modality   (if (contains? #{:open-dynamic-dispatch :unresolved-callee} (:reason kres))
                     :unknown
                     :refuted)
       :engine     :datalog-kernel-graph
       :check-spec {:kind :effect-boundary :root root-qn :allowed allowed-effects}
       :root       root-qn
       :reason     (:reason kres)
       :detail     (dissoc kres :proved :reason)})))

(defn check-only-ns-may-effect
  "Architectural security law: ONLY definitions inside `allowed-ns-set` may
   directly perform `target-effect` (covers BOTH `defn` and top-level `def`!)."
  [ws target-effect allowed-ns-set]
  (let [spec {:kind :only-ns-may-effect :effect target-effect :allowed allowed-ns-set}
        violators (vec
                    (for [[qn node] (:graph ws)
                          :when (and (contains? (:effects node) target-effect)
                                     (not (contains? allowed-ns-set (:ns node))))]
                      {:fn qn :ns (:ns node) :file (:file node) :effect target-effect}))
        open-fns  (vec
                    (for [[qn node] (:graph ws)
                          :when (and (not (:closed? node))
                                     (not (contains? allowed-ns-set (:ns node))))]
                      {:fn qn :open-sites (:open-sites node)}))]
    (cond
      (pos? (count violators))
      {:modality   :refuted
       :engine     :datalog-graph
       :check-spec spec
       :law        :only-ns-may-effect
       :effect     target-effect
       :allowed    allowed-ns-set
       :violators  violators}

      (pos? (count open-fns))
      {:modality   :unknown
       :engine     :datalog-graph
       :check-spec spec
       :law        :only-ns-may-effect
       :effect     target-effect
       :why        "workspace contains open/dynamic calls outside allowed namespaces"
       :open-fns   open-fns}

      :else
      {:modality   :proven
       :engine     :datalog-graph
       :check-spec spec
       :law        :only-ns-may-effect
       :effect     target-effect
       :allowed    allowed-ns-set
       :checked    (count (:graph ws))})))

(defn check-never-reaches
  "Verify that `entry-qn` never strictly transitively reaches `forbidden-qn`."
  [ws entry-qn forbidden-qn]
  (let [spec {:kind :never-reaches :entry entry-qn :target forbidden-qn}
        node (get-in ws [:graph entry-qn])]
    (cond
      (nil? node)
      {:modality :unknown :engine :datalog-graph :check-spec spec
       :why (str "unknown entry function " entry-qn)}

      (reaches? ws entry-qn forbidden-qn)
      {:modality :refuted :engine :datalog-graph :check-spec spec
       :law :never-reaches :entry entry-qn :target forbidden-qn}

      (not (:transitive-closed? node))
      {:modality   :unknown
       :engine     :datalog-graph
       :check-spec spec
       :law        :never-reaches
       :entry      entry-qn
       :target     forbidden-qn
       :why        "call closure contains dynamic or unresolved calls"
       :open-sites (:transitive-open-sites node)}

      :else
      {:modality :proven :engine :datalog-graph :check-spec spec
       :law :never-reaches :entry entry-qn :target forbidden-qn
       :visited (count (:closure node))})))

;; ── 3. Content-Addressed Durable Proof Ledger ───────────────────────────────

(defn basis-hashes
  "Compute the content-hash closure `{qname -> sha256}` of `qn` and every
   function it transitively calls in `ws`."
  [ws qn]
  (let [closure (conj (get-in ws [:graph qn :reaches] #{}) qn)]
    (reduce (fn [m r]
              (if-let [h (get-in ws [:graph r :hash])]
                (assoc m r h)
                m))
            {}
            closure)))

(defn workspace-file-hashes [ws]
  (reduce-kv (fn [m p f] (assoc m p (:hash f))) {} (:files ws)))

(defn new-ledger []
  {:verdicts {}
   :history  []
   :seq      0})

(defn verify-in-workspace
  "Run full contract + interprocedural effect verification on `qn` in `ws`."
  ([ws qn] (verify-in-workspace ws qn {}))
  ([ws qn opts]
   (if-let [node (get-in ws [:graph qn])]
     (assoc (contract/verify-defn (:defn node) (assoc opts :call-graph (:graph ws)))
            :check-spec {:kind :contract :qname qn})
     {:fn qn :modality :unknown :check-spec {:kind :contract :qname qn}
      :why (str "function not found in workspace: " qn)})))

(defn record-verdict!
  "Record a verification verdict in `ledger` pinned to either the transitive
   call-closure basis (per-fn verdicts) or the whole-workspace file hash map
   (for workspace-wide laws like `:only-ns-may-effect`)."
  [ledger ws {:keys [id claim about verdict check-spec]}]
  (let [next-seq (+ (:seq ledger) 1)
        vid      (or id (str "vd-" next-seq))
        spec     (or check-spec (:check-spec verdict)
                     (when (pos? (count about)) {:kind :contract :qname (first about)}))
        ws-wide? (= :only-ns-may-effect (:kind spec))
        basis    (if ws-wide?
                   {:scope :workspace :files (workspace-file-hashes ws)}
                   {:scope :closure
                    :fns (reduce (fn [m qn] (merge m (basis-hashes ws qn))) {} about)})
        entry    {:verdict/id         vid
                  :verdict/claim      claim
                  :verdict/about      (vec (or about []))
                  :verdict/check-spec spec
                  :verdict/basis      basis
                  :verdict/modality   (:modality verdict)
                  :verdict/engine     (or (:engine verdict) :contract)
                  :verdict/verdict    verdict
                  :verdict/seq        next-seq}]
    {:ledger (-> ledger
                 (assoc :seq next-seq)
                 (assoc-in [:verdicts vid] entry)
                 (update :history conj entry))
     :entry entry}))

(defn stale?
  "True iff any function in `entry`'s transitive basis (including its file's
   `ns` header!) changed, or for workspace-wide laws if any file was added,
   removed, or modified."
  [entry ws]
  (let [b (:verdict/basis entry)]
    (case (:scope b)
      :workspace
      (not= (:files b) (workspace-file-hashes ws))

      :closure
      (boolean
        (some (fn [[qn old-hash]]
                (not= old-hash (get-in ws [:graph qn :hash])))
              (:fns b)))

      true)))

(defn stale-verdicts
  "Return all recorded verdicts whose code closure or workspace scope changed in `ws`."
  [ledger ws]
  (filterv #(stale? % ws) (vals (:verdicts ledger))))

(defn- run-check-spec [ws spec]
  (case (:kind spec)
    :effect-boundary    (check-effect-boundary ws (:root spec) (:allowed spec))
    :only-ns-may-effect (check-only-ns-may-effect ws (:effect spec) (:allowed spec))
    :never-reaches      (check-never-reaches ws (:entry spec) (:target spec))
    :contract           (verify-in-workspace ws (:qname spec))
    {:modality :unknown :why (str "unknown check-spec: " spec)}))

(defn recheck-stale!
  "Re-verify ONLY stale verdicts in `ledger` by dispatching each entry's exact
   `:verdict/check-spec` against updated workspace `ws`, preserving history."
  [ledger ws]
  (let [stales (stale-verdicts ledger ws)]
    (reduce
      (fn [{:keys [ledger rechecked]} entry]
        (let [fresh (run-check-spec ws (:verdict/check-spec entry))
              res (record-verdict! ledger ws
                                   {:id         (:verdict/id entry)
                                    :claim      (:verdict/claim entry)
                                    :about      (:verdict/about entry)
                                    :check-spec (:verdict/check-spec entry)
                                    :verdict    fresh})]
          {:ledger    (:ledger res)
           :rechecked (conj rechecked (:entry res))}))
      {:ledger ledger :rechecked []}
      stales)))

(defn ledger-summary
  "Summarize current proof status across the ledger relative to workspace `ws`.
   Stale verdicts are counted solely in `:stale` so all buckets partition `:total`."
  [ledger ws]
  (let [vs    (vals (:verdicts ledger))
        fresh (filterv #(not (stale? % ws)) vs)
        st    (- (count vs) (count fresh))]
    {:total     (count vs)
     :proven    (count (filter #(= :proven (:verdict/modality %)) fresh))
     :bounded   (count (filter #(= :proven-bounded (:verdict/modality %)) fresh))
     :witnessed (count (filter #(= :witnessed (:verdict/modality %)) fresh))
     :refuted   (count (filter #(= :refuted (:verdict/modality %)) fresh))
     :unknown   (count (filter #(= :unknown (:verdict/modality %)) fresh))
     :unchecked (count (filter #(= :unchecked (:verdict/modality %)) fresh))
     :stale     st}))
