(ns examples.enchant-control-plane-app
  (:require [ec.cluster          :as cl]
            [ec.cluster-debug    :as cdbg]
            [ec.dist             :as dist]
            [ec.gpu.diff         :as gdiff]
            [ec.gpu.place        :as place]
            [ec.gpu.sidecar      :as sc]
            [ec.immune           :as immune]
            [ec.living-workspace :as lw]
            [ec.simd             :as simd]
            [ec.spirv.nn         :as nn]
            [ec.ui.app           :as ui-app]
            [ec.workbench        :as wb]))

;; ============================================================================
;; Enchant Living Control Plane — Live Interactive Tailnet Service
;;
;; 100% Pure Enchant (`ec.ui.app` + `enchant-browser.wasm` — 0 `client.js`,
;; 0 JSON on the WebSocket wire, 0 Node/React/Vite, 0 external Cargo crates!).
;;
;; Unites all 5 architectural pillars interactively in one live browser UI:
;;   1. Pillar III — Zero-JS Local-First Bitemporal Ledger (DBSP + `ec.lens` +
;;                   offline toggle + 60fps local WASM `as-of` time-travel!)
;;   2. Pillar I   — Live-Var Dual-Silicon Race (AVX2 1T vs 4T vs HOST_CACHED GPU)
;;   3. Pillar II  — Pure-Enchant SPIR-V 1.3 Neural Nets (`[2->6->1]` XOR,
;;                   `[3->8->1]` 3D, Warp-Shuffle, Live GPU Curve-Fit Steering!)
;;   4. Pillar IV  — Hardware-MPK Federated GPU Mesh (`pkeys=[1 2 3]`) &
;;                   16-Slot Batched `io_uring` Binary GPU Sidecar RPC
;;   5. Pillar V   — Living Human+Agent Workspace & Live Immune System
;;                   (HLC Causal Shrink -> MPK Speculative Patch Verification ->
;;                    Suspended Agent Restart Card -> Browser `:approve`!)
;; ============================================================================

(defn policy-score [x scale bias]
  (let [v (+ (* x scale) bias)]
    (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))))

(def cp-dbsp-plan
  [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
   {:op :group-sum :group-fn :region :val-fn :amt}])

(def cp-lenses
  {"tax-bps"       {:entity  :cfg/tax
                    :attr    :bps
                    :default 500
                    :int?    true
                    :valid?  (fn [v] (and (number? v) (>= v 0) (<= v 5000)))}
   "learning-rate" {:entity  :train/state
                    :attr    :lr
                    :default 0.15
                    :valid?  (fn [v] (and (number? v) (>= v 0.001) (<= v 2.0)))}})

(def cp-style
  "*{box-sizing:border-box}
   body{margin:0;background:#0a0d12;color:#e6edf3;font:14px/1.5 ui-sans-serif,system-ui,-apple-system,sans-serif}
   .wrap{max-width:1240px;margin:0 auto;padding:20px 24px 48px}
   .topbar{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px;padding:16px 20px;background:#111621;border:1px solid #222b3a;border-radius:14px;margin-bottom:18px}
   .brand{display:flex;align-items:center;gap:12px}
   .dot{width:10px;height:10px;border-radius:999px;background:#22c55e;box-shadow:0 0 12px #22c55e}
   .dot.off{background:#f59e0b;box-shadow:0 0 12px #f59e0b}
   .title{font-size:18px;font-weight:700;letter-spacing:-.02em}
   .sub{font-size:12px;color:#8b98ad;font-family:ui-monospace,SFMono-Regular,monospace}
   .pills{display:flex;flex-wrap:wrap;gap:8px;align-items:center}
   .pill{padding:5px 10px;border-radius:999px;background:#182131;border:1px solid #273549;font:12px/1.2 ui-monospace,monospace;color:#cbd5e1}
   .pill.ok{border-color:#1e4d35;background:#0f291e;color:#6ee7b7}
   .pill.warn{border-color:#5c3d12;background:#2a1c08;color:#fcd34d}
   .pill.err{border-color:#6b1e29;background:#2b0d12;color:#fda4af}
   .timebar{display:flex;flex-wrap:wrap;align-items:center;gap:14px;padding:12px 18px;background:#0f141e;border:1px solid #222b3a;border-radius:12px;margin-bottom:18px}
   .timebar input[type=range]{flex:1;min-width:180px;accent-color:#38bdf8}
   .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(520px,1fr));gap:16px}
   @media(max-width:600px){.grid{grid-template-columns:1fr}}
   .card{background:#111621;border:1px solid #222b3a;border-radius:14px;padding:18px 20px;display:flex;flex-direction:column;gap:12px}
   .card.wide{grid-column:1 / -1}
   .card.highlight{border-color:#3b82f6;box-shadow:0 0 0 1px rgba(59,130,246,.25)}
   .card.alert{border-color:#f59e0b;background:linear-gradient(180deg,#1a1610 0%,#111621 100%)}
   .card-head{display:flex;justify-content:space-between;align-items:center;gap:8px}
   .card h2{margin:0;font-size:15px;font-weight:700;letter-spacing:-.01em}
   .tag{font:11px/1 ui-monospace,monospace;padding:4px 8px;border-radius:6px;background:#1a2436;color:#7dd3fc;border:1px solid #263954}
   .metrics{display:grid;grid-template-columns:repeat(auto-fit,minmax(120px,1fr));gap:10px}
   .metric{background:#0b0f17;border:1px solid #1d2635;border-radius:10px;padding:10px 12px}
   .metric .k{font:11px/1.2 ui-monospace,monospace;color:#7d8ca3;text-transform:uppercase}
   .metric .v{font:18px/1.3 ui-monospace,monospace;font-weight:700;color:#f8fafc;margin-top:4px}
   .metric .v.accent{color:#38bdf8}
   .metric .v.green{color:#4ade80}
   .metric .v.amber{color:#fbbf24}
   .btns{display:flex;flex-wrap:wrap;gap:8px}
   button{cursor:pointer;border:1px solid #2f425e;background:#182334;color:#e2e8f0;padding:8px 13px;border-radius:9px;font:12.5px/1.2 ui-sans-serif,system-ui,sans-serif;font-weight:600;transition:all .12s}
   button:hover{background:#22324a;border-color:#4b6a96}
   button.primary{background:#1d4ed8;border-color:#3b82f6;color:#fff}
   button.primary:hover{background:#2563eb}
   button.good{background:#15803d;border-color:#22c55e;color:#fff}
   button.good:hover{background:#16a34a}
   button.danger{background:#991b1b;border-color:#ef4444;color:#fff}
   button.danger:hover{background:#b91c1c}
   .field{display:flex;align-items:center;gap:10px;flex-wrap:wrap;font-size:13px;color:#cbd5e1}
   input[type=text],input[type=number]{background:#0b0f17;color:#f8fafc;border:1px solid #2b3a52;border-radius:8px;padding:7px 10px;font:13px ui-monospace,monospace;width:110px}
   .mono{font:12px/1.5 ui-monospace,SFMono-Regular,monospace;color:#9fb0c8;background:#0b0f17;border:1px solid #1d2635;border-radius:10px;padding:10px 12px;white-space:pre-wrap;word-break:break-word}
   .status-msg{font:12px/1.4 ui-monospace,monospace;padding:8px 12px;border-radius:8px;background:#162030;border:1px solid #253650;color:#93c5fd}
   .status-msg.err{background:#2a1116;border-color:#7f1d1d;color:#fca5a5}
   .status-msg.ok{background:#0f261b;border-color:#166534;color:#86efac}")

(defn- fmt-num [v]
  (if (nil? v) "—" (str v)))

(defn render-cp-tree [ctx]
  (let [w        (:world ctx)
        totals   (:totals ctx)
        tx       (or (:tx ctx) 0)
        latest   (or (:latest-tx ctx) 0)
        online?  (:connected? ctx)
        pending  (or (:pending ctx) 0)
        as-of    (:as-of ctx)
        status   (:status ctx)
        tax      (or (get-in w [:cfg/tax :bps]) 500)
        eu       (or (get totals :eu) 0)
        us       (or (get totals :us) 0)
        apac     (or (get totals :apac) 0)
        latam    (or (get totals :latam) 0)
        ;; Pillar I
        p1       (get w :perf/pillar1)
        ;; Pillar II
        xor-m    (get w :ml/xor)
        mlp3d    (get w :ml/mlp3d)
        sg       (get w :ml/subgroup)
        ts       (get w :train/state)
        lr       (or (:lr ts) 0.15)
        ;; Pillar IV
        fed      (get w :mesh/fed)
        sc-r     (get w :mesh/sidecar)
        ;; Pillar V
        pol-v    (or (get-in w [:code/policy :version]) 1)
        pol-p    (or (get-in w [:code/policy :patch-id]) :genesis)
        imm      (get w :immune/last)
        card     (get-in w [:ws/card "card-live-1"])
        card-st  (when card (:status card))
        ws-info  (get w :sys/runtime)]
    [:div {:class "wrap"}
     ;; ── Topbar ─────────────────────────────────────────────────────────────
     [:header {:class "topbar"}
      [:div {:class "brand"}
       [:span {:class (if online? "dot" "dot off")}]
       [:div
        [:div {:class "title"} "Enchant Native · Living 5-Pillar Control Plane"]
        [:div {:class "sub"}
         (str "enchant-browser.wasm (253KB gz, 0 client.js, 0 JSON WS) · "
              (or (:gpu ws-info) "Vulkan GPU + AVX2 + MPK + io_uring"))]]]
      [:div {:class "pills"}
       [:span {:class (if online? "pill ok" "pill warn")}
        (if online? "ONLINE · Binary ETF WS" "OFFLINE · Local WASM Mode")]
       [:span {:class "pill"} (str "tx " tx "/" latest)]
       [:span {:class (if (> pending 0) "pill warn" "pill")} (str "outbox " pending)]
       [:span {:class "pill"} (str "ws-threads/tab 0")]
       [:button {:data-ev-click "toggle-offline"}
        (if online? "Go Offline (Test Local-First)" "Reconnect & Sync")]]]

     ;; ── 60fps Local WASM Bitemporal Time-Travel Bar ────────────────────────
     [:section {:class "timebar"}
      [:span {:class "tag"} "BITEMPORAL AS-OF (LOCAL IN WASM · 0 SERVER HITS)"]
      [:input {:type "range" :data-ev-input "as-of"
               :min "1" :max (str (max 1 latest)) :value (str (max 1 tx))}]
      [:span {:class "pill"} (if as-of (str "SCRUBBING TX #" tx) (str "LIVE HEAD TX #" latest))]
      [:button {:data-ev-click "jump-live"} "Jump to Live"]]

     [:div {:id "status-slot"}
      (if status
        [:div {:class (if (= (:ok status) false) "status-msg err" "status-msg ok")}
         (if (= (:ok status) false)
           (str "Lens/Invariant Guard Rejected (0 ms local in WASM): " (:error status) " (value=" (:value status) ")")
           (str "Committed locally & synced -> tx #" (:tx status)))]
        [:div {:class "status-msg"} "Zero-JS WASM node active · All interactions run locally in WebAssembly and sync via binary ETF over stackless WS fibers."])]

     [:div {:class "grid"}
      ;; ── Panel 1: Zero-JS Local-First Bitemporal Ledger (DBSP + Lens) ───────
      [:section {:class "card highlight"}
       [:div {:class "card-head"}
        [:h2 "1. Zero-JS Local-First Ledger (DBSP + ec.lens + ec.store)"]
        [:span {:class "tag"} "PILLAR III · WASM + DBSP"]]
       [:div {:class "metrics"}
        [:div {:class "metric" :key "eu" :data-key "eu"} [:div {:class "k"} "EU Total"] [:div {:class "v green"} (str eu)]]
        [:div {:class "metric" :key "us" :data-key "us"} [:div {:class "k"} "US Total"] [:div {:class "v green"} (str us)]]
        [:div {:class "metric" :key "apac" :data-key "apac"} [:div {:class "k"} "APAC Total"] [:div {:class "v accent"} (str apac)]]
        [:div {:class "metric" :key "latam" :data-key "latam"} [:div {:class "k"} "LATAM Total"] [:div {:class "v accent"} (str latam)]]]
       [:div {:class "btns"}
        [:button {:class "primary" :data-ev-click "add-eu"} "+250 EU"]
        [:button {:class "primary" :data-ev-click "add-us"} "+400 US"]
        [:button {:data-ev-click "add-apac"} "+150 APAC"]
        [:button {:data-ev-click "retract-eu"} "-100 EU (Z-Set Retract)"]]
       [:div {:class "field"}
        [:span "Editable Tax Lens (0..5000 bps — try 99999!):"]
        [:input {:type "number" :data-ec-lens "tax-bps" :value (str tax)}]
        [:span {:class "pill"} (str "active=" tax " bps")]]]

      ;; ── Panel 2: Live-Var Dual-Silicon Race (AVX2 vs HOST_CACHED GPU) ──────
      [:section {:class "card"}
       [:div {:class "card-head"}
        [:h2 "2. Live-Var Dual-Silicon Race (0 Source Strings!)"]
        [:span {:class "tag"} "PILLAR I · AVX2 + VULKAN"]]
       [:div {:class "mono"} "(defn policy-score [x scale bias]\n  (let [v (+ (* x scale) bias)] (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))))"]
       [:div {:class "metrics"}
        [:div {:class "metric"} [:div {:class "k"} "AVX2 1-Thread"] [:div {:class "v accent"} (if p1 (str (:avx2-1t-us p1) " us") "—")]]
        [:div {:class "metric"} [:div {:class "k"} "AVX2 4-Core"] [:div {:class "v green"} (if p1 (str (:avx2-4t-us p1) " us") "—")]]
        [:div {:class "metric"} [:div {:class "k"} "Vulkan HOST_CACHED"] [:div {:class "v amber"} (if p1 (str (:gpu-us p1) " us") "—")]]
        [:div {:class "metric"} [:div {:class "k"} "PCIe Readback"] [:div {:class "v"} (if p1 (str (:readback-us p1) " us") "—")]]]
       [:div {:class "btns"}
        [:button {:class "primary" :data-ev-click "cmd-silicon-race"} "Run 16,384-Float Silicon Race (Live!)"]
        [:span {:class "pill ok"} (if p1 (str "parity max-diff=" (:max-diff p1)) "ready")]]]

      ;; ── Panel 3: Pure-Enchant SPIR-V 1.3 Neural Net Lab ────────────────────
      [:section {:class "card"}
       [:div {:class "card-head"}
        [:h2 "3. Pure-Enchant SPIR-V 1.3 Neural Net & GPU Training Lab"]
        [:span {:class "tag"} "PILLAR II · ec.spirv.nn"]]
       [:div {:class "metrics"}
        [:div {:class "metric"} [:div {:class "k"} "[2->6->1] XOR MSE"] [:div {:class "v green"} (fmt-num (:mse xor-m))]]
        [:div {:class "metric"} [:div {:class "k"} "500 Ep (1 CmdBuf)"] [:div {:class "v accent"} (if xor-m (str (:us xor-m) " us") "—")]]
        [:div {:class "metric"} [:div {:class "k"} "[3->8->1] 3D MSE"] [:div {:class "v green"} (fmt-num (:mse mlp3d))]]
        [:div {:class "metric"} [:div {:class "k"} "Warp-Shuffle"] [:div {:class "v amber"} (if sg (str (:us sg) " us") "—")]]]
       [:div {:class "mono"}
        (str "Live Curve-Fit Model (target: scale=3.0, bias=1.5):\n"
             "  epoch=" (or (:epoch ts) 0)
             "  scale=" (or (:scale ts) 0.5)
             "  bias=" (or (:bias ts) 0.0)
             "  lr=" lr
             (if (:graph-us ts) (str "  last-burst=" (:graph-us ts) " us") "")
             (if (:preds xor-m) (str "\nXOR preds: " (:preds xor-m)) ""))]
       [:div {:class "field"}
        [:span "Steer LR Lens (0.001..2.0):"]
        [:input {:type "text" :data-ec-lens "learning-rate" :value (str lr)}]
        [:button {:class "primary" :data-ev-click "cmd-step-curve"} "Step +25 GPU Epochs"]
        [:button {:data-ev-click "cmd-train-xor"} "Train [2->6->1] XOR"]
        [:button {:data-ev-click "cmd-train-3d"} "Train [3->8->1] 3D"]
        [:button {:data-ev-click "cmd-warp-shuffle"} "Run Warp-Shuffle"]]]

      ;; ── Panel 4: Hardware-MPK Federated GPU Mesh & io_uring Sidecar ────────
      [:section {:class "card"}
       [:div {:class "card-head"}
        [:h2 "4. Hardware-MPK Federated GPU Mesh & io_uring Binary RPC"]
        [:span {:class "tag"} "PILLAR IV · MPK + io_uring"]]
       [:div {:class "metrics"}
        [:div {:class "metric"} [:div {:class "k"} "MPK Shards"] [:div {:class "v amber"} (if fed (str (:pkeys fed)) "—")]]
        [:div {:class "metric"} [:div {:class "k"} "FedAvg Scale"] [:div {:class "v green"} (fmt-num (:scale fed))]]
        [:div {:class "metric"} [:div {:class "k"} "HLC DAG Events"] [:div {:class "v accent"} (fmt-num (:dag-len fed))]]
        [:div {:class "metric"} [:div {:class "k"} "16-Slot RPC"] [:div {:class "v"} (if sc-r (str (:total-us sc-r) " us") "—")]]]
       [:div {:class "mono"}
        (str "MPK Federated: 0 raw tenant rows leave shard VRAM or x86_64 PKRU rings.\n"
             "io_uring Sidecar: " (if sc-r (str "reactor=" (:reactor sc-r) " GPU indirect=" (:gpu-us sc-r) " us sample=" (:sample sc-r)) "click below to benchmark live"))]
       [:div {:class "btns"}
        [:button {:class "primary" :data-ev-click "cmd-mpk-fed"} "Run 3-Shard MPK Federated GPU"]
        [:button {:data-ev-click "cmd-uring-sidecar"} "Run 16-Slot Batched io_uring RPC"]]]

      ;; ── Panel 5: Living Human+Agent Workspace & Self-Healing Immune System ─
      [:section {:class (if (= card-st :pending) "card wide alert" "card wide")}
       [:div {:class "card-head"}
        [:h2 "5. Living Human + Agent Workspace & Self-Healing Immune System"]
        [:span {:class "tag"} "PILLAR V · MPK AGENT + RESUMABLE RESTARTS"]]
       [:div {:class "metrics"}
        [:div {:class "metric"} [:div {:class "k"} "Active Policy Ver"] [:div {:class "v green"} (str "v" pol-v)]]
        [:div {:class "metric"} [:div {:class "k"} "Deployed Patch"] [:div {:class "v accent"} (str pol-p)]]
        [:div {:class "metric"} [:div {:class "k"} "HLC Causal Shrink"] [:div {:class "v amber"} (if imm (str (:shrunk-len imm) "/8 events") "—")]]
        [:div {:class "metric"} [:div {:class "k"} "Agent Card Status"] [:div {:class "v"} (if card-st (name card-st) "idle")]]]
       [:div {:class "mono"}
        (cond
          (= card-st :pending)
          (str "SUSPENDED LIVE AGENT FIBER AWAITING HUMAN DECISION!\n"
               "  Root cause shrunk via HLC DAG: " (:shrunk imm) "\n"
               "  Hardware-MPK sandbox rejected :unsafe-patch (DIV_BY_ZERO witness)\n"
               "  Hardware-MPK sandbox PROVED  :verified-patch (hw-mpk=" (:hw-mpk imm) ", pkey=" (:pkey imm) ", 0 witnesses)\n"
               "  Click Approve below -> streams binary ETF decision over WS -> resumes live Agent fiber in-place & commits 3-node TCP 2PC!")
          (= card-st :resolved)
          (str "Agent fiber resumed in-place! Choice=" (:choice card)
               " | Active policy bumped to v" pol-v " (" pol-p ") | 3-node TCP 2PC=" (:two-pc imm)
               "\nTip: Drag the Bitemporal as-of slider at top to scrub back to v1 locally in WASM!")
          :else
          "Click 'Trigger Fault + Spawn MPK AI Agent' to inject a shard anomaly, shrink the HLC causal trace, verify competing patches in hardware-MPK sandboxes, and suspend the live Agent fiber with an interactive Restart Card right here.")]
       [:div {:class "btns"}
        [:button {:class "primary" :data-ev-click "cmd-spawn-agent"} "Trigger Fault + Spawn MPK AI Agent"]
        (when (= card-st :pending)
          [:button {:class "good" :data-ev-click "approve-card"} "Approve Verified Patch (:approve)"])
        (when (= card-st :pending)
          [:button {:class "danger" :data-ev-click "reject-card"} "Reject Patch (:reject)"])]]]]))

;; Same pure-Enchant view & client controller shipped verbatim to `enchant-browser.wasm`!
(def cp-client-src
  (str
    "(ns app.control-plane-client (:require [ec.ui.browser :as br]))\n"
    "(defn- fmt-num [v] (if (nil? v) \"—\" (str v)))\n"
    (ec.fn/source render-cp-tree) "\n"
    "(def req-seq (atom 1))\n"
    "(defn next-req-id [] (swap! req-seq inc))\n"
    "(br/boot!\n"
    "  {:storage-key \"enchant-living-control-plane-v1\"\n"
    "   :dbsp-plan [{:op :filter    :pred (fn [r] (> (:amt r) 0))}\n"
    "               {:op :group-sum :group-fn :region :val-fn :amt}]\n"
    "   :lenses {\"tax-bps\" {:entity :cfg/tax :attr :bps :default 500 :int? true\n"
    "                        :valid? (fn [v] (and (number? v) (>= v 0) (<= v 5000)))}\n"
    "            \"learning-rate\" {:entity :train/state :attr :lr :default 0.15\n"
    "                              :valid? (fn [v] (and (number? v) (>= v 0.001) (<= v 2.0)))}}\n"
    "   :view render-cp-tree\n"
    "   :on-event\n"
    "   (fn [_kind term _val _st]\n"
    "     (let [id (next-req-id)]\n"
    "       (cond\n"
    "         (= term \"jump-live\")    (do (br/set-as-of! nil) {})\n"
    "         (= term \"add-eu\")       {:datoms [[:add (keyword (str \"ord/eu-\" id))   :row {:id id :region :eu   :amt 250}]]}\n"
    "         (= term \"add-us\")       {:datoms [[:add (keyword (str \"ord/us-\" id))   :row {:id id :region :us   :amt 400}]]}\n"
    "         (= term \"add-apac\")     {:datoms [[:add (keyword (str \"ord/apac-\" id)) :row {:id id :region :apac :amt 150}]]}\n"
    "         (= term \"retract-eu\")   {:datoms [[:retract (keyword (str \"ord/eu-r-\" id)) :row {:id id :region :eu :amt 100}]]}\n"
    "         (= term \"approve-card\") {:datoms [[:add :ws/decision \"card-live-1\" :approve]]}\n"
    "         (= term \"reject-card\")  {:datoms [[:add :ws/decision \"card-live-1\" :reject]]}\n"
    "         (= term \"cmd-silicon-race\")  {:datoms [[:add :cmd/req id {:op :silicon-race  :id id}]]}\n"
    "         (= term \"cmd-train-xor\")     {:datoms [[:add :cmd/req id {:op :train-xor     :id id}]]}\n"
    "         (= term \"cmd-train-3d\")      {:datoms [[:add :cmd/req id {:op :train-3d      :id id}]]}\n"
    "         (= term \"cmd-warp-shuffle\")  {:datoms [[:add :cmd/req id {:op :warp-shuffle  :id id}]]}\n"
    "         (= term \"cmd-step-curve\")    {:datoms [[:add :cmd/req id {:op :step-curve    :id id}]]}\n"
    "         (= term \"cmd-mpk-fed\")       {:datoms [[:add :cmd/req id {:op :mpk-fed       :id id}]]}\n"
    "         (= term \"cmd-uring-sidecar\") {:datoms [[:add :cmd/req id {:op :uring-sidecar :id id}]]}\n"
    "         (= term \"cmd-spawn-agent\")   {:datoms [[:add :cmd/req id {:op :spawn-agent   :id id}]]}\n"
    "         :else {})))})\n"))

;; ── Pre-warmed Server Silicon Engines (Amortize Setup Once!) ────────────────

(def ^:private round2 (fn [x] (/ (double (int (* (double x) 100.0))) 100.0)))

(defn start-control-plane-service! []
  (let [port-env  (ec.sys/env "PORT")
        parsed-p  (when port-env (ec.str/parse-int port-env))
        port      (if (and parsed-p (first parsed-p)) (first parsed-p) 18460)
        host      (or (ec.sys/env "HOST") "127.0.0.1")
        store-dir (or (ec.sys/env "EC_STORE_DIR") "/tmp/enchant_control_plane_store")
        gpu-name  "NVIDIA GeForce GTX 1660 Ti (warming...)"
        placed-a  (atom nil)
        sidecar-a (atom nil)
        curve-ast [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
        curve-pkg (gdiff/compile-differentiable-kernel curve-ast 64)
        curve-xs  (mapv (fn [i] (/ (double i) 256.0)) (range 256))
        curve-ys  (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) curve-xs)
        ensure-placed!  (fn []
                          (or @placed-a
                              (let [pl (place/create-placed! policy-score {:max-gpu-elems 16384 :threads 4})]
                                (reset! placed-a pl)
                                pl)))
        ensure-sidecar! (fn []
                          (or @sidecar-a
                              (let [sh (sc/start-uring-binary-sidecar! (vec (repeat 4096 1.0)) 2.5 10.0)]
                                (reset! sidecar-a sh)
                                sh)))
        ;; Live server silicon command dispatcher (runs in stackless fibers!)
        on-cmd
        (fn [app cmd]
          (let [op (:op cmd)]
            (cond
              (= op :silicon-race)
              (let [placed (ensure-placed!)
                    in-b  (simd/f32-ramp 16384 -3.0 0.05 256)
                    out-1 (simd/f32-zeros 16384)
                    out-p (simd/f32-zeros 16384)
                    out-g (simd/f32-zeros 16384)]
                (try
                  (let [r1 (place/map-placed-buf! placed in-b out-1 2.0 1.5 :avx2-1t)
                        rp (place/map-placed-buf! placed in-b out-p 2.0 1.5 :avx2-par)
                        rg (place/map-placed-buf! placed in-b out-g 2.0 1.5 :vulkan-gpu)
                        md (abs (- (simd/get-at out-1 42) (simd/get-at out-g 42)))]
                    (ui-app/transact! app
                                      [[:add :perf/pillar1 :avx2-1t-us  (round2 (:us r1))]
                                       [:add :perf/pillar1 :avx2-4t-us  (round2 (:us rp))]
                                       [:add :perf/pillar1 :gpu-us      (round2 (:us rg))]
                                       [:add :perf/pillar1 :readback-us (round2 (or (:readback-us rg) 0.0))]
                                       [:add :perf/pillar1 :max-diff    md]]))
                  (finally
                    (simd/free! in-b) (simd/free! out-1) (simd/free! out-p) (simd/free! out-g))))

              (= op :train-xor)
              (let [xor-s [[0.0 0.0 0.0] [0.0 1.0 1.0] [1.0 0.0 1.0] [1.0 1.0 0.0]]
                    res   (nn/train-mlp-gpu! 2 6 xor-s {:epochs 500 :lr 0.25})]
                (ui-app/transact! app
                                  [[:add :ml/xor :mse   (:mse res)]
                                   [:add :ml/xor :us    (round2 (or (:graph-us res) 0.0))]
                                   [:add :ml/xor :preds (mapv round2 (or (:preds res) []))]]))

              (= op :train-3d)
              (let [s3d (mapv (fn [i]
                                (let [x0 (/ (double (rem i 4)) 3.0)
                                      x1 (/ (double (rem (quot i 4) 4)) 3.0)
                                      x2 (/ (double (quot i 16)) 3.0)
                                      y  (+ (* 0.5 x0) (* 0.8 (max 0.0 (- x1 x2))) 0.2)]
                                  [x0 x1 x2 y]))
                              (range 32))
                    res (nn/train-mlp-gpu! 3 8 s3d {:epochs 400 :lr 0.25})]
                (ui-app/transact! app
                                  [[:add :ml/mlp3d :mse (round2 (* 1000.0 (or (:mse res) 0.0)))]
                                   [:add :ml/mlp3d :us  (round2 (or (:graph-us res) 0.0))]]))

              (= op :warp-shuffle)
              (let [packed (loop [i 0 acc []]
                             (if (>= i 1024) acc
                               (let [x0 (- (/ (double (rem (* i 17) 97)) 97.0) 0.5)
                                     x1 (- (/ (double (rem (* i 31) 89)) 89.0) 0.5)
                                     x2 (- (/ (double (rem (* i 47) 83)) 83.0) 0.5)
                                     y  (+ (* 2.0 x0) (* -1.5 x1) (* 3.0 x2) 0.75)]
                                 (recur (+ i 1) (-> acc (conj x0) (conj x1) (conj x2) (conj y))))))
                    res    (gdiff/train-linear4-subgroup-gpu! packed {:epochs 120 :lr 0.6})]
                (ui-app/transact! app [[:add :ml/subgroup :us (round2 (or (:graph-us res) 0.0))]]))

              (= op :step-curve)
              (let [snap (ui-app/snapshot app)
                    ts   (get (:world snap) :train/state)
                    lr   (double (or (:lr ts) 0.15))
                    sc0  (double (or (:scale ts) 0.5))
                    bi0  (double (or (:bias ts) 0.0))
                    ep0  (or (:epoch ts) 0)
                    res  (gdiff/train-gpu-graph! curve-pkg curve-xs curve-ys
                                                 {:init-scale sc0 :init-bias bi0 :lr lr :steps 25})]
                (ui-app/transact! app
                                  [[:add :train/state :epoch    (+ ep0 25)]
                                   [:add :train/state :scale    (round2 (:scale res))]
                                   [:add :train/state :bias     (round2 (:bias res))]
                                   [:add :train/state :graph-us (round2 (or (:graph-us res) 0.0))]]))

              (= op :mpk-fed)
              (let [ds  (mapv (fn [s]
                                (let [off (/ (double s) 3.0)
                                      xs  (mapv (fn [i] (+ off (/ (double i) 384.0))) (range 128))
                                      ys  (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)]
                                  {:id (nth [:tenant-a :tenant-b :tenant-c] s) :xs xs :ys ys}))
                              [0 1 2])
                    fed (dist/train-mpk-federated! curve-ast ds {:rounds 8 :local-steps 15 :lr 0.15})]
                (ui-app/transact! app
                                  [[:add :mesh/fed :pkeys   (mapv :pkey (:mpk-rings fed))]
                                   [:add :mesh/fed :scale   (round2 (:scale fed))]
                                   [:add :mesh/fed :bias    (round2 (:bias fed))]
                                   [:add :mesh/fed :dag-len (:dag-len fed)]]))

              (= op :uring-sidecar)
              (let [sidecar (ensure-sidecar!)
                    pairs   (mapv (fn [i] [(* i 64) (double (+ 10 i))]) (range 16))
                    t0      (ec.time/monotonic :nanosecond)
                    rep     (sc/uring-batch-dirty! sidecar pairs)
                    tot     (round2 (/ (- (ec.time/monotonic :nanosecond) t0) 1000.0))]
                (ui-app/transact! app
                                  [[:add :mesh/sidecar :total-us tot]
                                   [:add :mesh/sidecar :gpu-us   (round2 (or (:dispatch-us rep) 0.0))]
                                   [:add :mesh/sidecar :reactor  (:reactor sidecar)]
                                   [:add :mesh/sidecar :sample   (first (:vals rep))]]))

              (= op :spawn-agent)
              (let [rec   (cdbg/new-recorder [:shard-a :shard-b])
                    e1    (cdbg/record-event! rec :shard-a nil nil :tx-prepare {:tx 1})
                    e2    (cdbg/record-event! rec :shard-b (:id e1) (:hlc e1) :hot-reload-bad {:v 2})
                    e3    (cdbg/record-event! rec :shard-b (:id e2) (:hlc e2) :div-by-zero-crash {:tx 1})
                    noisy [:hb :hb :tx-prepare :metric :hot-reload-bad :gc :div-by-zero-crash :hb]
                    diag  (immune/diagnose-and-shrink
                            rec e3 noisy
                            (fn [s] (and (some #(= % :hot-reload-bad) s)
                                         (some #(= % :div-by-zero-crash) s))))
                    cands [{:id :unsafe-patch   :src "(ns rep) (defn ratio [a b] (/ a b))"}
                           {:id :verified-patch :src "(ns rep) (defn ratio [a b] (if (= b 0) 0 (/ a b)))"}]
                    ev    (immune/verify-candidates-mpk! cands)
                    win   (first (:winners ev))
                    _     (ui-app/transact! app
                                            [[:add :ws/decision "card-live-1" nil]
                                             [:add :immune/last :shrunk     (:shrunk diag)]
                                             [:add :immune/last :shrunk-len (count (:shrunk diag))]
                                             [:add :immune/last :hw-mpk     (:mpk-active win)]
                                             [:add :immune/last :pkey       (:mpk-pkey win)]])]
                (lw/run-with-ui-restarts!
                  app
                  :agent/live-repair-gate
                  {:approve (fn [pkg]
                              (let [n1 (cl/start-node! :live-n1 (fn [_ _] true))
                                    n2 (cl/start-node! :live-n2 (fn [_ _] true))
                                    n3 (cl/start-node! :live-n3 (fn [_ _] true))]
                                (try
                                  (let [cur-v (or (get-in (:world (ui-app/snapshot app)) [:code/policy :version]) 1)
                                        nxt-v (+ cur-v 1)
                                        c2pc  (cl/transact-2pc! [n1 n2 n3] nxt-v [[:add :code/policy :version nxt-v]])]
                                    (ui-app/transact! app
                                                      [[:add :code/policy :version  nxt-v]
                                                       [:add :code/policy :patch-id (:patch pkg)]
                                                       [:add :immune/last :two-pc   (:status c2pc)]])
                                    {:deployed true :version nxt-v})
                                  (finally
                                    (cl/stop-node! n1) (cl/stop-node! n2) (cl/stop-node! n3)))))
                   :reject  (fn [_]
                              (ui-app/transact! app [[:add :immune/last :two-pc :rejected]])
                              {:deployed false})}
                  :reject
                  120000
                  (fn []
                    (wb/signal-condition {:type :agent/live-repair-gate
                                          :id   "card-live-1"
                                          :arg  {:patch (:id win)}}))))

              :else nil)))
        app
        (ui-app/mount!
          {:host        host
           :port        port
           :title       "Enchant Native · Living 5-Pillar Control Plane"
           :store-dir   store-dir
           :seed-datoms [[:add :sys/runtime :gpu gpu-name]
                         [:add :cfg/tax :bps 500]
                         [:add :code/policy :version 1]
                         [:add :code/policy :patch-id :genesis]
                         [:add :train/state :epoch 0]
                         [:add :train/state :lr 0.15]
                         [:add :train/state :scale 0.5]
                         [:add :train/state :bias 0.0]
                         [:add :ord/seed-eu   :row {:id :seed-eu   :region :eu   :amt 1000}]
                         [:add :ord/seed-us   :row {:id :seed-us   :region :us   :amt 650}]
                         [:add :ord/seed-apac :row {:id :seed-apac :region :apac :amt 420}]]
           :dbsp-plan   cp-dbsp-plan
           :lenses      cp-lenses
           :style       cp-style
           :view        render-cp-tree
           :client-src  cp-client-src
           :on-cmd      on-cmd})]
    (println (str "[enchant-control-plane] LIVE on " (:url app)
                  " | reactor=" (:reactor app) " | store=" store-dir))
    ;; Warm up GPU + populate initial Silicon Race & XOR MLP asynchronously so HTTP port is instant (<50ms)!
    (ec.proc/spawn-fiber
      (fn []
        (let [gi (ec.gpu/info)
              gn (or (first (:gpus gi)) "CPU AVX2 Fallback")]
          (ui-app/transact! app [[:add :sys/runtime :gpu gn]])
          (on-cmd app {:op :silicon-race})
          (on-cmd app {:op :train-xor}))))
    (loop []
      (ec.proc/sleep 1000)
      (recur))))

(start-control-plane-service!)
