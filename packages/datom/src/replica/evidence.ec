(ns datom.replica.evidence
  "Distributed trace-vs-spec safety validator and self-invalidating Datom
   evidence ledger (Milestone 18).

   1. `validate-trace` independently checks recorded execution traces against
      six core Datom Next invariants:
        - Monotonic fenced lease epochs (`:fence-monotonicity`)
        - Raft Election Safety (`:raft-election-safety`)
        - Raft State Machine Safety (`:raft-state-machine-safety`)
        - DBSP incremental/oracle agreement (`:dbsp-oracle-equivalence`)
        - Escrow conservation law (`:escrow-conservation`)
        - Zero disclosure after revocation (`:disclosure-after-revocation`)
   2. Self-invalidating evidence ledger stores proofs, tests, and qualification
      artifacts as Datom entities with causal `:evidence/depends-on` edges so
      changing a module, schema, or policy marks ONLY affected evidence `:stale`."
  (:require [datom :as d]))

;; ── 1. Distributed trace-vs-spec safety validator ───────────────────────────

(defn validate-trace
  "Validate a sequence of recorded distributed events against the six Datom Next
   safety invariants. Supported event shapes:
     {:kind :fenced-write :resource r :epoch e :owner o}
     {:kind :raft-leader  :term t :node n}
     {:kind :raft-commit  :node n :index i :cmd-id id}
     {:kind :dbsp-step    :view v :incremental rows1 :oracle rows2}
     {:kind :escrow-audit :pool p :issued I :unspent U :in-transit T :consumed C}
     {:kind :grant-revoke :scope s :at t}
     {:kind :disclosure   :scope s :at t}

   Returns `{:ok? bool :checked-events n :violations [...] :summary {...}}`."
  [events]
  (let [res
        (reduce
          (fn [st ev]
            (let [k (:kind ev)
                  st1 (update st :checked inc)]
              (case k
                :fenced-write
                (let [r (:resource ev) e (:epoch ev)
                      prev (get-in st1 [:max-epoch r] 0)]
                  (if (< e prev)
                    (update st1 :violations conj
                            {:law :fence-monotonicity :resource r :epoch e :prev-max prev :event ev})
                    (assoc-in st1 [:max-epoch r] e)))

                :raft-leader
                (let [t (:term ev) n (:node ev)
                      prev (get-in st1 [:leaders t])]
                  (if (and prev (not= prev n))
                    (update st1 :violations conj
                            {:law :raft-election-safety :term t :leader-a prev :leader-b n :event ev})
                    (assoc-in st1 [:leaders t] n)))

                :raft-commit
                (let [i (:index ev) cid (:cmd-id ev)
                      prev (get-in st1 [:commits i])]
                  (if (and prev (not= prev cid))
                    (update st1 :violations conj
                            {:law :raft-state-machine-safety :index i :cmd-a prev :cmd-b cid :event ev})
                    (assoc-in st1 [:commits i] cid)))

                :dbsp-step
                (if (= (:incremental ev) (:oracle ev))
                  st1
                  (update st1 :violations conj
                          {:law :dbsp-oracle-equivalence :view (:view ev)
                           :incremental (:incremental ev) :oracle (:oracle ev)}))

                :escrow-audit
                (let [{:keys [issued unspent in-transit consumed]} ev
                      ok? (and (>= unspent 0) (>= in-transit 0) (>= consumed 0)
                               (= (+ unspent in-transit consumed) issued))]
                  (if ok?
                    st1
                    (update st1 :violations conj
                            {:law :escrow-conservation :pool (:pool ev)
                             :issued issued :sum (+ unspent in-transit consumed) :event ev})))

                :grant-revoke
                (let [s (:scope ev) at (:at ev)
                      prev (get-in st1 [:revoked s])]
                  (assoc-in st1 [:revoked s] (if prev (min prev at) at)))

                :disclosure
                (let [s (:scope ev) at (:at ev)
                      rev-at (get-in st1 [:revoked s])]
                  (if (and (some? rev-at) (>= at rev-at))
                    (update st1 :violations conj
                            {:law :disclosure-after-revocation :scope s :revoked-at rev-at :disclosed-at at})
                    st1))

                st1)))
          {:checked 0 :max-epoch {} :leaders {} :commits {} :revoked {} :violations []}
          events)]
    {:ok? (empty? (:violations res))
     :checked-events (:checked res)
     :violations (:violations res)
     :summary {:fenced-resources (count (:max-epoch res))
               :raft-terms-seen (count (:leaders res))
               :raft-commits-checked (count (:commits res))
               :revoked-scopes (count (:revoked res))}}))

;; ── 2. Self-invalidating Datom evidence ledger ──────────────────────────────

(def schema
  "Schema for the self-invalidating Datom verification evidence ledger."
  [{:db/ident :evidence/id         :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :evidence/kind       :db/valueType :db.type/keyword :db/index true}
   {:db/ident :evidence/status     :db/valueType :db.type/keyword :db/index true}
   {:db/ident :evidence/depends-on :db/valueType :db.type/string  :db/cardinality :db.cardinality/many :db/index true}
   {:db/ident :evidence/revision   :db/valueType :db.type/string}
   {:db/ident :evidence/summary    :db/valueType :db.type/string}
   {:db/ident :evidence/stale-cause :db/valueType :db.type/string}
   {:db/ident :evidence/at         :db/valueType :db.type/long}])

(defn record-artifact!
  "Record or refresh a verified evidence artifact (`id`, `:kind`, `:depends-on`
   set/vec of target module/schema/policy/artifact IDs, `:revision`, `:summary`)
   as `:valid` in `conn`."
  [conn artifact]
  (let [{:keys [id kind depends-on revision summary at]} artifact
        deps (vec (distinct (or depends-on [])))
        db0 (d/db conn)
        existing (first (d/eids-by db0 :evidence/id id))
        old-cause (when existing (:evidence/stale-cause (d/pull db0 [:evidence/stale-cause] existing)))
        ent {:db/id (or existing -1)
             :evidence/id id
             :evidence/kind (or kind :test)
             :evidence/status :valid
             :evidence/revision (or revision "dev")
             :evidence/summary (or summary "")
             :evidence/at (or at (ec.core.time/unix-now :millisecond))}
        tx (cond-> [(if (seq deps) (assoc ent :evidence/depends-on deps) ent)]
             (and existing old-cause) (conj [:db/retract existing :evidence/stale-cause old-cause]))]
    (d/transact! conn tx)
    id))

(defn- direct-dependents [db target]
  (let [eids (d/eids-by db :evidence/depends-on target)]
    (mapv (fn [eid]
            (let [m (d/pull db [:db/id :evidence/id :evidence/status] eid)]
              {:eid (:db/id m) :id (:evidence/id m) :status (:evidence/status m)}))
          eids)))

(defn record-change!
  "Notify the evidence ledger that `target` (e.g. a module, schema, policy, or
   upstream evidence ID) changed at `new-revision`. Propagates transitively in
   O(|affected-subgraph|) to mark ONLY dependent artifacts `:stale` with exact
   causal attribution."
  [conn target new-revision]
  (let [db0 (d/db conn)
        ;; BFS over reverse dependency edges (:evidence/depends-on)
        affected
        (loop [queue [target]
               visited #{target}
               found {}]
          (if (empty? queue)
            found
            (let [cur (first queue)
                  rest-q (subvec queue 1)
                  deps (direct-dependents db0 cur)
                  [next-q next-v next-f]
                  (reduce (fn [[q v f] d]
                            (let [id (:id d)]
                              (if (contains? v id)
                                [q v f]
                                [(conj q id)
                                 (conj v id)
                                 (assoc f id (assoc d :via cur))])))
                          [rest-q visited found]
                          deps)]
              (recur next-q next-v next-f))))
        cause-str (str "changed:" target "@" new-revision)
        tx (mapv (fn [[_ {:keys [eid via]}]]
                   {:db/id eid
                    :evidence/status :stale
                    :evidence/stale-cause (if (= via target)
                                            cause-str
                                            (str cause-str " (via " via ")"))})
                 affected)]
    (when (seq tx)
      (d/transact! conn tx))
    {:target target
     :revision new-revision
     :invalidated (vec (sort (keys affected)))}))

(defn ledger-status
  "Return `{:valid [...] :stale [...]}` summary maps from `db`."
  [db]
  (let [eids (mapv first (d/q '[:find ?e :where [?e :evidence/id _]] db))
        items (mapv (fn [eid]
                      (let [m (d/pull db [:evidence/id :evidence/kind :evidence/status
                                          :evidence/revision :evidence/stale-cause] eid)]
                        {:id (:evidence/id m)
                         :kind (:evidence/kind m)
                         :status (:evidence/status m)
                         :revision (:evidence/revision m)
                         :stale-cause (:evidence/stale-cause m)}))
                    eids)]
    {:valid (vec (sort-by :id (filter #(= :valid (:status %)) items)))
     :stale (vec (sort-by :id (filter #(= :stale (:status %)) items)))}))
