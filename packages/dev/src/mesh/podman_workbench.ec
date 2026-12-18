(ns ^:native dev.mesh.podman-workbench
  "Pure-Enchant Moldable Podman Workbench (`dev.mesh.podman-workbench`).

   Renders identically to BOTH:
     - Live interactive Browser UI (`start-web!` via `ui.render.portable` + OKLCH + Dev Pin)
     - Loom TUI (`render-top-tui` via `ui.render.engine.surface.targets`)

   Backed 100% by pure Enchant:
     - `rig.podman` bitemporal Datom world, speculative dry-run (`datom/with`),
       O(Δ) DBSP blast radius, 4-axis `clojure.datafy`, and Biscuit capability gate
     - Live Z3 5.1.0 homoiconic isolation proofs (`smt`)
     - In-place Common Lisp resumable restarts (`ec.core.conditions`)
     - 4-Rung Graduation Studio compiling Hybrid `rig` Blueprints (`:podman`/`:proc`/`:value`),
       `ecvm` KVM microVM specs, and Biscuit-sandboxed Enchant Realms."
  (:require [auth :as auth]
            [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [ec.core.conditions :as conds]
            [rig.core :as rc]
            [rig.podman :as rp]
            [ui.render.engine.surface.targets :as tui]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

;; ---------------------------------------------------------------------------
;; 1. Live Z3 Isolation Prover (Delegates to canonical `rig.podman/prove-isolation`)
;; ---------------------------------------------------------------------------

(defn prove-fleet-isolation
  "Compile the current container fleet topology into quoted SMT-LIB (`smt/script`)
   and prove whether any internet-exposed container can reach a `:vault?` container."
  [fleet tag]
  (rp/prove-isolation fleet tag))

;; ---------------------------------------------------------------------------
;; 2. Demo / Live Environment Seed
;; ---------------------------------------------------------------------------

(defn create-demo-env
  "Create a live Pure-Enchant Podman Workbench environment backed by a real
   `rig.podman` bitemporal Datom world, DBSP reachability graph, Biscuit keypair,
   and attenuated agent capability token."
  []
  (let [world (rp/open-world {:limits {:memory (* 1024 1024 1024)}})
        _ (d/transact! (:conn world)
                       [{:db/id -1 :net/name "net-dmz" :net/internal? false}
                        {:db/id -2 :net/name "net-app" :net/internal? true}
                        {:db/id -3 :net/name "net-vault" :net/internal? true}])
        r1 (rp/record-container! world
                                 {:name "postgres" :id "c01a8b9d12ef" :image "postgres:16-alpine" :host "prod-us"
                                  :status :running :memory (* 512 1048576) :ports [5432]
                                  :networks ["net-app"] :env {"POSTGRES_DB" "acme"}})
        r2 (rp/record-container! world
                                 {:name "worker" :id "c02b7c3e44fa" :image "ghcr.io/acme/worker:1.2" :host "prod-eu"
                                  :status :running :memory (* 256 1048576)
                                  :depends-on ["postgres"] :networks ["net-app"]})
        r3 (rp/record-container! world
                                 {:name "api" :id "c03d9e5a88bc" :image "ghcr.io/acme/api:1.4" :host "prod-us"
                                  :status :running :memory (* 128 1048576) :ports [8080]
                                  :depends-on ["worker"] :networks ["net-dmz" "net-app"]})
        r4 (rp/record-container! world
                                 {:name "vault-db" :id "c04f1a2b99de" :image "ghcr.io/acme/vault:2.0" :host "prod-us"
                                  :status :running :memory (* 128 1048576)
                                  :networks ["net-vault"]})
        worker-eid (:db/id (d/entity (d/db (:conn world)) [:ctr/name "worker"]))
        ep-views (rp/epistemic-views world
                                     {:now 1000
                                      :entity-coverages {[worker-eid :ctr/status] {:complete? true :expires-at 4000}}
                                      :scope-coverages {["prod-eu" :ctr/status] {:complete? true :expires-at 9000}
                                                        ["prod-us" :ctr/status] {:complete? true :expires-at 90000}}})
        root-kp (auth/keypair)
        root-pub (auth/public root-kp)
        ops-tok (rp/mint-ops-token root-kp "ghcr.io/acme")
        agent-tok (rp/attenuate-for-agent ops-tok 2000)]
    {:world world
     :ep-views ep-views
     :peers [{:id "prod-us"   :role :leader   :term 14 :lag 0 :reachable? true  :corrupt-segments 0}
             {:id "prod-eu"   :role :follower :term 14 :lag 2 :reachable? false :corrupt-segments 0}
             {:id "edge-west" :role :follower :term 14 :lag 0 :reachable? true  :corrupt-segments 0}]
     :root-pub root-pub
     :agent-tok agent-tok
     :tx-points [(:tx r1) (:tx r2) (:tx r3) (:tx r4)]
     :now-unix 1500}))

(defn- list-containers [world]
  (let [db (d/db (:conn world))
        rows (d/q '[:find ?name ?id ?img ?st ?mem
                    :where [?e :ctr/name ?name]
                           [?e :ctr/id ?id]
                           [?e :ctr/image ?img]
                           [?e :ctr/status ?st]
                           [?e :ctr/memory ?mem]]
                  db)
        port-rows (d/q '[:find ?name ?p :where [?e :ctr/name ?name] [?e :ctr/host-port ?p]] db)
        dep-rows  (d/q '[:find ?name ?d :where [?e :ctr/name ?name] [?e :ctr/depends-on ?d]] db)
        ports-by-nm (reduce (fn [m [nm p]] (update m nm (fnil conj []) p)) {} port-rows)
        deps-by-nm  (reduce (fn [m [nm d]] (update m nm (fnil conj []) d)) {} dep-rows)]
    (->> rows
         (map (fn [[nm id img st mem]]
                {:ctr/name nm
                 :ctr/id id
                 :ctr/image img
                 :ctr/status st
                 :ctr/memory mem
                 :ctr/host-port (vec (sort (get ports-by-nm nm [])))
                 :ctr/depends-on (vec (sort (get deps-by-nm nm [])))}))
         (sort-by :ctr/name)
         vec)))

;; ---------------------------------------------------------------------------
;; 3. Interactive Scenarios, Restarts & Graduation Logic
;; ---------------------------------------------------------------------------

(defn- run-speculation [env sc]
  (let [world (:world env)]
    (case sc
      :unsafe-sidecar
      {:scenario :unsafe-sidecar
       :label "Run privileged sidecar on :8080 with podman.sock mount & 512 MiB"
       :result (rp/speculate-create world
                                    {:name "debug-sidecar" :image "alpine:3.20"
                                     :ports [8080] :memory (* 512 1048576)
                                     :privileged? true
                                     :mounts [{:source "/var/run/podman.sock" :target "/p.sock"}]})}

      :stop-postgres
      {:scenario :stop-postgres
       :label "Stop `postgres` — compute O(Δ) DBSP downstream blast radius"
       :blast (rp/blast-radius world "postgres")}

      :safe-worker
      {:scenario :safe-worker
       :label "Scale `worker-2` (64 MiB, port 9090, non-privileged)"
       :result (rp/speculate-create world
                                    {:name "worker-2" :image "ghcr.io/acme/worker:1.2"
                                     :ports [9090] :memory (* 64 1048576)
                                     :privileged? false :networks ["net-app"]})}
      nil)))

(defn- run-biscuit-checks [env]
  (let [pub (:root-pub env)
        tok (:agent-tok env)
        now (:now-unix env)]
    [{:label "run ghcr.io/acme/worker:1.2"
      :verdict (:verdict (rp/authorize-spec pub tok {:op "run" :image "ghcr.io/acme/worker:1.2"} now))}
     {:label "run --privileged ghcr.io/acme/worker:1.2"
      :verdict (:verdict (rp/authorize-spec pub tok {:op "run" :image "ghcr.io/acme/worker:1.2" :privileged? true} now))}
     {:label "run -v /var/run/podman.sock:/p.sock"
      :verdict (:verdict (rp/authorize-spec pub tok {:op "run" :image "ghcr.io/acme/worker:1.2"
                                                     :mounts ["/var/run/podman.sock"]} now))}
     {:label "run docker.io/evil/miner:latest"
      :verdict (:verdict (rp/authorize-spec pub tok {:op "run" :image "docker.io/evil/miner:latest"} now))}]))

(defn- run-restart-heal [cond-kind]
  (let [resolved (atom nil)]
    (conds/with-condition-handler
      (fn [c _restarts]
        (case (:type c)
          :podman/missing-volume [:invoke :create-volume-and-retry "pgdata"]
          :podman/name-in-use    [:invoke :reclaim-stopped-and-retry "cache"]
          :podman/port-clash     [:invoke :remap-host-port 8080 8081]
          [:invoke :abort]))
      (fn []
        (conds/with-restarts
          {:create-volume-and-retry   (fn [v] (reset! resolved {:kind cond-kind :restart :create-volume-and-retry :detail (str "Created volume " v " & resumed db in-place")}))
           :reclaim-stopped-and-retry (fn [n] (reset! resolved {:kind cond-kind :restart :reclaim-stopped-and-retry :detail (str "Reclaimed stale " n " & resumed cache in-place")}))
           :remap-host-port           (fn [a b] (reset! resolved {:kind cond-kind :restart :remap-host-port :detail (str "Remapped host port " a " -> " b " & resumed api in-place")}))
           :abort                     (fn [] (reset! resolved {:kind cond-kind :restart :abort :detail "Aborted"}))}
          (fn []
            (conds/signal-condition {:type cond-kind})))))
    @resolved))

(defn- run-epistemic-scenario [env sc]
  (let [base {:views (:ep-views env) :now 1000 :peers (:peers env)}]
    (case sc
      :clock-jump
      (assoc (rp/speculate-multiworld
              (:world env)
              (assoc base
                     :label "Zero-write Clock Fast-Forward (+4,500 ms health probe lease expiry)"
                     :advance-time-ms 4500))
             :scenario :clock-jump)

      :eu-fault
      (assoc (rp/speculate-multiworld
              (:world env)
              (assoc base
                     :label "Chaos Injection: Remote prod-eu podman.sock Unreachable"
                     :coverage-faults {:scope {["prod-eu" :ctr/status] {:error :socket-unreachable}}}))
             :scenario :eu-fault)

      :role-diff
      (assoc (rp/speculate-multiworld
              (:world env)
              (assoc base
                     :label "Principal Epistemic Diff: :sre-admin vs :coding-agent"
                     :principal-diff {:a :sre-admin
                                      :pred-a (fn [_] true)
                                      :b :coding-agent
                                      :pred-b (fn [[_ nm _ _]] (not= nm "vault-db"))}))
             :scenario :role-diff)
      nil)))

(defn- compile-hybrid-preview [env modes]
  (let [ctrs (list-containers (:world env))
        bp (reduce (fn [m c]
                     (let [nm (:ctr/name c)
                           mode (get modes nm :podman)]
                       (assoc m (keyword nm) (rp/eject->rig-entry c mode))))
                   {} ctrs)
        want (rc/normalize bp)
        plan (rc/plan {:want {} :is {} :now 1000} want)]
    {:blueprint bp
     :plan (mapv (fn [a] [(:do a) (:key a)]) plan)
     :ecvm-postgres (when-let [pg (first (filter #(= "postgres" (:ctr/name %)) ctrs))]
                      (rp/eject->ecvm-spec pg))
     :realm-api (when-let [api (first (filter #(= "api" (:ctr/name %)) ctrs))]
                  (rp/eject->realm-spec api))}))

;; ---------------------------------------------------------------------------
;; 4. Portable Loom Hiccup View (Web + TUI)
;; ---------------------------------------------------------------------------

(defn- metric-tile [label val tone sub]
  [:stack {:data-ec-kpi (name (or tone :muted)) :gap 4 :pad [10 14]}
   [:text {:type :caption :ink :muted :nowrap true} label]
   [:text {:data-ec-kpi-val "1"} (str val)]
   (when sub [:text {:type :small :ink :muted} sub])])

(defn- pill [label tone]
  [:span {:data-ec-pill (name (or tone :neutral))} (str label)])

(defn- tab-btn [label ev active? kind]
  [:button {:key (str "pw-btn-" label "-" (pr-str ev))
            :on-click ev
            :data-ec-btn (cond
                           active? (if (= kind :scenario) "scenario-active" "tab-active")
                           kind (name kind)
                           :else "default")}
   label])

(defn render-workbench
  "Pure-Enchant portable Loom Hiccup tree for both Browser (`start-web!`) and TUI (`render-top-tui`)."
  [env st]
  (let [world (:world env)
        ctrs (list-containers world)
        tab (or (:tab st) :fleet)
        sel-nm (or (:selected st) "postgres")
        df-sel (rp/datafy-container world sel-nm)
        br-sel (datafy/nav df-sel :blast-radius nil)
        spec-res (:speculation st)
        iso (:isolation st)
        total-mem-mib (reduce + 0 (map #(quot (or (:ctr/memory %) 0) 1048576) ctrs))
        limit-mib (quot (or (get-in world [:limits :memory]) (* 1024 1048576)) 1048576)
        hybrid (compile-hybrid-preview env (or (:modes st) {"postgres" :podman "worker" :proc "api" :value "vault-db" :podman}))]
    [:stack {:gap :related :pad [18 24 64 24] :surface :base :data-ec-podman-wb "1"}
     ;; Top Command Header
     [:row {:data-ec-card "1" :justify :between :align :center :pad [12 16] :surface :surface}
      [:row {:gap :related :align :center}
       [:text {:type :title :ink :accent :nowrap true} "◈ ENCHANT × PODMAN"]
       (pill (str (count ctrs) " containers live") :ok)
       (pill (str "basis-t " (d/basis-t (d/db (:conn world)))) :neutral)]
      [:row {:gap 6}
       (tab-btn "Fleet & 4-Axis" [:pw/tab :fleet] (= tab :fleet) :default)
       (tab-btn "Speculate" [:pw/tab :speculate] (= tab :speculate) :default)
       (tab-btn "Epistemic" [:pw/tab :epistemic] (= tab :epistemic) :default)
       (tab-btn "Biscuit & Z3" [:pw/tab :security] (= tab :security) :default)
       (tab-btn "Restarts" [:pw/tab :restarts] (= tab :restarts) :default)
       (tab-btn "4-Rung Eject" [:pw/tab :eject] (= tab :eject) :default)]]

     ;; KPI Strip
     [:row {:gap :related}
      (metric-tile "REIFIED FLEET" (str (count ctrs) " / " (count ctrs) " UP") :ok "Mirrored in bitemporal Datom")
      (metric-tile "HOST MEMORY BUDGET" (str total-mem-mib " / " limit-mib " MiB") :accent "Enforced speculatively via datom/with")
      (metric-tile "DBSP BLAST RADIUS" (str (:affected-count br-sel) " dependents") :warn (str "Selected: " sel-nm " · O(Δ) reachability"))
      (metric-tile "SECURITY GATE" (if iso (str/upper-case (name (:verdict iso))) "BISCUIT + Z3") (if (and iso (not (:isolated? iso))) :error :ok) "Ed25519 tokens + SMT proofs")]

     (when (:notice st)
       [:row {:pad [8 14] :surface :raised :rounded true :line :accent :border :all :data-ec-notice "1"}
        [:text {:type :mono :ink :accent} (:notice st)]])

     ;; Active Tab Body
     (case tab
       :fleet
       [:stack {:gap :related}
        [:stack {:gap :tight :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "fleet"}
         [:row {:justify :between :align :center}
          [:text {:type :title} "Enchant × Podman Moldable Workbench — Reified Fleet"]
          (pill "PURE ENCHANT DATOM MIRROR" :accent)]
         (into [:stack {:gap 8}]
               (mapv (fn [c]
                       (let [nm (:ctr/name c)
                             sel? (= nm sel-nm)]
                         [:row {:key (str "ctr-" nm)
                                :justify :between :align :center :pad [10 14] :rounded true
                                :surface (if sel? :raised :sunken)
                                :line (if sel? :accent :subtle)
                                :border :all
                                :data-ec-container nm
                                :data-ec-selected (when sel? "1")
                                :on-click [:pw/select nm]}
                          [:row {:gap :related :align :center}
                           (pill (str/upper-case (name (or (:ctr/status c) :unknown))) :ok)
                           [:text {:type :mono :ink :text} nm]
                           [:text {:type :caption :ink :muted} (:ctr/image c)]
                           (when (seq (:ctr/depends-on c))
                             (pill (str "needs " (str/join "," (:ctr/depends-on c))) :neutral))]
                          [:row {:gap :tight :align :center}
                           [:text {:type :mono :ink :muted} (str (quot (or (:ctr/memory c) 0) 1048576) " MiB")]
                           (when (seq (:ctr/host-port c))
                             (pill (str ":" (str/join ",:" (:ctr/host-port c))) :accent))]]))
                     ctrs))]
        [:stack {:gap 8 :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "inspector"}
         [:row {:justify :between :align :center}
          [:text {:type :title} (str "4-Axis Moldable Inspector: " sel-nm)]
          (pill "CLOJURE.DATAFY / NAV" :accent)]
         [:row {:gap :related :pad [8 12] :surface :sunken :rounded true}
          (pill "STRUCTURAL" :neutral)
          [:text {:type :mono} (str "id=" (:id df-sel) "  ·  image=" (:image df-sel) "  ·  networks=" (pr-str (:networks df-sel)))]]
         [:row {:gap :related :pad [8 12] :surface :sunken :rounded true}
          (pill "CAUSAL DBSP" :warn)
          [:text {:type :mono} (str "dependents=" (pr-str (:dependents br-sel)) "  ·  impacted-ports=" (pr-str (:exposed-ports-impacted br-sel)))]]
         [:row {:gap :related :pad [8 12] :surface :sunken :rounded true}
          (pill "BITEMPORAL" :ok)
          [:text {:type :mono} (str "basis-t=" (d/basis-t (d/db (:conn world))) "  ·  tx-points=" (pr-str (:tx-points env)))]]]]

       :speculate
       [:stack {:gap :related :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "speculate"}
        [:row {:justify :between :align :center}
         [:text {:type :title} "Speculative Forward Blast Radius (Zero Containers Touched)"]
         (pill "DATOM/WITH O(Δ) SANDBOX" :accent)]
        [:row {:gap :tight}
         (tab-btn "Unsafe Privileged Sidecar" [:pw/speculate :unsafe-sidecar] (= (:scenario spec-res) :unsafe-sidecar) :scenario)
         (tab-btn "Stop postgres (Blast Radius)" [:pw/speculate :stop-postgres] (= (:scenario spec-res) :stop-postgres) :scenario)
         (tab-btn "Safe Worker Scale" [:pw/speculate :safe-worker] (= (:scenario spec-res) :safe-worker) :scenario)]
        (when spec-res
          [:stack {:gap 8 :pad [12 14] :surface :sunken :rounded true :data-ec-spec-result "1"}
           [:row {:justify :between :align :center}
            [:text {:type :mono :ink :text} (:label spec-res)]
            (when (:result spec-res)
              (pill (if (:safe? (:result spec-res)) "SAFE TO COMMIT" "REFUSED — HAZARDS DETECTED")
                    (if (:safe? (:result spec-res)) :ok :error)))]
           (when (:result spec-res)
             [:stack {:gap 6}
              [:text {:type :caption :ink :muted}
               (str "Projected Host Memory: " (quot (:projected-memory-bytes (:result spec-res)) 1048576) " MiB / " limit-mib " MiB limit")]
              (into [:stack {:gap 6}]
                    (mapv (fn [p]
                            [:row {:gap :related :pad [8 12] :surface :raised :rounded true :align :center}
                             (pill (str/upper-case (name (:problem p))) :error)
                             [:text {:type :mono} (pr-str (dissoc p :problem))]])
                          (:problems (:result spec-res))))])
           (when (:blast spec-res)
             [:row {:gap :related :pad [8 12] :surface :raised :rounded true :align :center}
              (pill "DOWNSTREAM BLAST RADIUS" :warn)
              [:text {:type :mono} (str "affected=" (pr-str (:dependents (:blast spec-res)))
                                        "  ·  ports=" (pr-str (:exposed-ports-impacted (:blast spec-res))))]])])]

       :epistemic
       (let [ep (:epistemic st)
             b (:blast ep)
             rv (when b (get-in b [:views :running]))
             after-v (:after-view rv)
             unk-entries (when after-v (epi/format-unknown-entries (:unknown-rows after-v)))
             present-rows (when after-v (vec (sort-by pr-str (:present-rows after-v))))
             pdiff (:principal-diff ep)]
         [:stack {:gap :related}
          [:stack {:gap :tight :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "epistemic"}
           [:row {:justify :between :align :center}
            [:text {:type :title} "Multi-World Epistemic Datalog ($observed · $sandbox · $mesh)"]
            (pill "3-VALUED DBSP (:PRESENT / :UNKNOWN)" :accent)]
           [:row {:gap :tight}
            (tab-btn "Clock Jump (+4,500 ms)" [:pw/epistemic :clock-jump] (= (:scenario ep) :clock-jump) :scenario)
            (tab-btn "Chaos: prod-eu Socket Fault" [:pw/epistemic :eu-fault] (= (:scenario ep) :eu-fault) :scenario)
            (tab-btn "Principal Diff (:sre vs :agent)" [:pw/epistemic :role-diff] (= (:scenario ep) :role-diff) :scenario)]
           (when ep
             [:stack {:gap 8 :pad [10 14] :surface :sunken :rounded true :data-ec-epistemic-result "1"}
              [:row {:justify :between :align :center}
               [:text {:type :mono :ink :text} (get-in ep [:blast :label])]
               [:row {:gap 6}
                (pill (str (count present-rows) " PRESENT") :ok)
                (pill (str (count unk-entries) " UNKNOWN") (if (pos? (count unk-entries)) :warn :neutral))]]
              (when (seq unk-entries)
                (into [:stack {:gap 6}]
                      (mapv (fn [u]
                              [:row {:justify :between :align :center :pad [8 12] :surface :raised :rounded true}
                               [:row {:gap :related :align :center}
                                (pill "? UNKNOWN" :warn)
                                [:text {:type :mono} (str (second (:row u)) " @ " (nth (:row u) 3))]]
                               (pill (:badge u) :warn)])
                            unk-entries)))
              (when (seq present-rows)
                [:row {:gap 6 :align :center}
                 [:text {:type :caption :ink :muted} "Unaffected (:present):"]
                 (into [:row {:gap 6}]
                       (mapv (fn [r] (pill (str (second r) " @ " (nth r 3)) :ok)) present-rows))])
              (when pdiff
                [:row {:gap :related :pad [8 12] :surface :raised :rounded true :align :center}
                 (pill "ONLY :SRE-ADMIN SEES" :accent)
                 [:text {:type :mono} (pr-str (mapv second (:only-a pdiff)))]])])]
          [:stack {:gap 6 :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "mesh-farm"}
           [:row {:justify :between :align :center}
            [:text {:type :title} "$mesh Multi-Host Podman Farm (Partitioned Peers Degrade to :unknown)"]
            (pill "RIG.MESH.WORLD" :neutral)]
           (into [:row {:gap :related}]
                 (mapv (fn [peer]
                         (let [ok? (:reachable? peer)]
                           [:row {:gap :tight :pad [8 12] :surface :sunken :rounded true :align :center}
                            (pill (if ok? "HEALTHY" "UNKNOWN (PARTITIONED)") (if ok? :ok :warn))
                            [:text {:type :mono} (str (:id peer) " · " (name (:role peer)))]]))
                       (:peers env)))]])

       :security
       [:stack {:gap :related}
        [:stack {:gap 8 :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "biscuit"}
         [:row {:justify :between :align :center}
          [:text {:type :title} "Biscuit Ed25519 Agent Capability Gate"]
          (pill "OFFLINE DATALOG ATTENUATION" :accent)]
         (into [:stack {:gap 6}]
               (mapv (fn [r]
                       [:row {:justify :between :align :center :pad [8 12] :surface :sunken :rounded true}
                        [:text {:type :mono} (:label r)]
                        (pill (str/upper-case (name (:verdict r))) (if (= :allow (:verdict r)) :ok :error))])
                     (run-biscuit-checks env)))]
        [:stack {:gap 8 :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "z3"}
         [:row {:justify :between :align :center}
          [:text {:type :title} "Homoiconic Z3 5.1.0 Multi-Hop Isolation Proof"]
          (pill "SMT-LIB AS QUOTED DATA" :accent)]
         [:row {:gap :tight}
          (tab-btn "Prove Vulnerable (Bridge net-vault)" [:pw/prove :vulnerable] (= (:mode iso) :vulnerable) :scenario)
          (tab-btn "Prove Hardened (Segmented)" [:pw/prove :hardened] (= (:mode iso) :hardened) :scenario)]
         (when iso
           [:stack {:gap 8 :pad [12 14] :surface :sunken :rounded true :data-ec-z3-verdict (name (:verdict iso))}
            [:row {:justify :between :align :center}
             [:row {:gap :tight :align :center}
              (pill (if (:isolated? iso) "PROVEN ISOLATED (UNSAT)" "COMPROMISABLE (SAT)") (if (:isolated? iso) :ok :error))
              (pill (str "Z3 5.1.0 · " (:smt-forms iso) " SMT forms") :neutral)]]
            (when (:witness iso)
              [:row {:gap 6 :align :center}
               [:text {:type :caption :ink :muted} "Synthesized minimal attack path:"]
               (into [:row {:gap 6 :align :center}]
                     (interpose [:text {:type :mono :ink :muted} "→"]
                                (map (fn [hop] (pill hop :error)) (:witness iso))))])])]]

       :restarts
       [:stack {:gap :related :pad :group :surface :surface :data-ec-card "1" :data-ec-panel "restarts"}
        [:row {:justify :between :align :center}
         [:text {:type :title} "Common Lisp In-Place Resumable Restarts"]
         (pill "EC.CORE.CONDITIONS" :accent)]
        [:row {:gap :tight}
         (tab-btn "Heal :missing-volume" [:pw/restart :podman/missing-volume] false :scenario)
         (tab-btn "Heal :name-in-use" [:pw/restart :podman/name-in-use] false :scenario)
         (tab-btn "Heal :port-clash" [:pw/restart :podman/port-clash] false :scenario)]
        (into [:stack {:gap 6}]
              (mapv (fn [r]
                      [:row {:gap :related :pad [8 12] :surface :sunken :rounded true :align :center :data-ec-restart-log "1"}
                       (pill (name (:restart r)) :ok)
                       [:text {:type :mono} (:detail r)]])
                    (or (:restart-log st) [])))]

       :eject
       [:stack {:gap :related :pad :group :surface :surface :data-ec-card "1" :data-ec-card-kind "eject" :data-ec-panel "eject"}
        [:row {:justify :between :align :center}
         [:text {:type :title} "4-Rung Graduation Studio — Hybrid rig + ecvm + Enchant Realm"]
         (pill "ONE-COMMAND EJECT" :accent)]
        [:row {:gap :tight}
         (tab-btn "Cycle worker (:podman → :proc → :value)" [:pw/cycle-mode "worker"] false :scenario)
         (tab-btn "Cycle api (:podman → :proc → :value)" [:pw/cycle-mode "api"] false :scenario)]
        [:stack {:gap 8}
         [:row {:gap :related :pad [10 14] :surface :sunken :rounded true :align :center}
          (pill "HYBRID RIG KINDS" :accent)
          [:text {:type :mono} (pr-str (into {} (map (fn [[k v]] [k (:kind v)]) (:blueprint hybrid))))]]
         [:row {:gap :related :pad [10 14] :surface :sunken :rounded true :align :center}
          (pill "RIG.CORE PLAN" :ok)
          [:text {:type :mono} (pr-str (:plan hybrid))]]
         [:row {:gap :related :pad [10 14] :surface :sunken :rounded true :align :center}
          (pill "EJECT → ECVM" :warn)
          [:text {:type :mono} (pr-str (select-keys (:ecvm-postgres hybrid) [:target :mem-mib :rootfs :isolation]))]]
         [:row {:gap :related :pad [10 14] :surface :sunken :rounded true :align :center}
          (pill "EJECT → REALM" :ok)
          [:text {:type :mono} (pr-str (select-keys (:realm-api hybrid) [:target :granted-caps :hot-reload?]))]]]]

       [:text "Unknown tab"])]))

;; ---------------------------------------------------------------------------
;; 5. Event Reducer & Web / TUI Launchers
;; ---------------------------------------------------------------------------

(def ^:private next-mode {:podman :proc :proc :value :value :podman})

(defn handle-event [env st ev]
  (case (first ev)
    :pw/tab        (assoc st :tab (second ev) :notice nil)
    :pw/select     (assoc st :selected (second ev))
    :pw/speculate  (let [sc (second ev)
                         r (run-speculation env sc)]
                     (assoc st :tab :speculate :speculation r :notice (str "Speculated: " (:label r))))
    :pw/epistemic  (let [sc (second ev)
                         r (run-epistemic-scenario env sc)]
                     (assoc st :tab :epistemic :epistemic r :notice (get-in r [:blast :label])))
    :pw/prove      (let [mode (second ev)
                         fleet (if (= mode :vulnerable)
                                 [{:name "ingress"  :public? true  :vault? false :networks ["net-dmz"]}
                                  {:name "api"      :public? false :vault? false :networks ["net-dmz" "net-app"]}
                                  {:name "worker"   :public? false :vault? false :networks ["net-app" "net-vault"]}
                                  {:name "vault-db" :public? false :vault? true  :networks ["net-vault"]}]
                                 [{:name "ingress"  :public? true  :vault? false :networks ["net-dmz"]}
                                  {:name "api"      :public? false :vault? false :networks ["net-dmz" "net-app"]}
                                  {:name "worker"   :public? false :vault? false :networks ["net-app"]}
                                  {:name "vault-db" :public? false :vault? true  :networks ["net-vault"]}])
                         res (assoc (prove-fleet-isolation fleet (name mode)) :mode mode)]
                     (assoc st :tab :security :isolation res
                            :notice (str "Z3 Isolation (" (name mode) "): " (name (:verdict res)))))
    :pw/restart    (let [r (run-restart-heal (second ev))]
                     (assoc st :tab :restarts
                            :restart-log (conj (or (:restart-log st) []) r)
                            :notice (:detail r)))
    :pw/cycle-mode (let [nm (second ev)
                         cur (get-in st [:modes nm] :podman)
                         nxt (get next-mode cur :podman)]
                     (-> st
                         (assoc :tab :eject)
                         (assoc-in [:modes nm] nxt)
                         (assoc :notice (str "Graduated " nm " -> " (name nxt)))))
    st))

(defn start-web!
  "Launch the live interactive Pure-Enchant Podman Workbench on `ui.render.portable`."
  ([opts] (start-web! (create-demo-env) opts))
  ([env opts]
   (let [host (or (:host opts) "127.0.0.1")
         port (if (int? (:port opts)) (:port opts) 0)
         init-spec (run-speculation env (or (:initial-scenario opts) :unsafe-sidecar))
         init-ep (run-epistemic-scenario env :clock-jump)
         state-atom (atom {:tab (or (:initial-tab opts) :fleet)
                           :selected "postgres"
                           :speculation init-spec
                           :epistemic init-ep
                           :isolation nil
                           :restart-log []
                           :modes {"postgres" :podman "worker" :proc "api" :value "vault-db" :podman}
                           :notice nil})
         session (live/create-session
                   {:id (keyword (str "ec-podman-wb-" (ec.sys/unique-id)))
                    :title "Enchant × Podman Moldable Workbench"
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
  "Render the Pure-Enchant Podman Workbench as a Loom TUI string."
  ([opts] (render-top-tui (create-demo-env) opts))
  ([env opts]
   (let [st {:tab (or (:tab opts) :fleet)
             :selected (or (:selected opts) "postgres")
             :speculation (run-speculation env :unsafe-sidecar)
             :isolation nil
             :restart-log []
             :modes {"postgres" :podman "worker" :proc "api" :value "vault-db" :podman}}
         tree (render-workbench env st)]
     {:ok true
      :hiccup tree
      :tui (tui/render-tui tree {:no-color? (boolean (:no-color? opts)) :width (or (:width opts) 110)})})))
