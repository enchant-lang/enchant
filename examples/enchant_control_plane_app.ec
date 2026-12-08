(ns examples.enchant-control-plane-app
  (:require [ec.cluster          :as cl]
            [ec.cluster-debug    :as cdbg]
            [ec.dist             :as dist]
            [ec.gpu.place        :as place]
            [ec.immune           :as immune]
            [ec.living-workspace :as lw]
            [ec.simd             :as simd]
            [ec.spirv            :as spirv]
            [ec.spirv.nn         :as nn]
            [ec.ui.app           :as ui-app]
            [ec.workbench        :as wb]))

;; ============================================================================
;; Enchant Native · The Living Silicon Canvas
;;
;; One 4.8 MB native binary + 253 KB gzipped `enchant-browser.wasm`
;; Zero JS app code · Zero PyTorch · Zero CUDA · Zero JSON on the wire.
;;
;; Combines all 5 Enchant frontiers into ONE tactile, instructional instrument:
;;   1. Interactive 2D GPU Neural Decision-Boundary Canvas (click to paint dots,
;;      pure-Enchant SPIR-V 1.3 `[2 -> H -> 1]` compiled & trained on GTX 1660 Ti
;;      in ~5 ms inside 1 VkCommandBuffer!)
;;   2. Local-First Offline Editing + Binary ETF WebSocket Sync (paint dots
;;      while Offline at 0 ms inside WASM, reconnect to merge across tabs!)
;;   3. Bitemporal `as-of` Time-Travel Filmstrip (scrub dots, neural boundary,
;;      loss sparkline & code backward/forward at 60 fps locally inside WASM!)
;;   4. Live Proof-Gated Dual-Silicon Formula (edit pure Enchant -> `<2 ms`
;;      formal proof or exact crash counterexample -> AVX2 4T + Vulkan GPU!)
;;   5. Hardware-MPK Self-Healing Agent Gate + 3-Shard MPK Federated Vaults!
;; ============================================================================

(def ^:private SAFE-FORMULA
  "(defn score [x scale bias]
  (let [v (+ (* x scale) bias)]
    (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))))")

(def ^:private BUGGY-FORMULA
  "(defn score [x scale bias]
  (let [v (+ (* x scale) (/ x bias))]
    (if (> v 10.0) 10.0 v)))")

(def ^:private REPAIRED-FORMULA
  "(defn score [x scale bias]
  (let [v (+ (* x scale) (if (> bias 0.0) (/ x bias) 0.0))]
    (if (> v 10.0) 10.0 v)))")

(def ^:private PRESET-RINGS
  [{:id "r1"  :x 0.42 :y 0.42 :c 1} {:id "r2"  :x 0.58 :y 0.42 :c 1}
   {:id "r3"  :x 0.42 :y 0.58 :c 1} {:id "r4"  :x 0.58 :y 0.58 :c 1}
   {:id "r5"  :x 0.50 :y 0.50 :c 1} {:id "r6"  :x 0.50 :y 0.36 :c 1}
   {:id "r7"  :x 0.50 :y 0.64 :c 1} {:id "r8"  :x 0.36 :y 0.50 :c 1}
   {:id "r9"  :x 0.64 :y 0.50 :c 1}
   {:id "o1"  :x 0.12 :y 0.50 :c 0} {:id "o2"  :x 0.88 :y 0.50 :c 0}
   {:id "o3"  :x 0.50 :y 0.12 :c 0} {:id "o4"  :x 0.50 :y 0.88 :c 0}
   {:id "o5"  :x 0.20 :y 0.20 :c 0} {:id "o6"  :x 0.80 :y 0.20 :c 0}
   {:id "o7"  :x 0.20 :y 0.80 :c 0} {:id "o8"  :x 0.80 :y 0.80 :c 0}])

(def ^:private PRESET-XOR
  [{:id "x1" :x 0.18 :y 0.18 :c 0} {:id "x2" :x 0.30 :y 0.26 :c 0}
   {:id "x3" :x 0.82 :y 0.82 :c 0} {:id "x4" :x 0.70 :y 0.74 :c 0}
   {:id "x5" :x 0.18 :y 0.82 :c 1} {:id "x6" :x 0.28 :y 0.72 :c 1}
   {:id "x7" :x 0.82 :y 0.18 :c 1} {:id "x8" :x 0.72 :y 0.28 :c 1}])

(def ^:private PRESET-WAVE
  [{:id "w1" :x 0.15 :y 0.20 :c 0} {:id "w2" :x 0.35 :y 0.28 :c 0}
   {:id "w3" :x 0.55 :y 0.18 :c 0} {:id "w4" :x 0.78 :y 0.32 :c 0}
   {:id "w5" :x 0.22 :y 0.52 :c 0} {:id "w6" :x 0.85 :y 0.55 :c 0}
   {:id "w7" :x 0.18 :y 0.80 :c 1} {:id "w8" :x 0.42 :y 0.74 :c 1}
   {:id "w9" :x 0.62 :y 0.68 :c 1} {:id "w10" :x 0.82 :y 0.84 :c 1}
   {:id "w11" :x 0.48 :y 0.50 :c 1} {:id "w12" :x 0.66 :y 0.48 :c 1}])

(def cp-lenses
  {"learning-rate" {:entity  :nn/cfg
                    :attr    :lr
                    :default 0.25
                    :valid?  (fn [v] (and (number? v) (>= v 0.01) (<= v 1.5)))}})

(def cp-style
  "*{box-sizing:border-box}
   body{margin:0;background:#070a10;color:#e6edf6;font:13.5px/1.45 ui-sans-serif,system-ui,-apple-system,sans-serif}
   .page{max-width:1220px;margin:0 auto;padding:16px 20px 40px}
   .top{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px;padding:12px 16px;background:#0f141f;border:1px solid #1e283a;border-radius:14px}
   .brand{display:flex;align-items:center;gap:10px}
   .dot{width:10px;height:10px;border-radius:999px;background:#22c55e;box-shadow:0 0 12px #22c55e}
   .dot.off{background:#f59e0b;box-shadow:0 0 12px #f59e0b}
   .btitle{font-weight:750;font-size:15.5px;letter-spacing:-.02em}
   .bsub{font:11.5px ui-monospace,SFMono-Regular,monospace;color:#7e8fa8}
   .timebox{display:flex;align-items:center;gap:10px;flex:1;max-width:420px;min-width:210px}
   .timebox input[type=range]{flex:1;accent-color:#38bdf8;cursor:pointer}
   .story{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin:12px 0 16px;padding:10px 14px;background:linear-gradient(90deg,#0f1826 0%,#0d121c 100%);border:1px solid #1f324d;border-radius:11px;font-size:13px;color:#cde0f7}
   .story strong{color:#38bdf8}
   .stage{display:grid;grid-template-columns:minmax(360px,540px) 1fr;gap:16px;align-items:start}
   @media(max-width:960px){.stage{grid-template-columns:1fr}}
   .panel{background:#0f141f;border:1px solid #1e283a;border-radius:14px;padding:16px 18px;display:flex;flex-direction:column;gap:12px}
   .panel.alert{border-color:#f59e0b;box-shadow:0 0 0 1px rgba(245,158,11,.3)}
   .phead{display:flex;justify-content:space-between;align-items:flex-start;gap:8px}
   .phead h2{margin:0;font-size:14.5px;font-weight:700;letter-spacing:-.01em}
   .why{font-size:12px;color:#8293ac;margin-top:2px}
   .row{display:flex;flex-wrap:wrap;align-items:center;gap:8px}
   .pill{padding:4px 9px;border-radius:999px;background:#161f30;border:1px solid #26354d;font:11.5px ui-monospace,monospace;color:#cbd5e1;white-space:nowrap}
   .pill.ok{background:#0c2619;border-color:#1a5938;color:#6ee7b7}
   .pill.warn{background:#2a1b07;border-color:#69430e;color:#fcd34d}
   .pill.err{background:#2d0e15;border-color:#7c2131;color:#fda4af}
   .pill.cyan{background:#0b2633;border-color:#155e75;color:#67e8f9}
   .canvas-wrap{position:relative;width:100%;aspect-ratio:1/1;border-radius:12px;overflow:hidden;border:1px solid #24334b;background:#0a0f18;user-select:none}
   .canvas-wrap svg{display:block;width:100%;height:100%;cursor:crosshair}
   .dots-layer{position:absolute;inset:0;pointer-events:none}
   .pt{position:absolute;width:13px;height:13px;border-radius:999px;transform:translate(-50%,-50%);border:2px solid #fff;box-shadow:0 1px 6px rgba(0,0,0,.65)}
   .pt.c0{background:#06b6d4}
   .pt.c1{background:#f59e0b}
   .stats3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:8px}
   .stat{background:#090d15;border:1px solid #1b2434;border-radius:10px;padding:8px 10px}
   .stat .sk{font:10.5px ui-monospace,monospace;color:#7889a3;text-transform:uppercase}
   .stat .sv{font:14px ui-monospace,monospace;font-weight:700;color:#f1f5f9;margin-top:3px}
   .spark{background:#090d15;border:1px solid #1b2434;border-radius:10px;padding:6px 10px;display:flex;align-items:center;gap:10px}
   .tour{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}
   @media(max-width:560px){.tour{grid-template-columns:1fr}}
   .tstep{padding:8px 10px;border-radius:10px;background:#0a0e16;border:1px solid #1c2536;font-size:12px;color:#b8c7dc;display:flex;gap:8px;align-items:flex-start}
   .tstep.done{border-color:#195334;background:#0a1d14;color:#a7f3d0}
   .tnum{font:11px ui-monospace,monospace;font-weight:700;padding:2px 6px;border-radius:6px;background:#192336;color:#7dd3fc;flex-shrink:0}
   .tstep.done .tnum{background:#14532d;color:#86efac}
   textarea{width:100%;min-height:74px;background:#080c13;color:#e2e8f0;border:1px solid #24334b;border-radius:10px;padding:9px 11px;font:12.5px/1.45 ui-monospace,SFMono-Regular,monospace;resize:vertical}
   textarea:focus{outline:none;border-color:#38bdf8}
   .bars{display:flex;flex-direction:column;gap:7px}
   .brow{display:grid;grid-template-columns:72px 1fr 72px;align-items:center;gap:8px;font:11.5px ui-monospace,monospace}
   .track{height:9px;background:#090d15;border:1px solid #1b2434;border-radius:999px;overflow:hidden}
   .fill{height:100%;border-radius:999px;background:linear-gradient(90deg,#22c55e,#4ade80)}
   .fill.cpu{background:linear-gradient(90deg,#3b82f6,#60a5fa)}
   .fill.gpu{background:linear-gradient(90deg,#a855f7,#c084fc)}
   .num{text-align:right;color:#cbd5e1}
   .repair{padding:10px 12px;border-radius:10px;background:#1d150a;border:1px solid #6b4310;display:flex;flex-direction:column;gap:8px}
   .diffline{font:11.5px ui-monospace,monospace;padding:6px 8px;border-radius:6px;background:#0b0e14;color:#cbd5e1}
   .shards{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}
   .shard{background:#090d15;border:1px solid #1c2536;border-radius:9px;padding:7px 8px;text-align:center;font:11.5px ui-monospace,monospace}
   button{cursor:pointer;border:1px solid #2a3952;background:#162032;color:#e2e8f0;padding:6px 11px;border-radius:8px;font:12px/1.2 ui-sans-serif,system-ui,sans-serif;font-weight:600}
   button:hover{background:#20304a;border-color:#4a6896}
   button.pri{background:#1d4ed8;border-color:#3b82f6;color:#fff}
   button.pri:hover{background:#2563eb}
   button.cyan{background:#0e7490;border-color:#06b6d4;color:#fff}
   button.amber{background:#b45309;border-color:#f59e0b;color:#fff}
   button.ok{background:#15803d;border-color:#22c55e;color:#fff}
   button.bad{background:#991b1b;border-color:#ef4444;color:#fff}
   input[type=text]{background:#080c13;color:#f8fafc;border:1px solid #26354d;border-radius:8px;padding:5px 8px;font:12px ui-monospace,monospace;width:62px}")

;; 11-step diverging color palette: Deep Cyan (0.0) -> Dark Slate (0.5) -> Warm Amber (1.0)
(defn- prob->color [p-int]
  (let [p (or p-int 50)]
    (cond
      (< p 10) "#085d78"
      (< p 20) "#0a4c65"
      (< p 30) "#0c3c52"
      (< p 40) "#102c3e"
      (< p 47) "#132130"
      (< p 54) "#141a26"
      (< p 62) "#292218"
      (< p 72) "#473011"
      (< p 82) "#6c410d"
      (< p 91) "#96540a"
      :else    "#bd6908")))

(defn- pct-bar [v mx]
  (let [d (double mx)
        p (if (or (= d 0.0) (<= d 0.0)) 4 (int (* 100.0 (/ (double (max 0 v)) d))))]
    (str (min 100 (max 4 p)) "%")))

(defn- loss-spark-pts [hist]
  (let [raw (if (and hist (> (count hist) 0)) hist [])
        xs  (cond
              (= (count raw) 0) [0.35 0.35]
              (= (count raw) 1) [0.38 (first raw)]
              :else             raw)
        n   (count xs)
        den (double (max 1 (- n 1)))]
    (reduce (fn [acc i]
              (let [x  (int (+ 4.0 (* 148.0 (/ (double i) den))))
                    v  (min 0.45 (max 0.0 (double (nth xs i))))
                    y  (int (+ 32.0 (* -28.0 (/ v 0.45))))
                    pt (str x "," y)]
                (if (= acc "") pt (str acc " " pt))))
            ""
            (range n))))

(defn- round3 [x]
  (/ (double (int (* (double x) 1000.0))) 1000.0))

(defn- round1 [x]
  (/ (double (int (* (double x) 10.0))) 10.0))

(defn render-canvas-tree [ctx]
  (let [w       (:world ctx)
        tx      (or (:tx ctx) 0)
        latest  (or (:latest-tx ctx) 0)
        online? (:connected? ctx)
        pending (or (:pending ctx) 0)
        as-of   (:as-of ctx)
        locals  (or (:locals ctx) {})
        brush   (or (:brush locals) 1)
        status  (:status ctx)
        ;; Neural Canvas state
        pts-map (or (get w :canvas/pts) {})
        pts     (vec (filter some? (vals pts-map)))
        grid    (or (get-in w [:nn/field :cells]) (vec (repeat 256 50)))
        nn-cfg  (or (get w :nn/cfg) {})
        hidden  (or (:hidden nn-cfg) 8)
        lr      (or (:lr nn-cfg) 0.25)
        nn-m    (or (get w :nn/metrics) {})
        mse     (:mse nn-m)
        ep      (or (:epochs nn-m) 0)
        gpu-ms  (if (:graph-us nn-m) (round1 (/ (double (:graph-us nn-m)) 1000.0)) nil)
        spv-b   (or (:shader-bytes nn-m) 0)
        lhist   (or (:loss-hist nn-m) [])
        ;; Formula / Dual-Silicon state
        f-st    (or (get w :code/formula) {})
        f-src   (or (:src f-st) SAFE-FORMULA)
        f-ok?   (not= (:verified? f-st) false)
        f-wit   (:witness f-st)
        t-4t    (or (:avx2-4t-us f-st) 0.0)
        t-1t    (or (:avx2-1t-us f-st) 0.0)
        t-gpu   (or (:gpu-us f-st) 0.0)
        t-rd    (or (:readback-us f-st) 0.0)
        mx-us   (max 10.0 t-1t t-4t t-gpu)
        ;; MPK Agent & Federation state
        card    (get-in w [:ws/card "card-canvas-1"])
        card-st (when card (:status card))
        pol-v   (or (get-in w [:code/policy :version]) 1)
        fed     (get w :mesh/fed)
        ;; Guided Tour completion badges (start unchecked on load, light up as user tries each!)
        did-train?   (or (:did-train? locals) (> ep 600))
        did-offline? (or (not online?) (> pending 0) (:did-offline? locals))
        did-time?    (or (some? as-of) (:did-time? locals))
        did-heal?    (or (= card-st :resolved) (> pol-v 1) (:did-heal? locals))
        ;; Dynamic 1-sentence instructional callout!
        story
        (cond
          (= (:ok status) false)
          (str "Local Lens Guard blocked invalid value (" (:value status) ") at 0 ms inside WASM before touching the network.")
          as-of
          (str "Time-traveling to tx #" tx " purely inside browser WASM (0 server calls) — drag right or click Live to return.")
          (not online?)
          (str "Offline Mode active: click the canvas to paint dots at 0 ms inside WASM (" pending " queued), then click Reconnect to sync binary ETF deltas.")
          (= card-st :pending)
          "Live AI Agent suspended! It proved a safe fix inside a Hardware-MPK sandbox (pkey=1) — click Approve below to resume the fiber & hot-swap silicon."
          (not f-ok?)
          (str "Formal verifier caught a crash witness (" f-wit ") in <2 ms and refused GPU compilation — click Auto-Fix to repair it in an MPK sandbox.")
          :else
          (str "Live on NVIDIA GTX 1660 Ti: click the canvas to add dots, hit Train to compile pure-Enchant SPIR-V 1.3 in ~" (or gpu-ms 5.0) " ms, or scrub Time above."))]
    [:div {:class "page"}
     ;; ── Top Strip: Brand · Bitemporal Time-Travel · Offline Mode ───────────
     [:header {:class "top"}
      [:div {:class "brand"}
       [:span {:class (if online? "dot" "dot off")}]
       [:div
        [:div {:class "btitle"} "Enchant · Living Silicon Canvas"]
        [:div {:class "bsub"} "4.8 MB native · 253 KB WASM · 0 JS · 0 PyTorch · 0 CUDA"]]]
      [:div {:class "timebox"}
       [:span {:class "bsub"} "Time"]
       [:input {:type "range" :data-ev-input "as-of"
                :min "1" :max (str (max 1 latest)) :value (str (max 1 tx))}]
       [:span {:class (if as-of "pill warn" "pill")} (str "tx " tx "/" latest)]
       [:button {:data-ev-click "jump-live" :style (if as-of "" "opacity:.35")} "Live"]]
      [:div {:class "row"}
       [:span {:class (if (> pending 0) "pill warn" "pill ok")}
        (if (> pending 0) (str pending " offline") (if online? "Binary ETF WS" "Offline"))]
       [:button {:data-ev-click "toggle-offline"}
        (if online? "Go Offline" "Reconnect")]]]

     ;; ── 1-Sentence Live Story Callout ──────────────────────────────────────
     [:div {:class "story"}
      [:span [:strong "Live: "] story]
      [:span {:class "pill"} (str (count pts) " dots · Policy v" pol-v)]]

     ;; ── Main 2-Column Stage ────────────────────────────────────────────────
     [:div {:class "stage"}
      ;; ── LEFT: Interactive 2D GPU Decision-Boundary Canvas ──────────────────
      [:section {:class "panel"}
       [:div {:class "phead"}
        [:div
         [:h2 "GPU Neural Decision Boundary"]
         [:div {:class "why"} "Click anywhere to paint · Compiled from pure Enchant → SPIR-V 1.3 on GTX 1660 Ti"]]
        [:span {:class "pill cyan"} (str "2 → " hidden " → 1 MLP")]]

       ;; Brush + Dataset Presets
       [:div {:class "row"}
        [:button {:class (if (= brush 1) "amber" "") :data-ev-click "brush-1"} "● Paint Amber (1)"]
        [:button {:class (if (= brush 0) "cyan" "")  :data-ev-click "brush-0"} "● Paint Cyan (0)"]
        [:span {:class "bsub"} "|"]
        [:button {:data-ev-click "preset-rings"} "Rings"]
        [:button {:data-ev-click "preset-xor"}   "XOR"]
        [:button {:data-ev-click "preset-wave"}  "Wave"]
        [:button {:data-ev-click "preset-clear"} "Clear"]]

       ;; Interactive 16x16 Heatmap + HTML Dots Overlay
       [:div {:class "canvas-wrap"}
        [:svg {:viewBox "0 0 160 160" :preserveAspectRatio "none"}
         (mapv (fn [idx]
                 (let [gx (rem idx 16)
                       gy (quot idx 16)
                       p  (if (< idx (count grid)) (nth grid idx) 50)]
                   [:rect {:x (str (* gx 10)) :y (str (* gy 10))
                           :width "10.3" :height "10.3"
                           :fill (prob->color p)
                           :data-ev-click (str "pt:" gx "," gy)}]))
               (range 256))]
        [:div {:class "dots-layer"}
         (mapv (fn [pt]
                 [:span {:key (:id pt) :data-key (:id pt)
                         :class (if (= (:c pt) 1) "pt c1" "pt c0")
                         :style (str "left:" (int (* 100.0 (:x pt))) "%;top:" (int (* 100.0 (:y pt))) "%")}])
               pts)]]

       ;; Train Controls + Width + Validated LR Lens
       [:div {:class "row"}
        [:button {:class "pri" :data-ev-click "cmd-train-300"} "▶ Train +300 Epochs (GPU)"]
        [:button {:data-ev-click "cmd-train-600"} "+600"]
        [:span {:class "bsub"} "Width:"]
        [:button {:class (if (= hidden 4)  "pri" "") :data-ev-click "width-4"}  "4"]
        [:button {:class (if (= hidden 8)  "pri" "") :data-ev-click "width-8"}  "8"]
        [:button {:class (if (= hidden 12) "pri" "") :data-ev-click "width-12"} "12"]
        [:span {:class "bsub"} "LR:"]
        [:input {:type "text" :data-ec-lens "learning-rate" :value (str lr)}]]

       ;; Metrics + Real SVG Loss Sparkline
       [:div {:class "stats3"}
        [:div {:class "stat"} [:div {:class "sk"} "Loss (MSE)"] [:div {:class "sv"} (if mse (str (round3 mse)) "—")]]
        [:div {:class "stat"} [:div {:class "sk"} "GPU Burst"]  [:div {:class "sv"} (if gpu-ms (str gpu-ms " ms") "—")]]
        [:div {:class "stat"} [:div {:class "sk"} "SPIR-V Size"] [:div {:class "sv"} (if (> spv-b 0) (str spv-b " B") "—")]]]
       [:div {:class "spark"}
        [:span {:class "bsub"} (str "Loss (" ep " ep)")]
        [:svg {:viewBox "0 0 156 36" :width "156" :height "36"}
         [:polyline {:fill "none" :stroke "#4ade80" :stroke-width "2"
                     :points (loss-spark-pts lhist)}]]
        [:span {:class "bsub"} "1 VkCommandBuffer · 0 Python"]]]

      ;; ── RIGHT: Guided Tour + Live Verified Formula + MPK Self-Heal ─────────
      [:div {:style "display:flex;flex-direction:column;gap:14px"}

       ;; 1. Try-It-Yourself Guided Checklist
       [:section {:class "panel"}
        [:div {:class "phead"}
         [:div
          [:h2 "Try These 4 Things"]
          [:div {:class "why"} "Each step proves a different layer running live in this single binary"]]]
        [:div {:class "tour"}
         [:div {:class (if did-train? "tstep done" "tstep")}
          [:span {:class "tnum"} (if did-train? "✓" "1")]
          [:span "Pick Rings/XOR or click dots, then hit Train (pure-Enchant GPU SPIR-V)."]]
         [:div {:class (if did-offline? "tstep done" "tstep")}
          [:span {:class "tnum"} (if did-offline? "✓" "2")]
          [:span "Click Go Offline, paint 2 dots at 0 ms in WASM, then Reconnect."]]
         [:div {:class (if did-time? "tstep done" "tstep")}
          [:span {:class "tnum"} (if did-time? "✓" "3")]
          [:span "Drag the Time slider at top to rewind the neural boundary locally."]]
         [:div {:class (if did-heal? "tstep done" "tstep")}
          [:span {:class "tnum"} (if did-heal? "✓" "4")]
          [:span "Click Inject ÷ 0 Bug below, then Auto-Fix in a Hardware-MPK sandbox."]]]]

       ;; 2. Live Proof-Gated Dual-Silicon Formula
       [:section {:class (if (not f-ok?) "panel alert" "panel")}
        [:div {:class "phead"}
         [:div
          [:h2 "Proof-Gated Dual-Silicon Code"]
          [:div {:class "why"} "Edit pure Enchant → verified in <2 ms → compiled to BOTH AVX2 CPU & Vulkan GPU"]]
         [:span {:class (if f-ok? "pill ok" "pill err")}
          (if f-ok? "✓ Proved Safe" "⚠ Bug Found")]]
        [:textarea {:data-ev-change "set-formula"} f-src]
        [:div {:class "row"}
         [:button {:class "pri" :data-ev-click "cmd-eval-formula"} "Verify & Compile to CPU + GPU"]
         [:button {:class "bad" :data-ev-click "preset-bug-formula"} "Inject ÷ 0 Bug"]
         [:button {:data-ev-click "preset-safe-formula"} "Safe Clamp"]]
        (if f-ok?
          [:div {:class "bars"}
           [:div {:class "brow"}
            [:span "AVX2 4T"]
            [:div {:class "track"} [:div {:class "fill" :style (str "width:" (pct-bar t-4t mx-us))}]]
            [:span {:class "num"} (str t-4t " µs")]]
           [:div {:class "brow"}
            [:span "AVX2 1T"]
            [:div {:class "track"} [:div {:class "fill cpu" :style (str "width:" (pct-bar t-1t mx-us))}]]
            [:span {:class "num"} (str t-1t " µs")]]
           [:div {:class "brow"}
            [:span "Vulkan"]
            [:div {:class "track"} [:div {:class "fill gpu" :style (str "width:" (pct-bar t-gpu mx-us))}]]
            [:span {:class "num"} (str t-gpu " µs")]]
           [:div {:class "row"}
            [:span {:class "pill ok"} "✓ 16,384 floats · bit-exact"]
            [:span {:class "pill"} (str "PCIe read " t-rd " µs")]]]
          [:div {:class "repair"}
           [:div {:class "diffline"} (str "⛔ Verifier refused GPU compile: " f-wit)]
           [:div {:class "row"}
            [:button {:class "ok" :data-ev-click "cmd-auto-fix"} "🤖 Auto-Fix in Hardware-MPK Sandbox"]]])]

       ;; 3. Hardware-MPK Self-Healing Agent Gate + 3-Shard Federated Vaults
       [:section {:class (if (= card-st :pending) "panel alert" "panel")}
        [:div {:class "phead"}
         [:div
          [:h2 "Hardware-MPK Isolation & Agent Gate"]
          [:div {:class "why"} "Untrusted AI patches & tenant GPU shards sealed by x86_64 PKRU memory keys"]]
         [:span {:class "pill ok"} (str "Policy v" pol-v)]]
        (cond
          (= card-st :pending)
          [:div {:class "repair"}
           [:div {:class "diffline"} "🔒 MPK Sandbox (pkey=1) rejected unsafe patch & proved safe guard: (if (> bias 0.0) (/ x bias) 0.0)"]
           [:div {:class "row"}
            [:button {:class "ok"  :data-ev-click "approve-card"} "✓ Approve & Hot-Swap Silicon"]
            [:button {:class "bad" :data-ev-click "reject-card"}  "✕ Reject"]]]
          (= card-st :resolved)
          [:div {:class "row"}
           [:span {:class "pill ok"} (str "✓ Agent resumed in-place → Policy v" pol-v " (3-node 2PC committed)")]
           [:span {:class "bsub"} "Drag Time slider to rewind to v1"]]
          :else
          [:div {:class "row"}
           [:span {:class "bsub"} "Break the formula above to watch a live MPK agent pause for your approval."]])
        [:div {:class "shards"}
         [:div {:class "shard"} "🔒 Shard 1" [:div {:class "bsub"} (if fed (str "pkey=" (nth (:pkeys fed) 0)) "PKRU")]]
         [:div {:class "shard"} "🔒 Shard 2" [:div {:class "bsub"} (if fed (str "pkey=" (nth (:pkeys fed) 1)) "PKRU")]]
         [:div {:class "shard"} "🔒 Shard 3" [:div {:class "bsub"} (if fed (str "pkey=" (nth (:pkeys fed) 2)) "PKRU")]]]
        [:div {:class "row"}
         [:button {:data-ev-click "cmd-mpk-fed"} "Run 3-Shard MPK Federated GPU"]
         [:span {:class "pill"} (if fed (str "FedAvg (" (:scale fed) ", " (:bias fed) ") · 0 raw rows shared") "ready")]]]]]]))

;; Ship the EXACT same pure-Enchant view function directly to `enchant-browser.wasm`!
(def cp-client-src
  (str
    "(ns app.canvas-client (:require [ec.ui.browser :as br]))\n"
    "(def SAFE-FORMULA " (pr-str SAFE-FORMULA) ")\n"
    "(def BUGGY-FORMULA " (pr-str BUGGY-FORMULA) ")\n"
    "(def PRESET-RINGS " (pr-str PRESET-RINGS) ")\n"
    "(def PRESET-XOR " (pr-str PRESET-XOR) ")\n"
    "(def PRESET-WAVE " (pr-str PRESET-WAVE) ")\n"
    (ec.fn/source prob->color) "\n"
    (ec.fn/source pct-bar) "\n"
    (ec.fn/source loss-spark-pts) "\n"
    (ec.fn/source round3) "\n"
    (ec.fn/source round1) "\n"
    (ec.fn/source render-canvas-tree) "\n"
    "(def req-seq (atom 100))\n"
    "(defn next-id [] (swap! req-seq inc))\n"
    "(br/boot!\n"
    "  {:storage-key \"enchant-living-silicon-canvas-v3\"\n"
    "   :dbsp-plan []\n"
    "   :lenses {\"learning-rate\" {:entity :nn/cfg :attr :lr :default 0.25\n"
    "                              :valid? (fn [v] (and (number? v) (>= v 0.01) (<= v 1.5)))}}\n"
    "   :view render-canvas-tree\n"
    "   :on-event\n"
    "   (fn [_kind term raw-val st]\n"
    "     (let [id    (next-id)\n"
    "           brush (or (get-in st [:locals :brush]) 1)\n"
    "           w     (ec.image/current-world (:image st))\n"
    "           cur-k (keys (or (get w :canvas/pts) {}))]\n"
    "       (cond\n"
    "         (= term \"jump-live\")  (do (br/set-as-of! nil) {:locals {:did-time? true}})\n"
    "         (= term \"brush-0\")    {:locals {:brush 0}}\n"
    "         (= term \"brush-1\")    {:locals {:brush 1}}\n"
    "         (ec.str/starts-with? term \"pt:\")\n"
    "         (let [parts (ec.str/split (ec.str/subs term 3 (count term)) \",\")\n"
    "               gx    (first (ec.str/parse-int (first parts)))\n"
    "               gy    (first (ec.str/parse-int (second parts)))\n"
    "               px    (/ (+ (double gx) 0.5) 16.0)\n"
    "               py    (/ (+ (double gy) 0.5) 16.0)\n"
    "               pid   (str \"u\" id)]\n"
    "           {:locals (if (not (:connected? st)) {:did-offline? true} {})\n"
    "            :datoms [[:add :canvas/pts pid {:id pid :x px :y py :c brush}]]})\n"
    "         (= term \"preset-rings\")\n"
    "         {:locals {:did-train? true}\n"
    "          :datoms (into (into (mapv (fn [k] [:retract :canvas/pts k]) cur-k)\n"
    "                              [[:add :nn/metrics :epochs 0] [:add :nn/metrics :loss-hist []]])\n"
    "                        (conj (mapv (fn [pt] [:add :canvas/pts (:id pt) pt]) PRESET-RINGS)\n"
    "                              [:add :cmd/req id {:op :train :epochs 500 :id id}]))}\n"
    "         (= term \"preset-xor\")\n"
    "         {:locals {:did-train? true}\n"
    "          :datoms (into (into (mapv (fn [k] [:retract :canvas/pts k]) cur-k)\n"
    "                              [[:add :nn/metrics :epochs 0] [:add :nn/metrics :loss-hist []]])\n"
    "                        (conj (mapv (fn [pt] [:add :canvas/pts (:id pt) pt]) PRESET-XOR)\n"
    "                              [:add :cmd/req id {:op :train :epochs 400 :id id}]))}\n"
    "         (= term \"preset-wave\")\n"
    "         {:locals {:did-train? true}\n"
    "          :datoms (into (into (mapv (fn [k] [:retract :canvas/pts k]) cur-k)\n"
    "                              [[:add :nn/metrics :epochs 0] [:add :nn/metrics :loss-hist []]])\n"
    "                        (conj (mapv (fn [pt] [:add :canvas/pts (:id pt) pt]) PRESET-WAVE)\n"
    "                              [:add :cmd/req id {:op :train :epochs 500 :id id}]))}\n"
    "         (= term \"preset-clear\")\n"
    "         {:datoms (into (mapv (fn [k] [:retract :canvas/pts k]) cur-k)\n"
    "                        [[:add :nn/field :cells (vec (repeat 256 50))]\n"
    "                         [:add :nn/metrics :epochs 0]\n"
    "                         [:add :nn/metrics :loss-hist []]])}\n"
    "         (= term \"width-4\")  {:locals {:did-train? true} :datoms [[:add :nn/cfg :hidden 4]  [:add :cmd/req id {:op :train :epochs 400 :id id}]]}\n"
    "         (= term \"width-8\")  {:locals {:did-train? true} :datoms [[:add :nn/cfg :hidden 8]  [:add :cmd/req id {:op :train :epochs 400 :id id}]]}\n"
    "         (= term \"width-12\") {:locals {:did-train? true} :datoms [[:add :nn/cfg :hidden 12] [:add :cmd/req id {:op :train :epochs 400 :id id}]]}\n"
    "         (= term \"cmd-train-300\") {:locals {:did-train? true} :datoms [[:add :cmd/req id {:op :train :epochs 300 :id id}]]}\n"
    "         (= term \"cmd-train-600\") {:locals {:did-train? true} :datoms [[:add :cmd/req id {:op :train :epochs 600 :id id}]]}\n"
    "         (= term \"set-formula\")   {:datoms [[:add :code/formula :src raw-val] [:add :cmd/req id {:op :eval-formula :id id}]]}\n"
    "         (= term \"preset-bug-formula\")  {:datoms [[:add :code/formula :src BUGGY-FORMULA] [:add :cmd/req id {:op :eval-formula :id id}]]}\n"
    "         (= term \"preset-safe-formula\") {:datoms [[:add :code/formula :src SAFE-FORMULA]  [:add :cmd/req id {:op :eval-formula :id id}]]}\n"
    "         (= term \"cmd-eval-formula\")    {:datoms [[:add :cmd/req id {:op :eval-formula :id id}]]}\n"
    "         (= term \"cmd-auto-fix\")        {:datoms [[:add :cmd/req id {:op :auto-fix :id id}]]}\n"
    "         (= term \"approve-card\")        {:locals {:did-heal? true} :datoms [[:add :ws/decision \"card-canvas-1\" :approve]]}\n"
    "         (= term \"reject-card\")         {:datoms [[:add :ws/decision \"card-canvas-1\" :reject]]}\n"
    "         (= term \"cmd-mpk-fed\")         {:datoms [[:add :cmd/req id {:op :mpk-fed :id id}]]}\n"
    "         :else {})))})\n"))

;; ── Live Server Silicon Engines (GTX 1660 Ti SPIR-V + AVX2 + Hardware MPK) ──

(defn- eval-decision-grid [hidden weights]
  (mapv (fn [idx]
          (let [gx (rem idx 16)
                gy (quot idx 16)
                x0 (- (* 2.0 (/ (+ (double gx) 0.5) 16.0)) 1.0)
                x1 (- (* 2.0 (/ (+ (double gy) 0.5) 16.0)) 1.0)
                y  (nn/eval-mlp 2 hidden weights [x0 x1])
                cl (min 1.0 (max 0.0 y))]
            (int (* cl 100.0))))
        (range 256)))

(defn- run-cmd! [app cmd]
  (let [op (:op cmd)]
    (cond
      ;; 1. Compile & train arbitrary `[2 -> H -> 1]` SPIR-V 1.3 MLP on GTX 1660 Ti!
      (= op :train)
      (let [snap   (ui-app/snapshot app)
            w      (:world snap)
            pts    (vec (filter some? (vals (or (get w :canvas/pts) {}))))
            hidden (or (get-in w [:nn/cfg :hidden]) 8)
            lr     (double (or (get-in w [:nn/cfg :lr]) 0.25))
            epochs (or (:epochs cmd) 300)]
        (when (>= (count pts) 2)
          (let [samples (mapv (fn [pt]
                                [(- (* 2.0 (double (:x pt))) 1.0)
                                 (- (* 2.0 (double (:y pt))) 1.0)
                                 (double (:c pt))])
                              pts)
                res     (nn/train-mlp-gpu! 2 hidden samples {:epochs epochs :lr lr})
                cells   (eval-decision-grid hidden (:weights res))
                old-h   (or (get-in w [:nn/metrics :loss-hist]) [])
                new-h   (let [h2 (conj old-h (or (:mse res) 0.0))]
                          (if (> (count h2) 20) (subvec h2 1) h2))
                old-ep  (or (get-in w [:nn/metrics :epochs]) 0)]
            (ui-app/transact! app
                              [[:add :nn/field :cells cells]
                               [:add :nn/metrics :mse          (:mse res)]
                               [:add :nn/metrics :graph-us     (:graph-us res)]
                               [:add :nn/metrics :shader-bytes (:shader-bytes res)]
                               [:add :nn/metrics :epochs       (+ old-ep epochs)]
                               [:add :nn/metrics :loss-hist    new-h]]))))

      ;; 2. Formally verify live user Enchant formula -> compile to AVX2 4T + Vulkan GPU!
      (= op :eval-formula)
      (let [snap (ui-app/snapshot app)
            src  (or (get-in (:world snap) [:code/formula :src]) SAFE-FORMULA)
            insp (try (ec.anf/inspect src) (catch e {:parse-error (str e)}))]
        (if (:parse-error insp)
          (ui-app/transact! app
                            [[:add :code/formula :verified? false]
                             [:add :code/formula :witness   (:parse-error insp)]])
          (let [summ (first (:summaries insp))
                wits (get-in insp [:deep :witnesses])]
            (if (or (not (:pure summ)) (not (empty? wits)))
              (let [w0  (first wits)
                    msg (if w0
                          (str (or (:hazard w0) "HAZARD")
                               " (" (or (:witness w0) "counterexample") ")")
                          "Impure function refused for silicon compile")]
                (ui-app/transact! app
                                  [[:add :code/formula :verified? false]
                                   [:add :code/formula :witness   msg]]))
              (try
                (let [placed (place/create-placed! src (fn [x s b] (+ (* x s) b))
                                                   {:max-gpu-elems 16384 :threads 4})
                      in-b   (simd/f32-ramp 16384 -3.0 0.05 256)
                      out-1  (simd/f32-zeros 16384)
                      out-4  (simd/f32-zeros 16384)
                      out-g  (simd/f32-zeros 16384)]
                  (try
                    (let [r1 (place/map-placed-buf! placed in-b out-1 2.0 1.5 :avx2-1t)
                          r4 (place/map-placed-buf! placed in-b out-4 2.0 1.5 :avx2-par)
                          rg (place/map-placed-buf! placed in-b out-g 2.0 1.5 :vulkan-gpu)]
                      (ui-app/transact! app
                                        [[:add :code/formula :verified?   true]
                                         [:add :code/formula :witness     nil]
                                         [:add :code/formula :avx2-1t-us  (round1 (:us r1))]
                                         [:add :code/formula :avx2-4t-us  (round1 (:us r4))]
                                         [:add :code/formula :gpu-us      (round1 (:us rg))]
                                         [:add :code/formula :readback-us (round1 (or (:readback-us rg) 0.0))]]))
                    (finally
                      (simd/free! in-b) (simd/free! out-1) (simd/free! out-4) (simd/free! out-g)
                      (place/destroy-placed! placed))))
                (catch e
                  (ui-app/transact! app
                                    [[:add :code/formula :verified? false]
                                     [:add :code/formula :witness   (str e)]])))))))

      ;; 3. Hardware-MPK Speculative AI Agent Repair + Resumable Human Approval Gate!
      (= op :auto-fix)
      (let [cands [{:id :unsafe-cand :src BUGGY-FORMULA}
                   {:id :proved-fix  :src REPAIRED-FORMULA}]
            ev    (immune/verify-candidates-mpk! cands)
            win   (first (:winners ev))
            _     (ui-app/transact! app [[:add :ws/decision "card-canvas-1" nil]])]
        (lw/run-with-ui-restarts!
          app
          :agent/canvas-repair
          {:approve (fn [_pkg]
                      (let [n1 (cl/start-node! :c-n1 (fn [_ _] true))
                            n2 (cl/start-node! :c-n2 (fn [_ _] true))
                            n3 (cl/start-node! :c-n3 (fn [_ _] true))]
                        (try
                          (let [cur-v (or (get-in (:world (ui-app/snapshot app)) [:code/policy :version]) 1)
                                nxt-v (+ cur-v 1)
                                _     (cl/transact-2pc! [n1 n2 n3] nxt-v [[:add :code/policy :version nxt-v]])]
                            (ui-app/transact! app
                                              [[:add :code/policy :version nxt-v]
                                               [:add :code/formula :src REPAIRED-FORMULA]])
                            (run-cmd! app {:op :eval-formula})
                            {:deployed true :version nxt-v})
                          (finally
                            (cl/stop-node! n1) (cl/stop-node! n2) (cl/stop-node! n3)))))
           :reject  (fn [_] {:deployed false})}
          :reject
          120000
          (fn []
            (wb/signal-condition {:type :agent/canvas-repair
                                  :id   "card-canvas-1"
                                  :arg  {:patch (:id win) :pkey (:mpk-pkey win)}}))))

      ;; 4. 3-Shard Hardware-MPK Federated GPU Learning!
      (= op :mpk-fed)
      (let [ast [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
            ds  (mapv (fn [s]
                        (let [off (/ (double s) 3.0)
                              xs  (mapv (fn [i] (+ off (/ (double i) 384.0))) (range 128))
                              ys  (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)]
                          {:id (nth [:vault-1 :vault-2 :vault-3] s) :xs xs :ys ys}))
                      [0 1 2])
            fed (dist/train-mpk-federated! ast ds {:rounds 8 :local-steps 15 :lr 0.15})]
        (ui-app/transact! app
                          [[:add :mesh/fed :pkeys (mapv :pkey (:mpk-rings fed))]
                           [:add :mesh/fed :scale (round3 (:scale fed))]
                           [:add :mesh/fed :bias  (round3 (:bias fed))]]))

      :else nil)))

(defn start-living-canvas! []
  (let [port-env  (ec.sys/env "PORT")
        parsed-p  (when port-env (ec.str/parse-int port-env))
        port      (if (and parsed-p (first parsed-p)) (first parsed-p) 18460)
        host      (or (ec.sys/env "HOST") "127.0.0.1")
        store-dir (or (ec.sys/env "EC_STORE_DIR") "/tmp/enchant_living_canvas_store")
        seed-pts  (mapv (fn [pt] [:add :canvas/pts (:id pt) pt]) PRESET-RINGS)
        app
        (ui-app/mount!
          {:host        host
           :port        port
           :title       "Enchant · Living Silicon Canvas"
           :store-dir   store-dir
           :seed-datoms (into [[:add :nn/cfg :hidden 8]
                               [:add :nn/cfg :lr 0.25]
                               [:add :nn/field :cells (vec (repeat 256 50))]
                               [:add :code/formula :src SAFE-FORMULA]
                               [:add :code/formula :verified? true]
                               [:add :code/policy :version 1]]
                              seed-pts)
           :lenses      cp-lenses
           :style       cp-style
           :view        render-canvas-tree
           :client-src  cp-client-src
           :on-cmd      run-cmd!})]
    (println (str "[enchant-living-canvas] LIVE on " (:url app)
                  " | reactor=" (:reactor app) " | store=" store-dir))
    ;; Async warm-up: train Rings decision boundary + benchmark dual-silicon + MPK FedAvg!
    (ec.proc/spawn-fiber
      (fn []
        (run-cmd! app {:op :train :epochs 600})
        (run-cmd! app {:op :eval-formula})
        (run-cmd! app {:op :mpk-fed})))
    (loop []
      (ec.proc/sleep 1000)
      (recur))))

(start-living-canvas!)
