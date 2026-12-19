(ns core.podman-workbench-test
  "Pure-Enchant end-to-end test of the live Moldable Podman Workbench (Web + TUI)."
  (:require [clojure.string :as str]
            [dev.mesh.podman-workbench :as pwb]
            [dev.test :as t]
            [ui.render.session :as live]))

;; 1. Live HTTP Web Workbench + Dev Pin + Interactive Event Flows
(let [h (pwb/start-web! {:host "127.0.0.1" :port 0 :initial-tab :fleet})
      url (:url h)
      sess (:session h)]
  (try
    (let [r-html (ec.http/request {:method "GET" :url url :timeout-ms 3000})]
      (t/assert-eq! "podman workbench HTTP 200" (:status r-html) 200)
      (t/assert-eq! "renders Enchant x Podman title"
                    (str/includes? (:body r-html) "Enchant × Podman Moldable Workbench") true)
      (t/assert-eq! "renders reified postgres container"
                    (str/includes? (:body r-html) "postgres:16-alpine") true)
      (t/assert-eq! "injects native Dev Pin overlay"
                    (str/includes? (:body r-html) "/__ec/devpin.js") true))

    ;; Speculate unsafe sidecar
    (live/dispatch! sess [:pw/speculate :unsafe-sidecar])
    (t/assert-eq! "unsafe sidecar flagged unsafe"
                  (get-in @(:state h) [:speculation :result :safe?]) false)
    (t/assert-eq! "speculate caught >= 3 hazards"
                  (>= (count (get-in @(:state h) [:speculation :result :problems])) 3) true)

    ;; Speculate stop postgres blast radius
    (live/dispatch! sess [:pw/speculate :stop-postgres])
    (t/assert-eq! "stop postgres blast radius includes api & worker"
                  (get-in @(:state h) [:speculation :blast :dependents]) ["api" "worker"])

    ;; Live Z3 5.1.0 Formal Isolation Proof: vulnerable (:sat) vs hardened (:unsat)
    (live/dispatch! sess [:pw/prove :vulnerable])
    (t/assert-eq! "vulnerable fleet proven :sat"
                  (get-in @(:state h) [:isolation :verdict]) :sat)
    (t/assert-eq! "attack chain synthesized"
                  (get-in @(:state h) [:isolation :witness]) ["ingress" "api" "worker" "vault-db"])

    (live/dispatch! sess [:pw/prove :hardened])
    (t/assert-eq! "hardened fleet proven :unsat"
                  (get-in @(:state h) [:isolation :verdict]) :unsat)

    ;; Live Common Lisp Resumable Restarts
    (live/dispatch! sess [:pw/restart :podman/port-clash])
    (t/assert-eq! "restart healed port-clash in-place"
                  (:restart (last (:restart-log @(:state h)))) :remap-host-port)

    ;; 4-Rung Graduation Studio
    (live/dispatch! sess [:pw/cycle-mode "worker"])
    (t/assert-eq! "worker graduated :proc -> :value"
                  (get-in @(:state h) [:modes "worker"]) :value)

    ;; Multi-World Epistemic Datalog tab: clock jump, chaos fault & principal diff
    (live/dispatch! sess [:pw/epistemic :clock-jump])
    (t/assert-eq! "clock jump degrades worker@prod-eu to :unknown"
                  (count (get-in @(:state h) [:epistemic :blast :views :running :after-view :unknown-rows])) 1)
    (t/assert-eq! "clock jump preserves 3 prod-us containers as :present"
                  (count (get-in @(:state h) [:epistemic :blast :views :running :after-view :present-rows])) 3)

    (live/dispatch! sess [:pw/epistemic :eu-fault])
    (t/assert-eq! "prod-eu socket fault degrades worker@prod-eu to :unknown"
                  (count (get-in @(:state h) [:epistemic :blast :views :running :after-view :unknown-rows])) 1)

    (live/dispatch! sess [:pw/epistemic :role-diff])
    (t/assert-eq! "principal diff isolates vault-db as :sre-admin only"
                  (mapv second (get-in @(:state h) [:epistemic :principal-diff :only-a])) ["vault-db"])

    ;; Closed-vocabulary datafy action dispatch & Data X-Ray switch
    (live/dispatch! sess [:pw/act [:certify! "postgres"]])
    (t/assert-eq! "dispatch-action! certified postgres via datafy world"
                  (get-in @(:state h) [:last-receipt :ok]) true)
    (t/assert-eq! "Data X-Ray starts off" (boolean (:xray? @(:state h))) false)
    (live/dispatch! sess [:pw/toggle-xray])
    (t/assert-eq! "Data X-Ray toggles on" (boolean (:xray? @(:state h))) true)
    (live/dispatch! sess [:pw/tab :eject])
    (let [r-eject (ec.http/request {:method "GET" :url url :timeout-ms 3000})]
      (t/assert-eq! "eject tab explains distributed supercomputer vision"
                    (str/includes? (:body r-eject) "distributed supercomputer") true))
    (finally
      (pwb/stop-web! h))))

;; 2. Loom TUI Rendering
(let [tui-res (pwb/render-top-tui {:tab :fleet :no-color? true :width 100})]
  (t/assert-eq! "TUI render ok" (:ok tui-res) true)
  (t/assert-eq! "TUI contains workbench title"
                (str/includes? (:tui tui-res) "Enchant × Podman Moldable Workbench") true)
  (t/assert-eq! "TUI contains 4-Axis Moldable Inspector"
                (str/includes? (:tui tui-res) "4-Axis Moldable Inspector: postgres") true))
