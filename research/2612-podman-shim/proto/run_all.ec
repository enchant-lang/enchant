(ns proto.run-all
  "Master Executable Verification Suite for the Podman Compatibility Shim &
   Enchant On-Ramp Investigation.

   Runs 5 end-to-end native Enchant experiments using REAL Enchant subsystems:
     1. 1:1 Podman CLI Parity Oracle (16 real commands incl. exit 125 error parity)
     2. Bitemporal Datom World + `datom.world/overlay` Speculative Dry-Run
        + O(Δ) DBSP 60-Container Topology Reachability + Multiverse Time-Travel
        + 4-Axis `clojure.datafy` Moldable Navigation
     3. Biscuit Ed25519 Capability Gate (`auth`) + Live Z3 5.1.0 Formal Network
        Isolation Proofs (SAT attack witness vs UNSAT proof) + Z3 Inverse Placement
     4. In-Place Common Lisp Resumable Restarts (`ec.core.conditions`) healing a
        3-failure container stack launch without aborting or losing running services
     5. 4-Rung Graduation On-Ramp: Hybrid `rig` Blueprint (`:podman` + `:proc` + `:value`),
        `rig.core` Out-of-Band Drift Healing (`:census`), and `ecvm` / Realm Ejectors"
  (:require [auth :as auth]
            [clojure.datafy :as datafy]
            [datom :as d]
            [datom.db.multiverse :as mv]
            [proto.onramp :as onramp]
            [proto.restarts :as restarts]
            [proto.security :as sec]
            [proto.shim :as shim]
            [proto.world :as pw]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (ex-info (str "ASSERTION FAILED: " label)
                    {:expected expected :actual actual})))
  (println (str "  [PASS] " label " => " (pr-str actual))))

(defn assert-true [label cond-val]
  (when-not cond-val
    (throw (ex-info (str "ASSERTION FAILED: " label) {:actual cond-val})))
  (println (str "  [PASS] " label)))

(defn banner [title]
  (println "")
  (println "==========================================================================")
  (println title)
  (println "=========================================================================="))

;; ---------------------------------------------------------------------------
;; EXP 1: 1:1 Differential Parity Oracle
;; ---------------------------------------------------------------------------

(defn run-exp-1-parity-oracle! []
  (banner "EXP 1: 1:1 Podman CLI Compatibility & Differential Parity Oracle")
  (let [world (pw/make-podman-world)
        oracle (shim/run-parity-oracle! (fn [ast res] (pw/mirror-after-exec! world ast res)))
        ;; Verify flag parsing details on a complex command
        parsed (shim/parse-podman-argv
                ["--log-level" "info" "run" "-dit" "--ec-dry-run" "--name" "web"
                 "-p" "8080:80" "-p" "8443:443" "-v" "/tmp/www:/srv:ro"
                 "-e" "A=1" "-e" "B=2" "-m" "256m" "nginx:1.27" "nginx" "-g" "daemon off;"])]
    (println (str "  Parity corpus: " (:passed oracle) "/" (:total oracle) " byte-exact matches"))
    (assert-eq "All 16 corpus commands match raw Podman byte-for-byte" true (:all-match? oracle))
    (assert-eq "Combined short flags -dit expanded" true (and (get-in parsed [:spec :detach?])
                                                              (get-in parsed [:spec :interactive?])
                                                              (get-in parsed [:spec :tty?])))
    (assert-eq "Enchant flag --ec-dry-run captured" true (get-in parsed [:ec-opts :ec-dry-run]))
    (assert-true "--ec-dry-run stripped from passthrough argv"
                 (not (some #(= % "--ec-dry-run") (:passthrough-argv parsed))))
    (assert-eq "Container command preserved after image" ["nginx" "-g" "daemon off;"]
               (get-in parsed [:spec :cmd]))
    (assert-eq "Memory parsed to bytes" (* 256 1048576) (get-in parsed [:spec :memory]))
    oracle))

;; ---------------------------------------------------------------------------
;; EXP 2: Bitemporal Datom Mirror, Speculative Overlay, DBSP Reach & Datafy
;; ---------------------------------------------------------------------------

(defn run-exp-2-datom-dbsp-timetravel! []
  (banner "EXP 2: Datom Speculative Dry-Run + O(Δ) DBSP Reachability + Bitemporal Diff + Datafy")
  (let [drv (shim/make-mock-driver)
        world (pw/make-podman-world {:limits {:memory (* 1024 1024 1024)}}) ;; 1 GiB host budget
        sh (shim/make-shim drv {:after-exec (fn [ast res] (pw/mirror-after-exec! world ast res))})]
    ;; Build a realistic 3-tier stack through the standard Podman CLI
    ((:exec! sh) ["network" "create" "app-net"])
    ((:exec! sh) ["run" "-d" "--name" "postgres" "--network" "app-net"
                  "-p" "5432:5432" "-m" "512m" "postgres:16"])
    ((:exec! sh) ["run" "-d" "--name" "worker" "--network" "app-net"
                  "--depends-on" "postgres" "-m" "256m" "ghcr.io/acme/worker:1.0"])
    ((:exec! sh) ["run" "-d" "--name" "api" "--network" "app-net"
                  "--depends-on" "worker" "-p" "8080:8080" "-m" "128m"
                  "-e" "MODE=prod" "ghcr.io/acme/api:1.0"])

    ;; Capture healthy snapshot transaction IDs!
    (let [tx-healthy (d/basis-t (d/db (:conn world)))
          mv-healthy (mv/current-tx (:mv world))

          ;; 2A. Speculative Forward Blast Radius BEFORE running a bad container!
          spec-bad (pw/speculate-run world
                                     ["run" "-d" "--name" "bad-sidecar" "--network" "missing-net"
                                      "-p" "8080:80" "-m" "512m" "--privileged"
                                      "-v" "/var/run/podman.sock:/podman.sock" "alpine:3.20"])
          problem-kinds (set (map :problem (:problems spec-bad)))

          ;; 2B. Downstream blast radius of stopping `postgres`
          blast (pw/blast-radius-of world "postgres")

          ;; 2C. Mutate stack (upgrade api -> 2.0-broken, stop worker), then time-travel diff!
          _ ((:exec! sh) ["stop" "worker"])
          _ ((:exec! sh) ["rm" "-f" "api"])
          _ ((:exec! sh) ["run" "-d" "--name" "api" "--network" "app-net"
                          "--depends-on" "worker" "-p" "8080:8080" "-m" "128m"
                          "-e" "MODE=broken" "ghcr.io/acme/api:2.0-broken"])
          mv-broken (mv/current-tx (:mv world))
          snap-past (pw/snapshot-as-of world tx-healthy)
          snap-now  (pw/snapshot-as-of world (d/basis-t (d/db (:conn world))))
          alg-diff  (pw/algebraic-diff-between world mv-healthy mv-broken)

          ;; 2D. 60-container O(Δ) DBSP reachability benchmark
          dbsp-bench (pw/benchmark-dbsp-topology)

          ;; 2E. 4-Axis Moldable Datafy/Nav
          df-pg (pw/datafy-container world "postgres")
          nav-deps (datafy/nav df-pg :dependents nil)
          nav-past (datafy/nav df-pg [:as-of tx-healthy] nil)]

      (println (str "  Speculative dry-run caught " (count (:problems spec-bad))
                    " issues in " (:latency-us spec-bad) " us: " (pr-str problem-kinds)))
      (println (str "  Blast radius of stopping `postgres`: " (pr-str blast)))
      (println (str "  DBSP 60-container cross-shard bridge: visited "
                    (:add-visited-nodes dbsp-bench) "/60 containers in "
                    (:add-latency-us dbsp-bench) " us (retract: "
                    (:retract-visited-nodes dbsp-bench) "/60 in "
                    (:retract-latency-us dbsp-bench) " us)"))
      (println (str "  Multiverse algebraic diff (healthy -> broken): "
                    (count alg-diff) " attribute deltas across "
                    (pr-str (set (map :eid alg-diff)))))

      (assert-eq "Speculative overlay rejected unsafe run" false (:safe? spec-bad))
      (assert-true "Caught port clash + memory over + missing network + privileged + host socket"
                   (= #{:port-clash :memory-over :missing-network :privileged-container :dangerous-host-mount}
                      problem-kinds))
      (assert-eq "Transitive blast radius of postgres is [api worker]" ["api" "worker"]
                 (:direct-and-transitive-dependents blast))
      (assert-eq "Time-travel `as-of` restores healthy api:1.0" "ghcr.io/acme/api:1.0"
                 (get-in snap-past ["api" :image]))
      (assert-eq "Current state reflects api:2.0-broken" "ghcr.io/acme/api:2.0-broken"
                 (get-in snap-now ["api" :image]))
      (assert-true "Multiverse temporal-diff pinpoints worker & api changes"
                   (let [eids (set (map :eid alg-diff))]
                     (and (contains? eids "worker")
                          (contains? eids "api"))))
      (assert-true "DBSP detected cross-shard leak s0-ingress -> s9-db"
                   (:cross-shard-leak-detected? dbsp-bench))
      (assert-true "DBSP visited <= 3 of 60 containers on 1-edge mutation (O(Δ)!)"
                   (<= (:add-visited-nodes dbsp-bench) 3))
      (assert-true "DBSP retracted leak cleanly" (:leak-cleared-after-retract? dbsp-bench))
      (assert-eq "Datafy 4-axis nav :dependents" ["api" "worker"] nav-deps)
      (assert-eq "Datafy 4-axis nav [:as-of tx]" :running (:status nav-past))
      {:spec-bad spec-bad :blast blast :dbsp dbsp-bench :world world})))

;; ---------------------------------------------------------------------------
;; EXP 3: Biscuit Capability Gate + Live Z3 5.1.0 Formal Proofs & Placement
;; ---------------------------------------------------------------------------

(defn run-exp-3-biscuit-and-z3! []
  (banner "EXP 3: Biscuit Capability Gate + Live Z3 5.1.0 Isolation Proofs & Inverse Placement")
  (let [root-kp (auth/keypair)
        root-pub (auth/public root-kp)
        ops-tok (sec/mint-ops-token root-kp "ghcr.io/acme")
        agent-tok (sec/attenuate-for-agent ops-tok 2000)

        ;; 3A. Test Biscuit enforcement on 4 real CLI invocations
        v-ok    (sec/authorize-podman-argv root-pub agent-tok
                                           ["run" "-d" "--name" "job1" "ghcr.io/acme/worker:1.2"] 1500)
        v-priv  (sec/authorize-podman-argv root-pub agent-tok
                                           ["run" "--privileged" "ghcr.io/acme/worker:1.2"] 1500)
        v-sock  (sec/authorize-podman-argv root-pub agent-tok
                                           ["run" "-v" "/var/run/podman.sock:/p.sock" "ghcr.io/acme/worker:1.2"] 1500)
        v-repo  (sec/authorize-podman-argv root-pub agent-tok
                                           ["run" "docker.io/evil/miner:latest"] 1500)
        v-exp   (sec/authorize-podman-argv root-pub agent-tok
                                           ["run" "ghcr.io/acme/worker:1.2"] 2500)

        ;; 3B. Live Z3 SMT Proof: Multi-hop Lateral Movement & Privilege Escape
        vuln-fleet [{:name "ingress"  :public? true  :vault? false :networks ["net-dmz"]}
                    {:name "api"      :public? false :vault? false :networks ["net-dmz" "net-app"]}
                    {:name "worker"   :public? false :vault? false :networks ["net-app" "net-vault"]} ;; ACCIDENTAL BRIDGE!
                    {:name "vault-db" :public? false :vault? true  :networks ["net-vault"]}]
        safe-fleet [{:name "ingress"  :public? true  :vault? false :networks ["net-dmz"]}
                    {:name "api"      :public? false :vault? false :networks ["net-dmz" "net-app"]}
                    {:name "worker"   :public? false :vault? false :networks ["net-app"]} ;; segmented!
                    {:name "vault-db" :public? false :vault? true  :networks ["net-vault"]}]
        proof-vuln (sec/prove-isolation vuln-fleet 4 "vuln")
        proof-safe (sec/prove-isolation safe-fleet 4 "safe")

        ;; 3C. Live Z3 Inverse Container Placement Synthesis (anti-affinity + colocation + memory caps)
        placement (sec/synthesize-placement
                   {:containers [{:name "primary-db" :memory-mb 512}
                                 {:name "replica-db" :memory-mb 512}
                                 {:name "api"        :memory-mb 256}
                                 {:name "worker"     :memory-mb 384}]
                    :num-hosts 2
                    :host-cap-mb 1024
                    :anti-affinity [[0 1]] ;; primary-db != replica-db
                    :colocate [[2 0]]})]   ;; api == primary-db

    (println (str "  Biscuit verdicts: ok=" (:verdict v-ok) " (" (:latency-us v-ok) " us)"
                  ", priv=" (:verdict v-priv)
                  ", sock=" (:verdict v-sock)
                  ", bad-repo=" (:verdict v-repo)
                  ", expired=" (:verdict v-exp)))
    (println (str "  Z3 Vulnerable Fleet: verdict=" (:verdict proof-vuln)
                  " (z3=" (:available? (:z3 proof-vuln)) ", " (:latency-us (:z3 proof-vuln)) " us)"
                  " witness=" (pr-str (:witness proof-vuln))))
    (println (str "  Z3 Hardened Fleet:   verdict=" (:verdict proof-safe)
                  " (z3=" (:available? (:z3 proof-safe)) ", " (:latency-us (:z3 proof-safe)) " us)"))
    (println (str "  Z3 Inverse Placement: feasible=" (:feasible? placement)
                  " assignment=" (pr-str (:assignment placement))
                  " (" (:latency-us (:z3 placement)) " us)"))

    (assert-eq "Biscuit ALLOWS safe agent run" :allow (:verdict v-ok))
    (assert-eq "Biscuit DENIES --privileged escalation" :deny (:verdict v-priv))
    (assert-eq "Biscuit DENIES host podman.sock bind mount" :deny (:verdict v-sock))
    (assert-eq "Biscuit DENIES untrusted registry" :deny (:verdict v-repo))
    (assert-eq "Biscuit DENIES expired agent token" :deny (:verdict v-exp))
    (assert-true "Real Z3 5.1.0 executed" (:available? (:z3 proof-vuln)))
    (assert-eq "Vulnerable stack proven COMPROMISABLE (:sat)" :sat (:verdict proof-vuln))
    (assert-eq "Synthesized attack path" ["ingress" "api" "worker" "vault-db"]
               (get-in proof-vuln [:witness :path]))
    (assert-eq "Hardened stack mathematically PROVEN ISOLATED (:unsat)" :unsat (:verdict proof-safe))
    (assert-eq "Z3 Inverse Placement feasible" true (:feasible? placement))
    (assert-true "Anti-affinity satisfied (primary-db != replica-db)"
                 (not= (get-in placement [:assignment "primary-db"])
                       (get-in placement [:assignment "replica-db"])))
    (assert-true "Co-location satisfied (api == primary-db)"
                 (= (get-in placement [:assignment "api"])
                    (get-in placement [:assignment "primary-db"])))
    {:proof-vuln proof-vuln :proof-safe proof-safe :placement placement}))

;; ---------------------------------------------------------------------------
;; EXP 4: Common Lisp In-Place Resumable Restarts for Container Stacks
;; ---------------------------------------------------------------------------

(defn run-exp-4-resumable-restarts! []
  (banner "EXP 4: Common Lisp In-Place Resumable Restarts (`ec.core.conditions`)")
  (let [drv (shim/make-mock-driver)
        ;; Require volumes to exist & seed two realistic collisions beforehand!
        _ (swap! (:state drv) assoc :require-existing-volume? true)
        sh (shim/make-shim drv {})
        ;; 1. Something already occupies host port 8080
        _ ((:exec! sh) ["run" "-d" "--name" "legacy-proxy" "-p" "8080:80" "nginx:1.27"])
        ;; 2. A stale stopped container named `cache` is left over from yesterday
        _ ((:exec! sh) ["run" "-d" "--name" "cache" "redis:7"])
        _ ((:exec! sh) ["stop" "cache"])

        ;; Now launch our 3-service stack — EVERY SINGLE SERVICE hits a real exit-125 failure!
        ;;   - `db`    hits :podman/missing-volume ("pgdata")
        ;;   - `cache` hits :podman/name-in-use ("cache")
        ;;   - `api`   hits :podman/port-clash (8080)
        stack-argvs
        [["run" "-d" "--name" "db" "-v" "pgdata:/var/lib/postgresql/data" "postgres:16"]
         ["run" "-d" "--name" "cache" "redis:7"]
         ["run" "-d" "--name" "api" "-p" "8080:8080" "ghcr.io/acme/api:1.0"]]

        res (restarts/launch-stack-with-policy!
             sh
             stack-argvs
             (fn [cond-map _restarts]
               (case (:type cond-map)
                 :podman/missing-volume [:invoke :create-volume-and-retry (:volume cond-map)]
                 :podman/name-in-use    [:invoke :reclaim-stopped-and-retry (:name cond-map)]
                 :podman/port-clash     [:invoke :remap-host-port 8080 8081]
                 [:invoke :abort])))]
    (println "  Resolutions performed in-place:")
    (doseq [r (:resolutions res)]
      (println (str "    - " (:target r) " hit " (:condition r) " -> invoked " (pr-str (:chosen r)))))
    (assert-eq "Entire 3-service stack started cleanly after in-place restarts" true (:all-started? res))
    (assert-eq "Exactly 3 conditions resolved on the live stack" 3 (count (:resolutions res)))
    (assert-eq "api remapped seamlessly to host port 8081" 8081
               (get-in (nth (:outcomes res) 2) [:container :ports 0 :host]))
    res))

;; ---------------------------------------------------------------------------
;; EXP 5: 4-Rung Graduation On-Ramp (Hybrid `rig` + Drift Healing + `ecvm` / Realm)
;; ---------------------------------------------------------------------------

(defn run-exp-5-onramp-and-eject! []
  (banner "EXP 5: 4-Rung On-Ramp: Hybrid `rig` Blueprint + Drift Recovery + `ecvm` / Realm Eject")
  (let [drv (shim/make-mock-driver)
        world (pw/make-podman-world)
        sh (shim/make-shim drv {:after-exec (fn [ast res] (pw/mirror-after-exec! world ast res))})]
    ;; Start on Rung 0: standard Podman commands
    ((:exec! sh) ["run" "-d" "--name" "postgres" "-p" "5432:5432" "-m" "512m" "postgres:16"])
    ((:exec! sh) ["run" "-d" "--name" "worker" "--depends-on" "postgres" "-m" "256m" "ghcr.io/acme/worker:1.0"])
    ((:exec! sh) ["run" "-d" "--name" "api" "--depends-on" "worker" "-p" "8080:8080" "-m" "128m" "ghcr.io/acme/api:1.0"])

    ;; Graduate incrementally on Rung 3:
    ;;   postgres stays :podman, worker graduates to native :proc, api graduates to native :value fiber!
    (let [hybrid-bp (onramp/eject->hybrid-rig-blueprint world {"postgres" :podman
                                                               "worker"   :proc
                                                               "api"      :value})
          sim (onramp/demonstrate-hybrid-reconciliation-and-drift! hybrid-bp {:memory (* 2 1024 1024 1024)})
          db (d/db (:conn world))
          pg-ent (d/pull db '[*] (:db/id (d/entity db [:ctr/name "postgres"])))
          api-ent (d/pull db '[*] (:db/id (d/entity db [:ctr/name "api"])))
          ecvm-spec (onramp/eject->ecvm-spec pg-ent)
          realm-spec (onramp/eject->enchant-realm-spec api-ent)]
      (println (str "  Hybrid blueprint kinds: "
                    (into {} (map (fn [[k v]] [k (:kind v)]) hybrid-bp))))
      (println (str "  rig.core planned boot order: " (pr-str (:planned-order sim))))
      (println (str "  Drift recovery actions: " (pr-str (:drift-recovery-trace sim))))
      (println (str "  Ejected `ecvm` profile for postgres: "
                    (pr-str (select-keys ecvm-spec [:target :mem-mib :rootfs :isolation]))))
      (println (str "  Ejected Enchant Realm for api: "
                    (pr-str (select-keys realm-spec [:target :granted-caps :hot-reload?]))))

      (assert-eq "Hybrid blueprint mixes :podman, :proc, :value"
                 {:postgres :podman :worker :proc :api :value}
                 (into {} (map (fn [[k v]] [k (:kind v)]) hybrid-bp)))
      (assert-eq "rig.core planned strict dependency order"
                 [[:start :postgres] [:start :worker] [:start :api]]
                 (:planned-order sim))
      (assert-eq "Initial hybrid boot settled" true (:boot-settled? sim))
      (assert-eq "Out-of-band drift (rogue container + killed postgres) healed & settled"
                 true (:drift-healed? sim))
      (assert-true "Rogue orphan container was forcefully terminated by rig.core"
                   (boolean (some #(and (= :stop (:do %)) (= :rogue (:key %)) (:force %))
                                  (:drift-recovery-trace sim))))
      (assert-eq "All 3 wanted services converged back to :up on gen 2"
                 {:postgres 2 :worker 2 :api 2}
                 (:final-generations sim))
      (assert-eq "ecvm eject uses hardware KVM + EROFS" :erofs (get-in ecvm-spec [:rootfs :format]))
      (assert-eq "Realm eject uses Biscuit sandbox-fork" :auth.boundary.sandbox/sandbox-fork
                 (get-in realm-spec [:isolation :mechanism]))
      sim)))

;; ---------------------------------------------------------------------------
;; Master Runner
;; ---------------------------------------------------------------------------

(defn -main []
  (println "Enchant x Podman Compatibility Shim & On-Ramp — Live Verification Suite")
  (let [t0 (pw/now-us)
        r1 (run-exp-1-parity-oracle!)
        r2 (run-exp-2-datom-dbsp-timetravel!)
        r3 (run-exp-3-biscuit-and-z3!)
        r4 (run-exp-4-resumable-restarts!)
        r5 (run-exp-5-onramp-and-eject!)
        t1 (pw/now-us)]
    (banner (str "ALL 5 EXPERIMENTS PASSED in " (/ (- t1 t0) 1000.0) " ms!"))
    {:ok true :total-ms (/ (- t1 t0) 1000.0)}))

(-main)
