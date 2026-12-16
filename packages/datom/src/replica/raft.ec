(ns datom.replica.raft
  "Pure-core + durable Raft replicated ordered log for Datom Next.

   Separates pure deterministic consensus transitions (testable across arbitrary
   fault schedules under `ec.system.concurrent.simulation/run-world`) from thin
   durable Datom persistence (`save-state!`, `load-state`, `apply-committed!`).

   Enforces Raft safety invariants:
     - Election Safety: at most one leader per term (strict majority > N/2).
     - Log Matching: identical [index, term] implies identical prefix.
     - Leader Completeness & Section 5.4.2 commit rule: leaders advance
       `:commit-index` only on entries from their own current term replicated
       to a strict majority.
     - State Machine Safety: every node applies the exact same command sequence
       and rejects stale-leader proposals."
  (:require [datom :as d]
            [datom.conn :as conn]
            [datom.lease :as lease]
            [datom.store :as store]))

(def schema
  "Schema for persisting Raft node durable metadata and committed ordered log
   entries inside a Datom store."
  (into (vec lease/schema)
        [{:db/ident :raft/node-id      :db/valueType :db.type/string :db/unique :db.unique/identity}
         {:db/ident :raft/term         :db/valueType :db.type/long}
         {:db/ident :raft/voted-for    :db/valueType :db.type/string}
         {:db/ident :raft/commit-index :db/valueType :db.type/long}
         {:db/ident :raft/last-applied :db/valueType :db.type/long}
         {:db/ident :raft/snapshot-idx :db/valueType :db.type/long}
         {:db/ident :raft/snapshot-trm :db/valueType :db.type/long}
         {:db/ident :raft/log-edn      :db/valueType :db.type/string}
         {:db/ident :raft/entry-index  :db/valueType :db.type/long   :db/unique :db.unique/identity}
         {:db/ident :raft/entry-term   :db/valueType :db.type/long}
         {:db/ident :raft/entry-cmd-id :db/valueType :db.type/string :db/index true}
         {:db/ident :raft/entry-edn    :db/valueType :db.type/string}]))

;; ── Pure Raft state machine ─────────────────────────────────────────────────

(defn quorum-size
  "Strict majority quorum size for `n` cluster members."
  [n]
  (inc (quot n 2)))

(defn init-node
  "Create a pure initial Raft follower state for `id` in cluster `members`."
  [id members]
  (let [ms (vec (sort-by pr-str (distinct members)))]
    (when-not (some #{id} ms)
      (throw (ex-info "Node id must belong to members" {:id id :members ms})))
    {:id id
     :members ms
     :peers (vec (remove #{id} ms))
     :role :follower
     :term 0
     :voted-for nil
     :leader-id nil
     :log []               ;; [{:index 1 :term t :cmd-id ... :entry ...} ...]
     :snapshot-index 0
     :snapshot-term 0
     :commit-index 0
     :last-applied 0
     :votes #{}
     :next-index {}
     :match-index {}}))

(defn last-log-index [st]
  (if (seq (:log st))
    (:index (peek (:log st)))
    (:snapshot-index st)))

(defn last-log-term [st]
  (if (seq (:log st))
    (:term (peek (:log st)))
    (:snapshot-term st)))

(defn term-at
  "Return the term at log `index`, or nil if not present (or compacted)."
  [st index]
  (cond
    (= index 0) 0
    (= index (:snapshot-index st)) (:snapshot-term st)
    (< index (:snapshot-index st)) nil
    :else
    (let [offset (- index (:snapshot-index st) 1)]
      (when (and (>= offset 0) (< offset (count (:log st))))
        (:term (nth (:log st) offset))))))

(defn entry-at [st index]
  (let [offset (- index (:snapshot-index st) 1)]
    (when (and (>= offset 0) (< offset (count (:log st))))
      (nth (:log st) offset))))

(defn entries-from [st from-index]
  (let [start (max 0 (- from-index (:snapshot-index st) 1))]
    (if (>= start (count (:log st)))
      []
      (subvec (:log st) start))))

(defn- step-down [st new-term leader-id]
  (assoc st
         :role :follower
         :term new-term
         :voted-for nil
         :leader-id leader-id
         :votes #{}))

(defn- log-up-to-date? [st cand-last-term cand-last-index]
  (let [my-term (last-log-term st)
        my-idx (last-log-index st)]
    (or (> cand-last-term my-term)
        (and (= cand-last-term my-term) (>= cand-last-index my-idx)))))

(defn- make-append-msg [st peer]
  (let [ni (max (inc (:snapshot-index st)) (get (:next-index st) peer (inc (last-log-index st))))
        prev-idx (dec ni)
        prev-term (or (term-at st prev-idx) 0)
        ents (entries-from st ni)]
    {:to peer
     :msg {:type :append-entries
           :term (:term st)
           :leader-id (:id st)
           :prev-index prev-idx
           :prev-term prev-term
           :entries ents
           :leader-commit (:commit-index st)}}))

(defn- broadcast-append [st]
  (mapv #(make-append-msg st %) (:peers st)))

(defn start-election
  "Transition follower/candidate `st` into a new election term and emit
   `:request-vote` RPCs to all peers. Handles single-node cluster immediately."
  [st]
  (let [new-term (inc (:term st))
        st1 (assoc st
                   :role :candidate
                   :term new-term
                   :voted-for (:id st)
                   :leader-id nil
                   :votes #{(:id st)})
        q (quorum-size (count (:members st1)))]
    (if (>= (count (:votes st1)) q)
      (let [next-i (inc (last-log-index st1))
            leader (assoc st1
                          :role :leader
                          :leader-id (:id st1)
                          :next-index (zipmap (:peers st1) (repeat next-i))
                          :match-index (zipmap (:peers st1) (repeat 0)))]
        {:state leader :emit (broadcast-append leader)})
      {:state st1
       :emit (mapv (fn [peer]
                     {:to peer
                      :msg {:type :request-vote
                            :term new-term
                            :candidate-id (:id st1)
                            :last-log-index (last-log-index st1)
                            :last-log-term (last-log-term st1)}})
                   (:peers st1))})))

(defn heartbeat
  "If `st` is `:leader`, broadcast `:append-entries` heartbeats/catch-ups."
  [st]
  (if (= :leader (:role st))
    {:state st :emit (broadcast-append st)}
    {:state st :emit []}))

(defn propose
  "Propose a new ordered command `{:cmd-id :entry}` on `st`.
   - If `st` is `:leader`, appends (idempotently by `:cmd-id`) and broadcasts.
   - Otherwise fails closed with `{:refused :not-leader :leader-hint ...}`."
  [st cmd-id entry]
  (if (not= :leader (:role st))
    {:state st
     :emit []
     :refused :not-leader
     :leader-hint (:leader-id st)}
    (if-let [existing (first (filter #(= cmd-id (:cmd-id %)) (:log st)))]
      {:state st :emit (broadcast-append st) :entry existing :duplicate? true}
      (let [idx (inc (last-log-index st))
            rec {:index idx :term (:term st) :cmd-id cmd-id :entry entry}
            st1 (update st :log conj rec)
            q (quorum-size (count (:members st1)))
            st2 (if (= 1 q) (assoc st1 :commit-index idx) st1)]
        {:state st2
         :emit (broadcast-append st2)
         :entry rec
         :duplicate? false}))))

(defn- advance-commit-index [st]
  (let [n (count (:members st))
        q (quorum-size n)
        my-term (:term st)
        last-i (last-log-index st)]
    (loop [i last-i]
      (if (<= i (:commit-index st))
        st
        (if (= (term-at st i) my-term)
          (let [replicated (inc (count (filter #(>= (get (:match-index st) % 0) i) (:peers st))))]
            (if (>= replicated q)
              (assoc st :commit-index i)
              (recur (dec i))))
          (recur (dec i)))))))

(defn step
  "Pure Raft RPC handler for `:request-vote`, `:vote-reply`, `:append-entries`,
   and `:append-reply`. Returns `{:state next-st :emit [{:to peer :msg ...} ...]}`."
  [st msg]
  (let [mtype (:type msg)
        mterm (:term msg)]
    (case mtype
      :request-vote
      (let [st1 (if (> mterm (:term st)) (step-down st mterm nil) st)
            cand (:candidate-id msg)
            grant? (and (= mterm (:term st1))
                        (or (nil? (:voted-for st1)) (= cand (:voted-for st1)))
                        (log-up-to-date? st1 (:last-log-term msg) (:last-log-index msg)))
            st2 (if grant? (assoc st1 :voted-for cand) st1)]
        {:state st2
         :emit [{:to cand
                 :msg {:type :vote-reply
                       :from (:id st2)
                       :term (:term st2)
                       :granted? (boolean grant?)}}]})

      :vote-reply
      (cond
        (> mterm (:term st))
        {:state (step-down st mterm nil) :emit []}

        (and (= :candidate (:role st)) (= mterm (:term st)) (:granted? msg))
        (let [st1 (update st :votes conj (:from msg))
              q (quorum-size (count (:members st1)))]
          (if (>= (count (:votes st1)) q)
            (let [next-i (inc (last-log-index st1))
                  leader (assoc st1
                                :role :leader
                                :leader-id (:id st1)
                                :next-index (zipmap (:peers st1) (repeat next-i))
                                :match-index (zipmap (:peers st1) (repeat 0)))]
              {:state leader :emit (broadcast-append leader)})
            {:state st1 :emit []}))

        :else {:state st :emit []})

      :append-entries
      (let [leader (:leader-id msg)]
        (if (< mterm (:term st))
          {:state st
           :emit [{:to leader
                   :msg {:type :append-reply
                         :from (:id st)
                         :term (:term st)
                         :success? false
                         :match-index 0}}]}
          (let [st1 (if (or (> mterm (:term st)) (not= :follower (:role st)))
                      (step-down st mterm leader)
                      (assoc st :leader-id leader))
                prev-idx (:prev-index msg)
                prev-term (:prev-term msg)
                local-prev-term (term-at st1 prev-idx)
                match? (and (some? local-prev-term) (= local-prev-term prev-term))]
            (if-not match?
              {:state st1
               :emit [{:to leader
                       :msg {:type :append-reply
                             :from (:id st1)
                             :term (:term st1)
                             :success? false
                             :match-index (:snapshot-index st1)}}]}
              (let [;; Merge incoming entries preserving matching suffix and truncating conflicts
                    base-log (:log st1)
                    snap-i (:snapshot-index st1)
                    merged-log
                    (reduce
                      (fn [lg ent]
                        (let [ei (:index ent)
                              off (- ei snap-i 1)]
                          (cond
                            (< off 0) lg
                            (< off (count lg))
                            (if (= (:term (nth lg off)) (:term ent))
                              lg
                              (conj (subvec lg 0 off) ent))
                            (= off (count lg))
                            (conj lg ent)
                            :else lg)))
                      base-log
                      (:entries msg))
                    st2 (assoc st1 :log merged-log)
                    last-new (last-log-index st2)
                    next-commit (if (> (:leader-commit msg) (:commit-index st2))
                                  (min (:leader-commit msg) last-new)
                                  (:commit-index st2))
                    st3 (assoc st2 :commit-index next-commit)]
                {:state st3
                 :emit [{:to leader
                         :msg {:type :append-reply
                               :from (:id st3)
                               :term (:term st3)
                               :success? true
                               :match-index last-new}}]})))))

      :append-reply
      (cond
        (> mterm (:term st))
        {:state (step-down st mterm nil) :emit []}

        (and (= :leader (:role st)) (= mterm (:term st)))
        (let [peer (:from msg)]
          (if (:success? msg)
            (let [mi (max (get (:match-index st) peer 0) (:match-index msg))
                  st1 (-> st
                          (assoc-in [:match-index peer] mi)
                          (assoc-in [:next-index peer] (inc mi))
                          advance-commit-index)
                  emits (if (> (:commit-index st1) (:commit-index st))
                          (broadcast-append st1)
                          [])]
              {:state st1 :emit emits})
            (let [cur-ni (get (:next-index st) peer (inc (last-log-index st)))
                  dec-ni (max (inc (:snapshot-index st)) (dec cur-ni))
                  st1 (assoc-in st [:next-index peer] dec-ni)]
              {:state st1 :emit [(make-append-msg st1 peer)]})))

        :else {:state st :emit []})

      {:state st :emit []})))

(defn committed-entries
  "Return all committed entries strictly after `:last-applied` in order."
  [st]
  (let [lo (inc (:last-applied st))
        hi (:commit-index st)]
    (if (> lo hi)
      []
      (vec (keep #(entry-at st %) (range lo (inc hi)))))))

(defn compact-log
  "Compact applied log prefix up to `through-index` (must be <= `:commit-index`),
   retaining bounded log memory while preserving snapshot index & term."
  [st through-index]
  (let [cap (min through-index (:commit-index st))]
    (if (<= cap (:snapshot-index st))
      st
      (let [trm (term-at st cap)
            kept (entries-from st (inc cap))]
        (assoc st :snapshot-index cap :snapshot-term trm :log kept)))))

;; ── Durable Datom persistence & lease bridge ────────────────────────────────

(defn save-state!
  "Persist Raft node durable metadata (`term`, `voted-for`, `commit-index`,
   `last-applied`, snapshot boundary, and log) into Datom connection `conn`
   with an explicit durability sync when backed by a durable store."
  [conn st]
  (let [nid (name (:id st))
        tx [{:db/id -1
             :raft/node-id nid
             :raft/term (:term st)
             :raft/voted-for (if (:voted-for st) (name (:voted-for st)) "")
             :raft/commit-index (:commit-index st)
             :raft/last-applied (:last-applied st)
             :raft/snapshot-idx (:snapshot-index st)
             :raft/snapshot-trm (:snapshot-term st)
             :raft/log-edn (pr-str (:log st))}]]
    (conn/serialized! conn
      (fn []
        (let [res (d/transact! conn tx)]
          (when (store/durable? (:store conn))
            (store/sync! (:store conn)))
          res)))))

(defn load-state
  "Reload durable Raft state for `id` (in `members`) from Datom `db`, or return
   fresh `init-node` if none persisted yet."
  [db id members]
  (let [base (init-node id members)
        nid (name id)]
    (if-let [eid (first (d/eids-by db :raft/node-id nid))]
      (let [m (d/pull db [:raft/term :raft/voted-for :raft/commit-index
                          :raft/last-applied :raft/snapshot-idx
                          :raft/snapshot-trm :raft/log-edn] eid)
            vf (:raft/voted-for m)]
        (assoc base
               :term (or (:raft/term m) 0)
               :voted-for (when (and (string? vf) (pos? (count vf))) (keyword vf))
               :commit-index (or (:raft/commit-index m) 0)
               :last-applied (or (:raft/last-applied m) 0)
               :snapshot-index (or (:raft/snapshot-idx m) 0)
               :snapshot-term (or (:raft/snapshot-trm m) 0)
               :log (if (string? (:raft/log-edn m)) (read-string (:raft/log-edn m)) [])))
      base)))

(defn apply-committed!
  "Apply all unapplied committed Raft entries into Datom connection `conn` using
   `apply-fn` `(fn [db entry] tx-data-vec)`, recording each applied log entry
   idempotently by `:raft/entry-index` and returning updated Raft state."
  [conn st apply-fn]
  (let [pending (committed-entries st)]
    (if (empty? pending)
      st
      (let [st-final
            (reduce
              (fn [cur ent]
                (let [idx (:index ent)
                      db0 (d/db conn)
                      already (first (d/eids-by db0 :raft/entry-index idx))]
                  (if already
                    (assoc cur :last-applied idx)
                    (let [extra-tx (vec (or (apply-fn db0 ent) []))
                          tx (into [{:db/id -1
                                     :raft/entry-index idx
                                     :raft/entry-term (:term ent)
                                     :raft/entry-cmd-id (:cmd-id ent)
                                     :raft/entry-edn (pr-str (:entry ent))}]
                                   extra-tx)]
                      (d/transact! conn tx)
                      (assoc cur :last-applied idx)))))
              st
              pending)]
        (save-state! conn st-final)
        st-final))))
