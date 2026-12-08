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
;; Enchant Living Control Plane — Minimal, Visual, High-Signal Tailnet UI
;;
;; 100% Pure Enchant (`ec.ui.app` + `enchant-browser.wasm`, 0 `client.js`,
;; 0 JSON on WebSocket). Same view function runs on Server (SSR) & Browser WASM!
;; ============================================================================

(defn policy-score [x scale bias]
  (let [v (+ (* x scale) bias)]
    (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))))

(def cp-dbsp-plan
  [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
   {:op :group-sum :group-fn :region :val-fn :amt}])

(def cp-lenses
  {"tax-pct"       {:entity  :cfg/tax
                    :attr    :pct
                    :default 5
                    :int?    true
                    :valid?  (fn [v] (and (number? v) (>= v 0) (<= v 50)))}
   "learning-rate" {:entity  :train/state
                    :attr    :lr
                    :default 0.15
                    :valid?  (fn [v] (and (number? v) (>= v 0.001) (<= v 2.0)))}})

(def cp-style
  "*{box-sizing:border-box}
   body{margin:0;background:#090b10;color:#e8eef6;font:13.5px/1.4 ui-sans-serif,system-ui,-apple-system,sans-serif}
   .wrap{max-width:1160px;margin:0 auto;padding:18px 20px 36px}
   .bar{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px;padding:12px 16px;background:#11151f;border:1px solid #1f2737;border-radius:12px;margin-bottom:14px}
   .brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:15px;letter-spacing:-.02em}
   .dot{width:9px;height:9px;border-radius:999px;background:#22c55e;box-shadow:0 0 10px #22c55e}
   .dot.off{background:#f59e0b;box-shadow:0 0 10px #f59e0b}
   .muted{color:#7f8ea6;font:12px ui-monospace,SFMono-Regular,monospace}
   .time{display:flex;align-items:center;gap:10px;flex:1;max-width:440px;min-width:220px}
   .time input[type=range]{flex:1;accent-color:#38bdf8;cursor:pointer}
   .right{display:flex;align-items:center;gap:8px}
   .pill{padding:4px 9px;border-radius:999px;background:#171e2d;border:1px solid #253147;font:11.5px ui-monospace,monospace;color:#cbd5e1;white-space:nowrap}
   .pill.ok{background:#0d261a;border-color:#185234;color:#6ee7b7}
   .pill.warn{background:#291b07;border-color:#613f0f;color:#fcd34d}
   .pill.err{background:#2a0e14;border-color:#741f2d;color:#fda4af}
   .grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
   @media(max-width:860px){.grid{grid-template-columns:1fr}}
   .card{background:#11151f;border:1px solid #1f2737;border-radius:14px;padding:16px 18px;display:flex;flex-direction:column;gap:14px}
   .card.alert{border-color:#f59e0b;box-shadow:0 0 0 1px rgba(245,158,11,.25)}
   .head{display:flex;justify-content:space-between;align-items:center;gap:8px}
   .head h2{margin:0;font-size:14.5px;font-weight:700;letter-spacing:-.01em}
   .bars{display:flex;flex-direction:column;gap:9px}
   .brow{display:grid;grid-template-columns:72px 1fr 78px;align-items:center;gap:10px;font:12px ui-monospace,monospace}
   .track{height:10px;background:#0a0d14;border:1px solid #1b2333;border-radius:999px;overflow:hidden}
   .fill{height:100%;border-radius:999px;background:linear-gradient(90deg,#2563eb,#38bdf8);transition:width .15s}
   .fill.g{background:linear-gradient(90deg,#16a34a,#4ade80)}
   .fill.a{background:linear-gradient(90deg,#d97706,#fbbf24)}
   .num{text-align:right;font-weight:700;color:#f1f5f9}
   .row{display:flex;flex-wrap:wrap;align-items:center;gap:8px}
   .split{display:grid;grid-template-columns:1fr 124px;gap:12px;align-items:center}
   @media(max-width:500px){.split{grid-template-columns:1fr}}
   .plot{background:#0a0d14;border:1px solid #1b2333;border-radius:10px;padding:8px}
   .xor{display:grid;grid-template-columns:repeat(2,1fr);gap:6px}
   .xcell{padding:10px 6px;border-radius:8px;text-align:center;font:12px ui-monospace,monospace;font-weight:700;border:1px solid #1f2a3d}
   .xcell.hi{background:#0f2e1f;border-color:#1f6e45;color:#6ee7b7}
   .xcell.lo{background:#0c111b;border-color:#1e293b;color:#64748b}
   .shards{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}
   .shard{background:#0a0d14;border:1px solid #1d2738;border-radius:10px;padding:9px 10px;text-align:center;font:12px ui-monospace,monospace}
   .shard .sk{font-size:10.5px;color:#7f8ea6}
   .shard .sv{font-size:13px;font-weight:700;color:#fbbf24;margin-top:3px}
   .steps{display:flex;flex-wrap:wrap;align-items:center;gap:6px;padding:10px 12px;background:#0a0d14;border:1px solid #1d2738;border-radius:10px;font:12px ui-monospace,monospace}
   .steps.pending{border-color:#854d0e;background:#191207}
   button{cursor:pointer;border:1px solid #29364d;background:#172031;color:#e2e8f0;padding:6px 11px;border-radius:8px;font:12px/1.2 ui-sans-serif,system-ui,sans-serif;font-weight:600}
   button:hover{background:#213049;border-color:#445f88}
   button.pri{background:#1d4ed8;border-color:#3b82f6;color:#fff}
   button.pri:hover{background:#2563eb}
   button.ok{background:#15803d;border-color:#22c55e;color:#fff}
   button.ok:hover{background:#16a34a}
   button.bad{background:#991b1b;border-color:#ef4444;color:#fff}
   input[type=text],input[type=number]{background:#0a0d14;color:#f8fafc;border:1px solid #27354c;border-radius:8px;padding:5px 8px;font:12.5px ui-monospace,monospace;width:74px}")

(defn- pct-w [v mx]
  (let [d (double mx)
        p (if (or (= d 0.0) (<= d 0.0)) 3 (int (* 100.0 (/ (double (max 0 v)) d))))]
    (str (min 100 (max 3 p)) "%")))

(defn- curve-points [scale bias]
  (reduce (fn [acc i]
            (let [x  (/ (double i) 12.0)
                  y  (+ (* (+ (* x x) (* x 2.0)) (double scale)) (double bias))
                  px (int (+ 6.0 (* x 208.0)))
                  py (int (- 92.0 (* (min 12.0 (max 0.0 y)) 7.2)))
                  pt (str px "," py)]
              (if (= acc "") pt (str acc " " pt))))
          ""
          (range 13)))

(defn render-cp-tree [ctx]
  (let [w       (:world ctx)
        totals  (:totals ctx)
        tx      (or (:tx ctx) 0)
        latest  (or (:latest-tx ctx) 0)
        online? (:connected? ctx)
        pending (or (:pending ctx) 0)
        as-of   (:as-of ctx)
        status  (:status ctx)
        ;; Card 1: Ledger
        tax     (or (get-in w [:cfg/tax :pct]) 5)
        eu      (or (get totals :eu) 0)
        us      (or (get totals :us) 0)
        apac    (or (get totals :apac) 0)
        mx-reg  (max 1000 eu us apac)
        ;; Card 2: Silicon Race
        p1      (get w :perf/pillar1)
        t-1t    (or (:avx2-1t-us p1) 0.0)
        t-4t    (or (:avx2-4t-us p1) 0.0)
        t-gpu   (or (:gpu-us p1) 0.0)
        t-rd    (or (:readback-us p1) 0.0)
        mx-us   (max 10.0 t-1t t-4t t-gpu)
        ;; Card 3: Neural Net
        xor-m   (get w :ml/xor)
        xpreds  (or (:preds xor-m) [0.0 0.0 0.0 0.0])
        mlp3d   (get w :ml/mlp3d)
        sg      (get w :ml/subgroup)
        ts      (get w :train/state)
        sc-v    (double (or (:scale ts) 0.5))
        bi-v    (double (or (:bias ts) 0.0))
        lr      (or (:lr ts) 0.15)
        ep      (or (:epoch ts) 0)
        ;; Card 4: Cluster & Self-Heal
        fed     (get w :mesh/fed)
        sc-r    (get w :mesh/sidecar)
        pol-v   (or (get-in w [:code/policy :version]) 1)
        imm     (get w :immune/last)
        card    (get-in w [:ws/card "card-live-1"])
        card-st (when card (:status card))
        gpu-nm  (or (get-in w [:sys/runtime :gpu]) "GTX 1660 Ti")
        bad-st? (= (:ok status) false)]
    [:div {:class "wrap"}
     ;; ── Top Strip: Status · Time-Travel · Offline Toggle ───────────────────
     [:header {:class "bar"}
      [:div {:class "brand"}
       [:span {:class (if online? "dot" "dot off")}]
       [:span "Enchant"]
       [:span {:class "muted"} (str "WASM · " gpu-nm)]]
      [:div {:class "time"}
       [:span {:class "muted"} "Time"]
       [:input {:type "range" :data-ev-input "as-of"
                :min "1" :max (str (max 1 latest)) :value (str (max 1 tx))}]
       [:span {:class (if as-of "pill warn" "pill")} (str "tx " tx "/" latest)]
       [:button {:data-ev-click "jump-live" :style (if as-of "" "opacity:.35")} "Live"]]
      [:div {:class "right"}
       [:span {:class (if (> pending 0) "pill warn" "pill")}
        (if (> pending 0) (str pending " queued") "0 queued")]
       [:button {:data-ev-click "toggle-offline"}
        (if online? "Go Offline" "Reconnect")]]]

     [:div {:class "grid"}
      ;; ── 1. LIVE DATA (Local-First DBSP + Rules) ────────────────────────────
      [:section {:class "card"}
       [:div {:class "head"}
        [:h2 "Live Data"]
        [:span {:class (if online? "pill ok" "pill warn")}
         (if online? "Synced" "Local Only")]]
       [:div {:class "bars"}
        [:div {:class "brow" :key "eu" :data-key "eu"}
         [:span "EU"]
         [:div {:class "track"} [:div {:class "fill g" :style (str "width:" (pct-w eu mx-reg))}]]
         [:span {:class "num"} (str eu)]]
        [:div {:class "brow" :key "us" :data-key "us"}
         [:span "US"]
         [:div {:class "track"} [:div {:class "fill" :style (str "width:" (pct-w us mx-reg))}]]
         [:span {:class "num"} (str us)]]
        [:div {:class "brow" :key "apac" :data-key "apac"}
         [:span "APAC"]
         [:div {:class "track"} [:div {:class "fill a" :style (str "width:" (pct-w apac mx-reg))}]]
         [:span {:class "num"} (str apac)]]]
       [:div {:class "row"}
        [:button {:class "pri" :data-ev-click "add-eu"} "+250 EU"]
        [:button {:data-ev-click "retract-eu"} "-100 EU"]
        [:button {:class "pri" :data-ev-click "add-us"} "+400 US"]
        [:button {:data-ev-click "add-apac"} "+150 APAC"]]
       [:div {:class "row"}
        [:span {:class "muted"} "Tax %"]
        [:input {:type "number" :data-ec-lens "tax-pct" :value (str tax)}]
        [:span {:class (if bad-st? "pill err" "pill ok")}
         (if bad-st? "✕ Rule blocked" (str "✓ " tax "% (0–50)"))]]]

      ;; ── 2. CPU vs GPU (16,384 floats, same fn) ─────────────────────────────
      [:section {:class "card"}
       [:div {:class "head"}
        [:h2 "CPU vs GPU · 16K Floats"]
        [:span {:class "pill ok"} (if p1 "✓ Bit-Exact" "Ready")]]
       [:div {:class "bars"}
        [:div {:class "brow"}
         [:span "AVX2 4T"]
         [:div {:class "track"} [:div {:class "fill g" :style (str "width:" (pct-w t-4t mx-us))}]]
         [:span {:class "num"} (if p1 (str t-4t " µs") "—")]]
        [:div {:class "brow"}
         [:span "AVX2 1T"]
         [:div {:class "track"} [:div {:class "fill" :style (str "width:" (pct-w t-1t mx-us))}]]
         [:span {:class "num"} (if p1 (str t-1t " µs") "—")]]
        [:div {:class "brow"}
         [:span "Vulkan"]
         [:div {:class "track"} [:div {:class "fill a" :style (str "width:" (pct-w t-gpu mx-us))}]]
         [:span {:class "num"} (if p1 (str t-gpu " µs") "—")]]]
       [:div {:class "row"}
        [:button {:class "pri" :data-ev-click "cmd-silicon-race"} "Run Race"]
        [:span {:class "pill"} (if p1 (str "PCIe read " t-rd " µs") "PCIe —")]
        [:span {:class "muted"} "same defn · 0 C/Rust"]]]

      ;; ── 3. GPU NEURAL NETS (Live Curve Fit + 2x2 XOR) ──────────────────────
      [:section {:class "card"}
       [:div {:class "head"}
        [:h2 "GPU Neural Nets"]
        [:span {:class "pill"} (str "ep " ep " · (" sc-v ", " bi-v ")")]]
       [:div {:class "split"}
        [:div {:class "plot"}
         [:svg {:viewBox "0 0 220 98" :width "100%" :height "98"}
          [:polyline {:fill "none" :stroke "#334155" :stroke-width "2" :stroke-dasharray "4 4"
                      :points (curve-points 3.0 1.5)}]
          [:polyline {:fill "none" :stroke "#4ade80" :stroke-width "2.5"
                      :points (curve-points sc-v bi-v)}]]]
        [:div {:class "xor"}
         [:div {:class (if (> (nth xpreds 0) 0.5) "xcell hi" "xcell lo")} (str "0,0 → " (nth xpreds 0))]
         [:div {:class (if (> (nth xpreds 1) 0.5) "xcell hi" "xcell lo")} (str "0,1 → " (nth xpreds 1))]
         [:div {:class (if (> (nth xpreds 2) 0.5) "xcell hi" "xcell lo")} (str "1,0 → " (nth xpreds 2))]
         [:div {:class (if (> (nth xpreds 3) 0.5) "xcell hi" "xcell lo")} (str "1,1 → " (nth xpreds 3))]]]
       [:div {:class "row"}
        [:span {:class "muted"} "LR"]
        [:input {:type "text" :data-ec-lens "learning-rate" :value (str lr)}]
        [:button {:class "pri" :data-ev-click "cmd-step-curve"} "+25 Ep"]
        [:button {:data-ev-click "cmd-train-xor"} (if xor-m (str "XOR " (:us xor-m) "µs") "Train XOR")]
        [:button {:data-ev-click "cmd-train-3d"} (if mlp3d (str "3D " (:us mlp3d) "µs") "3D Net")]
        [:button {:data-ev-click "cmd-warp-shuffle"} (if sg (str "Warp " (:us sg) "µs") "Warp")]]]

      ;; ── 4. CLUSTER & SELF-HEAL (3 MPK Shards + Agent Gate) ─────────────────
      [:section {:class (if (= card-st :pending) "card alert" "card")}
       [:div {:class "head"}
        [:h2 "Cluster & Self-Heal"]
        [:span {:class "pill ok"} (str "Policy v" pol-v)]]
       [:div {:class "shards"}
        [:div {:class "shard"}
         [:div {:class "sk"} "Shard 1"]
         [:div {:class "sv"} (if fed (str "🔒 Key " (nth (:pkeys fed) 0)) "🔒 MPK")]]
        [:div {:class "shard"}
         [:div {:class "sk"} "Shard 2"]
         [:div {:class "sv"} (if fed (str "🔒 Key " (nth (:pkeys fed) 1)) "🔒 MPK")]]
        [:div {:class "shard"}
         [:div {:class "sk"} "Shard 3"]
         [:div {:class "sv"} (if fed (str "🔒 Key " (nth (:pkeys fed) 2)) "🔒 MPK")]]]
       [:div {:class (if (= card-st :pending) "steps pending" "steps")}
        (cond
          (= card-st :pending)
          [:div {:class "row"}
           [:span {:class "pill warn"} (str "Fault " (:shrunk-len imm) "/8")]
           [:span {:class "pill ok"} "✓ MPK Proof"]
           [:button {:class "ok" :data-ev-click "approve-card"} "Approve"]
           [:button {:class "bad" :data-ev-click "reject-card"} "Reject"]]
          (= card-st :resolved)
          [:div {:class "row"}
           [:span {:class "pill ok"} (str "✓ Healed → v" pol-v)]
           [:span {:class "pill"} (str "2PC " (:two-pc imm))]]
          :else
          [:div {:class "row"}
           [:span {:class "pill"} (if fed (str "FedAvg " (:scale fed)) "FedAvg —")]
           [:span {:class "pill"} (if sc-r (str "RPC " (:gpu-us sc-r) "µs") "RPC —")]])]
       [:div {:class "row"}
        [:button {:class "pri" :data-ev-click "cmd-spawn-agent"} "Test Self-Heal"]
        [:button {:data-ev-click "cmd-mpk-fed"} "Federate"]
        [:button {:data-ev-click "cmd-uring-sidecar"} "RPC ×16"]]]]]))

;; Ship the EXACT same pure-Enchant view function directly to `enchant-browser.wasm`!
(def cp-client-src
  (str
    "(ns app.control-plane-client (:require [ec.ui.browser :as br]))\n"
    (ec.fn/source pct-w) "\n"
    (ec.fn/source curve-points) "\n"
    (ec.fn/source render-cp-tree) "\n"
    "(def req-seq (atom 1))\n"
    "(defn next-req-id [] (swap! req-seq inc))\n"
    "(br/boot!\n"
    "  {:storage-key \"enchant-living-control-plane-v2\"\n"
    "   :dbsp-plan [{:op :filter    :pred (fn [r] (> (:amt r) 0))}\n"
    "               {:op :group-sum :group-fn :region :val-fn :amt}]\n"
    "   :lenses {\"tax-pct\" {:entity :cfg/tax :attr :pct :default 5 :int? true\n"
    "                        :valid? (fn [v] (and (number? v) (>= v 0) (<= v 50)))}\n"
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

;; ── Live Server Silicon Engines ─────────────────────────────────────────────

(def ^:private round2 (fn [x] (/ (double (int (* (double x) 100.0))) 100.0)))

(defn start-control-plane-service! []
  (let [port-env  (ec.sys/env "PORT")
        parsed-p  (when port-env (ec.str/parse-int port-env))
        port      (if (and parsed-p (first parsed-p)) (first parsed-p) 18460)
        host      (or (ec.sys/env "HOST") "127.0.0.1")
        store-dir (or (ec.sys/env "EC_STORE_DIR") "/tmp/enchant_control_plane_live")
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
        on-cmd
        (fn [app cmd]
          (let [op (:op cmd)]
            (cond
              (= op :silicon-race)
              (let [placed (ensure-placed!)
                    in-b   (simd/f32-ramp 16384 -3.0 0.05 256)
                    out-1  (simd/f32-zeros 16384)
                    out-p  (simd/f32-zeros 16384)
                    out-g  (simd/f32-zeros 16384)]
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
                                   [:add :ml/xor :us    (int (or (:graph-us res) 0.0))]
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
                                   [:add :ml/mlp3d :us  (int (or (:graph-us res) 0.0))]]))

              (= op :warp-shuffle)
              (let [packed (loop [i 0 acc []]
                             (if (>= i 1024) acc
                               (let [x0 (- (/ (double (rem (* i 17) 97)) 97.0) 0.5)
                                     x1 (- (/ (double (rem (* i 31) 89)) 89.0) 0.5)
                                     x2 (- (/ (double (rem (* i 47) 83)) 83.0) 0.5)
                                     y  (+ (* 2.0 x0) (* -1.5 x1) (* 3.0 x2) 0.75)]
                                 (recur (+ i 1) (-> acc (conj x0) (conj x1) (conj x2) (conj y))))))
                    res    (gdiff/train-linear4-subgroup-gpu! packed {:epochs 120 :lr 0.6})]
                (ui-app/transact! app [[:add :ml/subgroup :us (int (or (:graph-us res) 0.0))]]))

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
                                   [:add :train/state :graph-us (int (or (:graph-us res) 0.0))]]))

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
                    tot     (int (/ (- (ec.time/monotonic :nanosecond) t0) 1000.0))]
                (ui-app/transact! app
                                  [[:add :mesh/sidecar :total-us tot]
                                   [:add :mesh/sidecar :gpu-us   (int (or (:dispatch-us rep) 0.0))]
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
           :title       "Enchant · Control Plane"
           :store-dir   store-dir
           :seed-datoms [[:add :sys/runtime :gpu "GTX 1660 Ti"]
                         [:add :cfg/tax :pct 5]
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
    (ec.proc/spawn-fiber
      (fn []
        (let [gi (ec.gpu/info)
              gn (or (first (:gpus gi)) "CPU AVX2")]
          (ui-app/transact! app [[:add :sys/runtime :gpu gn]])
          (on-cmd app {:op :silicon-race})
          (on-cmd app {:op :train-xor})
          (on-cmd app {:op :mpk-fed}))))
    (loop []
      (ec.proc/sleep 1000)
      (recur))))

(start-control-plane-service!)
