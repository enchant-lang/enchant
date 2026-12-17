(ns ^:native dev.mesh.workbench
  "Flagship Moldable Mesh & Speculative Blast-Radius Workbench (`dev.mesh.workbench`).

   Powers BOTH `ec mesh web` (live interactive browser workbench on `ui.render.portable`
   with Enchant's OKLCH design systems + opt-out native Dev Pin) AND `ec mesh top`
   (Loom TUI Miller-column workbench), backed 100% by `datom.world` and `rig.mesh.world`."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epi]
            [datom.inspect :as dinspect]
            [datom.world :as world]
            [ec.data.lens :as lens]
            [rig.mesh.inspect :as minspect]
            [rig.mesh.world :as mworld]
            [ui.render.engine.surface.targets :as tui]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

;; ── Rich Realistic Demo / Live Seed Context ─────────────────────────────────

(def demo-schema
  (into dinspect/moldable-view-schema
        [{:db/ident :org/name      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
         {:db/ident :cust/name     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
         {:db/ident :cust/org      :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one}
         {:db/ident :cust/arr      :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
         {:db/ident :cust/tier     :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
         {:db/ident :cust/appt     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
         {:db/ident :cust/email    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
         {:db/ident :db/expires-at :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}]))

(def q-vip
  '[:find ?e ?name ?arr ?tier
    :where
    [?e :cust/name ?name]
    [?e :cust/arr ?arr]
    [?e :cust/tier ?tier]
    [(>= ?arr 15000)]])

(def q-outreach
  '[:find ?e ?name ?arr
    :where
    [?e :cust/name ?name]
    [?e :cust/arr ?arr]
    [:not [?e :cust/appt _]]])

(defn create-demo-env
  "Boot a live in-memory multi-world CRM + Mesh showcase environment with
   realistic Epistemic DBSP views, TTLs, outbox triggers, bidirectional lenses,
   Raft peers, multi-tenant PII redaction, and a multiplayer `$room`."
  []
  (let [conn (d/connect demo-schema)
        r1 (d/transact! conn [{:db/id -1 :org/name "Acme Enterprise"}
                              {:db/id -2 :org/name "Globex Labs"}
                              {:db/id -10 :cust/name "Alice Vance"  :cust/org -1 :cust/arr 18000 :cust/tier :enterprise :cust/email "alice@acme.io"}
                              {:db/id -11 :cust/name "Bob Sterling" :cust/org -1 :cust/arr 11500 :cust/tier :growth     :cust/email "bob@acme.io"   :cust/appt "2026-12-20 14:00"}
                              {:db/id -12 :cust/name "Carol Chen"   :cust/org -2 :cust/arr 29500 :cust/tier :enterprise :cust/email "carol@globex.io" :cust/appt "2026-12-22 09:30" :db/expires-at 5000}
                              {:db/id -13 :cust/name "Devon Brooks" :cust/org -2 :cust/arr 16200 :cust/tier :enterprise :cust/email "devon@globex.io"}])
        alice (get (:tempids r1) -10)
        bob   (get (:tempids r1) -11)
        carol (get (:tempids r1) -12)
        devon (get (:tempids r1) -13)
        t1 (:tx r1)
        r2 (d/transact! conn [{:db/id alice :cust/arr 24000}])
        t2 (:tx r2)
        _ (dinspect/define-view! conn
            {:id :enterprise-high-arr
             :title "Enterprise Accounts (≥ $20k)"
             :for-type :datom/db
             :query '[:find ?name ?arr :where [?e :cust/name ?name] [?e :cust/arr ?arr] [?e :cust/tier :enterprise] [(>= ?arr 20000)]]})
        db-now (d/db conn)
        now0 1000
        ev-vip (epi/materialize db-now q-vip {:now now0})
        ev-out (epi/materialize db-now q-outreach
                                {:now now0
                                 :entity-coverages {[alice :cust/appt] {:complete? true :expires-at 4000}
                                                    [devon :cust/appt] {:complete? true :expires-at 12000}}})
        arr-lens (lens/make-lens identity identity #(and (int? %) (>= % 0) (<= % 500000)))
        room (world/room-open "inc-42" "othman")
        _ (world/room-dispatch! room [:join "agent-antigravity"])
        _ (world/room-dispatch! room [:focus [:row :outreach [alice "Alice Vance" 24000]]])
        tenant-reg {:tenants {"acme"   {:status :degraded :quota-bytes 104857600 :shredded #{9901}}
                              "globex" {:status :healthy  :quota-bytes 104857600 :shredded #{}}}
                    :audit-log []}
        audit-1 (mworld/inspect-tenant-safe! tenant-reg "acme" "othman"
                  {:db/id 9901 :cust/name "Former EU User" :cust/email {:ciphertext "8af2..." :iv "91bc"}} 9901)
        audit-2 (mworld/inspect-tenant-safe! (:tenant-reg audit-1) "acme" "agent-antigravity"
                  {:db/id alice :cust/name "Alice Vance" :cust/email {:ciphertext "44e1..." :iv "70ad"}} alice)]
    {:conn conn
     :node "crm-west-1"
     :eids {:alice alice :bob bob :carol carol :devon devon}
     :tx-points [t1 t2 (d/basis-t db-now)]
     :now now0
     :views-atom (atom {:vip ev-vip :outreach ev-out})
     :lenses {:cust/arr arr-lens}
     :outbox-rules [{:id :send-reminder
                     :view-id :outreach
                     :on :added
                     :effect "enqueue-reminder-email"
                     :describe (fn [[e nm arr]] (str "Would email " nm " ($" arr " ARR, eid=" e ")"))}
                    {:id :vip-slack-alert
                     :view-id :vip
                     :on :added
                     :effect "post-vip-deal-channel"
                     :describe (fn [[_ nm arr _]] (str "Would alert #enterprise-deals: " nm " crossed $" arr " ARR"))}]
     :code-meta {:vip      {:file "apps/crm/views.ec" :line 42 :fn "vip-accounts"   :proof-status :proved :heap-bound-bytes 128 :incremental? true}
                 :outreach {:file "apps/crm/views.ec" :line 78 :fn "needs-outreach" :proof-status :proved :heap-bound-bytes 256 :incremental? true}}
     :peers [{:id "crm-west-1" :role :leader   :term 12 :lag 0 :reachable? true  :corrupt-segments 0}
             {:id "crm-east-2" :role :follower :term 12 :lag 1 :reachable? true  :corrupt-segments 0}
             {:id "crm-eu-3"   :role :follower :term 12 :lag 8 :reachable? false :corrupt-segments 0}]
     :tenants [{:tenant-id "acme"   :status :degraded :outbox-uncertain 1}
               {:tenant-id "globex" :status :healthy  :outbox-uncertain 0}]
     :tenant-reg (atom (:tenant-reg audit-2))
     :tenant-samples [audit-1 audit-2]
     :room room}))

(defn- fmt-usd [n]
  (if (int? n)
    (let [neg? (< n 0)
          s (str (if neg? (- n) n))
          len (count s)
          grouped (if (> len 3)
                    (str (subs s 0 (- len 3)) "," (subs s (- len 3)))
                    s)]
      (str (when neg? "-") "$" grouped))
    (str n)))

;; ── Reusable OKLCH Loom Surface Primitives ──────────────────────────────────

(defn- kpi-card [label val tone sub]
  [:stack {:data-ec-kpi (name (or tone :muted)) :gap 4}
   [:text {:type :caption :ink :muted :nowrap true} label]
   [:text {:data-ec-kpi-val "1"} (str val)]
   (when sub [:text {:type :small :ink :muted} sub])])

(defn- pill-tag [label tone]
  [:span {:data-ec-pill (name (or tone :neutral))} label])

(defn- pill-btn [label ev active? kind]
  [:button {:key (str "btn-" label "-" (pr-str ev))
            :on-click ev
            :data-ec-btn (cond
                           active? (if (= kind :scenario) "scenario-active" "tab-active")
                           kind    (name kind)
                           :else   "default")}
   label])

;; ── Panel 1: Live Epistemic App + Ghost Diff + Right Speculative Drawer ─────

(defn- render-app-row [view-id basis code-meta focused-row ghost badge-text cols]
  (let [row (:row cols)
        selected? (= focused-row [view-id row])
        st (if (or badge-text (= ghost :unknown)) :unknown :present)
        src-str (when code-meta (str (:file code-meta) ":" (:line code-meta)))
        prf-str (when code-meta
                  (str "✓ " (str/upper-case (name (:proof-status code-meta)))
                       " · AARA ≤ " (:heap-bound-bytes code-meta) "B · O(Δ)"))]
    [:row (cond-> {:key (str "row-" (name view-id) "-" (name (or ghost st)) "-" (pr-str row))
                   :gap :related
                   :pad [9 13]
                   :rounded true
                   :justify :between
                   :align :center
                   :surface (if selected? :raised :base)
                   :line :subtle
                   :border :all
                   :data-ec-view (name view-id)
                   :data-ec-row (pr-str row)
                   :data-ec-basis (str basis)
                   :data-ec-epistemic (name st)
                   :on-click [:wb/focus [view-id row]]}
            selected? (assoc :data-ec-selected "1")
            ghost (assoc :data-ec-ghost (name ghost))
            src-str (assoc :data-ec-source src-str)
            prf-str (assoc :data-ec-proof prf-str)
            badge-text (assoc :data-ec-reasons badge-text))
     [:row {:gap :related :align :center}
      (when ghost
        (pill-tag (case ghost
                    :added "+ WOULD ADD"
                    :removed "− WOULD RETRACT"
                    :unknown "? WOULD DEGRADE"
                    :principal-only "ADMIN ONLY"
                    (name ghost))
                  (case ghost :added :ok :removed :error :unknown :warn :accent)))
      [:text {:type :mono :ink :muted} (str "#" (first row))]
      [:text {:data-ec-strike "1" :ink :text} (str (second row))]
      (when (> (count row) 3)
        (pill-tag (name (nth row 3)) :neutral))]
     [:row {:gap :related :align :center}
      (when badge-text
        (pill-tag badge-text :warn))
      [:text {:data-ec-strike "1" :type :mono :ink (if (= ghost :added) :ok :text)}
       (fmt-usd (nth row 2))]]]))

(defn- render-live-view-card [view-id title eview vd pdiff code-meta focused-row]
  (let [basis (:basis eview)
        status (or (:after-status vd) (:view-status eview))
        added (or (:added-present vd) [])
        removed-set (set (or (:removed-present vd) []))
        new-unk-map (into {} (map (fn [u] [(:row u) u]) (or (:newly-unknown vd) [])))
        only-a-set (set (or (:only-a pdiff) []))
        present (vec (sort-by pr-str (:present-rows eview)))
        unknowns (epi/format-unknown-entries (:unknown-rows eview))
        effective-present (+ (count present) (count added) (- (count removed-set)) (- (count new-unk-map)))
        effective-unknown (+ (count unknowns) (count new-unk-map))]
    [:stack {:key (str "card-" (name view-id))
             :data-ec-card "1"
             :data-ec-epistemic-root (name view-id)
             :data-ec-basis (str basis)
             :data-ec-status (name status)
             :gap :related
             :pad :group
             :surface :surface}
     [:row {:justify :between :align :center :gap :related}
      [:stack {:gap 4}
       [:row {:gap :tight :align :center}
        [:text {:type :title} title]
        (pill-tag (name status) (case status :complete :ok :partially-degraded :warn :error))]
       [:text {:type :mono :ink :muted}
        (str (:file code-meta) ":" (:line code-meta)
             "  ·  ✓ " (name (or (:proof-status code-meta) :proved))
             " ≤ " (or (:heap-bound-bytes code-meta) 128) "B"
             "  ·  O(Δ) join-work=" (or (:join-work vd) (get-in eview [:stats :join-work] 0)))]]
      (pill-tag (str effective-present " present · " effective-unknown " unknown")
                (if (pos? effective-unknown) :warn :neutral))]
     (into [:stack {:gap 6}]
           (concat
             (mapv (fn [r] (render-app-row view-id basis code-meta focused-row :added nil {:row r})) added)
             (mapv (fn [r]
                     (let [u (get new-unk-map r)
                           g (cond
                               u :unknown
                               (contains? removed-set r) :removed
                               (contains? only-a-set r) :principal-only
                               :else nil)]
                       (render-app-row view-id basis code-meta focused-row g (:badge u) {:row r})))
                   present)
             (mapv (fn [u] (render-app-row view-id basis code-meta focused-row :unknown (:badge u) u)) unknowns)))]))

(defn- render-spec-drawer [env st blast pdiff]
  (let [eids (:eids env)
        alice (:alice eids)
        s (or (:summary blast) {:total-added 0 :total-removed 0 :total-degraded 0 :blocked-effects 0 :lens-ok? true})
        focused (:focused st)
        focused-eid (when (and (vector? focused) (vector? (second focused))) (first (second focused)))
        target-eid (or focused-eid alice)
        db-now (d/db (:conn env))
        ent-pull (d/pull db-now [:cust/name :cust/arr :cust/tier :cust/appt] target-eid)
        views-now @(:views-atom env)
        ldb (world/lineage-world views-now)
        cdb (world/code-world (:code-meta env))
        affects (world/query-affects ldb cdb target-eid)
        tx-pts (:tx-points env)
        cur-as-of (:as-of st)
        ent-hist-val (if cur-as-of
                       (:cust/arr (d/pull (d/as-of db-now cur-as-of) [:cust/arr] target-eid))
                       (:cust/arr ent-pull))
        lens-v (:lens-verdict blast)]
    [:stack {:width 440 :data-ec-card "1" :gap :related :pad :group :surface :surface}
     ;; Drawer Header
     [:row {:justify :between :align :center}
      [:stack {:gap 2}
       [:text {:type :caption :ink :accent} "SPECULATIVE FORWARD BLAST RADIUS"]
       [:text {:type :small :ink :muted} "Zero-write $sandbox · $shared untouched"]]
      (when (or blast pdiff)
        (pill-btn "Reset" [:wb/discard] false :default))]

     ;; 4 Tabular KPI Tiles (exact equal height, zero wrapping!)
     [:row {:gap :tight :align :stretch}
      (kpi-card "ADDED"   (:total-added s)     (if (pos? (:total-added s)) :ok :muted) nil)
      (kpi-card "RETRACT" (:total-removed s)   (if (pos? (:total-removed s)) :error :muted) nil)
      (kpi-card "UNKNOWN" (:total-degraded s)  (if (pos? (:total-degraded s)) :warn :muted) nil)
      (kpi-card "BLOCKED" (:blocked-effects s) (if (pos? (:blocked-effects s)) :accent :muted) nil)]

     ;; One-Click What-If Scenarios (clean vertical stack — universal geometric glyphs!)
     [:stack {:gap 5 :pad [9 11] :surface :sunken :rounded true}
      [:text {:type :caption :ink :muted} "1-CLICK WHAT-IF SCENARIOS ($SANDBOX)"]
      [:stack {:gap 4}
       (pill-btn "↗ Promote Bob → $20k & cancel appointment" [:wb/scenario :promote-bob] (= :promote-bob (:scenario st)) :scenario)
       (pill-btn "▸ Time Travel +4.5s (TTLs & calendar expire)" [:wb/scenario :time-jump] (= :time-jump (:scenario st)) :scenario)
       (pill-btn "◆ Chaos: Revoke Google Calendar OAuth" [:wb/scenario :revoke-oauth] (= :revoke-oauth (:scenario st)) :scenario)
       (pill-btn "↘ Drop Alice ARR → $9k (via lens putback)" [:wb/scenario :drop-alice] (= :drop-alice (:scenario st)) :scenario)
       (pill-btn "◈ Security Diff: Admin vs Sales Rep" [:wb/scenario :role-diff] (= :role-diff (:scenario st)) :scenario)]]

     ;; Bidirectional Inline Lens Editor (`ec.data.lens`)
     [:stack {:gap 5 :pad [9 11] :surface :sunken :rounded true}
      [:row {:justify :between :align :center}
       [:text {:type :caption :ink :muted} (str "INLINE LENS · " (or (:cust/name ent-pull) (str "#" target-eid)))]
       (when lens-v
         (pill-tag (if (:ok lens-v) "✓ INVARIANT OK" "✗ VIOLATION") (if (:ok lens-v) :ok :error)))]
      [:row {:gap 6}
       (pill-btn "$9k"   [:wb/lens-edit target-eid 9000]  false :default)
       (pill-btn "$18k"  [:wb/lens-edit target-eid 18000] false :default)
       (pill-btn "$32k"  [:wb/lens-edit target-eid 32000] false :default)
       (pill-btn "−$500 (bad)" [:wb/lens-edit target-eid -500] false :danger-soft)]
      (when (and lens-v (not (:ok lens-v)))
        [:text {:type :mono :ink :error}
         (str "Refused by ec.data.lens/putback: " (:error lens-v) " (val=" (:value lens-v) ")")])]

     ;; Focused Entity 4-Axis Causal & Bitemporal X-Ray
     [:stack {:gap 5 :pad [9 11] :surface :sunken :rounded true}
      [:row {:justify :between :align :center}
       [:text {:type :caption :ink :muted} (str "$LINEAGE + AS-OF · #" target-eid)]
       (pill-tag (if cur-as-of (str "as-of t=" cur-as-of) "LIVE") (if cur-as-of :accent :ok))]
      [:row {:gap :related :justify :between}
       [:text {:type :mono} (str (or (:cust/name ent-pull) "Entity") " · " (fmt-usd ent-hist-val))]
       [:text {:type :mono :ink :muted} (str "Affects " (count affects) " views")]]
      [:row {:gap 6}
       (pill-btn (str "t1 (" (first tx-pts) ")")  [:wb/as-of (first tx-pts)] (= cur-as-of (first tx-pts)) :default)
       (pill-btn (str "t2 (" (second tx-pts) ")") [:wb/as-of (second tx-pts)] (= cur-as-of (second tx-pts)) :default)
       (pill-btn "Live" [:wb/as-of nil] (nil? cur-as-of) :default)]
      (when (seq affects)
        (into [:stack {:gap 3}]
              (mapv (fn [af]
                      [:row {:gap :tight :justify :between}
                       [:text {:type :mono :ink :accent} (str "→ :" (name (:view-id af)))]
                       [:text {:type :mono :ink :muted}
                        (str (get-in af [:code :file]) ":" (get-in af [:code :line]) " · ✓ " (name (get-in af [:code :proof-status] :proved)))]])
                    affects)))]

     ;; Promote / Freeze / Discard Footer
     (when blast
       [:row {:gap 8 :justify :between}
        (pill-btn "✓ Commit (Fenced)" [:wb/commit]  false :primary-ok)
        (pill-btn "✦ Freeze .ec Test" [:wb/freeze]  false :primary-accent)
        (pill-btn "Discard"           [:wb/discard] false :default)])]))

;; ── Panel 2: Miller-Column 4-Axis Lineage & Bitemporal Explorer ─────────────

(defn- render-miller-panel [env st]
  (let [db-live (d/db (:conn env))
        cur-as-of (:as-of st)
        db-eff (if cur-as-of (d/as-of db-live cur-as-of) db-live)
        eids (:eids env)
        sel-eid (or (:miller-eid st) (:alice eids))
        ent-df (dinspect/datafy-entity db-eff sel-eid {:db db-eff :views @(:views-atom env)})
        views-now @(:views-atom env)
        ldb (world/lineage-world views-now)
        cdb (world/code-world (:code-meta env))
        affects (world/query-affects ldb cdb sel-eid)
        tx-pts (:tx-points env)]
    [:stack {:gap :related}
     [:row {:data-ec-card "1" :justify :between :align :center :pad [10 14] :surface :surface}
      [:text {:type :mono :ink :accent}
       (str "4-AXIS MILLER NAV  ·  $shared" (when cur-as-of (str " @ as-of t=" cur-as-of))
            "  ›  Entity #" sel-eid " (" (:cust/name ent-df) ")  ›  $lineage (" (count affects) " dependents)")]
      [:row {:gap 6}
       (pill-btn (str "Scrub t1 (" (first tx-pts) ")")  [:wb/as-of (first tx-pts)] (= cur-as-of (first tx-pts)) :default)
       (pill-btn (str "Scrub t2 (" (second tx-pts) ")") [:wb/as-of (second tx-pts)] (= cur-as-of (second tx-pts)) :default)
       (pill-btn "Live" [:wb/as-of nil] (nil? cur-as-of) :default)]]
     [:row {:gap :related :align :stretch}
      ;; Column 1: Entities in $shared
      [:stack {:width 270 :data-ec-card "1" :gap 8 :pad :group :surface :surface}
       [:text {:type :caption :ink :muted} "COL 1 · $SHARED ENTITIES"]
       (into [:stack {:gap 6}]
             (mapv (fn [[k eid]]
                     (let [m (d/pull db-eff [:cust/name :cust/arr] eid)
                           sel? (= sel-eid eid)]
                       [:row (cond-> {:key (str "m-ent-" eid)
                                      :pad [9 12] :rounded true :justify :between :align :center
                                      :surface (if sel? :raised :base)
                                      :line :subtle :border :all
                                      :on-click [:wb/miller-eid eid]}
                               sel? (assoc :data-ec-selected "1"))
                        [:text (or (:cust/name m) (name k))]
                        [:text {:type :mono :ink :muted} (fmt-usd (:cust/arr m))]]))
                   (sort-by first eids)))]
      ;; Column 2: Selected Entity Attributes + History
      [:stack {:grow true :data-ec-card "1" :gap 8 :pad :group :surface :surface}
       [:text {:type :caption :ink :muted} (str "COL 2 · ENTITY #" sel-eid " @ BASIS t=" (d/basis-t db-eff))]
       (into [:stack {:gap 5}]
             (mapv (fn [k]
                     [:row {:gap :related :pad [7 12] :surface :sunken :rounded true :justify :between}
                      [:text {:type :mono :ink :muted} (str k)]
                      [:text {:type :mono} (pr-str (get ent-df k))]])
                   [:db/id :cust/name :cust/arr :cust/tier :cust/appt :cust/org :datom/history-count]))]
      ;; Column 3: Forward $lineage Blast Radius + $code Proofs
      [:stack {:grow true :data-ec-card "1" :gap 8 :pad :group :surface :surface}
       [:text {:type :caption :ink :muted} "COL 3 · $LINEAGE ⋈ $CODE (FORWARD AFFECTS)"]
       (into [:stack {:gap 8}]
             (mapv (fn [af]
                     [:stack {:gap 5 :pad [10 12] :surface :sunken :rounded true}
                      [:row {:justify :between :align :center}
                       [:text {:type :mono :ink :accent} (str "view :" (name (:view-id af)))]
                       (pill-tag (name (:state af)) (if (= :present (:state af)) :ok :warn))]
                      [:text {:type :mono} (pr-str (:row af))]
                      [:row {:justify :between :align :center}
                       [:text {:type :mono :ink :muted} (str (get-in af [:code :file]) ":" (get-in af [:code :line]))]
                       (pill-tag (str "✓ PROVED ≤ " (get-in af [:code :heap-bound-bytes] 128) "B") :ok)]])
                   affects))]]]))

;; ── Panel 3: Distributed $mesh Cluster, Tenants (PII-Safe) & Room ───────────

(defn- render-cluster-panel [env]
  (let [mdb (mworld/cluster-world {:peers (:peers env) :tenants (:tenants env)})
        peers (sort-by first (d/q '[:find ?id ?role ?term ?lag ?st
                                    :where [?e :mesh/peer-id ?id] [?e :mesh/role ?role]
                                           [?e :mesh/term ?term] [?e :mesh/lag ?lag] [?e :mesh/status ?st]] mdb))
        tenants (sort-by first (d/q '[:find ?tid ?st ?unc
                                      :where [?e :mesh/tenant-id ?tid] [?e :mesh/status ?st]
                                             [?e :mesh/outbox-uncertain ?unc]] mdb))
        room-snap (world/room-snapshot (:room env))]
    [:stack {:gap :related}
     [:row {:gap :related :align :stretch}
      ;; Raft Cluster Peers
      [:stack {:grow true :data-ec-card "1" :gap 8 :pad :group :surface :surface}
       [:text {:type :caption :ink :accent} "$MESH WORLD · RAFT CLUSTER PEERS (3-VALUED REACHABILITY)"]
       (into [:stack {:gap 6}]
             (mapv (fn [[id role term lag st]]
                     [:row {:pad [9 13] :surface :sunken :rounded true :justify :between :align :center}
                      [:row {:gap :related :align :center}
                       (pill-tag (name st) (case st :healthy :ok :unknown :warn :error))
                       [:text {:type :mono} id]
                       (pill-tag (name role) :neutral)]
                      [:text {:type :mono :ink :muted} (str "term=" term " · lag=" lag)]])
                   peers))]
      ;; Multi-Tenant Isolation & Multiplayer Room
      [:stack {:grow true :data-ec-card "1" :gap 8 :pad :group :surface :surface}
       [:text {:type :caption :ink :accent} "MULTI-TENANT ISOLATION + MULTIPLAYER $ROOM"]
       (into [:stack {:gap 6}]
             (mapv (fn [[tid st unc]]
                     [:row {:pad [9 13] :surface :sunken :rounded true :justify :between :align :center}
                      [:text {:type :mono} (str "tenant/" tid)]
                      [:row {:gap :tight :align :center}
                       (pill-tag (name st) (if (= st :healthy) :ok :warn))
                       [:text {:type :mono :ink :muted} (str unc " uncertain outbox")]]])
                   tenants))
       [:stack {:gap 5 :pad [10 12] :surface :sunken :rounded true}
        [:row {:justify :between :align :center}
         [:text {:type :caption :ink :muted} (str "SYNCED DEBUG ROOM #" (:room-id room-snap))]
         (pill-tag (str (count (:participants room-snap)) " CONNECTED") :accent)]
        [:text {:type :mono} (str "Participants: " (str/join ", " (:participants room-snap)))]
        [:text {:type :mono :ink :muted} (str "Shared focus: " (pr-str (:focus room-snap)))]]]]
     ;; Hash-Chained PII Redaction Audit Log
     [:stack {:data-ec-card "1" :gap 8 :pad :group :surface :surface}
      [:text {:type :caption :ink :accent} "HASH-CHAINED CROSS-TENANT INSPECTION AUDIT LOG (GDPR PII MASKED)"]
      (into [:stack {:gap 6}]
            (mapv (fn [sample]
                    (let [au (:audit sample)]
                      [:row {:pad [8 12] :surface :sunken :rounded true :justify :between :align :center}
                       [:row {:gap :tight :align :center}
                        (pill-tag (if (:shredded? sample) "SHREDDED" "SEALED-PII") (if (:shredded? sample) :error :warn))
                        [:text {:type :mono}
                         (str (:actor au) " → tenant/" (:tenant-id au) " #" (:subject-id au) " " (pr-str (:entity sample)))]]
                       (pill-tag (str "sha256:" (subs (:hash au) 0 10)) :neutral)]))
                  (:tenant-samples env)))]]))

;; ── Panel 4: $code World (Source Spans, DBSP Cost X-Ray & Compiler Proofs) ──

(defn- render-code-panel [env blast]
  (let [cdb (world/code-world (:code-meta env))
        rows (sort-by first (d/q '[:find ?v ?f ?ln ?fn ?ps ?hb ?inc
                                   :where [?e :code/view ?v] [?e :code/file ?f] [?e :code/line ?ln]
                                          [?e :code/fn ?fn] [?e :code/proof-status ?ps]
                                          [?e :code/heap-bound-bytes ?hb] [?e :code/incremental? ?inc]]
                                 cdb))]
    [:stack {:data-ec-card "1" :gap 8 :pad :group :surface :surface}
     [:text {:type :caption :ink :accent} "$CODE WORLD · PROOF-CARRYING INFRASTRUCTURAL SOURCE MAP"]
     (into [:stack {:gap 8}]
           (mapv (fn [[v f ln fnm ps hb inc?]]
                   (let [vd (when blast (get-in blast [:views v]))
                         smells (get-in vd [:cost-xray :smell-count] 0)]
                     [:row {:pad [12 14] :surface :sunken :rounded true :justify :between :align :center}
                      [:stack {:gap 3}
                       [:row {:gap :tight :align :center}
                        [:text {:type :mono :ink :accent} (str ":" (name v))]
                        [:text {:type :mono} (str f ":" ln " (" fnm ")")]]
                       [:text {:type :small :ink :muted}
                        (str (if inc? "Incremental DBSP O(Δ)" "Rebuild") " · query smells=" smells)]]
                      [:row {:gap :tight}
                       (pill-tag (str "✓ " (str/upper-case (name ps))) :ok)
                       (pill-tag (str "AARA ≤ " hb "B") :accent)]]))
                 rows))]))

;; ── Panel 5: Auto-Frozen .ec Regression Test Preview ────────────────────────

(defn- render-frozen-panel [st]
  (let [src (:frozen-test st)]
    [:stack {:data-ec-card "1" :gap 8 :pad :group :surface :surface}
     [:row {:justify :between :align :center}
      [:text {:type :caption :ink :accent} "FROZEN CAUSAL REGRESSION TEST (.EC)"]
      (pill-tag "RUNNABLE VIA `ec test`" :ok)]
     [:stack {:pad :group :surface :sunken :rounded true}
      [:text {:type :mono} (or src "Trigger any What-If scenario and click 'Freeze .ec Test' to generate a self-contained runnable regression test.")]]]))

;; ── Root Workbench View ─────────────────────────────────────────────────────

(defn render-workbench
  "Pure Loom Hiccup view for the full Enchant Moldable Mesh & Speculative
   Blast-Radius Workbench (`ec mesh web` and `ec mesh top`)."
  [env st]
  (let [tab (or (:tab st) :live)
        blast (:blast st)
        pdiff (:principal-diff st)
        views-now @(:views-atom env)
        db-now (d/db (:conn env))
        basis (d/basis-t db-now)
        room-snap (world/room-snapshot (:room env))
        notice (:notice st)]
    [:stack {:key "ec-mesh-workbench"
             :data-ec-basis (str basis)
             :gap :related
             :pad [16 22 84 22]
             :surface :base}
     ;; Top Command Header
     [:row {:data-ec-card "1" :justify :between :align :center :pad [10 16] :surface :surface}
      [:row {:gap :related :align :center}
       [:text {:type :title :ink :accent :nowrap true} "◈ ENCHANT MESH"]
       (pill-tag (str (:node env) " · t=" basis) :neutral)
       (pill-tag (if blast "$SANDBOX ACTIVE" "$SHARED LIVE") (if blast :accent :ok))]
      [:row {:gap 6}
       (pill-btn "Live + Blast Radius" [:wb/tab :live]    (= tab :live)    :default)
       (pill-btn "4-Axis Miller"       [:wb/tab :miller]  (= tab :miller)  :default)
       (pill-btn "Cluster & Tenants"   [:wb/tab :cluster] (= tab :cluster) :default)
       (pill-btn "Code & Proofs"       [:wb/tab :code]    (= tab :code)    :default)
       (pill-btn "Frozen Test"         [:wb/tab :frozen]  (= tab :frozen)  :default)]
      [:row {:gap :tight :align :center}
       (pill-tag (str "Room #" (:room-id room-snap) " · " (count (:participants room-snap)) " live") :neutral)
       (pill-btn (if (= :light (:color-mode st)) "Dark" "Light") [:wb/toggle-mode] false :default)]]

     ;; Optional Toast / Notice Banner
     (when notice
       [:row {:pad [8 14] :surface :raised :rounded true :line :accent :border :all :justify :between :align :center}
        [:text {:type :mono :ink :accent} notice]
        (pill-btn "×" [:wb/clear-notice] false :default)])

     ;; Speculative `$sandbox` Global Banner (visible across tabs when active!)
     (when blast
       (let [s (:summary blast)]
         [:stack {:key "wb-sandbox-banner" :data-ec-sandbox-banner "1" :gap 10 :pad [12 16] :rounded true}
          [:row {:justify :between :align :center :gap :related}
           [:row {:gap :related :align :center}
            (pill-tag "SPECULATIVE $SANDBOX" :accent)
            [:text {:ink :text} (str (:label blast) "  ·  $shared untouched @ t=" (:base-basis blast))]]
           [:row {:gap 6 :align :center}
            (pill-tag (str "+" (:total-added s) " added")      (if (pos? (:total-added s)) :ok :neutral))
            (pill-tag (str "−" (:total-removed s) " retracted") (if (pos? (:total-removed s)) :error :neutral))
            (pill-tag (str "?" (:total-degraded s) " unknown")  (if (pos? (:total-degraded s)) :warn :neutral))
            (pill-tag (str "◆ " (:blocked-effects s) " blocked") (if (pos? (:blocked-effects s)) :accent :neutral))]]
          (when (seq (:blocked-side-effects blast))
            (into [:stack {:key "wb-blocked-tray" :data-ec-blocked-tray "1" :gap 6 :pad [10 14] :rounded true}
                   [:text {:type :caption :ink :warn} "◆ BLOCKED SIDE EFFECTS (HELD IN $SANDBOX — ZERO EMAILS / WEBHOOKS FIRED)"]]
                  (mapv (fn [eff]
                          [:row {:gap :related :align :center}
                           (pill-tag (name (:rule-id eff)) :warn)
                           [:text {:type :mono} (:summary eff)]])
                        (:blocked-side-effects blast))))]))

     ;; Live Security / Principal Visibility Diff Banner
     (when (and pdiff (nil? blast))
       [:row {:key "wb-pdiff-banner" :data-ec-sandbox-banner "1" :justify :between :align :center :pad [10 16] :rounded true}
        [:row {:gap :related :align :center}
         (pill-tag "◈ PRINCIPAL VISIBILITY DIFF" :accent)
         [:text {:ink :text}
          (str "Comparing :" (name (:principal-a pdiff)) " vs :" (name (:principal-b pdiff))
               " — exclusive rows highlighted on live page")]]
        [:row {:gap 6 :align :center}
         (pill-tag (str (get-in pdiff [:counts :only-a]) " " (name (:principal-a pdiff)) " only") :accent)
         (pill-tag (str (get-in pdiff [:counts :shared]) " shared") :ok)
         (pill-btn "Exit Diff" [:wb/discard] false :default)]])

     ;; Active Tab Body
     (case tab
       :miller  (render-miller-panel env st)
       :cluster (render-cluster-panel env)
       :code    (render-code-panel env blast)
       :frozen  (render-frozen-panel st)
       ;; Default :live — Split Canvas (Live Epistemic App + Right Speculative Drawer)
       [:row {:gap :related :align :stretch}
        [:stack {:grow true :gap :related}
         (render-live-view-card :vip "VIP Accounts (ARR ≥ $15k)"
                                (:vip views-now) (when blast (get-in blast [:views :vip]))
                                pdiff (get-in env [:code-meta :vip]) (:focused st))
         (render-live-view-card :outreach "Needs Advisor Outreach (not-join active appt)"
                                (:outreach views-now) (when blast (get-in blast [:views :outreach]))
                                nil (get-in env [:code-meta :outreach]) (:focused st))]
        (render-spec-drawer env st blast pdiff)])]))

;; ── Event Reducer (Shared by Web & TUI Sessions) ────────────────────────────

(defn- run-scenario [env sc]
  (let [eids (:eids env)
        db-now (d/db (:conn env))
        views-now @(:views-atom env)
        wctx {:db db-now :views views-now :now (:now env)
              :lenses (:lenses env) :outbox-rules (:outbox-rules env)
              :code-meta (:code-meta env)}]
    (case sc
      :promote-bob
      {:blast (world/speculate wctx
                {:label "Promote Bob Sterling → $20,000 ARR & cancel appointment"
                 :tx-data [[:db/add (:bob eids) :cust/arr 20000]
                           [:db/retract (:bob eids) :cust/appt "2026-12-20 14:00"]]})
       :principal-diff nil}

      :time-jump
      {:blast (world/speculate wctx
                {:label "Zero-write Clock Fast-Forward (+4,500 ms TTL & Calendar expiry)"
                 :advance-time-ms 4500})
       :principal-diff nil}

      :revoke-oauth
      {:blast (world/speculate wctx
                {:label "Chaos Injection: Revoke Google Calendar OAuth Grant"
                 :coverage-faults {:attr {:cust/appt {:grant-valid? false}}}})
       :principal-diff nil}

      :drop-alice
      {:blast (world/speculate wctx
                {:label "Lens Edit: Reduce Alice Vance ARR → $9,000"
                 :lens-edit {:lens-id :cust/arr :eid (:alice eids) :attr :cust/arr :value 9000}})
       :principal-diff nil}

      :role-diff
      {:blast nil
       :principal-diff (world/diff-principals (:vip views-now)
                         :admin (fn [_] true)
                         :sales-rep (fn [[_ _ arr _]] (< arr 20000)))}

      {:blast nil :principal-diff nil})))

(defn handle-event [env st ev]
  (let [op (first ev)]
    (case op
      :wb/tab          (assoc st :tab (second ev))
      :wb/toggle-mode  (assoc st :color-mode (if (= :light (:color-mode st)) :dark :light))
      :wb/clear-notice (assoc st :notice nil)
      :wb/focus        (do (world/room-dispatch! (:room env) [:focus [:row (first (second ev)) (second (second ev))]])
                           (assoc st :focused (second ev)))
      :wb/miller-eid   (assoc st :miller-eid (second ev))
      :wb/as-of        (do (world/room-dispatch! (:room env) [:as-of (second ev)])
                           (assoc st :as-of (second ev)))
      :wb/discard      (assoc st :blast nil :principal-diff nil :scenario nil :notice "Discarded $sandbox overlay ($shared untouched).")
      :wb/scenario     (let [sc (second ev)
                             {:keys [blast principal-diff]} (run-scenario env sc)]
                         (assoc st :scenario sc :blast blast :principal-diff principal-diff :notice nil))
      :wb/lens-edit    (let [[_ eid new-val] ev
                             wctx {:db (d/db (:conn env)) :views @(:views-atom env) :now (:now env)
                                   :lenses (:lenses env) :outbox-rules (:outbox-rules env)
                                   :code-meta (:code-meta env)}
                             blast (world/speculate wctx
                                     {:label (str "Inline Lens Putback: #" eid " :cust/arr → " (fmt-usd new-val))
                                      :lens-edit {:lens-id :cust/arr :eid eid :attr :cust/arr :value new-val}})]
                         (assoc st :scenario :lens :blast blast :principal-diff nil :notice nil))
      :wb/freeze       (if-let [b (:blast st)]
                         (let [src (world/freeze-as-test b {:ns "crm.frozen-blast-radius-test"})]
                           (assoc st :frozen-test src :tab :frozen :notice "Generated runnable .ec regression test from $sandbox!"))
                         (assoc st :notice "Run a speculative scenario first before freezing."))
      :wb/commit       (if-let [b (:blast st)]
                         (let [res (world/commit-speculation! (:conn env) b)]
                           (if (:ok res)
                             (let [db2 (d/db (:conn env))
                                   ev-vip2 (epi/materialize db2 q-vip {:now (:now env)})
                                   ev-out2 (epi/materialize db2 q-outreach {:now (:now env)})]
                               (reset! (:views-atom env) {:vip ev-vip2 :outreach ev-out2})
                               (assoc st :blast nil :scenario nil
                                      :notice (str "Committed atomically at tx=" (:tx res) " (" (:committed-datoms res) " datoms).")))
                             (assoc st :notice (str "Commit refused (" (:error res) ")."))))
                         st)
      st)))

;; ── Public Launchers (`start-web!` & `render-top-tui`) ──────────────────────

(defn start-web!
  "Launch the live interactive `ec mesh web` workbench on `ui.render.portable`
   (with opt-out native Dev Pin + Hover X-Ray Halo automatically enabled!)."
  ([opts] (start-web! (create-demo-env) opts))
  ([env opts]
   (let [host (or (:host opts) "127.0.0.1")
         port (if (int? (:port opts)) (:port opts) 0)
         init-scenario (:initial-scenario opts)
         init-res (when init-scenario (run-scenario env init-scenario))
         state-atom (atom {:tab (or (:initial-tab opts) :live)
                           :color-mode (or (:color-mode opts) :dark)
                           :focused [:outreach [(:alice (:eids env)) "Alice Vance" 24000]]
                           :miller-eid (:alice (:eids env))
                           :as-of nil
                           :scenario init-scenario
                           :blast (:blast init-res)
                           :principal-diff (:principal-diff init-res)
                           :frozen-test (when (:blast init-res) (world/freeze-as-test (:blast init-res)))
                           :notice nil})
         session (live/create-session
                   {:id (keyword (str "ec-mesh-web-" (ec.sys/unique-id)))
                    :title "Enchant Mesh — Speculative Blast Radius & Moldable Workbench"
                    :state-atom state-atom
                    :target :web
                    :theme (or (:theme opts) :loom)
                    :color-mode (or (:color-mode opts) :dark)
                    :view (fn [st] (render-workbench env st))
                    :on-event (fn [st ev] (handle-event env st ev))})
         web (portable/start-web! session
               (cond-> {:host host :port port :web-clicks :offered :web-inputs true}
                 (contains? opts :dev-pin) (assoc :dev-pin (:dev-pin opts))))]
     {:env env :session session :state state-atom :web web :url (:url web) :port (:port web)})))

(defn stop-web! [h]
  (when (:web h) (portable/stop-web! (:web h)))
  :ok)

(defn render-top-tui
  "Render the live Miller-column + Speculative Blast Radius `ec mesh top` TUI view."
  ([opts] (render-top-tui (create-demo-env) opts))
  ([env opts]
   (let [init-sc (or (:scenario opts) :promote-bob)
         res (run-scenario env init-sc)
         st {:tab (or (:tab opts) :live)
             :focused [:outreach [(:alice (:eids env)) "Alice Vance" 24000]]
             :miller-eid (:alice (:eids env))
             :scenario init-sc
             :blast (:blast res)
             :principal-diff (:principal-diff res)}
         tree (render-workbench env st)]
     {:ok true
      :subcommand "top"
      :scenario init-sc
      :summary (:summary (:blast res))
      :hiccup tree
      :tui (tui/render-tui tree {:no-color? (boolean (:no-color? opts)) :width (or (:width opts) 110)})})))
