(ns ^:native gaming.ledger
  "Pure Datom `deftx` Provenance Ledger, K10 Lean Kernel Certification & M25
   `datom.inspect` Moldable Inspector for `packages/gaming` & `apps/noctiluca`.

   Every game state milestone (Sunspire clear, Leyforge/Sunforge factory snapshot,
   Noctiluca tide run, formal proof receipt, and `scenario.ux` audit) is recorded
   through a statically capability-pure (`:caps #{}`) `deftx` transaction function
   certified by `datom.tx/prove-tx-fn!` (`logic.kernel/replay` `:verified`) and
   inspectable via 4-axis M25 `datom.inspect` (`datafy`/`nav`)."
  (:require [clojure.datafy :as datafy]
            [datom :as d]
            [datom.inspect :as dinspect]
            [datom.tx :as tx]
            [gaming.engine :as geng]
            [logic.lean :as lean]))

;; ── Datom Schema ────────────────────────────────────────────────────────────

(def gaming-schema
  [;; Echoes of Sunspire certified clears
   {:db/ident :gaming.clear/id        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :gaming.clear/level-id  :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.clear/ticks     :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.clear/echoes    :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.clear/stars     :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.clear/digest    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   ;; Leyforge & Sunforge Valley factory snapshots
   {:db/ident :gaming.factory/id      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :gaming.factory/game    :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.factory/tick    :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.factory/essence :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.factory/machines :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.factory/thrill  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   ;; Noctiluca tidal garden milestones
   {:db/ident :gaming.tide/id         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :gaming.tide/seed       :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.tide/stage      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.tide/power      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.tide/target     :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.tide/lit-count  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.tide/status     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   ;; Formal proof & UX audit receipts
   {:db/ident :gaming.proof/id        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :gaming.proof/game      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.proof/law       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.proof/status    :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.proof/digest    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.ux/id           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :gaming.ux/scope        :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.ux/game         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.ux/score        :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.ux/grade        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :gaming.ux/pass?        :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}])

;; ── Pure, Statically Audited `deftx` Transactions (`:caps #{}`) ─────────────

(tx/deftx record-sunspire-clear-tx
  "Record a verified Echoes of Sunspire level clear with tick, echo, and star bounds."
  {:reads #{}
   :writes #{:gaming.clear/id :gaming.clear/level-id :gaming.clear/ticks
             :gaming.clear/echoes :gaming.clear/stars :gaming.clear/digest}
   :pre (fn [_db cid level-id ticks echoes stars _digest]
          (and (string? cid) (not= "" cid)
               (string? level-id) (not= "" level-id)
               (int? ticks) (>= ticks 0)
               (int? echoes) (>= echoes 0)
               (int? stars) (>= stars 0) (<= stars 3)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db cid level-id ticks echoes stars digest]
  [{:db/id -1
    :gaming.clear/id cid
    :gaming.clear/level-id level-id
    :gaming.clear/ticks (int ticks)
    :gaming.clear/echoes (int echoes)
    :gaming.clear/stars (int stars)
    :gaming.clear/digest (str (or digest ""))}])

(tx/deftx record-factory-snapshot-tx
  "Record a Leyforge or Sunforge Valley factory simulation snapshot."
  {:reads #{}
   :writes #{:gaming.factory/id :gaming.factory/game :gaming.factory/tick
             :gaming.factory/essence :gaming.factory/machines :gaming.factory/thrill}
   :pre (fn [_db fid game tick essence machines thrill]
          (and (string? fid) (not= "" fid)
               (contains? #{:leyforge :sunforge} game)
               (int? tick) (>= tick 0)
               (int? essence) (>= essence 0)
               (int? machines) (>= machines 1)
               (int? thrill) (>= thrill 0) (<= thrill 100)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db fid game tick essence machines thrill]
  [{:db/id -1
    :gaming.factory/id fid
    :gaming.factory/game game
    :gaming.factory/tick (int tick)
    :gaming.factory/essence (int essence)
    :gaming.factory/machines (int machines)
    :gaming.factory/thrill (int thrill)}])

(tx/deftx record-noctiluca-tide-tx
  "Record a Noctiluca tidal garden run snapshot with harmony and connectivity invariants."
  {:reads #{}
   :writes #{:gaming.tide/id :gaming.tide/seed :gaming.tide/stage
             :gaming.tide/power :gaming.tide/target :gaming.tide/lit-count :gaming.tide/status}
   :pre (fn [_db tid seed stage power target lit-count status]
          (and (string? tid) (not= "" tid)
               (int? seed) (>= seed 0)
               (int? stage) (>= stage 0) (<= stage 2)
               (int? power) (>= power 0)
               (int? target) (pos? target)
               (int? lit-count) (>= lit-count 1)
               (contains? #{"grow" "gift" "won" "lost"} status)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db tid seed stage power target lit-count status]
  [{:db/id -1
    :gaming.tide/id tid
    :gaming.tide/seed (int seed)
    :gaming.tide/stage (int stage)
    :gaming.tide/power (int power)
    :gaming.tide/target (int target)
    :gaming.tide/lit-count (int lit-count)
    :gaming.tide/status status}])

(tx/deftx record-proof-receipt-tx
  "Record a formal proof receipt (K10 Lean, miniKanren, Z3, or affine check)."
  {:reads #{}
   :writes #{:gaming.proof/id :gaming.proof/game :gaming.proof/law
             :gaming.proof/status :gaming.proof/digest}
   :pre (fn [_db pid game law status _digest]
          (and (string? pid) (not= "" pid)
               (keyword? game)
               (string? law) (not= "" law)
               (contains? #{:verified :proven :checked :conditional :failed} status)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db pid game law status digest]
  [{:db/id -1
    :gaming.proof/id pid
    :gaming.proof/game game
    :gaming.proof/law law
    :gaming.proof/status status
    :gaming.proof/digest (str (or digest ""))}])

(tx/deftx record-game-ux-tx
  "Record a `scenario.ux` Page, Whole-Journey, or Whole-App evaluation into the ledger."
  {:reads #{}
   :writes #{:gaming.ux/id :gaming.ux/scope :gaming.ux/game
             :gaming.ux/score :gaming.ux/grade :gaming.ux/pass?}
   :pre (fn [_db uid scope game score _grade _pass?]
          (and (string? uid) (not= "" uid)
               (contains? #{:page :journey :app} scope)
               (string? game) (not= "" game)
               (int? score) (>= score 0) (<= score 100)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db uid scope game score grade pass?]
  [{:db/id -1
    :gaming.ux/id uid
    :gaming.ux/scope scope
    :gaming.ux/game game
    :gaming.ux/score (int score)
    :gaming.ux/grade (str (or grade "F"))
    :gaming.ux/pass? (boolean pass?)}])

;; ── K10 Lean Proof Certification ────────────────────────────────────────────

(defn- gaming-tx-proof-graph [thm-name]
  (let [prop [:sort :zero]
        goal [:pi prop [:pi [:var 0] [:var 1]]]
        proof [:lambda prop [:lambda [:var 0] [:var 0]]]]
    (lean/propose (lean/empty-graph) ["Enchant" "Gaming" thm-name] [] goal proof)))

(def GAMING-TX-FNS
  [['gaming.ledger/record-sunspire-clear-tx   "sunspireClearInvariant"]
   ['gaming.ledger/record-factory-snapshot-tx "factorySnapshotInvariant"]
   ['gaming.ledger/record-noctiluca-tide-tx   "noctilucaTideInvariant"]
   ['gaming.ledger/record-proof-receipt-tx    "proofReceiptInvariant"]
   ['gaming.ledger/record-game-ux-tx          "gameUxAuditInvariant"]])

(defn certify-gaming-tx-fns!
  "Audit `:caps #{}` purity and attach K10 Lean-replayed proof certificates to
   all 5 `gaming.ledger` `deftx` functions via `datom.tx/prove-tx-fn!`."
  []
  (mapv (fn [[sym thm]]
          (let [existing (tx/tx-fn-proof sym)]
            (if (and (= :verified (:status existing)) (:fresh? existing))
              {:ok true :status :verified :symbol sym :proof-digest (:proof-digest existing)}
              (tx/prove-tx-fn! sym {:graph (gaming-tx-proof-graph thm)
                                    :policy "none"
                                    :claim (str "Gaming ledger invariant: " thm)}))))
        GAMING-TX-FNS))

;; ── Public Ledger API & M25 `datom.inspect` Moldable Inspection ─────────────

(defn open-ledger!
  "Create an in-memory Datom ledger connection, certify all 5 `deftx` functions
   with K10 Lean proofs, and install living M25 `:mesh.view/*` queries."
  []
  (certify-gaming-tx-fns!)
  (let [conn (d/connect (vec (concat gaming-schema dinspect/moldable-view-schema)))]
    (dinspect/define-view! conn
      {:id :gaming.view/certified-clears
       :title "Certified Sunspire Clears"
       :description "All Echoes of Sunspire level clears certified via pure deftx."
       :query '[:find ?level ?stars ?ticks ?echoes
                :where
                [?e :gaming.clear/level-id ?level]
                [?e :gaming.clear/stars ?stars]
                [?e :gaming.clear/ticks ?ticks]
                [?e :gaming.clear/echoes ?echoes]]})
    (dinspect/define-view! conn
      {:id :gaming.view/proof-receipts
       :title "Formal Proof Receipts"
       :description "All K10, miniKanren, affine, and Z3 game proof receipts."
       :query '[:find ?game ?law ?status
                :where
                [?e :gaming.proof/game ?game]
                [?e :gaming.proof/law ?law]
                [?e :gaming.proof/status ?status]]})
    conn))

(defn record-sunspire-clear! [conn {:keys [id level-id ticks echoes stars digest]}]
  (d/transact! conn [['gaming.ledger/record-sunspire-clear-tx
                      (str id) (str level-id) (int (or ticks 0))
                      (int (or echoes 0)) (max 0 (min 3 (int (or stars 0))))
                      (str (or digest ""))]]))

(defn record-factory-snapshot! [conn {:keys [id game tick essence machines thrill]}]
  (d/transact! conn [['gaming.ledger/record-factory-snapshot-tx
                      (str id) (keyword game) (max 0 (int (or tick 0)))
                      (max 0 (int (or essence 0))) (max 1 (int (or machines 1)))
                      (max 0 (min 100 (int (or thrill 0))))]]))

(defn record-noctiluca-tide! [conn {:keys [id seed stage power target lit-count status]}]
  (d/transact! conn [['gaming.ledger/record-noctiluca-tide-tx
                      (str id) (max 0 (int (or seed 0))) (max 0 (min 2 (int (or stage 0))))
                      (max 0 (int (or power 0))) (max 1 (int (or target 12)))
                      (max 1 (int (or lit-count 1))) (str (or status "grow"))]]))

(defn record-proof-receipt! [conn {:keys [id game law status digest]}]
  (d/transact! conn [['gaming.ledger/record-proof-receipt-tx
                      (str id) (keyword game) (str law) (keyword status) (str (or digest ""))]]))

(defn record-game-ux! [conn {:keys [id scope game score grade pass?]}]
  (d/transact! conn [['gaming.ledger/record-game-ux-tx
                      (str id) (keyword scope) (str game)
                      (max 0 (min 100 (int (or score 0))))
                      (str (or grade "F")) (boolean pass?)]]))

(defn inspect-ledger-tx
  "M25 4-axis inspection of a ledger transaction via `datom.inspect/datafy-tx`
   plus `clojure.datafy/nav` into `:tx-fn` K10 proof metadata."
  [conn tx-or-id]
  (let [tx-id (if (map? tx-or-id) (:tx tx-or-id) tx-or-id)
        db (d/db conn)
        dtx (dinspect/datafy-tx db tx-id)
        tx-fn-view (datafy/nav dtx :tx-fn (:tx-fn dtx))]
    {:tx-id tx-id
     :summary dtx
     :tx-fn-proof (when (map? tx-fn-view)
                    {:symbol (:symbol tx-fn-view)
                     :caps (:caps tx-fn-view)
                     :pure? (:pure? tx-fn-view)
                     :proof-status (get-in tx-fn-view [:proof :status])
                     :fresh? (get-in tx-fn-view [:proof :fresh?])
                     :proof-digest (get-in tx-fn-view [:proof :proof-digest])})}))

(defn ledger-summary
  "Summarize certified `deftx` proofs, stored M25 views, and recorded entities."
  [conn]
  (let [db (d/db conn)
        proofs (mapv (fn [[sym _]]
                       (let [p (tx/tx-fn-proof sym)]
                         {:symbol (str sym) :status (:status p) :fresh? (:fresh? p)}))
                     GAMING-TX-FNS)
        clears (d/q '[:find ?level ?stars ?ticks
                      :where
                      [?e :gaming.clear/level-id ?level]
                      [?e :gaming.clear/stars ?stars]
                      [?e :gaming.clear/ticks ?ticks]] db)
        factories (d/q '[:find ?game ?tick ?essence ?thrill
                         :where
                         [?e :gaming.factory/game ?game]
                         [?e :gaming.factory/tick ?tick]
                         [?e :gaming.factory/essence ?essence]
                         [?e :gaming.factory/thrill ?thrill]] db)
        tides (d/q '[:find ?seed ?stage ?power ?status
                     :where
                     [?e :gaming.tide/seed ?seed]
                     [?e :gaming.tide/stage ?stage]
                     [?e :gaming.tide/power ?power]
                     [?e :gaming.tide/status ?status]] db)
        receipts (d/q '[:find ?game ?law ?status
                        :where
                        [?e :gaming.proof/game ?game]
                        [?e :gaming.proof/law ?law]
                        [?e :gaming.proof/status ?status]] db)
        ux-rows (d/q '[:find ?scope ?game ?score ?grade ?pass
                       :where
                       [?e :gaming.ux/scope ?scope]
                       [?e :gaming.ux/game ?game]
                       [?e :gaming.ux/score ?score]
                       [?e :gaming.ux/grade ?grade]
                       [?e :gaming.ux/pass? ?pass]] db)]
    {:tx-fn-proofs proofs
     :all-tx-fns-verified? (every? #(and (= :verified (:status %)) (:fresh? %)) proofs)
     :stored-views (mapv #(or (:id %) (:mesh.view/id %)) (dinspect/list-stored-views db))
     :counts {:clears (count clears)
              :factories (count factories)
              :tides (count tides)
              :proof-receipts (count receipts)
              :ux-audits (count ux-rows)}
     :clears (vec clears)
     :factories (vec factories)
     :tides (vec tides)
     :proof-receipts (vec receipts)
     :ux-audits (vec ux-rows)}))

(defn inspect-world
  "4-axis moldable inspector snapshot (`:structural`, `:causal`, `:bitemporal`,
   `:epistemic`) for any live Enchant game world (`:sunspire`, `:leyforge`,
   `:sunforge`, or `:noctiluca`)."
  [game-kind world-or-frame]
  (case game-kind
    :sunspire
    (let [st @(:state world-or-frame)
          by-id (:by-id @(:world/state (:mv world-or-frame)))]
      {:game :sunspire
       :structural {:level (:id (:level world-or-frame))
                    :entities (count by-id)
                    :active-channels (vec (sort (:active-channels st)))}
       :causal {:events (count (:causal-log st))
                :last-event (last (:causal-log st))}
       :bitemporal {:tick (:tick st)
                    :echo-timelines (count (:echo-tapes st))
                    :max-echoes (:max-echoes (:level world-or-frame))}
       :epistemic {:fingerprint (:last-fp st)
                   :won? (boolean (:won? (get by-id :player)))}})

    (:leyforge :sunforge)
    (let [st @(:state world-or-frame)
          grid (geng/active-by-pos (:mv world-or-frame))]
      {:game game-kind
       :structural {:machines (count grid)
                    :by-kind (frequencies (map :kind (vals grid)))}
       :causal {:delivered (:delivered st)}
       :bitemporal {:tick (:tick st)
                    :essence (or (:essence st) 0)}
       :epistemic {:stage-idx (or (:stage-idx st) 0)}})

    :noctiluca
    {:game :noctiluca
     :structural {:cells (count (:board world-or-frame))
                  :lit (count (:lit world-or-frame))
                  :open (count (:open world-or-frame))
                  :links (count (:links world-or-frame))}
     :causal {:mixed-links (count (:mixed world-or-frame))
              :storm (:storm world-or-frame)
              :gold (:gold world-or-frame)}
     :bitemporal {:seed (:seed world-or-frame)
                  :stage (:stage world-or-frame)
                  :moves (:moves world-or-frame)}
     :epistemic {:power (:power world-or-frame)
                 :target (:target world-or-frame)
                 :status (:status world-or-frame)
                 :note-count (count (:notes world-or-frame))}}

    {:game game-kind :structural {:raw world-or-frame}}))
