;; ecinit/bridge_ui.ec — OpenBridge-inspired EnchantOS Bridge Interface.
;;
;; Written in ad-hoc pure Enchant `loom.motif` / `loom.parts` style:
;;   - Declarative design tokens (OpenBridge NIGHT / DUSK / DAY palettes)
;;   - Composable pure-Enchant Hiccup/HTML parts (`ob-top-bar`, `ob-alert-strip`,
;;     `ob-gauge-card`, `ob-service-matrix`, `ob-datom-timeline`, `ob-run-deck`)
;;   - Zero external CDN assets, zero Node/Vite, zero forks — rendered directly
;;     inside PID 1 (`ecinit.ec`) with smooth live JSON polling (`/api/telemetry.json`).
(ns ecinit.bridge-ui
  (:require [clojure.string :as str]))

;; ── Ad-hoc loom.motif: OpenBridge Design Tokens ─────────────────────────

(def ob-motif
  {:typography
   {:ui   "'Inter', -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif"
    :mono "'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace"}
   :palettes
   {:night {:bg-canvas "#070b12" :bg-surface "#0e1522" :bg-raised "#151f31" :bg-inset "#0a101b"
            :border "#223049" :border-strong "#334769"
            :ink "#e8effa" :ink-dim "#8fa3c0" :ink-muted "#5a6e8c"
            :accent "#38bdf8" :accent-soft "rgba(56,189,248,0.14)"
            :ok "#22c55e" :ok-soft "rgba(34,197,94,0.14)"
            :warn "#f59e0b" :warn-soft "rgba(245,158,11,0.16)"
            :alarm "#ef4444" :alarm-soft "rgba(239,68,68,0.18)"
            :vm "#c084fc" :vm-soft "rgba(192,132,252,0.16)"}
    :dusk  {:bg-canvas "#121a26" :bg-surface "#1a2536" :bg-raised "#223147" :bg-inset "#141d2b"
            :border "#2f415c" :border-strong "#465e82"
            :ink "#f0f5fc" :ink-dim "#a3b8d4" :ink-muted "#7086a6"
            :accent "#60a5fa" :accent-soft "rgba(96,165,250,0.16)"
            :ok "#34d399" :ok-soft "rgba(52,211,153,0.16)"
            :warn "#fbbf24" :warn-soft "rgba(251,191,36,0.18)"
            :alarm "#f87171" :alarm-soft "rgba(248,113,113,0.18)"
            :vm "#d8b4fe" :vm-soft "rgba(216,180,254,0.16)"}
    :day   {:bg-canvas "#eef2f7" :bg-surface "#ffffff" :bg-raised "#f8fafc" :bg-inset "#e6ecf4"
            :border "#cbd5e1" :border-strong "#94a3b8"
            :ink "#0f172a" :ink-dim "#475569" :ink-muted "#64748b"
            :accent "#0284c7" :accent-soft "rgba(2,132,199,0.10)"
            :ok "#15803d" :ok-soft "rgba(21,128,61,0.10)"
            :warn "#b45309" :warn-soft "rgba(180,83,9,0.12)"
            :alarm "#b91c1c" :alarm-soft "rgba(185,28,28,0.12)"
            :vm "#7e22ce" :vm-soft "rgba(126,34,206,0.10)"}}})

(defn- css-vars [theme-key m]
  (str "[data-theme='" (name theme-key) "']{"
       (str/join ";" (map (fn [[k v]] (str "--" (name k) ":" v)) m))
       "}"))

;; ── Tiny pure-Enchant HTML/JSON helpers ─────────────────────────────────

(defn esc-html [s]
  (-> (str s)
      (str/replace "&" "&amp;")
      (str/replace "<" "&lt;")
      (str/replace ">" "&gt;")
      (str/replace "\"" "&quot;")))

(defn json-str [s]
  (str "\""
       (-> (str s)
           (str/replace "\\" "\\\\")
           (str/replace "\"" "\\\"")
           (str/replace "\n" "\\n")
           (str/replace "\r" "\\r")
           (str/replace "\t" "\\t"))
       "\""))

(defn to-json [v]
  (cond
    (nil? v) "null"
    (true? v) "true"
    (false? v) "false"
    (number? v) (str v)
    (keyword? v) (json-str (name v))
    (string? v) (json-str v)
    (vector? v) (str "[" (str/join "," (map to-json v)) "]")
    (map? v) (str "{"
                  (str/join "," (map (fn [[k x]]
                                       (str (json-str (if (keyword? k) (name k) (str k))) ":" (to-json x)))
                                     v))
                  "}")
    :else (json-str (str v))))

;; ── Ad-hoc loom.parts: OpenBridge Maritime Instrumentation Styles ───────

(defn ob-stylesheet []
  (str
   (css-vars :night (get-in ob-motif [:palettes :night])) "\n"
   (css-vars :dusk  (get-in ob-motif [:palettes :dusk])) "\n"
   (css-vars :day   (get-in ob-motif [:palettes :day])) "\n"
   "@font-face{font-family:'EcPixel8';src:url(data:font/woff;base64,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) format('woff');font-weight:400;font-style:normal;font-display:block}"
   "*{box-sizing:border-box;margin:0;padding:0}"
   "body{background:var(--bg-canvas);color:var(--ink);font-family:" (get-in ob-motif [:typography :ui]) ";font-size:13px;line-height:1.45;min-height:100vh}"
   ".mono,.num{font-family:" (get-in ob-motif [:typography :mono]) ";font-variant-numeric:tabular-nums}"
   ;; Top Bridge Bar
   ".ob-topbar{position:sticky;top:0;z-index:20;display:flex;align-items:center;justify-content:space-between;gap:12px;height:52px;padding:0 20px;background:var(--bg-surface);border-bottom:1px solid var(--border)}"
   ".ob-brand{display:flex;align-items:center;gap:10px;font-weight:700;letter-spacing:.03em;font-size:14px}"
   ".ob-mark{width:26px;height:26px;border-radius:6px;display:grid;place-items:center;background:var(--vm-soft);color:var(--vm);border:1px solid var(--vm);font-size:14px}"
   ".ob-pill{display:inline-flex;align-items:center;gap:6px;padding:3px 9px;border-radius:999px;font-size:11px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;border:1px solid var(--border)}"
   ".ob-pill.ok{background:var(--ok-soft);color:var(--ok);border-color:var(--ok)}"
   ".ob-pill.warn{background:var(--warn-soft);color:var(--warn);border-color:var(--warn)}"
   ".ob-pill.alarm{background:var(--alarm-soft);color:var(--alarm);border-color:var(--alarm)}"
   ".ob-pill.vm{background:var(--vm-soft);color:var(--vm);border-color:var(--vm)}"
   ".ob-pill.accent{background:var(--accent-soft);color:var(--accent);border-color:var(--accent)}"
   ".ob-top-right{display:flex;align-items:center;gap:10px}"
   ".ob-seg{display:inline-flex;background:var(--bg-inset);border:1px solid var(--border);border-radius:6px;overflow:hidden}"
   ".ob-seg button{border:0;background:transparent;color:var(--ink-dim);padding:5px 10px;font-size:11px;font-weight:600;cursor:pointer;letter-spacing:.04em}"
   ".ob-seg button.active{background:var(--accent);color:#04101d}"
   ;; Alert strip
   ".ob-alertbar{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:8px 20px;background:var(--bg-inset);border-bottom:1px solid var(--border);font-size:12px}"
   ".ob-alertbar.has-alarm{background:var(--warn-soft);border-bottom-color:var(--warn)}"
   ;; Main Bridge Grid
   ".ob-shell{max-width:1440px;margin:0 auto;padding:18px 20px 40px;display:grid;gap:16px}"
   ".ob-deck-3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:16px}"
   ".ob-deck-2{display:grid;grid-template-columns:1.55fr 1fr;gap:16px}"
   "@media(max-width:1024px){.ob-deck-3,.ob-deck-2{grid-template-columns:1fr}}"
   ;; Instrument Card
   ".ob-card{background:var(--bg-surface);border:1px solid var(--border);border-radius:10px;overflow:hidden;display:flex;flex-direction:column}"
   ".ob-card-hd{display:flex;align-items:center;justify-content:space-between;padding:11px 16px;border-bottom:1px solid var(--border);background:var(--bg-raised)}"
   ".ob-card-title{font-size:11px;font-weight:700;letter-spacing:.08em;text-transform:uppercase;color:var(--ink-dim)}"
   ".ob-card-bd{padding:14px 16px;flex:1}"
   ;; Gauge layout
   ".ob-gauge-row{display:flex;align-items:center;gap:18px}"
   ".ob-gauge-wrap{position:relative;width:108px;height:108px;flex-shrink:0}"
   ".ob-gauge-val{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center}"
   ".ob-gauge-big{font-size:22px;font-weight:700;line-height:1}"
   ".ob-gauge-sub{font-size:10px;color:var(--ink-muted);text-transform:uppercase;letter-spacing:.06em;margin-top:3px}"
   ".ob-kv-list{display:grid;gap:7px;flex:1}"
   ".ob-kv{display:flex;justify-content:space-between;align-items:center;font-size:12px}"
   ".ob-kv span:first-child{color:var(--ink-dim)}"
   ".ob-spark{width:100%;height:38px;margin-top:10px;display:block}"
   ;; Service Matrix Table
   ".ob-table{width:100%;border-collapse:collapse}"
   ".ob-table th{font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:var(--ink-muted);text-align:left;padding:9px 12px;border-bottom:1px solid var(--border);background:var(--bg-inset)}"
   ".ob-table td{padding:9px 12px;border-bottom:1px solid var(--border);vertical-align:middle}"
   ".ob-table tr:last-child td{border-bottom:0}"
   ".ob-table tr:hover td{background:var(--bg-raised)}"
   ".ob-bar-bg{width:84px;height:6px;background:var(--bg-inset);border-radius:99px;overflow:hidden;border:1px solid var(--border);display:inline-block;vertical-align:middle;margin-right:6px}"
   ".ob-bar-fg{height:100%;background:var(--accent);border-radius:99px}"
   ;; Buttons & Inputs
   ".ob-btn{display:inline-flex;align-items:center;gap:5px;padding:4px 9px;border-radius:5px;border:1px solid var(--border-strong);background:var(--bg-raised);color:var(--ink);font-size:11px;font-weight:600;cursor:pointer;text-decoration:none}"
   ".ob-btn:hover{border-color:var(--accent);color:var(--accent)}"
   ".ob-btn.primary{background:var(--accent);border-color:var(--accent);color:#04101d}"
   ".ob-btn.danger:hover{border-color:var(--alarm);color:var(--alarm)}"
   ".ob-input{background:var(--bg-inset);border:1px solid var(--border-strong);border-radius:6px;padding:6px 10px;color:var(--ink);font-size:12px;outline:none}"
   ".ob-input:focus{border-color:var(--accent)}"
   ".ob-run-form{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px}"
   ".ob-journal{max-height:310px;overflow-y:auto;font-size:11.5px}"
   ".ob-fact{display:grid;grid-template-columns:46px 68px 115px 120px 1fr;gap:8px;padding:5px 8px;border-bottom:1px solid var(--border);align-items:baseline}"
   ".ob-fact:nth-child(odd){background:var(--bg-inset)}"
   ".ob-vnc-box{position:relative;width:100%;aspect-ratio:16/10;max-height:680px;overflow:hidden;background:#070c16;cursor:none;user-select:none;outline:none;font-family:'EcPixel8',ui-monospace,monospace;-webkit-font-smoothing:none;font-smooth:never}"
   ".ec-aurora{position:absolute;inset:0;width:100%;height:100%;pointer-events:none;z-index:0}"
   ".ec-grid{position:absolute;inset:0;background-image:radial-gradient(rgba(136,170,255,.22) 1px,transparent 1px);background-size:32px 32px;pointer-events:none;z-index:1}"
   ".ec-scan{position:absolute;inset:0;background:repeating-linear-gradient(0deg,rgba(0,0,0,.13) 0px,rgba(0,0,0,.13) 1px,transparent 1px,transparent 3px),radial-gradient(120% 100% at 50% 50%,transparent 62%,rgba(0,0,0,.42) 100%);pointer-events:none;z-index:45;transition:opacity 200ms}"
   ".ec-scan.off{opacity:0}"
   ".ec-stage{position:absolute;left:0;top:0;width:1440px;height:900px;transform-origin:0 0;z-index:2}"
   ".ec-win{position:absolute;left:0;top:0;border-radius:8px;overflow:hidden;background:#0b1120;transition:transform 110ms cubic-bezier(.16,1,.3,1),box-shadow 180ms,filter 220ms;box-shadow:0 10px 32px rgba(0,0,0,.62),0 0 0 1px rgba(100,116,139,.38);z-index:5}"
   ".ec-win.focused{box-shadow:0 0 34px rgba(56,189,248,.48),0 0 10px rgba(96,165,250,.55),0 0 0 2px #60a5fa;z-index:8}"
   ".ob-vnc-box.dusk .ec-win.focused{box-shadow:0 0 36px rgba(245,158,11,.52),0 0 10px rgba(251,191,36,.6),0 0 0 2px #fbbf24}"
   ".ob-vnc-box.day .ec-win.focused{box-shadow:0 0 26px rgba(37,99,235,.4),0 0 0 2px #2563eb}"
   ".ec-win.frozen canvas{filter:saturate(.12) hue-rotate(178deg) brightness(1.08) contrast(1.06)}"
   ".ob-vnc-box.no-frost .ec-win.frozen canvas{filter:none}"
   ".ec-win.frozen::after{content:'';position:absolute;inset:0;pointer-events:none;background:repeating-linear-gradient(135deg,rgba(125,211,252,.14) 0px,rgba(125,211,252,.14) 3px,transparent 3px,transparent 24px),radial-gradient(100% 100% at 50% 50%,rgba(56,189,248,.08),rgba(14,165,233,.28));box-shadow:inset 0 0 38px rgba(56,189,248,.55);animation:ec-ice 3.2s linear infinite}"
   ".ob-vnc-box.no-frost .ec-win.frozen::after{display:none}"
   "@keyframes ec-ice{0%{background-position:0 0,0 0}100%{background-position:64px 64px,0 0}}"
   ".ob-vnc-box.no-aura .ec-win.focused{box-shadow:0 8px 24px rgba(0,0,0,.55),0 0 0 1px #60a5fa}"
   ".ob-vnc-box.no-glass .ec-island,.ob-vnc-box.no-glass .ec-drawer,.ob-vnc-box.no-glass .ec-cop{backdrop-filter:none;-webkit-backdrop-filter:none;background:rgba(10,16,28,.96)}"
   ".ec-warm{position:absolute;inset:0;pointer-events:none;z-index:44;background:rgba(245,158,11,.14);mix-blend-mode:multiply;opacity:0;transition:opacity 200ms}"
   ".ob-vnc-box.warm-fx .ec-warm{opacity:1}"
   ".ec-win canvas{display:block;width:auto;height:auto;image-rendering:pixelated}"
   ".ec-win-frz{position:absolute;top:14px;left:14px;display:flex;align-items:center;gap:8px;padding:6px 12px;border-radius:8px;background:rgba(8,18,36,.9);backdrop-filter:blur(14px);border:1.5px solid #38bdf8;box-shadow:0 0 22px rgba(56,189,248,.55);color:#e0f2fe;font:400 11px/1.3 'EcPixel8',monospace;letter-spacing:.04em;text-transform:uppercase;text-shadow:0 0 8px rgba(56,189,248,.7);z-index:10}"
   ".ec-bar{position:absolute;top:8px;left:12px;right:12px;height:40px;display:flex;justify-content:space-between;align-items:center;pointer-events:none;z-index:20}"
   ".ec-island{display:flex;align-items:center;gap:6px;padding:4px 11px;height:40px;border-radius:12px;background:rgba(9,15,26,.82);backdrop-filter:blur(20px) saturate(1.45);-webkit-backdrop-filter:blur(20px) saturate(1.45);border:1.5px solid rgba(96,165,250,.55);box-shadow:inset 0 1px 0 rgba(255,255,255,.2),0 8px 24px rgba(0,0,0,.55),0 0 14px rgba(56,189,248,.14);color:#e2e8f0;font:400 11px/1.3 'EcPixel8',monospace;letter-spacing:.04em;text-transform:uppercase;text-shadow:0 0 6px rgba(56,189,248,.35);pointer-events:auto}"
   ".ob-vnc-box.dusk .ec-island{background:rgba(24,17,36,.84);border-color:rgba(245,158,11,.6);box-shadow:inset 0 1px 0 rgba(255,245,220,.2),0 8px 24px rgba(0,0,0,.55),0 0 14px rgba(245,158,11,.18);text-shadow:0 0 6px rgba(245,158,11,.4)}"
   ".ob-vnc-box.day .ec-island{background:rgba(248,250,252,.88);border-color:rgba(37,99,235,.55);color:#0f172a;text-shadow:none}"
   ".ec-pill{padding:5px 9px;border-radius:6px;border:1px solid rgba(255,255,255,.08);background:rgba(255,255,255,.05);color:#94a3b8;font:400 10px/1.2 'EcPixel8',monospace;letter-spacing:.04em;text-transform:uppercase;cursor:none;transition:all 110ms}"
   ".ec-pill.act,.ec-pill:hover{background:rgba(36,59,102,.92);border-color:#38bdf8;color:#38bdf8;box-shadow:0 0 12px rgba(56,189,248,.32)}"
   ".ob-vnc-box.dusk .ec-pill.act,.ob-vnc-box.dusk .ec-pill:hover{background:rgba(68,42,78,.92);border-color:#f59e0b;color:#fbbf24;box-shadow:0 0 12px rgba(245,158,11,.35)}"
   ".ec-pill.mag{background:rgba(192,132,252,.18);color:#d8b4fe;border-color:rgba(192,132,252,.45)}"
   ".ec-pill.mag:hover{background:rgba(192,132,252,.32);box-shadow:0 0 14px rgba(192,132,252,.4)}"
   ".ec-pill.danger{background:rgba(248,113,113,.16);color:#fca5a5;border-color:rgba(248,113,113,.35)}"
   ".ec-pill.danger:hover{background:rgba(248,113,113,.34);border-color:#f87171}"
   ".ec-drawer{position:absolute;top:58px;right:14px;width:348px;padding:16px;border-radius:14px;background:rgba(9,15,26,.9);backdrop-filter:blur(22px) saturate(1.4);border:1.5px solid rgba(96,165,250,.6);box-shadow:inset 0 1px 0 rgba(255,255,255,.18),0 20px 50px rgba(0,0,0,.7),0 0 22px rgba(56,189,248,.2);color:#e2e8f0;font:400 11px/1.3 'EcPixel8',monospace;letter-spacing:.04em;text-transform:uppercase;z-index:35;display:none}"
   ".ob-vnc-box.dusk .ec-drawer{background:rgba(24,17,36,.92);border-color:rgba(245,158,11,.62);box-shadow:0 20px 50px rgba(0,0,0,.7),0 0 22px rgba(245,158,11,.22)}"
   ".ec-drawer.open{display:block}"
   ".ec-cop{position:absolute;top:68px;left:370px;width:700px;padding:18px;border-radius:14px;background:rgba(9,15,26,.92);backdrop-filter:blur(24px) saturate(1.5);border:1.5px solid rgba(192,132,252,.7);box-shadow:inset 0 1px 0 rgba(255,255,255,.2),0 22px 54px rgba(0,0,0,.75),0 0 28px rgba(192,132,252,.25);color:#e2e8f0;font:400 11px/1.35 'EcPixel8',monospace;letter-spacing:.04em;z-index:36;display:none}"
   ".ec-cop.open{display:block}"
   ".ec-scroll-track{position:absolute;bottom:4px;left:580px;width:280px;height:4px;background:rgba(255,255,255,.16);border-radius:2px;z-index:25;overflow:hidden}"
   ".ec-scroll-thumb{height:100%;background:#38bdf8;box-shadow:0 0 10px #38bdf8;transition:transform 100ms cubic-bezier(.16,1,.3,1)}"
   ".ob-vnc-box.dusk .ec-scroll-thumb{background:#f59e0b;box-shadow:0 0 10px #f59e0b}"
   ".ec-ptr{position:absolute;left:0;top:0;width:26px;height:26px;pointer-events:none;z-index:99;will-change:transform;filter:drop-shadow(0 0 9px rgba(56,189,248,.9))}"
   ".ec-trail{position:absolute;border-radius:50%;pointer-events:none;z-index:97;animation:ec-tr .22s ease-out forwards}"
   "@keyframes ec-tr{0%{opacity:.75;transform:scale(1)}100%{opacity:0;transform:scale(.15)}}"
   ".ec-ripple{position:absolute;border-radius:50%;border:2px solid #c084fc;box-shadow:0 0 12px rgba(192,132,252,.7);pointer-events:none;z-index:98;animation:ec-rip .3s cubic-bezier(.16,1,.3,1) forwards}"
   "@keyframes ec-rip{0%{width:8px;height:8px;margin:-4px;opacity:.95}100%{width:62px;height:62px;margin:-31px;opacity:0}}"
   ".ob-code{background:var(--bg-inset);border:1px solid var(--border);border-radius:6px;padding:10px 12px;font-size:11.5px;overflow:auto;max-height:220px;white-space:pre;color:var(--ink-dim)}"))

;; ── Bridge UI HTML Document (pure loom.parts shell + live telemetry JS) ─

(defn render-bridge-html
  "Render the OpenBridge-inspired EnchantOS Bridge Control Interface."
  [initial-json nix-src]
  (str
   "<!doctype html><html lang='en' data-theme='night'><head><meta charset='utf-8'>"
   "<meta name='viewport' content='width=device-width,initial-scale=1'>"
   "<title>✦ EnchantOS Bridge — Pure Enchant PID 1</title>"
   "<style>" (ob-stylesheet) "</style></head><body>"

   ;; Part 1: OpenBridge Top Navigation & Status Bar
   "<header class='ob-topbar'>"
   "  <div class='ob-brand'>"
   "    <div class='ob-mark'>✦</div>"
   "    <div>ENCHANT BRIDGE <span id='b-host' class='mono' style='color:var(--accent);margin-left:6px'>...</span></div>"
   "    <span id='b-mode' class='ob-pill vm'>PID 1</span>"
   "    <span id='b-health' class='ob-pill ok'>ALL NOMINAL</span>"
   "  </div>"
   "  <div class='ob-top-right'>"
   "    <span class='mono' style='color:var(--ink-dim);font-size:12px'>TX <b id='b-tx' style='color:var(--ink)'>#0</b></span>"
   "    <span class='mono' style='color:var(--ink-dim);font-size:12px'>UP <b id='b-up' style='color:var(--ink)'>0s</b></span>"
   "    <button class='ob-btn' onclick='apiOp(\"reload\")'>↻ Reload Nix</button>"
   "    <a class='ob-btn' href='/api/status.edn' target='_blank'>EDN</a>"
   "    <div class='ob-seg' id='theme-seg'>"
   "      <button data-t='night' class='active' onclick='setTheme(\"night\")'>NIGHT</button>"
   "      <button data-t='dusk' onclick='setTheme(\"dusk\")'>DUSK</button>"
   "      <button data-t='day' onclick='setTheme(\"day\")'>DAY</button>"
   "    </div>"
   "  </div>"
   "</header>"

   ;; Part 2: OpenBridge Alert / Alarm Strip
   "<div id='b-alertbar' class='ob-alertbar'>"
   "  <div id='b-alerts' class='mono'>● Bridge Telemetry Active · Zero-Fork In-VM Enchant Interface</div>"
   "  <div id='b-toast' class='mono' style='color:var(--accent)'></div>"
   "</div>"

   ;; Part 3: Main Instrumentation Deck
   "<main class='ob-shell'>"

   ;; Row 1: 3-column OpenBridge Instrumentation Cards
   "  <section class='ob-deck-3'>"
   ;; Card 1: CPU Instrument
   "    <div class='ob-card'><div class='ob-card-hd'><span class='ob-card-title'>CPU &amp; Load Instrument</span><span id='c-load' class='mono' style='color:var(--accent);font-size:11px'>load 0.00</span></div>"
   "      <div class='ob-card-bd'>"
   "        <div class='ob-gauge-row'>"
   "          <div class='ob-gauge-wrap'><svg viewBox='0 0 120 120' width='108' height='108'>"
   "            <circle cx='60' cy='60' r='48' fill='none' stroke='var(--border)' stroke-width='9' stroke-dasharray='226 302' transform='rotate(135 60 60)' stroke-linecap='round'/>"
   "            <circle id='g-cpu-arc' cx='60' cy='60' r='48' fill='none' stroke='var(--accent)' stroke-width='9' stroke-dasharray='0 302' transform='rotate(135 60 60)' stroke-linecap='round' style='transition:stroke-dasharray .4s'/>"
   "          </svg><div class='ob-gauge-val'><span id='g-cpu-val' class='ob-gauge-big num'>0%</span><span class='ob-gauge-sub'>CPU</span></div></div>"
   "          <div class='ob-kv-list'>"
   "            <div class='ob-kv'><span>Active Services</span><b id='k-active' class='num'>0 / 0</b></div>"
   "            <div class='ob-kv'><span>Managed pidfds</span><b id='k-pidfds' class='num'>0</b></div>"
   "            <div class='ob-kv'><span>Socket FDs</span><b id='k-socks' class='num'>0</b></div>"
   "          </div>"
   "        </div>"
   "        <svg id='spark-cpu' class='ob-spark' viewBox='0 0 300 40' preserveAspectRatio='none'></svg>"
   "      </div></div>"

   ;; Card 2: Memory & Cgroup Instrument
   "    <div class='ob-card'><div class='ob-card-hd'><span class='ob-card-title'>Memory &amp; Cgroup Pressure</span><span id='m-ratio' class='mono' style='color:var(--vm);font-size:11px'>0 / 0 MiB</span></div>"
   "      <div class='ob-card-bd'>"
   "        <div class='ob-gauge-row'>"
   "          <div class='ob-gauge-wrap'><svg viewBox='0 0 120 120' width='108' height='108'>"
   "            <circle cx='60' cy='60' r='48' fill='none' stroke='var(--border)' stroke-width='9' stroke-dasharray='226 302' transform='rotate(135 60 60)' stroke-linecap='round'/>"
   "            <circle id='g-mem-arc' cx='60' cy='60' r='48' fill='none' stroke='var(--vm)' stroke-width='9' stroke-dasharray='0 302' transform='rotate(135 60 60)' stroke-linecap='round' style='transition:stroke-dasharray .4s'/>"
   "          </svg><div class='ob-gauge-val'><span id='g-mem-val' class='ob-gauge-big num'>0%</span><span class='ob-gauge-sub'>RAM</span></div></div>"
   "          <div class='ob-kv-list'>"
   "            <div class='ob-kv'><span>PID 1 RSS</span><b id='k-rss' class='num'>-</b></div>"
   "            <div class='ob-kv'><span>Page Cache</span><b id='k-cache' class='num'>-</b></div>"
   "            <div class='ob-kv'><span>Cgroup v2</span><b id='k-cg' class='num'>-</b></div>"
   "          </div>"
   "        </div>"
   "        <svg id='spark-mem' class='ob-spark' viewBox='0 0 300 40' preserveAspectRatio='none'></svg>"
   "      </div></div>"

   ;; Card 3: PID 1 Safety & Fault-Tolerance Instrument
   "    <div class='ob-card'><div class='ob-card-hd'><span class='ob-card-title'>PID 1 Engine &amp; Safety</span><span class='ob-pill ok' style='padding:1px 7px'>GUARDED</span></div>"
   "      <div class='ob-card-bd'><div class='ob-kv-list'>"
   "        <div class='ob-kv'><span>Runtime</span><b class='mono'>enchant-native (.ecimg)</b></div>"
   "        <div class='ob-kv'><span>Early Boot</span><b id='k-early' class='mono'>pure Enchant</b></div>"
   "        <div class='ob-kv'><span>Config Fallback</span><b id='k-lkg' class='mono' style='color:var(--ok)'>last-known-good ready</b></div>"
   "        <div class='ob-kv'><span>Panic Isolation</span><b class='mono' style='color:var(--ok)'>per-handler try/catch</b></div>"
   "        <div class='ob-kv'><span>Teardown</span><b class='mono'>atomic cgroup.kill</b></div>"
   "      </div></div></div>"
   "  </section>"

   ;; Row 1.5: Native GPU-Accelerated Wayland-Delta Desktop Bridge (ZERO VNC / ZERO websockify!)
   "  <section id='vnc-card' class='ob-card' style='display:none'>"
   "    <div class='ob-card-hd'>"
   "      <div style='display:flex;align-items:center;gap:10px;flex-wrap:wrap'><span class='ob-card-title'>✦ Native Wayland-Delta GPU Bridge</span><span id='ec-ws-pill' class='ob-pill ok' style='padding:1px 7px'>● DELTA STREAM</span><span id='ec-bw-pill' class='ob-pill' style='padding:1px 7px'>Δ 0 KB</span></div>"
   "      <div style='display:flex;gap:6px;flex-wrap:wrap'>"
   "        <input id='ec-cop-in' class='ob-in' style='width:210px;padding:3px 8px;font-size:11px' placeholder='(theme :dusk) | (mode :tile) | (freeze!)' onkeydown='if(event.key==="Enter")sendCopilot()'/>"
   "        <button class='ob-btn primary' onclick='sendCopilot()'>✦ Eval</button>"
   "        <button class='ob-btn' onclick='wsSend("ACT :launch :browser")'>+ Browser</button>"
   "        <button class='ob-btn' onclick='wsSend("ACT :launch :foot")'>+ Shell</button>"
   "        <button class='ob-btn' onclick='reloadVnc()'>↻ Sync</button>"
   "        <button class='ob-btn' onclick='fsVnc()'>⛶ Fullscreen</button>"
   "      </div>"
   "    </div>"
   "    <div id='vnc-frame' class='ob-vnc-box' tabindex='0'>"
   "      <canvas id='ec-aurora' class='ec-aurora' width='180' height='112'></canvas>"
   "      <div class='ec-grid'></div>"
   "      <div class='ec-warm'></div>"
   "      <div id='ec-scan' class='ec-scan'></div>"
   "      <div id='ec-stage' class='ec-stage'>"
   "        <div id='ec-bar' class='ec-bar'></div>"
   "        <div id='ec-wins'></div>"
   "        <div id='ec-drawer' class='ec-drawer'></div>"
   "        <div id='ec-cop' class='ec-cop'></div>"
   "        <div class='ec-scroll-track'><div id='ec-scroll-thumb' class='ec-scroll-thumb'></div></div>"
   "        <svg id='ec-ptr' class='ec-ptr' viewBox='0 0 24 24'><polygon points='1,1 1,21 7,15 16,15' fill='#09101d' stroke='#38bdf8' stroke-width='1.8' stroke-linejoin='round'/><circle cx='5.2' cy='10.8' r='1.7' fill='#ffffff'/></svg>"
   "      </div>"
   "    </div>"
   "  </section>"

   ;; Row 2: Service Supervision Matrix
   "  <section class='ob-card'>"
   "    <div class='ob-card-hd'><span class='ob-card-title'>Service Supervision Matrix</span>"
   "      <span class='mono' style='color:var(--ink-muted);font-size:11px'>Live cgroup v2 · pidfd · sd_notify · LISTEN_FDS</span></div>"
   "    <div style='overflow-x:auto'><table class='ob-table'><thead><tr>"
   "      <th>Service</th><th>State</th><th>PID</th><th>Cgroup RAM</th><th>PIDs</th><th>CPU</th><th>Restarts</th><th>Uptime</th><th style='text-align:right'>Bridge Controls</th>"
   "    </tr></thead><tbody id='svc-tbody'></tbody></table></div>"
   "  </section>"

   ;; Row 3: 2-Column Split — Datom Event Journal + Transient Runner & Nix Manifest
   "  <section class='ob-deck-2'>"
   "    <div class='ob-card'>"
   "      <div class='ob-card-hd'><span class='ob-card-title'>Live Datom Event Journal</span><span id='f-count' class='mono' style='color:var(--ink-muted);font-size:11px'>0 facts</span></div>"
   "      <div id='fact-list' class='ob-journal mono'></div>"
   "    </div>"
   "    <div style='display:grid;gap:16px'>"
   "      <div class='ob-card'>"
   "        <div class='ob-card-hd'><span class='ob-card-title'>Transient Unit Deck (ecctl run)</span><span class='mono' style='color:var(--ink-muted);font-size:11px'>cgroup-bounded</span></div>"
   "        <div class='ob-card-bd'>"
   "          <form class='ob-run-form' onsubmit='runUnit(event)'>"
   "            <input id='r-cmd' class='ob-input mono' style='flex:1;min-width:160px' placeholder='echo hello from bridge' value='echo hello-from-openbridge'/>"
   "            <input id='r-mem' class='ob-input mono' style='width:72px' placeholder='32M' value='32M'/>"
   "            <button class='ob-btn primary' type='submit'>▶ Spawn</button>"
   "          </form>"
   "          <div id='r-out' class='mono' style='font-size:11.5px;color:var(--ink-dim)'>Spawn any one-off cgroup-bounded command directly under PID 1.</div>"
   "        </div>"
   "      </div>"
   "      <div class='ob-card'>"
   "        <div class='ob-card-hd'><span class='ob-card-title'>Live Nix Manifest (/etc/ecinit)</span><span class='mono' style='color:var(--ink-muted);font-size:11px'>parsed natively</span></div>"
   "        <div class='ob-card-bd'><pre class='ob-code mono'>" (esc-html nix-src) "</pre></div>"
   "      </div>"
   "    </div>"
   "  </section>"
   "</main>"

   ;; Live client bridge (polls /api/telemetry.json every 1.5s, zero full-page flicker)
   "<script>"
   "const INIT=" initial-json ";"
   "function setTheme(t){document.documentElement.setAttribute('data-theme',t);document.querySelectorAll('#theme-seg button').forEach(b=>b.classList.toggle('active',b.dataset.t===t));}"
   "function fmtB(b){if(b==null)return'-';if(b>=1048576)return Math.round(b/1048576)+'M';if(b>=1024)return Math.round(b/1024)+'K';return b+'B';}"
   "function fmtUp(ms){if(ms==null)return'-';const s=Math.floor(ms/1000);if(s<60)return s+'s';return Math.floor(s/60)+'m '+(s%60)+'s';}"
   "function drawSpark(id,pts,color){const el=document.getElementById(id);if(!el||!pts||!pts.length)return;const w=300,h=40,n=Math.max(pts.length,2);const xs=pts.map((v,i)=>((i/(n-1))*w).toFixed(1)+','+(h-Math.min(100,Math.max(0,v))/100*(h-6)-3).toFixed(1));el.innerHTML='<polyline fill=\"none\" stroke=\"'+color+'\" stroke-width=\"2\" points=\"'+xs.join(' ')+'\"/>';}"
   "function badge(st){if(st==='running')return'<span class=\"ob-pill ok\">● RUN</span>';if(st==='in-vm')return'<span class=\"ob-pill vm\">✦ IN-VM</span>';if(st==='done')return'<span class=\"ob-pill accent\">✓ DONE</span>';if(st==='backoff'||st==='starting')return'<span class=\"ob-pill warn\">▲ '+st.toUpperCase()+'</span>';return'<span class=\"ob-pill alarm\">■ '+st.toUpperCase()+'</span>';}"
   "let vncLoaded=false,ecWs=null,ecPort=6080,ecScale=1,ecScene=null,ecMask=0;"
   "const winMap=new Map();"
   "function wsSend(s){if(ecWs&&ecWs.readyState===1)ecWs.send(s);}"
   "function sendCopilot(){const i=document.getElementById('ec-cop-in');if(i&&i.value.trim()){wsSend('COPILOT '+i.value.trim());i.value='';}}"
   "function reloadVnc(){if(ecWs&&ecWs.readyState===1)wsSend('SYNC');else connectEcWs(ecPort);}"
   "function fsVnc(){const f=document.getElementById('vnc-frame');if(f&&f.requestFullscreen)f.requestFullscreen();}"
   "function fitStage(){const box=document.getElementById('vnc-frame'),st=document.getElementById('ec-stage');if(!box||!st||!box.clientWidth||!box.clientHeight)return;ecScale=Math.min(box.clientWidth/1440,box.clientHeight/900);const ox=Math.max(0,(box.clientWidth-1440*ecScale)/2),oy=Math.max(0,(box.clientHeight-900*ecScale)/2);st.style.transform='translate('+ox.toFixed(1)+'px,'+oy.toFixed(1)+'px) scale('+ecScale+')';}"
   "window.addEventListener('resize',fitStage);document.addEventListener('fullscreenchange',()=>setTimeout(fitStage,50));"
   "async function inflateRaw(u8){const ds=new DecompressionStream('deflate-raw');const w=ds.writable.getWriter();w.write(u8);w.close();return new Uint8Array(await new Response(ds.readable).arrayBuffer());}"
   "function ensureWin(w){let e=winMap.get(w.id);if(!e){const d=document.createElement('div');d.className='ec-win';const c=document.createElement('canvas');c.width=w.w||640;c.height=w.h||480;const fz=document.createElement('div');fz.className='ec-win-frz';fz.innerHTML='<span>❄ CGROUP FROZEN · 0.0% CPU</span>'+ecBtn('THAW','ACT :freeze '+w.id,'act');fz.style.display='none';d.appendChild(c);d.appendChild(fz);document.getElementById('ec-wins').appendChild(d);e={div:d,cvs:c,ctx:c.getContext('2d'),fz:fz};winMap.set(w.id,e);}return e;}"
   "function esc(s){return String(s||'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}"
   "function ecBtn(lbl,act,cls){return '<button class=\"ec-pill '+(cls||'')+'\" data-act=\"'+act+'\">'+lbl+'</button>';}"
   "let ecCtlOpen=false,ecCopOpen=false,ecLastTrail=0,ecAuroraRunning=false,lastBarHtml='',lastDrHtml='',lastCpHtml='';"
   "const ecSh={aurora:true,glass:true,aura:true,frost:true,crt:true,warm:false};"
   "function startAurora(){if(ecAuroraRunning)return;ecAuroraRunning=true;const c=document.getElementById('ec-aurora');if(!c)return;const ctx=c.getContext('2d'),w=c.width,h=c.height,img=ctx.createImageData(w,h),d=img.data;"
   "  const pals={night:[[7,12,22],[20,40,75],[44,26,77]],dusk:[[20,17,31],[43,34,68],[74,37,56]],day:[[219,234,254],[191,219,254],[233,213,255]]};"
   "  let t=0;function step(){if(!ecSh.aurora){ctx.fillStyle=(ecScene&&ecScene.theme==='day')?'#dbeafe':'#070c16';ctx.fillRect(0,0,w,h);requestAnimationFrame(step);return;}t+=0.018;const p=pals[(ecScene&&ecScene.theme)||'night']||pals.night;let idx=0;"
   "    for(let y=0;y<h;y++){const ny=y/h,wy=Math.sin(ny*4.2+t*0.7),wy2=Math.cos(ny*2.6-t*0.45),nf=0.45*(1-ny*0.4);"
   "      for(let x=0;x<w;x++){const nx=x/w,w1=0.5+0.5*Math.sin(nx*3.1+wy*0.85+t*0.55),w2=0.5+0.5*Math.cos(nx*2.2-ny*1.9+wy2*0.7-t*0.38);"
   "        const a=w1*0.65,b=w2*nf,ia=1-a,ib=1-b;"
   "        d[idx++]=((p[0][0]*ia+p[1][0]*a)*ib+p[2][0]*b)|0;d[idx++]=((p[0][1]*ia+p[1][1]*a)*ib+p[2][1]*b)|0;d[idx++]=((p[0][2]*ia+p[1][2]*a)*ib+p[2][2]*b)|0;d[idx++]=255;}}"
   "    ctx.putImageData(img,0,0);requestAnimationFrame(step);}requestAnimationFrame(step);}"
   "function ecRing(pct,col){const d=(Math.min(100,Math.max(0,pct||0))/100*56.5).toFixed(1);return '<svg width=\"22\" height=\"22\" viewBox=\"0 0 24 24\" style=\"transform:rotate(-90deg)\"><circle cx=\"12\" cy=\"12\" r=\"9\" fill=\"none\" stroke=\"rgba(255,255,255,.18)\" stroke-width=\"3\"/><circle cx=\"12\" cy=\"12\" r=\"9\" fill=\"none\" stroke=\"'+col+'\" stroke-width=\"3\" stroke-dasharray=\"'+d+' 60\"/></svg>';}"
   "function renderScene(sc){"
   "  ecScene=sc;const box=document.getElementById('vnc-frame');box.className='ob-vnc-box '+(sc.theme||'night')+(ecSh.glass?'':' no-glass')+(ecSh.aura?'':' no-aura')+(ecSh.frost?'':' no-frost')+(ecSh.warm?' warm-fx':'');const sn=document.getElementById('ec-scan');if(sn)sn.className='ec-scan'+(ecSh.crt?'':' off');"
   "  const acc=sc.theme==='dusk'?'#f59e0b':(sc.theme==='day'?'#2563eb':'#38bdf8');"
   "  const ptr=document.getElementById('ec-ptr');if(ptr){const poly=ptr.querySelector('polygon');if(poly)poly.setAttribute('stroke',acc);ptr.style.filter='drop-shadow(0 0 8px '+acc+')';}"
   "  const ratio=sc.wire_kb>0?(sc.raw_kb/sc.wire_kb).toFixed(1)+'x':'-';"
   "  const bw=document.getElementById('ec-bw-pill');if(bw)bw.textContent='Δ '+sc.wire_kb+' KB / '+sc.raw_kb+' KB ('+ratio+') · '+sc.deltas+' Wayland deltas';"
   "  const seen=new Set();"
   "  for(const w of sc.windows){seen.add(w.id);const e=ensureWin(w);e.div.style.transform='translate3d('+w.x+'px,'+w.y+'px,0)';e.div.style.width=w.w+'px';e.div.style.height=w.h+'px';e.div.className='ec-win'+(w.id===sc.focused?' focused':'')+(w.frozen?' frozen':'');e.fz.style.display=w.frozen?'flex':'none';}"
   "  for(const [id,e] of winMap.entries()){if(!seen.has(id)){e.div.remove();winMap.delete(id);}}"
   "  const idx=Math.max(0,sc.windows.findIndex(w=>w.id===sc.focused));const thb=document.getElementById('ec-scroll-thumb');"
   "  if(thb&&sc.windows.length>0){const sw=Math.round(240/sc.windows.length);thb.style.width=sw+'px';thb.style.transform='translateX('+(idx*sw)+'px)';}"
   "  const fw=sc.windows.find(x=>x.id===sc.focused);"
   "  const bar=document.getElementById('ec-bar');"
   "  const wsBtns=['all','apps','sys','heavy'].map(k=>ecBtn(k.toUpperCase(),'ACT :ws :'+k,sc.ws===k?'act':'')).join('');"
   "  const winBtns=sc.windows.slice(0,3).map(w=>ecBtn((w.frozen?'❄':'')+esc((w.app||'win').slice(0,8)),'ACT :focus '+w.id,w.id===sc.focused?'act':'')).join('');"
   "  const ctr=fw?('<span style=\"max-width:170px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap\">'+esc(fw.title||fw.app)+'</span><span style=\"color:'+acc+'\">'+fw.mem+'M '+fw.pids+'p</span>'+ecBtn(fw.frozen?'THAW':'❄FRZ','ACT :freeze '+fw.id,'')+ecBtn('WIDE','ACT :width','')+ecBtn('×','ACT :close '+fw.id,'danger')):'<span style=\"color:#94a3b8\">ENCHANTOS PURE WAYLAND</span>';"
   "  const bh='<div class=\"ec-island\"><span style=\"color:'+acc+'\">✦ ecwm</span>'+wsBtns+winBtns+'</div><div class=\"ec-island\">'+ctr+'</div><div class=\"ec-island\">'+ecRing(sc.cpu,acc)+'<span>CPU '+sc.cpu+'%</span>'+ecRing(sc.ram,'#c084fc')+'<span>RAM '+sc.ram+'%</span>'+ecBtn('✦ REPL','LOCAL:COP','mag')+(ecBtn((sc.theme||'night').toUpperCase(),'ACT :cycle-theme','act'))+ecBtn('⚙ CTL','LOCAL:CTL',ecCtlOpen?'act':'')+'</div>';if(bh!==lastBarHtml){bar.innerHTML=bh;lastBarHtml=bh;}"
   "  const dr=document.getElementById('ec-drawer');dr.className='ec-drawer'+(ecCtlOpen?' open':'');"
   "  if(ecCtlOpen){const shGrid=[['aurora','Aurora Mesh'],['glass','Frosted Glass'],['aura','Focus Aura'],['frost','Frozen Ice'],['crt','CRT Scanlines'],['warm','Night Warmth']].map(([k,l])=>ecBtn((ecSh[k]?'● ':'○ ')+l,'LOCAL:SH:'+k,ecSh[k]?'act':'')).join('');const dh='<div style=\"color:'+acc+';margin-bottom:10px\">ENCHANT CONTROL CENTER</div><div style=\"color:#94a3b8;margin-bottom:6px\">WM LAYOUT MODE</div><div style=\"display:flex;gap:6px;margin-bottom:12px\">'+ecBtn('SCROLL','ACT :mode :scroll',sc.mode==='scroll'?'act':'')+ecBtn('TILE','ACT :mode :tile',sc.mode==='tile'?'act':'')+ecBtn('MONOCLE','ACT :mode :monocle',sc.mode==='monocle'?'act':'')+'</div><div style=\"color:#94a3b8;margin-bottom:6px\">FIRST-PARTY SHADERS</div><div style=\"display:grid;grid-template-columns:1fr 1fr;gap:6px;margin-bottom:12px\">'+shGrid+'</div><div style=\"color:#94a3b8;margin-bottom:6px\">LAUNCH IN ECINIT CGROUP</div><div style=\"display:flex;gap:6px;margin-bottom:12px\">'+ecBtn('Browser','ACT :launch :browser','act')+ecBtn('Shell','ACT :launch :foot','act')+ecBtn('ectop','ACT :launch :ectop','act')+'</div><div style=\"display:flex;gap:6px;margin-bottom:10px\">'+ecBtn('◀ UNDO ('+(sc.undo||0)+')','ACT :undo','mag')+ecBtn('▶ SCROLL NEXT','ACT :focus-next','act')+'</div><div style=\"color:'+acc+'\">DELTA: '+sc.wire_kb+'KB / '+sc.raw_kb+'KB ('+ratio+')</div><div style=\"color:#94a3b8\">SHD: '+sc.shader_us+'us · BLIT: '+sc.blit_us+'us</div>';if(dh!==lastDrHtml){dr.innerHTML=dh;lastDrHtml=dh;}}"
   "  const cp=document.getElementById('ec-cop');cp.className='ec-cop'+(ecCopOpen?' open':'');"
   "  if(ecCopOpen){const ch='<div style=\"display:flex;justify-content:space-between;margin-bottom:10px\"><span style=\"color:#c084fc\">✦ ENCHANT HARNESS COPILOT · LIVE COMPOSITOR REPL</span>'+ecBtn('×','LOCAL:COP','danger')+'</div><div style=\"color:#34d399;margin-bottom:10px\">'+esc(sc.copilot_out||'Ready · Click a preset or type in the bridge header')+'</div><div style=\"display:flex;flex-wrap:wrap;gap:6px\">'+['(theme :dusk)','(theme :night)','(mode :tile)','(mode :scroll)','(freeze!)','(launch :browser)','(undo!)','(status)'].map(e=>ecBtn(e,'COPILOT '+e,'act')).join('')+'</div>';if(ch!==lastCpHtml){cp.innerHTML=ch;lastCpHtml=ch;}}"
   "}"
   "function connectEcWs(port){"
   "  ecPort=port;const proto=location.protocol==='https:'?'wss:':'ws:';"
   "  const pill=document.getElementById('ec-ws-pill');"
   "  if(ecWs){try{ecWs.close();}catch(_){}}"
   "  ecWs=new WebSocket(proto+'//'+location.hostname+':'+port+'/');"
   "  ecWs.binaryType='arraybuffer';"
   "  ecWs.onopen=()=>{if(pill){pill.textContent='● 120Hz WAYLAND DELTA';pill.className='ob-pill ok';}fitStage();};"
   "  ecWs.onclose=()=>{if(pill){pill.textContent='○ RECONNECTING';pill.className='ob-pill warn';}setTimeout(()=>connectEcWs(port),1500);};"
   "  ecWs.onmessage=async(ev)=>{"
   "    if(typeof ev.data==='string'){try{renderScene(JSON.parse(ev.data));}catch(_){}return;}"
   "    const dv=new DataView(ev.data);if(dv.getUint8(0)!==1)return;"
   "    const wlen=dv.getUint8(1);const wid=new TextDecoder().decode(new Uint8Array(ev.data,2,wlen));"
   "    const o=2+wlen;const sw=dv.getUint16(o),sh=dv.getUint16(o+2),dx=dv.getUint16(o+4),dy=dv.getUint16(o+6),dw=dv.getUint16(o+8),dh=dv.getUint16(o+10);"
   "    const raw=await inflateRaw(new Uint8Array(ev.data,o+12));"
   "    const e=ensureWin({id:wid,w:sw,h:sh});"
   "    if(e.cvs.width!==sw||e.cvs.height!==sh){e.cvs.width=sw;e.cvs.height=sh;}"
   "    if(raw.length===dw*dh*4){e.ctx.putImageData(new ImageData(new Uint8ClampedArray(raw.buffer,raw.byteOffset,raw.byteLength),dw,dh),dx,dy);}"
   "  };"
   "}"
   "function initStageInput(){"
   "  const box=document.getElementById('vnc-frame'),st=document.getElementById('ec-stage'),ptr=document.getElementById('ec-ptr');"
   "  if(window.ResizeObserver){new ResizeObserver(()=>fitStage()).observe(box);}"
   "  const toXY=(e)=>{const r=st.getBoundingClientRect();if(!r.width||!r.height)return [0,0];return [Math.max(0,Math.min(1439,Math.round((e.clientX-r.left)*1440/r.width))),Math.max(0,Math.min(899,Math.round((e.clientY-r.top)*900/r.height)))];};"
   "  const isUi=(t)=>!!(t&&t.closest&&t.closest('.ec-bar,.ec-drawer,.ec-cop,.ec-win-frz'));"
   "  let pendPtr=null,ptrRaf=0;"
   "  const flushPtr=()=>{ptrRaf=0;if(pendPtr){wsSend('PTR '+pendPtr[0]+' '+pendPtr[1]+' '+ecMask);pendPtr=null;}};"
   "  box.addEventListener('contextmenu',(e)=>e.preventDefault());"
   "  st.addEventListener('mousedown',(e)=>{const b=e.target.closest('button[data-act]');if(!b)return;e.preventDefault();e.stopPropagation();const a=b.dataset.act;if(a==='LOCAL:CTL'){ecCtlOpen=!ecCtlOpen;if(ecScene)renderScene(ecScene);}else if(a==='LOCAL:COP'){ecCopOpen=!ecCopOpen;if(ecScene)renderScene(ecScene);}else if(a.startsWith('LOCAL:SH:')){const k=a.slice(9);ecSh[k]=!ecSh[k];if(ecScene)renderScene(ecScene);}else{wsSend(a);}});"
   "  box.addEventListener('mousemove',(e)=>{const [x,y]=toXY(e);ptr.style.transform='translate3d('+x+'px,'+y+'px,0)';const now=performance.now();if(now-ecLastTrail>28){ecLastTrail=now;const tr=document.createElement('div');tr.className='ec-trail';const col=(ecScene&&ecScene.theme==='dusk')?'#f59e0b':'#38bdf8';tr.style.cssText='left:'+(x-3)+'px;top:'+(y-3)+'px;width:6px;height:6px;background:'+col;st.appendChild(tr);setTimeout(()=>tr.remove(),190);}if(ecMask!==0&&((e.buttons&1)===0&&(e.buttons&2)===0)){ecMask=0;wsSend('PTR '+x+' '+y+' 0');return;}if(ecMask===0&&isUi(e.target))return;pendPtr=[x,y];if(!ptrRaf)ptrRaf=requestAnimationFrame(flushPtr);});"
   "  box.addEventListener('mousedown',(e)=>{box.focus();const [x,y]=toXY(e);const rp=document.createElement('div');rp.className='ec-ripple';rp.style.left=x+'px';rp.style.top=y+'px';st.appendChild(rp);setTimeout(()=>rp.remove(),270);if(isUi(e.target))return;e.preventDefault();pendPtr=null;ecMask|=(e.button===2?4:1);wsSend('PTR '+x+' '+y+' '+ecMask);});"
   "  window.addEventListener('mouseup',(e)=>{if(ecMask===0)return;const [x,y]=toXY(e);pendPtr=null;ecMask&=~(e.button===2?4:1);wsSend('PTR '+x+' '+y+' '+ecMask);});"
   "  box.addEventListener('wheel',(e)=>{if(isUi(e.target))return;e.preventDefault();const [x,y]=toXY(e);wsSend('PTR '+x+' '+y+' '+(e.deltaY<0?8:16));wsSend('PTR '+x+' '+y+' '+ecMask);},{passive:false});"
   "  const kmap={Escape:[0xff1b,1],Backspace:[0xff08,14],Tab:[0xff09,15],Enter:[0xff0d,28],ShiftLeft:[0xffe1,42],ShiftRight:[0xffe2,54],ControlLeft:[0xffe3,29],AltLeft:[0xffe9,56],ArrowUp:[0xff52,103],ArrowDown:[0xff54,108],ArrowLeft:[0xff51,105],ArrowRight:[0xff53,106],Delete:[0xffff,111],Home:[0xff50,102],End:[0xff57,107]};"
   "  const sendKey=(e,dn)=>{if(document.activeElement!==box)return;e.preventDefault();let ks=0,kc=0;if(kmap[e.code]){[ks,kc]=kmap[e.code];}else if(e.key&&e.key.length===1){ks=e.key.charCodeAt(0);const c=e.key.toLowerCase();const t={'1':2,'2':3,'3':4,'4':5,'5':6,'6':7,'7':8,'8':9,'9':10,'0':11,'-':12,'=':13,'q':16,'w':17,'e':18,'r':19,'t':20,'y':21,'u':22,'i':23,'o':24,'p':25,'[':26,']':27,'a':30,'s':31,'d':32,'f':33,'g':34,'h':35,'j':36,'k':37,'l':38,';':39,\"'\":40,'`':41,'\\\\':43,'z':44,'x':45,'c':46,'v':47,'b':48,'n':49,'m':50,',':51,'.':52,'/':53,' ':57};kc=t[c]||0;}if(kc>0||ks>0)wsSend('KEY '+(dn?1:0)+' '+ks+' '+kc);};"
   "  box.addEventListener('keydown',(e)=>sendKey(e,true));box.addEventListener('keyup',(e)=>sendKey(e,false));"
   "}"
   "function render(d){"
   "  document.getElementById('b-host').textContent=d.hostname||'ecinit';"
   "  document.getElementById('b-mode').textContent=d.pid1?'ENCHANT PID 1':'SUBREAPER';"
   "  document.getElementById('b-tx').textContent='#'+(d.tx||0);"
   "  document.getElementById('b-up').textContent=fmtUp(d.uptime_ms);"
   "  const svcs=Object.entries(d.services||{});"
   "  const alarms=svcs.filter(([n,s])=>s.status==='backoff'||s.status==='failed');"
   "  const active=svcs.filter(([n,s])=>s.status==='running'||s.status==='in-vm').length;"
   "  const hb=document.getElementById('b-health');"
   "  hb.className='ob-pill '+(alarms.length?'warn':'ok');hb.textContent=alarms.length?(alarms.length+' ALERT'+(alarms.length>1?'S':'')):'ALL NOMINAL';"
   "  const ab=document.getElementById('b-alertbar');ab.className='ob-alertbar'+(alarms.length?' has-alarm':'');"
   "  document.getElementById('b-alerts').textContent=alarms.length?('▲ ACTIVE ALERTS: '+alarms.map(([n,s])=>n+' ('+s.status+', restarts='+s.restarts+')').join(' · ')):'● All bridge systems nominal · Zero-fork in-VM Enchant telemetry active';"
   "  const cpu=d.cpu_pct||0;document.getElementById('g-cpu-val').textContent=cpu+'%';document.getElementById('g-cpu-arc').setAttribute('stroke-dasharray',(cpu/100*226).toFixed(1)+' 302');"
   "  document.getElementById('c-load').textContent='load '+(d.loadavg||'0.00')+(d.psi_mem!=null?(' · PSI '+d.psi_mem+'%/'+d.psi_cpu+'%'):'');"
   "  document.getElementById('k-active').textContent=active+' / '+svcs.length;"
   "  document.getElementById('k-pidfds').textContent=d.pidfd_count||0;"
   "  document.getElementById('k-socks').textContent=d.socket_count||0;"
   "  const mp=d.mem_pct||0;document.getElementById('g-mem-val').textContent=mp+'%';document.getElementById('g-mem-arc').setAttribute('stroke-dasharray',(mp/100*226).toFixed(1)+' 302');"
   "  document.getElementById('m-ratio').textContent=(d.mem_used_mb||0)+' / '+(d.mem_total_mb||0)+' MiB';"
   "  document.getElementById('k-rss').textContent=(d.pid1_rss_mb||0)+' MiB';"
   "  document.getElementById('k-cache').textContent=(d.mem_cache_mb||0)+' MiB';"
   "  document.getElementById('k-cg').textContent=d.cgroups?'delegated v2':'fallback';"
   "  if(d.early_txt)document.getElementById('k-early').textContent=d.early_txt;"
   "  drawSpark('spark-cpu',d.cpu_hist,'var(--accent)');drawSpark('spark-mem',d.mem_hist,'var(--vm)');"
   "  if(d.vnc_port&&!vncLoaded&&location.hostname!=='127.0.0.1'&&location.hostname!=='localhost'){vncLoaded=true;document.getElementById('vnc-card').style.display='flex';initStageInput();fitStage();startAurora();connectEcWs(d.vnc_port);}"
   "  const tb=document.getElementById('svc-tbody');"
   "  tb.innerHTML=svcs.map(([n,s])=>{const cg=s.cgroup||{};const mm=cg.mem_max&&cg.mem_max!=='max'?parseInt(cg.mem_max,10):null;const pct=mm&&cg.mem_bytes?Math.min(100,Math.round(cg.mem_bytes/mm*100)):0;"
   "    const ramCell=cg.mem_bytes!=null?((mm?'<span class=\"ob-bar-bg\"><span class=\"ob-bar-fg\" style=\"width:'+pct+'%\"></span></span>':'')+fmtB(cg.mem_bytes)+(mm?' / '+fmtB(mm):'')):'-';"
   "    const stLbl=s.frozen?'frozen':s.status;const frzOp=s.frozen?'thaw':'freeze';const frzLbl=s.frozen?'☀':'❄';"
   "    return'<tr><td><b class=\"mono\">'+n+'</b></td><td>'+badge(stLbl)+'</td><td class=\"num\">'+(s.pid||(s.in_vm?'in-vm':'-'))+'</td><td class=\"num\">'+ramCell+'</td><td class=\"num\">'+(cg.pids!=null?cg.pids:'-')+'</td><td class=\"num\">'+(cg.cpu_ms!=null?cg.cpu_ms+'ms':'-')+'</td><td class=\"num\">'+s.restarts+'</td><td class=\"num\">'+fmtUp(s.up_ms)+'</td><td style=\"text-align:right;white-space:nowrap\"><button class=\"ob-btn\" onclick=\"apiOp(\\''+frzOp+'\\',\\''+n+'\\')\">'+frzLbl+'</button> <button class=\"ob-btn\" onclick=\"apiOp(\\'restart\\',\\''+n+'\\')\">↻</button> <button class=\"ob-btn\" onclick=\"apiOp(\\'start\\',\\''+n+'\\')\">▶</button> <button class=\"ob-btn danger\" onclick=\"apiOp(\\'stop\\',\\''+n+'\\')\">■</button></td></tr>';}).join('');"
   "  const fs=(d.facts||[]).slice().reverse();"
   "  document.getElementById('f-count').textContent=fs.length+' recent facts (tx #'+d.tx+')';"
   "  document.getElementById('fact-list').innerHTML=fs.map(f=>'<div class=\"ob-fact\"><span style=\"color:var(--accent)\">#'+f.tx+'</span><span style=\"color:var(--ink-muted)\">+'+f.ts+'ms</span><b>'+f.e+'</b><span style=\"color:var(--vm)\">'+f.a+'</span><span style=\"color:var(--ink-dim)\">'+f.v+'</span></div>').join('');"
   "}"
   "async function apiOp(op,name){const u=name?('/api/'+op+'/'+encodeURIComponent(name)):('/api/'+op);await fetch(u);document.getElementById('b-toast').textContent='→ '+op+(name?' '+name:'');poll();}"
   "async function runUnit(ev){ev.preventDefault();const cmd=document.getElementById('r-cmd').value;const mem=document.getElementById('r-mem').value||'32M';const r=await fetch('/api/run?mem='+encodeURIComponent(mem)+'&cmd='+encodeURIComponent(cmd));const t=await r.text();document.getElementById('r-out').textContent='Spawned: '+t;poll();}"
   "async function poll(){try{const r=await fetch('/api/telemetry.json');if(r.ok)render(await r.json());}catch(e){}}"
   "render(INIT);setInterval(poll,1500);"
   "</script></body></html>"))
