(ns ec.rig.podman-test
  "Pure-Enchant verification of:
     1. First-class `:kind :podman` component supervision inside `rig` alongside `:proc` & `:value`
     2. Generation-scoped `rig.podman/run-argv` compiler & graduation ejectors (`ecvm` / Realm)
     3. Plane B: Live Pure-Enchant `podman.sock` Unix-socket HTTP/1.1 + `Upgrade: tcp` hijack proxy
        with real Biscuit 403 gating, `datom/with` 409 speculative conflict blocking,
        bitemporal Datom mirroring, and DBSP blast-radius tracking."
  (:require [auth :as auth]
            [clojure.datafy :as datafy]
            [clojure.string :as str]
            [clojure.test :refer [deftest is run-ns-report]]
            [datom :as d]
            [rig :as rig]
            [rig.mesh.inspect :as minspect]
            [rig.podman :as rp]
            [rig.store :as store]))

(defn start-api [_cfg needs]
  {:worker (get needs :worker)})

(defn api-handle [inst msg]
  [:podman-hybrid-ok (:rig/key (:worker inst)) msg])

;; ---------------------------------------------------------------------------
;; 1. Live `:kind :podman` + `:kind :proc` + `:kind :value` inside `rig`
;; ---------------------------------------------------------------------------

(deftest kind-podman-live-rig
  (let [h (rig/open {:limits {:memory 1073741824}})
        ;; `:db` uses `:kind :podman` with explicit `:argv` (representing a managed container process)
        bp {:db     {:kind :podman
                     :image "postgres:16-alpine"
                     :argv ["/bin/sh" "-c" "exec sleep 6191"]
                     :ports [5432]
                     :memory 536870912}
            :worker {:kind :proc
                     :argv ["/bin/sh" "-c" "exec sleep 6192"]
                     :needs [:db]
                     :memory 134217728}
            :api    {:kind :value
                     :start 'ec.rig.podman-test/start-api
                     :handle 'ec.rig.podman-test/api-handle
                     :needs [:worker]
                     :ports [8080]
                     :memory 134217728}}]
    (try
      (is (= [:db :worker :api] (mapv :key (:actions (rig/plan h bp)))))
      (rig/apply! h bp)
      (is (rig/await h 5000))
      (is (= {:db :up :worker :up :api :up} (rig/status h)))
      (let [db-info (rig/info h :db)
            db-addr (rig/address h :db)]
        (is (= :podman (:kind db-info)))
        (is (= "postgres:16-alpine" (:image db-info)))
        (is (str/starts-with? (:container-name db-info) "rig-"))
        (is (= :podman (:kind db-addr)))
        (is (= (:container-name db-info) (:container-name db-addr))))
      (is (= [:podman-hybrid-ok :worker :ping] (rig/ask (rig/address h :api) :ping)))
      (is (= #{:worker :api} (store/downstream (rig/db h) :db)))
      (finally
        (rig/close! h)))))

;; ---------------------------------------------------------------------------
;; 2. `rig.podman/run-argv` Compiler & Graduation Ejectors
;; ---------------------------------------------------------------------------

(deftest podman-compiler-and-ejectors
  (let [argv (rp/run-argv "ab12" :postgres 3
                          {:kind :podman
                           :image "postgres:16-alpine"
                           :ports [5432]
                           :memory 536870912
                           :mounts ["pgdata:/var/lib/postgresql/data"]
                           :networks ["app-net"]
                           :env {"POSTGRES_DB" "acme"}})]
    (is (= "podman" (first argv)))
    (is (= "run" (second argv)))
    (is (some #(= % "rig-ab12-postgres-3") argv))
    (is (some #(= % "enchant.rig.key=postgres") argv))
    (is (some #(= % "enchant.rig.gen=3") argv))
    (is (some #(= % "5432:5432") argv))
    (is (some #(= % "postgres:16-alpine") argv)))
  (let [ctr {:ctr/name "postgres" :ctr/image "postgres:16" :ctr/memory 536870912
             :ctr/host-port [5432] :ctr/depends-on ["storage"]}
        ecvm-s (rp/eject->ecvm-spec ctr)
        realm-s (rp/eject->realm-spec ctr)]
    (is (= :ecvm/microvm (:target ecvm-s)))
    (is (= :erofs (get-in ecvm-s [:rootfs :format])))
    (is (= 512 (:mem-mib ecvm-s)))
    (is (= :enchant/sandbox-realm (:target realm-s)))
    (is (= :auth.boundary.sandbox/sandbox-fork (get-in realm-s [:isolation :mechanism])))))

;; ---------------------------------------------------------------------------
;; 3. Plane B: Pure-Enchant `podman.sock` Unix-Socket HTTP/1.1 + Hijack Proxy
;; ---------------------------------------------------------------------------

(defn- start-mock-upstream-podman!
  "Pure-Enchant mock `podman.sock` Unix-socket server speaking Docker Engine / Libpod HTTP/1.1
   plus HTTP `101 Switching Protocols` (`Upgrade: tcp`) hijack stream."
  [sock-path]
  (when (ec.io.files/exists? sock-path)
    (ec.io.files/rm sock-path))
  (let [srv (elem (ec.io.net/listen-unix sock-path :raw) 1)
        stop? (atom false)
        seen (atom [])
        fiber (spawn
               (fn []
                 (try
                   (loop []
                     (when-not @stop?
                       (let [acc (try (ec.io.net/accept srv) (catch _ nil))
                             c (when (and (tuple? acc) (= :ok (elem acc 0))) (elem acc 1))]
                         (when c
                           (if @stop?
                             (try (ec.io.net/close c) (catch _ nil))
                             (spawn
                              (fn []
                                (try
                                  (let [r (ec.io.net/recv c 0 3000)
                                        raw (when (and (tuple? r) (= :ok (elem r 0))) (elem r 1))]
                                    (when (string? raw)
                                      (let [first-line (first (str/split raw #"\r\n"))
                                            parts (str/split first-line #" ")
                                            method (nth parts 0 "")
                                            target (nth parts 1 "/")]
                                        (swap! seen conj [method target])
                                        (cond
                                          (str/includes? raw "Upgrade: tcp")
                                          (do
                                            (ec.io.net/send c "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
                                            (let [r2 (ec.io.net/recv c 0 3000)]
                                              (when (and (tuple? r2) (= :ok (elem r2 0)))
                                                (ec.io.net/send c (str "echo:" (elem r2 1))))))

                                          (= target "/_ping")
                                          (ec.io.net/send c "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

                                          (and (= method "POST") (str/includes? target "/containers/create"))
                                          (let [body "{\"Id\":\"cid_mock_123456\",\"Warnings\":[]}\n"]
                                            (ec.io.net/send c (str "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: " (count body) "\r\n\r\n" body)))

                                          (and (= method "POST") (str/includes? target "/start"))
                                          (ec.io.net/send c "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")

                                          :else
                                          (ec.io.net/send c "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")))))
                                  (finally
                                    (try (ec.io.net/close c) (catch _ nil))))))))
                         (when-not @stop? (recur)))))
                   (finally
                     (try (ec.io.net/close srv) (catch _ nil))))))]
    {:sock sock-path :server srv :stop? stop? :seen seen :fiber fiber}))

(defn- stop-mock-upstream! [u]
  (reset! (:stop? u) true)
  (try
    (let [c (ec.io.net/connect-unix (:sock u) :raw)]
      (when (and (tuple? c) (= :ok (elem c 0))) (ec.io.net/close (elem c 1))))
    (catch _ nil))
  (try (ec.io.net/close (:server u)) (catch _ nil))
  (ec.system.process/sleep 20)
  (when (ec.io.files/exists? (:sock u))
    (try (ec.io.files/rm (:sock u)) (catch _ nil))))

(deftest plane-b-unix-socket-http-and-hijack-proxy
  (let [uid (ec.sys/unique-id)
        up-sock (str "/tmp/ec_rig_podman_up_" uid ".sock")
        px-sock (str "/tmp/ec_rig_podman_px_" uid ".sock")
        upstream (start-mock-upstream-podman! up-sock)
        world (rp/open-world {:limits {:memory (* 1024 1024 1024)}})
        root-kp (auth/keypair)
        root-pub (auth/public root-kp)
        ops-tok (rp/mint-ops-token root-kp "ghcr.io/acme")
        agent-tok (rp/attenuate-for-agent ops-tok 2000)
        proxy (rp/start-socket-proxy!
               {:listen-sock px-sock
                :upstream-sock up-sock
                :world world
                :root-pub root-pub
                :token-fn (fn [_req] agent-tok)
                :now-fn (fn [] 1500)
                :strict-speculate? true})]
    (try
      ;; 1. GET /_ping passes straight through
      (let [r-ping (rp/unix-http-request px-sock "GET" "/_ping")]
        (is (= 200 (:status r-ping)))
        (is (= "OK" (:body r-ping))))

      ;; 2. Safe POST /v1.45/containers/create -> 201 Created + mirrored to Datom!
      (let [body-db (ec.data.json/encode
                     {"Image" "ghcr.io/acme/postgres:16"
                      "HostConfig" {"Memory" 536870912
                                    "Privileged" false
                                    "PortBindings" {"5432/tcp" [{"HostPort" "5432"}]}}})
            r-db (rp/unix-http-request px-sock "POST" "/v1.45/containers/create?name=db" body-db {"Content-Type" "application/json"})]
        (is (= 201 (:status r-db)))
        (let [ent (d/entity (d/db (:conn world)) [:ctr/name "db"])]
          (is (some? ent))
          (is (= :created (:ctr/status (d/pull (d/db (:conn world)) '[:ctr/status] (:db/id ent)))))))

      ;; 3. POST /v1.45/containers/db/start -> 204 No Content + Datom status => :running!
      (let [r-start (rp/unix-http-request px-sock "POST" "/v1.45/containers/db/start")]
        (is (= 204 (:status r-start)))
        (let [ent (d/entity (d/db (:conn world)) [:ctr/name "db"])]
          (is (= :running (:ctr/status (d/pull (d/db (:conn world)) '[:ctr/status] (:db/id ent)))))))

      ;; 4. Safe dependent container `api` -> updates DBSP blast radius of `db`!
      (let [body-api (ec.data.json/encode
                      {"Image" "ghcr.io/acme/api:1.0"
                       "Labels" {"enchant.depends-on" "db"}
                       "HostConfig" {"Memory" 134217728
                                     "PortBindings" {"8080/tcp" [{"HostPort" "8080"}]}}})
            r-api (rp/unix-http-request px-sock "POST" "/v1.45/containers/create?name=api" body-api {"Content-Type" "application/json"})]
        (is (= 201 (:status r-api)))
        (is (= ["api"] (:dependents (rp/blast-radius world "db"))))
        (is (= ["api"] (datafy/nav (rp/datafy-container world "db") :dependents nil))))

      (let [upstream-count-before (count @(:seen upstream))]
        ;; 5. Biscuit Gate BLOCKS --privileged container with 403 BEFORE upstream sees it!
        (let [body-priv (ec.data.json/encode
                         {"Image" "ghcr.io/acme/worker:1.0"
                          "HostConfig" {"Privileged" true}})
              r-priv (rp/unix-http-request px-sock "POST" "/v1.45/containers/create?name=priv" body-priv {"Content-Type" "application/json"})]
          (is (= 403 (:status r-priv)))
          (is (= upstream-count-before (count @(:seen upstream)))))

        ;; 6. Biscuit Gate BLOCKS podman.sock host mount with 403 BEFORE upstream sees it!
        (let [body-sock (ec.data.json/encode
                         {"Image" "ghcr.io/acme/worker:1.0"
                          "HostConfig" {"Binds" ["/var/run/podman.sock:/p.sock"]}})
              r-sock (rp/unix-http-request px-sock "POST" "/v1.45/containers/create?name=sock" body-sock {"Content-Type" "application/json"})]
          (is (= 403 (:status r-sock)))
          (is (= upstream-count-before (count @(:seen upstream)))))

        ;; 7. Speculative Datom dry-run BLOCKS port-5432 clash with 409 BEFORE upstream sees it!
        (let [body-clash (ec.data.json/encode
                          {"Image" "ghcr.io/acme/postgres:16"
                           "HostConfig" {"Memory" 134217728
                                         "PortBindings" {"5432/tcp" [{"HostPort" "5432"}]}}})
              r-clash (rp/unix-http-request px-sock "POST" "/v1.45/containers/create?name=db2" body-clash {"Content-Type" "application/json"})]
          (is (= 409 (:status r-clash)))
          (is (= upstream-count-before (count @(:seen upstream))))))

      ;; 8. Live HTTP 101 Switching Protocols (`Upgrade: tcp`) bidirectional hijack splice!
      (let [cli (elem (ec.io.net/connect-unix px-sock :raw) 1)]
        (try
          (ec.io.net/send cli "POST /v1.45/containers/db/attach HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
          (let [r-101 (ec.io.net/recv cli 0 3000)]
            (is (= :ok (elem r-101 0)))
            (is (str/includes? (elem r-101 1) "101 Switching Protocols"))
            (ec.io.net/send cli "hello-hijack\n")
            (let [r-echo (ec.io.net/recv cli 0 3000)]
              (is (= :ok (elem r-echo 0)))
              (is (= "echo:hello-hijack\n" (elem r-echo 1)))))
          (finally
            (ec.io.net/close cli))))

      (is (= 2 (:blocked-auth @(:stats proxy))))
      (is (= 1 (:blocked-speculate @(:stats proxy))))
      (is (= 1 (:hijacks @(:stats proxy))))
      (finally
        (rp/stop-socket-proxy! proxy)
        (stop-mock-upstream! upstream)))))

;; ---------------------------------------------------------------------------
;; 4. Multi-World Epistemic Datalog & Certified Self-Correcting Container Agents
;; ---------------------------------------------------------------------------

(deftest multiworld-epistemic-and-certified-agents
  (let [w (rp/open-agent-world {:limits {:memory (* 1024 1024 1024)}})]
    (rp/record-container! w {:name "postgres" :id "pg1" :image "postgres:16" :host "prod-us"
                             :status :running :memory (* 512 1048576) :ports [5432]})
    (rp/record-container! w {:name "worker" :id "wk1" :image "ghcr.io/acme/worker:1.2" :host "prod-eu"
                             :status :running :memory (* 256 1048576)})
    (rp/record-container! w {:name "vault-db" :id "vt1" :image "ghcr.io/acme/vault:2.0" :host "prod-us"
                             :status :running :memory (* 128 1048576)})
    (let [w-eid (:db/id (d/entity (d/db (:conn w)) [:ctr/name "worker"]))
          views (rp/epistemic-views w {:now 1000
                                       :entity-coverages {[w-eid :ctr/status] {:complete? true :expires-at 4000}}
                                       :scope-coverages {["prod-eu" :ctr/status] {:complete? true :expires-at 9000}
                                                         ["prod-us" :ctr/status] {:complete? true :expires-at 90000}}})
          ;; 1. Zero-write clock jump (+4500ms -> t=5500): ONLY worker degrades to :unknown!
          jump (rp/speculate-multiworld w {:views views :now 1000 :advance-time-ms 4500
                                           :peers [{:id "prod-us" :role :leader :reachable? true}
                                                   {:id "prod-eu" :role :follower :reachable? false}]})
          after-run (get-in jump [:blast :views :running :after-view])
          ;; 2. Chaos fault on prod-eu podman.sock -> surgical degradation
          chaos (rp/speculate-multiworld w {:views views :now 1000
                                            :coverage-faults {:scope {["prod-eu" :ctr/status] {:error :socket-unreachable}}}})
          ;; 3. Principal diff: :sre-admin vs :coding-agent (hides vault-db)
          pdiff (rp/speculate-multiworld w {:views views :now 1000
                                            :principal-diff {:a :sre-admin :pred-a (fn [_] true)
                                                             :b :coding-agent :pred-b (fn [[_ nm _ _]] (not= nm "vault-db"))}})
          ;; 4. Proof-carrying certified container action + auto-cancellation on expiry!
          wk-row (first (filter #(= "worker" (second %)) (:present-rows (:running views))))
          cert (rp/certify-running-container (:running views) wk-row 1000)
          _ (is (= :present (:epistemic cert)))
          _ (is (= 4000 (:valid-until cert)))
          ;; Fail-closed at t=5000 (past valid-until=4000): refused BEFORE emitting outbox!
          refused? (try
                     (rp/commit-certified-action! w "sre-expired" "cmd-exp" cert {:op :restart :target "worker"} 5000)
                     false
                     (catch e (= :belief-invalid (:kind (ex-data e)))))
          ;; Valid commit at t=1500, then reconcile at t=5000 -> auto-invalidated to :needs-replan!
          _ (rp/commit-certified-action! w "sre-live" "cmd-1" cert {:op :restart :target "worker"} 1500)
          reconciled (rp/reconcile-agent-actions! w 5000)]
      (is (= 1 (count (:unknown-rows after-run))))
      (is (= 2 (count (:present-rows after-run))))
      (is (= 1 (count (get-in chaos [:blast :views :running :after-view :unknown-rows]))))
      (is (= ["vault-db"] (mapv second (get-in pdiff [:principal-diff :only-a]))))
      (is (string? (:frozen-test jump)))
      (is (some? (:mesh-db jump)))
      (is (= true refused?))
      (is (= 1 (count (:invalidated reconciled))))
      (is (= "sre-live" (:agent-id (first (:invalidated reconciled)))))

      ;; 5. Full 4-axis datafy-world / nav-path / dispatch-action! / rig.mesh.inspect synergy!
      (let [dw (rp/datafy-world w {:now 1000 :views views
                                   :peers [{:id "prod-us" :role :leader :reachable? true}
                                           {:id "prod-eu" :role :follower :reachable? false}]})
            pg-df (rp/nav-path dw [[:container "postgres"]])
            pg-ep (rp/nav-path dw [[:container "postgres"] :epistemic])
            pg-tl (rp/nav-path dw [[:container "postgres"] :timeline])
            pg-ecvm (rp/nav-path dw [[:container "postgres"] :eject-ecvm])
            mesh-df (minspect/datafy-mesh {:node "mesh-1" :podman w :now 1000 :views views})
            mesh-pod (datafy/nav mesh-df :podman nil)
            act-eject (rp/dispatch-action! w [:eject! "postgres" :ecvm])
            act-cert  (rp/dispatch-action! w [:certify! "postgres"] {:now 1000 :views views})]
        (is (= :podman/world (:datom.inspect/kind (datafy/datafy dw))))
        (is (= "postgres" (:name (datafy/datafy pg-df))))
        (is (= :present (:state pg-ep)))
        (is (pos? (count pg-tl)))
        (is (= :ecvm/microvm (:target pg-ecvm)))
        (is (= :podman/world (:datom.inspect/kind (datafy/datafy mesh-pod))))
        (is (= true (:ok act-eject)))
        (is (= :ecvm/microvm (get-in act-eject [:result :target])))
        (is (= true (:ok act-cert)))
        (is (= :present (get-in act-cert [:result :epistemic])))))))

(let [r (run-ns-report "ec.rig.podman-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r)) (println (pr-str (dissoc r :passed))))
  (assert (= 0 (count (:failed r))))
  (assert (= 4 (count (:passed r)))))
