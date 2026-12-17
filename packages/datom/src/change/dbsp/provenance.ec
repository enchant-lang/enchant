(ns datom.change.dbsp.provenance
  "Incremental DBSP retraction with causal provenance over Datom.

   Maintains a signed-multiplicity causal dependency graph linking source
   `:discover/tier :observation` facts to derived `:discover/tier :quotient`
   router entries (`:discover/derived-from` and `[run vocab sig]` provenance)
   and downstream derived views (including `datom.query.live` views and
   multi-hop derived view DAGs).

   When a counterexample retracts or contradicts a `:discover/tier :observation`
   fact, `step` propagates in O(|affected-subgraph|) to:
     1. Compute exact Datom invalidation ops for dependent `:quotient` router
        entries (retracting stale `:discover/answer`, downgrading `:discover/mode`
        to `:fallback`, setting `:discover/status :invalidated`, and recording
        causal provenance) while leaving unrelated `:quotient` entries and
        Tier-3 `:strategy` facts untouched.
     2. Transitively invalidate dependent derived views with exact root causes."
  (:require [datom :as d]
            [datom.index :as idx]
            [datom.query.live :as live]
            [logic.discover :as discover]))

(def schema
  "Discovery schema extended with generic causal provenance and auto-retraction
   transaction annotations."
  (into discover/datom-schema
        [{:db/ident :provenance/derived-from :db/valueType :db.type/ref     :db/cardinality :db.cardinality/many :db/index true}
         {:db/ident :provenance/view         :db/valueType :db.type/string  :db/unique :db.unique/identity}
         {:db/ident :provenance/status       :db/valueType :db.type/keyword :db/index true}
         {:db/ident :provenance/cause        :db/valueType :db.type/string}
         {:db/ident :provenance/auto         :db/valueType :db.type/boolean}]))

(defn- sig-key [ent]
  (when (and (:discover/run ent) (:discover/sig ent))
    [(:discover/run ent) (:discover/vocab ent) (:discover/sig ent)]))

(defn- add-edge [m k v]
  (update m k (fn [s] (conj (or s #{}) v))))

(defn- remove-edge [m k v]
  (let [s (disj (or (get m k) #{}) v)]
    (if (seq s) (assoc m k s) (dissoc m k))))

(defn- link-support [st derived-id source-id]
  (-> st
      (update :supports add-edge derived-id source-id)
      (update :dependents add-edge source-id derived-id)))

(defn- unlink-support [st derived-id source-id]
  (-> st
      (update :supports remove-edge derived-id source-id)
      (update :dependents remove-edge source-id derived-id)))

(defn- index-observation [st eid ent]
  (let [sk (sig-key ent)
        row {:eid eid
             :run (:discover/run ent)
             :vocab (:discover/vocab ent)
             :sig (:discover/sig ent)
             :input (:discover/input ent)
             :answer (:discover/answer ent)
             :counterexample (:discover/counterexample ent)}
        st1 (-> st
                (assoc-in [:obs eid] row)
                (assoc-in [:weights eid] 1))]
    (if sk
      (update-in st1 [:by-sig sk :obs] (fn [s] (conj (or s #{}) eid)))
      st1)))

(defn- index-quotient [st eid ent]
  (let [sk (sig-key ent)
        row {:eid eid
             :run (:discover/run ent)
             :vocab (:discover/vocab ent)
             :sig (:discover/sig ent)
             :mode (:discover/mode ent)
             :answer (:discover/answer ent)
             :support (:discover/support ent)
             :status (:discover/status ent)}
        refs (let [raw (or (:discover/derived-from ent) (:provenance/derived-from ent))]
               (cond (vector? raw) raw
                     (int? raw) [raw]
                     :else []))
        st1 (assoc-in st [:quotients eid] row)
        st2 (if sk
              (update-in st1 [:by-sig sk :quotients] (fn [s] (conj (or s #{}) eid)))
              st1)]
    (reduce (fn [acc src] (link-support acc eid src)) st2 refs)))

(defn empty-state
  "Construct an empty incremental provenance state."
  ([] (empty-state 0))
  ([basis]
   {:basis basis
    :obs {}
    :quotients {}
    :by-sig {}
    :weights {}
    :supports {}
    :dependents {}
    :views {}
    :view-deps {}}))

(defn index-db
  "Build an initial causal provenance graph from immutable database value `db`."
  [db]
  (let [obs-eids (d/eids-by db :discover/tier :observation)
        quot-eids (d/eids-by db :discover/tier :quotient)
        st0 (empty-state (d/basis-t db))
        st1 (reduce (fn [acc eid]
                      (if-let [ent (d/entity db eid)]
                        (index-observation acc eid ent)
                        acc))
                    st0
                    obs-eids)
        st2 (reduce (fn [acc eid]
                      (if-let [ent (d/entity db eid)]
                        (index-quotient acc eid ent)
                        acc))
                    st1
                    quot-eids)
        ;; Also index any generic :provenance/derived-from links outside :discover/tier
        gen-datoms (d/datoms db :aevt :provenance/derived-from)]
    (reduce (fn [acc dt]
              (link-support acc (idx/-e dt) (idx/-v dt)))
            st2
            gen-datoms)))

(defn register-view
  "Register a derived view in `state`.
   `view-spec` keys:
     :id         unique view identifier (keyword or string)
     :depends-on collection of entity IDs, `[run vocab sig]` keys, or other view IDs
     :compute    optional `(fn [db] value)` for recomputation on refresh
     :live-view  optional `datom.query.live` view kept synchronized with `db`
     :value      optional initial materialized value"
  [state view-spec]
  (let [vid (:id view-spec)
        deps (set (:depends-on view-spec))
        entry {:id vid
               :depends-on deps
               :compute (:compute view-spec)
               :live-view (:live-view view-spec)
               :value (:value view-spec)
               :status :valid
               :causes #{}}
        st1 (assoc-in state [:views vid] entry)]
    (reduce (fn [acc dep]
              (update acc :view-deps add-edge dep vid))
            st1
            deps)))

(defn unregister-view
  "Remove derived view `view-id` and its reverse dependency edges from `state`."
  [state view-id]
  (if-let [entry (get-in state [:views view-id])]
    (let [st1 (reduce (fn [acc dep] (update acc :view-deps remove-edge dep view-id))
                      state
                      (:depends-on entry))]
      (update st1 :views dissoc view-id))
    state))

(defn causal-dependents
  "Traverse the causal graph from `root-causes` (`{seed-id cause-info}`) in
   O(|affected-subgraph|). Returns `{:derived #{...} :views #{...} :causes {id #{root...}}}`."
  [state root-causes]
  (loop [queue (vec (keys root-causes))
         causes (reduce (fn [m [k c]] (assoc m k #{c})) {} root-causes)
         derived #{}
         views #{}]
    (if (empty? queue)
      {:derived derived :views views :causes causes}
      (let [node (first queue)
            rest-q (subvec queue 1)
            node-causes (get causes node #{})
            next-derived (get-in state [:dependents node] #{})
            next-views (get-in state [:view-deps node] #{})
            [q1 c1 d1]
            (reduce (fn [[q c d] target]
                      (let [prev (get c target #{})
                            merged (into prev node-causes)]
                        (if (= prev merged)
                          [q c d]
                          [(conj q target) (assoc c target merged) (conj d target)])))
                    [rest-q causes derived]
                    next-derived)
            [q2 c2 v2]
            (reduce (fn [[q c v] vid]
                      (let [prev (get c vid #{})
                            merged (into prev node-causes)]
                        (if (= prev merged)
                          [q c v]
                          [(conj q vid) (assoc c vid merged) (conj v vid)])))
                    [q1 c1 views]
                    next-views)]
        (recur q2 c2 d1 v2)))))

(defn- remove-obs-from-state [st eid]
  (let [old (get-in st [:obs eid])
        sk (when old [(:run old) (:vocab old) (:sig old)])
        st1 (-> st
                (update :obs dissoc eid)
                (assoc-in [:weights eid] 0))
        st2 (if sk
              (let [rem (disj (get-in st1 [:by-sig sk :obs] #{}) eid)]
                (assoc-in st1 [:by-sig sk :obs] rem))
              st1)
        deps (get-in st2 [:dependents eid] #{})]
    (reduce (fn [acc d-eid] (unlink-support acc d-eid eid)) st2 deps)))

(defn- remove-quot-from-state [st eid]
  (let [old (get-in st [:quotients eid])
        sk (when old [(:run old) (:vocab old) (:sig old)])
        st1 (update st :quotients dissoc eid)
        st2 (if sk
              (let [rem (disj (get-in st1 [:by-sig sk :quotients] #{}) eid)]
                (assoc-in st1 [:by-sig sk :quotients] rem))
              st1)
        srcs (get-in st2 [:supports eid] #{})]
    (reduce (fn [acc s-eid] (unlink-support acc eid s-eid)) st2 srcs)))

(defn- auto-invalidation-tx? [tx-datoms]
  (boolean
    (some (fn [d] (and (= :provenance/auto (idx/-a d))
                       (true? (idx/-v d))
                       (idx/assertion? d)))
          tx-datoms)))

(defn- build-quotient-invalidation-ops
  "Emit exact Datom transaction ops to invalidate `q-eid` given remaining
   support, retracted observation eids, and causal evidence."
  [db-after q-eid q-row retracted-srcs remaining-obs cause-set opts]
  (let [retract-empty? (true? (:retract-empty? opts))
        ent (d/entity db-after q-eid)]
    (if (nil? ent)
      []
      (if (and retract-empty? (empty? remaining-obs))
        [[:db/retractEntity q-eid]]
        (let [old-ans (:discover/answer ent)
              old-refs (let [r (:discover/derived-from ent)]
                         (cond (vector? r) (set r)
                               (int? r) #{r}
                               :else #{}))
              dead-ref-ops (mapv (fn [src] [:db/retract q-eid :discover/derived-from src])
                                 (filterv #(contains? old-refs %) retracted-srcs))
              base-ops (cond-> (into [] dead-ref-ops)
                         (some? old-ans)
                         (conj [:db/retract q-eid :discover/answer old-ans]))
              cause-str (pr-str (vec (sort-by pr-str cause-set)))]
          (into base-ops
                [[:db/add q-eid :discover/mode :fallback]
                 [:db/add q-eid :discover/status :invalidated]
                 [:db/add q-eid :discover/support (count remaining-obs)]
                 [:db/add q-eid :discover/counterexample cause-str]]))))))

(defn step
  "Pure O(Delta) DBSP provenance transition for one Datom transaction report
   `{:db-before :db-after :tx-datoms :tx}`.

   Detects:
     - Retracted or modified `:discover/tier :observation` facts
     - Newly asserted counterexample observations contradicting an `:exact`
       `:discover/tier :quotient` router entry for the same `[run vocab sig]`
     - Explicit `:discover/counterexample` assertions on observations
     - Generic `:provenance/derived-from` retractions

   Returns:
     {:state                next-provenance-state
      :tx                   tx-id
      :retracted-obs        #{obs-eid ...}
      :counterexamples      #{obs-eid ...}
      :invalidated-quotients #{quot-eid ...}
      :invalidated-views    #{view-id ...}
      :causes               {eid-or-view-id #{cause ...}}
      :tx-ops               [datom-tx-op ...]
      :visited              count-of-touched-datoms}"
  ([state report] (step state report {}))
  ([state report opts]
   (let [{:keys [db-after tx-datoms tx]} report
         auto? (auto-invalidation-tx? tx-datoms)
         touched-eids (reduce (fn [s d] (conj s (idx/-e d))) #{} tx-datoms)
         ;; Classify deltas on existing/new observations & quotients in O(Delta)
         retracted-obs-attrs #{:discover/tier :discover/answer :discover/sig :discover/input}
         retracted-obs
         (reduce (fn [s d]
                   (let [e (idx/-e d) a (idx/-a d)]
                     (if (and (contains? (:obs state) e)
                              (or (and (idx/retraction? d) (contains? retracted-obs-attrs a))
                                  (and (idx/assertion? d) (= a :discover/counterexample))))
                       (conj s e)
                       s)))
                 #{}
                 tx-datoms)
         ;; Track newly added/updated observations and quotients from db-after
         obs-before (:obs state)
         ;; Compute updated state for touched entities
         [st1 added-obs]
         (reduce (fn [[acc new-obs] e]
                   (let [ent (d/entity db-after e)
                         tier (:discover/tier ent)
                         was-obs? (contains? obs-before e)
                         was-quot? (contains? (:quotients acc) e)]
                     (cond
                       (= tier :observation)
                       (let [acc0 (if was-obs? (remove-obs-from-state acc e) acc)
                             acc1 (index-observation acc0 e ent)]
                         [acc1 (if (or (not was-obs?)
                                       (not= (:discover/answer ent) (get-in obs-before [e :answer]))
                                       (some? (:discover/counterexample ent)))
                                 (conj new-obs e)
                                 new-obs)])

                       (= tier :quotient)
                       (let [acc0 (if was-quot? (remove-quot-from-state acc e) acc)]
                         [(index-quotient acc0 e ent) new-obs])

                       was-obs?
                       [(remove-obs-from-state acc e) new-obs]

                       was-quot?
                       [(remove-quot-from-state acc e) new-obs]

                       :else
                       [acc new-obs])))
                 [state #{}]
                 touched-eids)
         ;; Update generic :provenance/derived-from edges
         st2 (reduce (fn [acc d]
                       (if (= :provenance/derived-from (idx/-a d))
                         (if (idx/assertion? d)
                           (link-support acc (idx/-e d) (idx/-v d))
                           (unlink-support acc (idx/-e d) (idx/-v d)))
                         acc))
                     st1
                     tx-datoms)]
     (if auto?
       ;; Our own remediation commit: update indexed state & live views without re-emitting ops
       (let [st-auto (assoc st2 :basis tx)]
         {:state st-auto
          :tx tx
          :retracted-obs #{}
          :counterexamples #{}
          :invalidated-quotients #{}
          :invalidated-views #{}
          :causes {}
          :tx-ops []
          :visited (count tx-datoms)})
       (let [;; Detect counterexample observations contradicting existing :quotient entries
             counterexamples
             (reduce (fn [cs obs-eid]
                       (let [o (get-in st2 [:obs obs-eid])
                             sk (when o [(:run o) (:vocab o) (:sig o)])
                             q-eids (when sk (get-in st2 [:by-sig sk :quotients] #{}))
                             contradicts?
                             (or (some? (:counterexample o))
                                 (some (fn [q-eid]
                                         (let [q (get-in st2 [:quotients q-eid])]
                                           (and q
                                                (= :exact (:mode q))
                                                (some? (:answer q))
                                                (not= (:answer q) (:answer o)))))
                                       q-eids))]
                         (if contradicts? (conj cs obs-eid) cs)))
                     #{}
                     added-obs)
             ;; Build root cause map over BEFORE-state dependency graph + signature index
             ;; Seed both obs-eids and affected [run vocab sig] keys
             root-causes
             (as-> {} m
               (reduce (fn [acc e]
                         (let [old (get obs-before e)
                               sk (when old [(:run old) (:vocab old) (:sig old)])
                               cause {:kind :retracted-observation :eid e :sig (:sig old) :answer (:answer old)}]
                           (cond-> (assoc acc e cause)
                             sk (assoc sk cause))))
                       m
                       retracted-obs)
               (reduce (fn [acc e]
                         (let [o (get-in st2 [:obs e])
                               sk (when o [(:run o) (:vocab o) (:sig o)])
                               cause {:kind :counterexample :eid e :sig (:sig o) :input (:input o) :answer (:answer o)}]
                           (cond-> (assoc acc e cause)
                             sk (assoc sk cause))))
                       m
                       counterexamples)
               ;; Also link any quotient sharing the same [run vocab sig] as a retracted/counterexample obs
               (reduce (fn [acc k]
                         (if (vector? k)
                           (let [c (get acc k)
                                 qs (into (get-in state [:by-sig k :quotients] #{})
                                          (get-in st2 [:by-sig k :quotients] #{}))]
                             (reduce (fn [a2 q-eid] (assoc a2 q-eid c)) acc qs))
                           acc))
                       m
                       (keys m)))
             ;; Propagate causally across BEFORE dependency edges (which still hold dead obs -> quotient links)
             ;; merged with current view-deps
             prop-state (assoc st2
                               :dependents (merge-with into (:dependents state) (:dependents st2))
                               :view-deps (merge-with into (:view-deps state) (:view-deps st2)))
             prop (causal-dependents prop-state root-causes)
             direct-quot-seeds (set (filter #(contains? (:quotients st2) %) (keys root-causes)))
             inv-quotients (into direct-quot-seeds
                                 (filter #(contains? (:quotients st2) %) (:derived prop)))
             ;; Propagate from invalidated quotients into any views depending on those quotients
             prop2 (if (seq inv-quotients)
                     (let [q-roots (reduce (fn [m q-eid]
                                             (assoc m q-eid
                                                    (or (first (get-in prop [:causes q-eid]))
                                                        (get root-causes q-eid)
                                                        {:kind :quotient-invalidated :eid q-eid})))
                                           root-causes
                                           inv-quotients)]
                       (causal-dependents prop-state q-roots))
                     prop)
             inv-views (:views prop2)
             all-causes (:causes prop2)
             ;; Build remediation Datom tx-ops for each invalidated :quotient entry
             raw-ops
             (reduce (fn [ops q-eid]
                       (let [q-row (get-in st2 [:quotients q-eid])
                             sk (when q-row [(:run q-row) (:vocab q-row) (:sig q-row)])
                             rem-obs (if sk (get-in st2 [:by-sig sk :obs] #{}) #{})
                             cset (get all-causes q-eid #{})]
                         (into ops (build-quotient-invalidation-ops
                                     db-after q-eid q-row retracted-obs rem-obs cset opts))))
                     []
                     (sort inv-quotients))
             tx-ops (if (seq raw-ops)
                      (conj raw-ops {:db/id :db/current-tx
                                     :provenance/auto true
                                     :provenance/cause (pr-str {:retracted (sort retracted-obs)
                                                                :counterexamples (sort counterexamples)
                                                                :invalidated (sort inv-quotients)})})
                      [])
             ;; Mark affected views as :invalidated with exact root causes; advance attached live-views
             st3 (reduce (fn [acc vid]
                           (let [v (get-in acc [:views vid])
                                 lv (:live-view v)
                                 lv2 (if lv (live/advance lv report) nil)]
                             (assoc-in acc [:views vid]
                                       (cond-> (assoc v
                                                      :status :invalidated
                                                      :causes (get all-causes vid #{}))
                                         lv2 (assoc :live-view lv2)))))
                         (assoc st2 :basis tx)
                         inv-views)
             ;; Also advance unaffected live-views so their basis stays synchronized
             st4 (reduce (fn [acc [vid v]]
                           (if (and (:live-view v) (not (contains? inv-views vid)))
                             (assoc-in acc [:views vid :live-view] (live/advance (:live-view v) report))
                             acc))
                         st3
                         (:views st3))]
         {:state st4
          :tx tx
          :retracted-obs retracted-obs
          :counterexamples counterexamples
          :invalidated-quotients inv-quotients
          :invalidated-views inv-views
          :causes all-causes
          :tx-ops tx-ops
          :visited (count tx-datoms)})))))

(defn refresh-views
  "Recompute invalidated derived views against current `db` (typically after
   applying `:tx-ops`), syncing any attached `datom.query.live` views and
   resetting `:status` to `:valid`."
  [state db]
  (reduce (fn [acc [vid v]]
            (let [lv (when (:live-view v) (live/catch-up (:live-view v) db))]
              (if (= :invalidated (:status v))
                (let [next-val (cond
                                 (:compute v) ((:compute v) db)
                                 lv (:rows lv)
                                 :else (:value v))]
                  (assoc-in acc [:views vid]
                            (cond-> (assoc v :value next-val :status :valid :causes #{})
                              lv (assoc :live-view lv))))
                (if lv
                  (assoc-in acc [:views vid :live-view] lv)
                  acc))))
          state
          (:views state)))

;; ── Live Datom drivers ──────────────────────────────────────────────────────

(defn apply-step!
  "Commit `tx-data` to `conn`, advance `state-atom` via `step`, and if any
   dependent `:quotient` router entries were invalidated, commit their
   remediation `:tx-ops` and optionally refresh derived views (`:refresh? true`).
   Returns `{:report :invalidation-report :provenance}`."
  ([conn state-atom tx-data] (apply-step! conn state-atom tx-data {}))
  ([conn state-atom tx-data opts]
   (let [report (d/transact! conn tx-data)
         res (step @state-atom report opts)
         _ (reset! state-atom (:state res))
         inv-report (when (seq (:tx-ops res))
                      (let [r2 (d/transact! conn (:tx-ops res))
                            s2 (:state (step @state-atom r2 opts))]
                        (reset! state-atom s2)
                        r2))
         _ (when (:refresh? opts)
             (swap! state-atom refresh-views (d/db conn)))]
     {:report report
      :invalidation-report inv-report
      :provenance res})))

(defn retract-observation!
  "Retract observation entity `obs-eid` from `conn` and automatically
   invalidate all causally dependent `:quotient` router entries and derived views."
  ([conn state-atom obs-eid] (retract-observation! conn state-atom obs-eid {}))
  ([conn state-atom obs-eid opts]
   (apply-step! conn state-atom [[:db/retractEntity obs-eid]] opts)))

(defn assert-counterexample!
  "Assert a counterexample `:discover/tier :observation` for `[run vocab sig]`
   and automatically invalidate dependent `:quotient` router entries and views."
  ([conn state-atom {:keys [run vocab sig input answer note]}]
   (assert-counterexample! conn state-atom {:run run :vocab vocab :sig sig :input input :answer answer :note note} {}))
  ([conn state-atom {:keys [run vocab sig input answer note]} opts]
   (let [row (cond-> {:db/id -1
                      :discover/run run
                      :discover/tier :observation
                      :discover/kind :counterexample
                      :discover/vocab vocab
                      :discover/sig sig
                      :discover/input (if (string? input) input (pr-str input))
                      :discover/answer (if (string? answer) answer (pr-str answer))}
               note (assoc :discover/counterexample (if (string? note) note (pr-str note))))]
     (apply-step! conn state-atom [row] opts))))

(defn attach!
  "Attach a live DBSP causal provenance maintainer to `conn`.
   Automatically listens for Datom commits touching discovery/provenance
   attributes and propagates counterexample retractions to dependent `:quotient`
   router entries and derived views.

   Opts:
     :retract-empty? bool — retract `:quotient` entity when support drops to 0
     :refresh?       bool — recompute invalidated derived views after remediation
     :on-invalidate  (fn [prov-res inv-report]) — callback on causal invalidation

   Returns handle `{:pid :state :register-view! :unregister-view! :views :sync! :stop!}`."
  ([conn] (attach! conn {}))
  ([conn opts]
   (let [st (atom (index-db (d/db conn)))
         on-inv (:on-invalidate opts)
         watch-attrs #{:discover/tier :discover/answer :discover/sig
                       :discover/input :discover/counterexample
                       :discover/derived-from :provenance/derived-from}
         caller (ec.system.process/self)
         ready-ref (ec.system.process/make-ref)
         pid (spawn
               (fn []
                 (d/listen! conn {:attrs watch-attrs})
                 (ec.system.process/send caller [:provenance/ready ready-ref])
                 (try
                   (loop []
                     (let [action
                           (receive
                             :stop :stop
                             [:sync from r]
                             (do (ec.system.process/send from [:provenance/synced r])
                                 :continue)
                             [:datom/tx tx tx-datoms]
                             (do
                               (when (and (> tx (:basis @st))
                                          (not (auto-invalidation-tx? tx-datoms)))
                                 (let [db-after (d/as-of (d/db conn) tx)
                                       db-before (d/as-of db-after (:basis @st))
                                       report {:db-before db-before :db-after db-after
                                               :tx tx :tx-datoms tx-datoms}
                                       res (step @st report opts)]
                                   (reset! st (:state res))
                                   (let [inv-rep (when (seq (:tx-ops res))
                                                   (let [r2 (d/transact! conn (:tx-ops res))]
                                                     (swap! st (fn [s] (:state (step s r2 opts))))
                                                     r2))]
                                     (when (:refresh? opts)
                                       (swap! st refresh-views (d/db conn)))
                                     (when (and on-inv
                                                (or (seq (:invalidated-quotients res))
                                                    (seq (:invalidated-views res))))
                                       (on-inv res inv-rep)))))
                               :continue)
                             _ :continue)]
                       (when (= action :continue)
                         (recur))))
                   (finally (d/unlisten! conn)))))]
     (receive
       [:provenance/ready got] :when (= got ready-ref) nil
       (after 5000 (throw (ex-info "Provenance listener failed to start" {:reason :timeout}))))
     {:pid pid
      :state st
      :register-view! (fn [spec] (swap! st register-view spec))
      :unregister-view! (fn [vid] (swap! st unregister-view vid))
      :views (fn [] (:views @st))
      :sync! (fn []
               (let [r (ec.system.process/make-ref)]
                 (ec.system.process/send pid [:sync (ec.system.process/self) r])
                 (receive
                   [:provenance/synced got] :when (= got r) @st
                   (after 5000 (throw (ex-info "Provenance sync timed out" {:reason :timeout}))))))
      :stop! (fn [] (ec.system.process/send pid :stop) :ok)})))
