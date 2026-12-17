(ns core.mesh-workbench-v2-test
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [datom.world :as world]
            [dev.mesh :as mesh]
            [dev.mesh.workbench :as wb]
            [dev.test :as t]
            [live.dev-pin-native :as dp]
            [live.epistemic :as lepi]
            [rig.mesh.world :as mworld]
            [ui.render.session :as live]))

;; ── 1. Opt-Out Native Dev Pin Middleware ────────────────────────────────────

(let [base-h (fn [_] {:status 200 :headers {"content-type" "text/html"} :resp-body "<html><head></head><body>ok</body></html>"})
      h-on (dp/wrap-handler base-h {})
      h-off (dp/wrap-handler base-h {:dev-pin false})
      r-html (h-on {:path "/"})
      r-css (h-on {:path "/__ec/devpin.css"})
      r-js (h-on {:path "/__ec/devpin.js"})
      r-off (h-off {:path "/"})]
  (t/assert-eq! "dev-pin injects CSS & JS by default in dev"
                (and (str/includes? (:resp-body r-html) "/__ec/devpin.css")
                     (str/includes? (:resp-body r-html) "/__ec/devpin.js"))
                true)
  (t/assert-eq! "dev-pin serves CSS 200" (:status r-css) 200)
  (t/assert-eq! "dev-pin serves JS 200" (:status r-js) 200)
  (t/assert-eq! "opt-out :dev-pin false injects zero bytes"
                (str/includes? (:resp-body r-off) "/__ec/devpin.js") false))

;; ── 2. `live.epistemic` Speculative Ghost Diff Intents ──────────────────────

(let [env (wb/create-demo-env)
      db0 (d/db (:conn env))
      ev0 (:vip @(:views-atom env))
      sock0 (lepi/mount-socket :vip ev0
              {:db db0 :conn (:conn env) :views @(:views-atom env) :now (:now env)
               :lenses (:lenses env) :outbox-rules (:outbox-rules env) :code-meta (:code-meta env)})
      sock1 (lepi/handle-intent sock0
              [:intent :world/speculate {:label "Promote Bob"
                                         :tx-data [[:db/add (:bob (:eids env)) :cust/arr 20000]]}])
      sock2 (lepi/handle-intent sock1 [:intent :world/freeze-test {:ns "test.frozen"}])
      sock3 (lepi/handle-intent sock2 [:intent :world/discard {}])]
  (t/assert-eq! "speculate intent computes +1 added" (get-in sock1 [:blast :summary :total-added]) 1)
  (t/assert-eq! "speculate renders ghost added attribute"
                (str/includes? (pr-str (:tree (:projection sock1))) ":data-ec-ghost") true)
  (t/assert-eq! "freeze-test intent generates .ec source"
                (str/includes? (:last-frozen-test sock2) "(ns test.frozen") true)
  (t/assert-eq! "discard clears active speculation" (:blast sock3) nil))

;; ── 3. Live `ec mesh web` Server + Scenarios + Lens Guard + Commit ──────────

(let [h (wb/start-web! {:host "127.0.0.1" :port 0 :initial-scenario :promote-bob})
      url (:url h)
      sess (:session h)]
  (try
    (let [r1 (ec.http/request {:method "GET" :url url :timeout-ms 3000})
          r-css (ec.http/request {:method "GET" :url (str url "/__ec/devpin.css") :timeout-ms 3000})]
      (t/assert-eq! "ec mesh web returns HTTP 200" (:status r1) 200)
      (t/assert-eq! "ec mesh web injects native Dev Pin overlay" (str/includes? (:body r1) "/__ec/devpin.js") true)
      (t/assert-eq! "ec mesh web renders Ghost Diff added rail" (str/includes? (:body r1) "data-ec-ghost=\"added\"") true)
      (t/assert-eq! "ec mesh web renders Blocked Side Effects tray" (str/includes? (:body r1) "data-ec-blocked-tray=\"1\"") true)
      (t/assert-eq! "devpin.css served live HTTP 200" (:status r-css) 200))
    ;; Dispatch time-jump -> verify exact -1 retract & ?1 unknown (no double count!)
    (live/dispatch! sess [:wb/scenario :time-jump])
    (let [b (:blast @(:state h))]
      (t/assert-eq! "time-jump has 1 retracted (Carol)" (get-in b [:summary :total-removed]) 1)
      (t/assert-eq! "time-jump has 1 unknown (Alice)" (get-in b [:summary :total-degraded]) 1))
    ;; Dispatch invalid lens edit -> refused by ec.data.lens invariant!
    (live/dispatch! sess [:wb/lens-edit (:alice (:eids (:env h))) -500])
    (t/assert-eq! "negative ARR lens edit rejected" (get-in @(:state h) [:blast :lens-verdict :ok]) false)
    ;; Dispatch freeze -> generates test source & switches to :frozen tab
    (live/dispatch! sess [:wb/scenario :promote-bob])
    (live/dispatch! sess [:wb/freeze])
    (t/assert-eq! "freeze switches to :frozen tab" (:tab @(:state h)) :frozen)
    (t/assert-eq! "frozen test populated" (string? (:frozen-test @(:state h))) true)
    (finally
      (wb/stop-web! h))))

;; ── 4. `ec mesh top` + `ec mesh speculate --freeze-out` + `rig.mesh.world` ──

(let [top-res (mesh/execute ["top" "--scenario" "time-jump" "--no-color"])
      freeze-path (str "/tmp/ec-mesh-frozen-" (ec.sys/unique-id) ".ec")
      spec-res (mesh/execute ["speculate" "--demo" "--advance-ms" "4500" "--freeze-out" freeze-path])]
  (try
    (t/assert-eq! "ec mesh top ok" (:ok top-res) true)
    (t/assert-eq! "ec mesh top renders TUI string" (string? (:tui top-res)) true)
    (t/assert-eq! "ec mesh speculate ok" (:ok spec-res) true)
    (t/assert-eq! "ec mesh speculate wrote frozen .ec file" (ec.io.files/exists? freeze-path) true)
    (finally
      (try (ec.io.files/rm freeze-path) (catch _ nil)))))

;; ── 5. Distributed `$mesh` World & PII-Redacted Hash-Chained Audit ──────────

(let [reg {:tenants {"acme" {:status :healthy :shredded #{77}}} :audit-log []}
      r1 (mworld/inspect-tenant-safe! reg "acme" "ops-1" {:db/id 77 :cust/email "x@y.io"} 77)
      r2 (mworld/inspect-tenant-safe! (:tenant-reg r1) "acme" "agent-1" {:db/id 88 :cust/email {:ciphertext "ab" :iv "cd"}} 88)]
  (t/assert-eq! "shredded subject masked" (get-in r1 [:entity :cust/email]) "[SHREDDED]")
  (t/assert-eq! "sealed PII masked" (get-in r2 [:entity :cust/email]) "[SEALED-PII]")
  (t/assert-eq! "audit hash chain links r1 -> r2" (get-in r2 [:audit :prev-hash]) (get-in r1 [:audit :hash])))

(println "ALL M26 MULTI-WORLD, SPECULATIVE BLAST RADIUS, DEV PIN & MESH WORKBENCH TESTS PASSED")
