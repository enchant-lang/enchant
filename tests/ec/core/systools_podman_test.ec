(ec.sys/load-file "apps/enchantos/systools/src/systools/podman.ec")

(ns core.systools-podman-test
  "End-to-end Pure-Enchant productization test for `systools.podman` (`ecpod`)
   and durable `rig.podman` Datom worlds."
  (:require [auth :as auth]
            [clojure.string :as str]
            [dev.mesh.podman-workbench :as pwb]
            [dev.test :as t]
            [rig.podman :as rp]
            [systools.podman :as ecpod]))

(let [dir (str "/tmp/ec_systools_podman_test_" (ec.core.time/system-time :nanosecond))]
  (try
    ;; 1. Durable on-disk Datom world survives close + reopen with DBSP reachability hydrated!
    (let [w1 (rp/open-world {:dir dir :limits {:memory (* 1024 1024 1024)}})]
      (rp/record-container! w1 {:name "postgres" :id "pg1" :image "postgres:16"
                                :status :running :memory (* 512 1048576) :ports [5432]
                                :networks ["net-app"]})
      (rp/record-container! w1 {:name "api" :id "api1" :image "ghcr.io/acme/api:1.0"
                                :status :running :memory (* 128 1048576) :ports [8080]
                                :networks ["net-dmz" "net-app"] :depends-on ["postgres"]})
      (rp/close-world! w1))

    (let [w2 (rp/open-world {:dir dir :limits {:memory (* 1024 1024 1024)}})]
      (try
        (t/assert-eq! "durable DBSP blast-radius hydrated after reopen"
                      (:dependents (rp/blast-radius w2 "postgres")) ["api"])

        ;; 2. `ecpod run --ec-dry-run` refuses port clash + privileged + host socket with exit 125
        (let [r-dry (ecpod/execute! ["run" "--ec-dry-run" "-d" "--name" "bad"
                                     "-p" "8080:80" "--privileged" "-m" "512m"
                                     "-v" "/var/run/podman.sock:/p.sock" "alpine:3.20"]
                                    {:world w2})]
          (t/assert-eq! "dry-run exits 125 on hazards" (:exit r-dry) 125)
          (t/assert-eq! "dry-run reports safe?=false" (get-in r-dry [:data :safe?]) false)
          (t/assert-eq! "dry-run caught >= 4 hazards" (>= (count (get-in r-dry [:data :problems])) 4) true))

        ;; 3. `ecpod run --ec-restarts` heals exit-125 port clash IN PLACE via ec.core.conditions!
        (let [calls (atom [])
              fake-exec (fn [argv]
                          (swap! calls conj argv)
                          (if (some #(str/starts-with? % "8080:") argv)
                            {:exit 125 :stdout "" :stderr "Error: port 8080: address already in use\n"}
                            {:exit 0 :stdout "cid_healed_8081\n" :stderr ""}))
              r-heal (ecpod/execute!
                      ["run" "--ec-restarts" "-d" "--name" "api2" "-p" "8080:80" "ghcr.io/acme/api:1.0"]
                      {:world w2
                       :exec-fn fake-exec
                       :restart-policy (fn [c _]
                                         (if (= :podman/port-clash (:type c))
                                           [:invoke :remap-host-port 8080 8081]
                                           [:invoke :abort]))})]
          (t/assert-eq! "resumable run healed exit 125 -> 0" (:exit r-heal) 0)
          (t/assert-eq! "restarted? flag recorded" (get-in r-heal [:data :restarted?]) true)
          (t/assert-eq! "remapped to 8081 on retry"
                        (boolean (some #(str/starts-with? % "8081:") (last @calls))) true))

        ;; 4. Biscuit gate inside `ecpod` blocks escalated run BEFORE exec-fn runs
        (let [kp (auth/keypair)
              pub (auth/public kp)
              tok (rp/attenuate-for-agent (rp/mint-ops-token kp "ghcr.io/acme") 2000)
              ran? (atom false)
              r-deny (ecpod/execute! ["run" "--privileged" "ghcr.io/acme/worker:1.0"]
                                     {:world w2 :root-pub pub :token tok :now-unix 1500
                                      :exec-fn (fn [_] (reset! ran? true) {:exit 0 :stdout "" :stderr ""})})]
          (t/assert-eq! "Biscuit gate blocks --privileged with exit 125" (:exit r-deny) 125)
          (t/assert-eq! "Podman binary never invoked on Biscuit deny" @ran? false))

        ;; 5. `ecpod blast` & `ecpod eject --to rig|ecvm|realm`
        (let [r-bl (ecpod/execute! ["blast" "postgres" "--json"] {:world w2})
              r-ecvm (ecpod/execute! ["eject" "postgres" "--to" "ecvm"] {:world w2})
              r-realm (ecpod/execute! ["eject" "api" "--to" "realm"] {:world w2})]
          (t/assert-eq! "ecpod blast exit 0" (:exit r-bl) 0)
          (t/assert-eq! "ecpod blast dependents" (get-in r-bl [:data :dependents]) ["api"])
          (t/assert-eq! "ecpod eject ecvm target" (get-in r-ecvm [:data :target]) :ecvm/microvm)
          (t/assert-eq! "ecpod eject realm target" (get-in r-realm [:data :target]) :enchant/sandbox-realm))

        ;; 6. Plane C `ecpod sync` reconciles real `podman ps -a --format json` output + Z3 `ecpod prove`
        (let [ps-json (ec.data.json/encode
                       [{"Id" "c1" "Names" ["ingress"] "Image" "nginx:1.27" "State" "running"
                         "Ports" [{"host_port" 443}] "Networks" ["net-dmz"]}
                        {"Id" "c2" "Names" ["worker"] "Image" "ghcr.io/acme/worker:1.0" "State" "running"
                         "Ports" [] "Networks" ["net-dmz" "net-vault"]
                         "Labels" {"enchant.depends-on" "vault-db"}}
                        {"Id" "c3" "Names" ["vault-db"] "Image" "ghcr.io/acme/vault:2.0" "State" "running"
                         "Ports" [] "Networks" ["net-vault"]}])
              r-sync (ecpod/execute! ["sync" "--json"]
                                     {:world w2
                                      :exec-fn (fn [_] {:exit 0 :stdout ps-json :stderr ""})})
              r-prove-vuln (ecpod/execute! ["prove"] {:world w2})]
          (t/assert-eq! "ecpod sync exit 0" (:exit r-sync) 0)
          (t/assert-eq! "ecpod sync synced 3 containers" (get-in r-sync [:data :synced]) 3)
          (t/assert-eq! "ecpod prove catches bridged vault leak (:sat -> exit 1)" (:exit r-prove-vuln) 1)
          (t/assert-eq! "Z3 synthesized attack path ingress->worker->vault-db"
                        (get-in r-prove-vuln [:data :witness]) ["ingress" "worker" "vault-db"]))

        ;; 7. `ecpod top --no-color` Loom TUI snapshot
        (let [r-top (ecpod/execute! ["top" "--no-color"] {:world w2})]
          (t/assert-eq! "ecpod top exit 0" (:exit r-top) 0)
          (t/assert-eq! "ecpod top renders EnchantOS header"
                        (str/includes? (:stdout r-top) "✦ ecpod — EnchantOS Podman Fleet") true)
          (t/assert-eq! "ecpod top renders vault-db"
                        (str/includes? (:stdout r-top) "vault-db") true))

        ;; 8. `ecpod web --port 0` boots live OKLCH Moldable Workbench
        (let [r-web (ecpod/execute! ["web" "--port" "0"] {:world w2})
              h (get-in r-web [:data :handle])]
          (try
            (t/assert-eq! "ecpod web exit 0" (:exit r-web) 0)
            (let [http-r (ec.http/request {:method "GET" :url (:url h) :timeout-ms 3000})]
              (t/assert-eq! "ecpod web serves HTTP 200" (:status http-r) 200))
            (finally
              (pwb/stop-web! h))))

        ;; 9. `ecpod inspect` & `ecpod act` (4-axis datafy/nav + closed-vocabulary actions)
        (let [r-insp (ecpod/execute! ["inspect" "--path" "[[:container \"vault-db\"] :eject-ecvm]"] {:world w2})
              r-act  (ecpod/execute! ["act" "[:eject! \"vault-db\" :realm]"] {:world w2})]
          (t/assert-eq! "ecpod inspect nav-path exit 0" (:exit r-insp) 0)
          (t/assert-eq! "ecpod inspect returns ecvm spec" (get-in r-insp [:data :value :target]) :ecvm/microvm)
          (t/assert-eq! "ecpod act exit 0" (:exit r-act) 0)
          (t/assert-eq! "ecpod act returns realm spec" (get-in r-act [:data :result :target]) :enchant/sandbox-realm))

        ;; 10. `ecpod help`
        (let [r-help (ecpod/execute! ["--help"] {:world w2})]
          (t/assert-eq! "ecpod --help exit 0" (:exit r-help) 0)
          (t/assert-eq! "help lists proxy & eject"
                        (and (str/includes? (:stdout r-help) "ecpod proxy")
                             (str/includes? (:stdout r-help) "ecpod eject")) true))
        (finally
          (rp/close-world! w2))))
    (finally
      (try (ec.sys/cmd "rm" ["-rf" dir] {}) (catch _ nil)))))
