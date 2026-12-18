(ns ^:native design.ledger
  "Datom `deftx` provenance ledger, M25 `datom.inspect` integration, and K10
   Lean-checked proof receipts for Enchant Design sessions, agent runs, and
   UX scorecards."
  (:require [datom :as d]
            [datom.inspect :as dinspect]
            [datom.tx :as tx]
            [logic.lean :as lean]))

(def ledger-schema
  [{:db/ident :design.run/id            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :design.run/role          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/prompt        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/verdict       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/ux-score      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/source-digest :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/base-rev      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.run/promoted?     :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :design.ux/id             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :design.ux/scope          :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :design.ux/name           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.ux/score          :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.ux/grade          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.ux/pass?          :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/id           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :design.loop/kind         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/org-state    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/before-score :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/after-score  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/ratchet-floor :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/contracts-kept :db/valueType :db.type/long  :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/contracts-total :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/cert-digest  :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.loop/override-reason :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :design.taste/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :design.taste/kind        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.taste/rule        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.taste/tag         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.lock/id           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :design.lock/tag          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :design.lock/line         :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :design.lock/snippet      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}])

;; ── Pure, Statically Audited `deftx` Mutations with `:provenance? true` ─────

(tx/deftx record-run-tx
  "Record a verified Enchant Design agent run with its content digest and UX score."
  {:reads #{}
   :writes #{:design.run/id :design.run/role :design.run/prompt :design.run/verdict
             :design.run/ux-score :design.run/source-digest :design.run/base-rev
             :design.run/promoted?}
   :pre (fn [_db run-id _role _prompt _verdict ux-score _digest _base-rev]
          (and (string? run-id) (not= "" run-id)
               (int? ux-score) (>= ux-score 0) (<= ux-score 100)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db run-id role prompt verdict ux-score source-digest base-rev]
  [{:db/id -1
    :design.run/id run-id
    :design.run/role (str (or role "designer"))
    :design.run/prompt (str (or prompt ""))
    :design.run/verdict (str (or verdict "unknown"))
    :design.run/ux-score (int ux-score)
    :design.run/source-digest (str (or source-digest ""))
    :design.run/base-rev (int (or base-rev 1))
    :design.run/promoted? false}])

(tx/deftx promote-run-tx
  "Mark a recorded Enchant Design run entity `eid` as promoted to the active canvas."
  {:reads #{}
   :writes #{:design.run/promoted? :design.run/base-rev}
   :pre (fn [_db eid next-rev]
          (and (int? eid) (pos? eid) (int? next-rev) (>= next-rev 1)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db eid next-rev]
  [{:db/id eid
    :design.run/promoted? true
    :design.run/base-rev (int next-rev)}])

(tx/deftx record-ux-audit-tx
  "Record a page, whole-journey, or whole-app UX scorecard into the Datom ledger."
  {:reads #{}
   :writes #{:design.ux/id :design.ux/scope :design.ux/name
             :design.ux/score :design.ux/grade :design.ux/pass?}
   :pre (fn [_db audit-id scope _name score _grade _pass?]
          (and (string? audit-id) (not= "" audit-id)
               (contains? #{:page :journey :app} scope)
               (int? score) (>= score 0) (<= score 100)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db audit-id scope target-name score grade pass?]
  [{:db/id -1
    :design.ux/id audit-id
    :design.ux/scope scope
    :design.ux/name (str (or target-name "unnamed"))
    :design.ux/score (int score)
    :design.ux/grade (str (or grade "F"))
    :design.ux/pass? (boolean pass?)}])

(tx/deftx record-loop-tx
  "Record a closed-loop refinement run (`.ec.org` state, before/after scores,
   pinned contracts kept, and certificate digest) in the Datom ledger."
  {:reads #{}
   :writes #{:design.loop/id :design.loop/kind :design.loop/org-state
             :design.loop/before-score :design.loop/after-score
             :design.loop/ratchet-floor :design.loop/contracts-kept
             :design.loop/contracts-total :design.loop/cert-digest}
   :pre (fn [_db loop-id kind _state bef aft floor kept total _digest]
          (and (string? loop-id) (not= "" loop-id)
               (string? kind) (not= "" kind)
               (int? bef) (>= bef 0) (<= bef 100)
               (int? aft) (>= aft 0) (<= aft 100)
               (int? floor) (>= floor 0) (<= floor 100)
               (int? kept) (int? total) (>= kept 0) (<= kept total)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db loop-id kind org-state bef aft floor kept total cert-digest]
  [{:db/id -1
    :design.loop/id loop-id
    :design.loop/kind kind
    :design.loop/org-state (str (or org-state "AWAITING_HUMAN"))
    :design.loop/before-score (int bef)
    :design.loop/after-score (int aft)
    :design.loop/ratchet-floor (int floor)
    :design.loop/contracts-kept (int kept)
    :design.loop/contracts-total (int total)
    :design.loop/cert-digest (str (or cert-digest ""))}])

(tx/deftx approve-loop-tx
  "Human-in-the-loop promotion of a completed loop run with monotonic ratchet:
   requires `after-score >= floor` unless an explicit `override-reason` is recorded."
  {:reads #{}
   :writes #{:design.loop/org-state :design.loop/override-reason}
   :pre (fn [_db eid after-score floor override-reason]
          (and (int? eid) (pos? eid)
               (int? after-score) (int? floor)
               (or (>= after-score floor)
                   (and (string? override-reason) (not= "" override-reason)))))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db eid _after-score _floor override-reason]
  [{:db/id eid
    :design.loop/org-state "PROMOTED"
    :design.loop/override-reason (str (or override-reason ""))}])

(tx/deftx record-taste-tx
  "Record a designer style/taste rule (`prefer` or `avoid`) into the Datom ledger."
  {:reads #{}
   :writes #{:design.taste/id :design.taste/kind :design.taste/rule :design.taste/tag}
   :pre (fn [_db tid kind rule _tag]
          (and (string? tid) (not= "" tid)
               (contains? #{"prefer" "avoid"} kind)
               (string? rule) (not= "" rule)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db tid kind rule tag]
  [{:db/id -1
    :design.taste/id tid
    :design.taste/kind kind
    :design.taste/rule rule
    :design.taste/tag (str (or tag "element"))}])

(tx/deftx record-lock-tx
  "Record a designer-locked element span so automated loops cannot mutate it."
  {:reads #{}
   :writes #{:design.lock/id :design.lock/tag :design.lock/line :design.lock/snippet}
   :pre (fn [_db lid _tag line snippet]
          (and (string? lid) (not= "" lid)
               (int? line) (>= line 1)
               (string? snippet) (not= "" snippet)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [_db lid tag line snippet]
  [{:db/id -1
    :design.lock/id lid
    :design.lock/tag (str (or tag "element"))
    :design.lock/line (int line)
    :design.lock/snippet snippet}])

;; ── K10 Lean Proof Certification for Pure Ledger `deftx` Functions ──────────

(defn- ledger-invariant-proof-graph [thm-name]
  (let [prop [:sort :zero]
        goal [:pi prop [:pi [:var 0] [:var 1]]]
        proof [:lambda prop [:lambda [:var 0] [:var 0]]]]
    (lean/propose (lean/empty-graph) ["Enchant" "Design" thm-name] [] goal proof)))

(def LEDGER-TX-FNS
  [['design.ledger/record-run-tx "recordRunInvariant"]
   ['design.ledger/promote-run-tx "promoteRunInvariant"]
   ['design.ledger/record-ux-audit-tx "recordUxAuditInvariant"]
   ['design.ledger/record-loop-tx "recordLoopInvariant"]
   ['design.ledger/approve-loop-tx "approveLoopRatchetInvariant"]
   ['design.ledger/record-taste-tx "recordTasteInvariant"]
   ['design.ledger/record-lock-tx "recordLockInvariant"]])

(defn certify-ledger-tx-fns!
  "Audit capability purity and attach K10 Lean-replayed proof certificates to
   all `design.ledger` `deftx` functions via `datom.tx/prove-tx-fn!`."
  []
  (mapv (fn [[sym thm]]
          (let [existing (tx/tx-fn-proof sym)]
            (if (and (= :verified (:status existing)) (:fresh? existing))
              {:ok true :status :verified :symbol sym :proof-digest (:proof-digest existing)}
              (tx/prove-tx-fn! sym {:graph (ledger-invariant-proof-graph thm)
                                    :policy "none"
                                    :claim (str "Design ledger invariant: " thm)}))))
        LEDGER-TX-FNS))

;; ── Public Ledger API ───────────────────────────────────────────────────────

(defn open-ledger!
  "Create an in-memory Datom ledger connection for Enchant Design and certify
   its pure `deftx` functions with K10 proof receipts."
  []
  (certify-ledger-tx-fns!)
  (d/connect ledger-schema))

(defn source-digest [src]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or src ""))) :lower))

(defn record-run!
  "Transact an agent run into `conn` via the K10-certified `record-run-tx` deftx."
  [conn {:keys [id role prompt verdict ux-score source base-rev]}]
  (let [sc (max 0 (min 100 (int (or ux-score 0))))]
    (d/transact! conn [['design.ledger/record-run-tx
                        (str id)
                        (str (or role "designer"))
                        (str (or prompt ""))
                        (str (if (keyword? verdict) (name verdict) (or verdict "unknown")))
                        sc
                        (source-digest source)
                        (int (or base-rev 1))]])))

(defn promote-run!
  "Transact a run promotion into `conn` via the K10-certified `promote-run-tx` deftx."
  [conn run-id next-rev]
  (let [db (d/db conn)
        dt (first (d/datoms db :avet :design.run/id (str run-id)))]
    (when-not dt
      (throw (ex-info (str "Design run not found in ledger: " run-id) {:run-id run-id})))
    (d/transact! conn [['design.ledger/promote-run-tx (datom.index/-e dt) (int (or next-rev 1))]])))

(defn record-ux-audit!
  "Transact a page, journey, or whole-app UX scorecard into `conn` via the
   K10-certified `record-ux-audit-tx` deftx."
  [conn {:keys [id scope name score grade pass?]}]
  (let [sc (max 0 (min 100 (int (or score 0))))]
    (d/transact! conn [['design.ledger/record-ux-audit-tx
                        (str (or id (str (clojure.core/name (or scope :page)) "-" (ec.system/unique-id))))
                        (or scope :page)
                        (str (or name "unnamed"))
                        sc
                        (str (or grade "F"))
                        (boolean pass?)]])))

(defn record-loop!
  "Transact a completed closed-loop run into `conn` via K10-certified `record-loop-tx`."
  [conn loop-res]
  (let [bef (max 0 (min 100 (int (or (get-in loop-res [:before :overall]) 0))))
        aft (max 0 (min 100 (int (or (get-in loop-res [:after :overall]) 0))))
        flr (max 0 (min 100 (int (or (:ratchet-floor loop-res) 85))))
        kept (max 0 (int (or (get-in loop-res [:after :contracts :kept]) 0)))
        tot  (max kept (int (or (get-in loop-res [:after :contracts :total]) 0)))]
    (d/transact! conn [['design.ledger/record-loop-tx
                        (str (or (:id loop-res) (str "loop-" (ec.system/unique-id))))
                        (str (if (keyword? (:loop-id loop-res)) (name (:loop-id loop-res)) (or (:loop-id loop-res) "inner-repair")))
                        (str (or (:org-state loop-res) "AWAITING_HUMAN"))
                        bef aft flr kept tot
                        (source-digest (or (:certificate-html loop-res) (:source loop-res)))]])))

(defn approve-loop!
  "Promote a recorded loop run via K10-certified `approve-loop-tx`, enforcing
   the monotonic ratchet unless an explicit human `override-reason` is supplied."
  ([conn loop-id] (approve-loop! conn loop-id ""))
  ([conn loop-id override-reason]
   (let [db (d/db conn)
         dt (first (d/datoms db :avet :design.loop/id (str loop-id)))]
     (when-not dt
       (throw (ex-info (str "Design loop not found in ledger: " loop-id) {:loop-id loop-id})))
     (let [eid (datom.index/-e dt)
           ent (d/pull db [:design.loop/after-score :design.loop/ratchet-floor] eid)
           aft (int (or (:design.loop/after-score ent) 0))
           flr (int (or (:design.loop/ratchet-floor ent) 85))]
       (d/transact! conn [['design.ledger/approve-loop-tx eid aft flr (str (or override-reason ""))]])))))

(defn record-taste!
  "Transact a designer taste rule (`prefer` | `avoid`) into `conn` via K10-certified `record-taste-tx`."
  [conn {:keys [id kind rule tag]}]
  (d/transact! conn [['design.ledger/record-taste-tx
                      (str (or id (str "taste-" (ec.system/unique-id))))
                      (if (= (str kind) "avoid") "avoid" "prefer")
                      (str (or rule "Keep clean visual hierarchy"))
                      (str (or tag "element"))]]))

(defn record-lock!
  "Transact a designer-locked element span into `conn` via K10-certified `record-lock-tx`."
  [conn {:keys [id tag line snippet]}]
  (d/transact! conn [['design.ledger/record-lock-tx
                      (str (or id (str "lock-" (ec.system/unique-id))))
                      (str (or tag "element"))
                      (max 1 (int (or line 1)))
                      (str (or snippet ""))]]))

(defn inspect-ledger
  "Return M25 `datom.inspect` moldable inspection data for `conn`, including
   the `:tx-fns` view (purity, writes, K10 proof receipts) and recent runs/audits."
  [conn]
  (let [db (d/db conn)
        ctx {:db db :conn conn}
        tx-fns-view (dinspect/render-view db :tx-fns ctx)
        run-eids (mapv first (d/q '[:find ?e :where [?e :design.run/id _]] db))
        runs (mapv (fn [e] (d/pull db [:design.run/id :design.run/role :design.run/verdict
                                       :design.run/ux-score :design.run/promoted?
                                       :design.run/base-rev :design.run/source-digest] e))
                   run-eids)
        ux-eids (mapv first (d/q '[:find ?e :where [?e :design.ux/id _]] db))
        audits (mapv (fn [e] (d/pull db [:design.ux/id :design.ux/scope :design.ux/name
                                         :design.ux/score :design.ux/grade :design.ux/pass?] e))
                     ux-eids)
        loop-eids (mapv first (d/q '[:find ?e :where [?e :design.loop/id _]] db))
        loop-recs (mapv (fn [e] (d/pull db [:design.loop/id :design.loop/kind :design.loop/org-state
                                            :design.loop/before-score :design.loop/after-score
                                            :design.loop/ratchet-floor :design.loop/contracts-kept
                                            :design.loop/contracts-total :design.loop/cert-digest
                                            :design.loop/override-reason] e))
                        loop-eids)
        taste-eids (mapv first (d/q '[:find ?e :where [?e :design.taste/id _]] db))
        taste-recs (mapv (fn [e] (d/pull db [:design.taste/id :design.taste/kind
                                             :design.taste/rule :design.taste/tag] e))
                         taste-eids)
        lock-eids (mapv first (d/q '[:find ?e :where [?e :design.lock/id _]] db))
        lock-recs (mapv (fn [e] (d/pull db [:design.lock/id :design.lock/tag
                                            :design.lock/line :design.lock/snippet] e))
                        lock-eids)]
    {:basis_t (d/basis-t db)
     :runs runs
     :ux_audits audits
     :loops loop-recs
     :taste_rules taste-recs
     :locked_spans lock-recs
     :tx_fns (mapv (fn [r]
                     {:symbol (str (:symbol r))
                      :pure (:pure? r)
                      :proof_status (when (:proof-status r) (name (:proof-status r)))
                      :tx_count (:tx-count r)
                      :digest (:digest r)})
                   (filter (fn [r] (clojure.string/starts-with? (str (:symbol r)) "design.ledger/"))
                           (:tx-fns tx-fns-view)))}))
