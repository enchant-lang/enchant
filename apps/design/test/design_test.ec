(ns design.design-test
  (:require [clojure.string :as str]
            [dev.source.change :as chg]
            [design :as engine]
            [design.sourcemap :as sm]
            [design.verify :as ds]
            [design.agents :as agents]
            [design.client :as client]
            [design.ux :as ux]))

(let [raw "Sure! Here is your Enchant interface:\n```enchant\n{:title \"Counter\" :state {:n 0} :on-event (fn [s _] (update s :n inc)) :view (fn [s] [:div (str (:n s))])}\n```\nEnjoy!"
      extracted (engine/extract-enchant-source raw)]
  (assert (string? extracted))
  (assert (str/starts-with? extracted "{:title"))
  (assert (str/ends-with? extracted ")}")))

(doseq [[label prompt] engine/STARTER-PROMPTS]
  (let [src (engine/synthesize-for-prompt prompt)
        res (engine/compile-ui-source src nil)]
    (assert (:ok res) (str "Failed to compile starter: " label " -> " (:error res)))
    (let [comp (:ok res)
          tree (engine/normalize-hiccup-events ((:view comp) (:init-state comp)))]
      (assert (vector? tree))
      (assert (= :div (first tree)))
      (assert (str/includes? (get-in comp [:theme :css]) ".design-canvas{"))
      (assert (str/includes? (get-in comp [:theme :css]) "--p-accent-solid-bg:")))))

(let [src (engine/synthesize-for-prompt "Pomodoro focus timer")
      comp (:ok (engine/compile-ui-source src nil))
      s0 (:init-state comp)
      s1 (:ok (engine/dispatch-app-event comp s0 "click" "app:inc" ""))
      s2 (:ok (engine/dispatch-app-event comp s1 "click" "app:toggle" ""))
      s3 (:ok (engine/dispatch-app-event comp s2 "input" "app:draft" "Ship Enchant Design"))
      s4 (:ok (engine/dispatch-app-event comp s3 "click" "app:add-task" ""))]
  (assert (= (+ (:minutes s0) 5) (:minutes s1)))
  (assert (= true (:running? s2)))
  (assert (= (+ (count (:tasks s0)) 1) (count (:tasks s4))))
  (assert (= "Ship Enchant Design" (:text (last (:tasks s4))))))

(let [src (engine/synthesize-for-prompt "Solar microgrid battery controller")
      res (engine/compile-ui-source src {:system :reactor :mode :light :accent-hue 140})]
  (assert (:ok res))
  (assert (= :reactor (get-in res [:ok :system])))
  (assert (= :light (get-in res [:ok :mode])))
  (assert (= 140 (get-in res [:ok :accent-hue]))))

(assert (:error (engine/compile-ui-source "not enchant at all")))
(assert (:error (engine/compile-ui-source "{:title \"No View\" :state {}}")))
(assert (:error (engine/compile-ui-source "{:title \"Bad View\" :state {} :view (fn [_] 42)}")))

;; ── Round 1: Source-Mapped Visual Selection & AST Span Algebra ──────────────
(let [src (engine/synthesize-for-prompt (second (first engine/STARTER-PROMPTS)))
      comp (:ok (engine/compile-ui-source src nil))
      idx (sm/index-source src)
      norm (engine/normalize-hiccup-events ((:view comp) (:init-state comp)))
      ann (sm/annotate-hiccup norm idx "0.0" true)
      h0 (first (:hiccup-nodes idx))
      sel0 (sm/resolve-selection idx "0" (:node-id h0))
      child (sm/walk-selection idx sel0 1)
      spliced (sm/apply-span-edit src sel0 (:snippet sel0))
      reverted (chg/apply-change (:source spliced) (:inverse spliced))]
  (assert (> (count (:hiccup-nodes idx)) 10))
  (assert (string? (get-in ann [1 :data-bl-src])))
  (assert (= "0" (get-in ann [1 :data-design-path])))
  (assert (not= (:node-id sel0) (:node-id child)))
  (assert (= src (:source spliced)))
  (assert (= src reverted))
  (assert (str/includes? (sm/build-scoped-prompt src sel0 "Make bolder") "TARGETED VISUAL EDIT")))

;; ── Round 2A: Deep `scenario` Namespace Verification, Bisect & Certificate ──
(let [src (engine/synthesize-for-prompt (second (first engine/STARTER-PROMPTS)))
      comp (:ok (engine/compile-ui-source src nil))
      ver (ds/run-verification comp)
      frame (ds/frame-at ver 2)
      cert-html (ds/render-certificate ver)
      rec-scen (ds/recorded->scenario (:title comp)
                 [{:kind "input" :term "app:draft-name" :val "GPU Node"}
                  {:kind "input" :term "app:draft-amt"  :val "120"}
                  {:kind "click" :term "app:add"}]
                 [{:text "GPU Node" :msg "New expense renders in view"}])
      rec-ver (ds/run-verification comp rec-scen)]
  (assert (:ok ver))
  (assert (= :proven (:verdict ver)))
  (assert (> (:step-count ver) 2))
  (assert (= 2 (:step frame)))
  (assert (map? (:state frame)))
  (assert (str/includes? cert-html "scenario certificate"))
  (assert (:ok rec-ver))
  (assert (= :proven (:verdict rec-ver))))

;; ── Round 2B: Supervised Parallel Agent Swarm (Actor + Choreography) ────────
(let [swarm (agents/start-coordinator!)
      src (engine/synthesize-for-prompt (second (first engine/STARTER-PROMPTS)))
      spawned (agents/spawn-swarm! swarm nil {:preset "variants"
                                              :prompt "Build an executive metrics board"
                                              :current-code src
                                              :base-rev 1})]
  (assert (= 3 (count (:runs spawned))))
  (ec.system.process/sleep 800)
  (let [listed (agents/list-runs swarm)
        first-run (first (:runs listed))
        merged (agents/merge-run! swarm (:id first-run) 1)]
    (assert (= 3 (:total listed)))
    (assert (= 0 (:active listed)))
    (assert (= 5 (count (get-in listed [:choreography :roles]))))
    (assert (every? (fn [r] (= "done" (:status r))) (:runs listed)))
    (assert (every? (fn [r] (= "proven" (:verdict r))) (:runs listed)))
    (assert (:ok merged))
    (assert (string? (:source merged)))))

;; ── Gestalt + `logic` + `ui.catalog.audit` UX Gate (>= 95 / 100, 0 issues) ─
(let [init-prompt (second (first engine/STARTER-PROMPTS))
      init-src    (engine/synthesize-for-prompt init-prompt)
      init-comp   (:ok (engine/compile-ui-source init-src nil))
      base-world  {:design/code      {:val (:source init-comp)}
                   :design/prompt    {:val init-prompt}
                   :design/app-state {:val (:init-state init-comp)}
                   :design/meta      {:val {:title (:title init-comp)
                                            :system (:system init-comp)
                                            :mode (:mode init-comp)
                                            :accent-hue (:accent-hue init-comp)
                                            :accent-css (get-in init-comp [:theme :accent-css])}}
                   :design/messages  {:val [{:id 1 :role :assistant :source "Enchant Design"
                                             :text "Describe what you want to build below, or pick any element on the preview to change it."}]}
                   :design/req       {:val nil}}
      auth-locals {:auth {:mode "server" :connected? true :label "user@example.com"}
                   :model "gpt-6.3-astra"}
      mk-ctx      (fn [tab] {:world base-world :tx 1 :latest-tx 1 :as-of nil
                             :locals (assoc auth-locals :left-tab tab)})
      ux-report   (ux/evaluate-ux
                    {:landing-tree   (client/render-design (mk-ctx :prompt))
                     :mode-renderers {:landing   (fn [] (client/render-design (mk-ctx :prompt)))
                                      :scenarios (fn [] (client/render-design (mk-ctx :scenarios)))
                                      :code      (fn [] (client/render-design (mk-ctx :code)))}
                     :app-title      (:title init-comp)
                     :scenario-goals [{:id :build   :title "Create or update an interface" :target-evs ["generate"]       :max-steps 1}
                                      {:id :pick    :title "Click an element to edit it"   :target-evs ["toggle-inspect"] :max-steps 1}
                                      {:id :explore :title "Compare 3 design directions"   :target-evs ["swarm:variants"] :max-steps 1}
                                      {:id :verify  :title "Check that interactions work"  :target-evs ["scen-run-auto"]  :max-steps 2}
                                      {:id :code    :title "View or edit Enchant code"     :target-evs ["apply-code"]     :max-steps 2}]})]
  (assert (>= (:score ux-report) 95) (str "UX score regressed: " (:score ux-report) " -> " (:diagnostics ux-report)))
  (assert (:pass? ux-report) (str "UX diagnostics failed: " (:diagnostics ux-report)))
  (assert (get-in ux-report [:scenario-proof :all-intuitive?]))

  ;; ── Extended Page, Whole-Journey & Whole-App UX Metrics (`scenario` + `logic`) ─
  (let [pux (ux/evaluate-page-ux init-comp)
        jux-res (ux/evaluate-journey-ux init-comp)
        jux (:journey-ux jux-res)
        aux (ux/evaluate-app-ux
              {:app-name "Enchant Design Studio"
               :landing-page :landing
               :pages {:landing   (client/render-design (mk-ctx :prompt))
                       :scenarios (client/render-design (mk-ctx :scenarios))
                       :code      (client/render-design (mk-ctx :code))}
               :nav-edges [[:landing :scenarios "tab:scenarios" "Scenarios"]
                           [:landing :code "tab:code" "Code"]
                           [:scenarios :landing "tab:prompt" "Design"]
                           [:code :landing "tab:prompt" "Design"]]
               :journeys [jux-res]})]
    (assert (>= (:overall pux) 85) (str "Compiled page UX low: " (:overall pux) " -> " (:diagnostics pux)))
    (assert (= :proven (:verdict jux-res)) (str "Journey scenario failed: " (:diagnostics jux)))
    (assert (>= (:overall jux) 85) (str "Journey UX low: " (:overall jux)))
    (assert (get-in jux [:logic-proof :proven?]) "Journey logic proof failed")
    (assert (str/includes? (:certificate-html jux-res) "whole-journey ux scorecard"))
    (assert (get-in aux [:app-proof :all-reachable?]) (str "Studio app unreachable pages: " (get-in aux [:app-proof :unreachable-pages])))
    (assert (>= (:overall aux) 85) (str "Whole-app UX low: " (:overall aux) " -> " (:diagnostics aux)))))

;; ── Datom `deftx` Provenance Ledger, M25 `datom.inspect`, K10 Proofs & Hardened Server ─
(ec.sys/set-env! "DESIGN_SERVER_NO_AUTORUN" "1")
(require '[clojure.datafy :as datafy]
         '[datom :as d]
         '[datom.inspect :as dinspect]
         '[datom.tx :as dtx]
         '[design.ledger :as ledger]
         '[design.server :as server])

(let [conn (ledger/open-ledger!)
      r1 (ledger/record-run! conn {:id "run-1" :role "Atelier" :prompt "Build CRM" :verdict :proven
                                   :ux-score 96 :source "{:title \"CRM\"}" :base-rev 1})
      _  (ledger/promote-run! conn "run-1" 2)
      r3 (ledger/record-ux-audit! conn {:id "ux-1" :scope :app :name "CRM" :score 95 :grade "A" :pass? true})
      db-now (d/db conn)
      ctx {:db db-now :conn conn}
      df-tx (dinspect/datafy-tx db-now (:tx r1) ctx)
      df-fn (datafy/nav df-tx :tx-fn nil)
      summary (ledger/inspect-ledger conn)]
  (assert (= 'design.ledger/record-run-tx (:tx-fn df-tx)))
  (assert (= :verified (:proof-status df-tx)))
  (assert (= false (:digest-drift? df-tx)))
  (assert (= :verified (get-in df-fn [:proof :status])))
  (assert (= 1 (count (:runs summary))))
  (assert (= 1 (count (:ux_audits summary))))
  (assert (>= (count (:tx_fns summary)) 5))
  (assert (every? #(= "verified" (:proof_status %)) (:tx_fns summary)))
  (assert (some? (:tx r3))))

;; Server security hardening: OAuth open-redirect rejection + path traversal defense + live HTTP endpoints
(assert (= "http://127.0.0.1:4141" (server/allowed-return-origin? "http://127.0.0.1:4141")))
(assert (= "http://localhost:4141" (server/allowed-return-origin? "http://localhost:4141")))
(assert (= "https://box.tail123.ts.net" (server/allowed-return-origin? "https://box.tail123.ts.net")))
(assert (= "http://100.124.205.18:4141" (server/allowed-return-origin? "http://100.124.205.18:4141" "100.124.205.18")))
(assert (nil? (server/allowed-return-origin? "https://evil.example")))
(assert (nil? (server/allowed-return-origin? "http://127.0.0.1@evil.example")))
(assert (nil? (server/safe-dist-path "apps/design/dist" "/../env.ec")))
(assert (nil? (server/safe-dist-path "apps/design/dist" "/%2e%2e/env.ec")))
(assert (nil? (server/safe-dist-path "apps/design/dist" "/foo\\..\\bar")))
(assert (= "apps/design/dist/index.html" (server/safe-dist-path "apps/design/dist" "/")))

;; Live loopback HTTP server integration checks (/api/auth/status, /api/ledger, /api/ux/evaluate, traversal 404)
(let [srv (ec.http/serve! "127.0.0.1" 0 (server/handler 0))
      base (str "http://127.0.0.1:" (:port srv))]
  (try
    (let [r-auth (ec.http/request {:method "GET" :url (str base "/api/auth/status")})
          r-ledg (ec.http/request {:method "GET" :url (str base "/api/ledger")})
          r-trav (ec.http/request {:method "GET" :url (str base "/%2e%2e/env.ec")})
          sample-src (engine/synthesize-for-prompt "Pomodoro focus timer")
          r-ux (ec.http/request {:method "POST"
                                 :url (str base "/api/ux/evaluate")
                                 :headers {"content-type" "application/json"}
                                 :body (ec.data.json/encode {:code sample-src :scope "journey"})})
          ux-body (ec.data.json/decode (:body r-ux))
          ledg-after (ec.data.json/decode (:body (ec.http/request {:method "GET" :url (str base "/api/ledger")})))]
      (assert (= 200 (:status r-auth)))
      (assert (= 200 (:status r-ledg)))
      (assert (= 404 (:status r-trav)))
      (assert (= 200 (:status r-ux)))
      (assert (= true (get ux-body "ok")))
      (assert (>= (get ux-body "score") 85))
      (assert (= 1 (count (get ledg-after "ux_audits")))))
    (finally
      (ec.http/stop! (:id srv)))))

(println "[design-test] All Enchant Design checks passed.")
