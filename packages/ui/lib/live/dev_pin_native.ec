(ns ^:native live.dev-pin-native
  "Opt-out Native Enchant Dev Pin, Live X-Ray Halo, and Speculative Forward
   Blast-Radius Ghost Diff Overlay (`live.dev-pin-native`).

   100% pure native Enchant (zero BEAM/Elixir dependencies). Automatically wraps
   every `ui.render.portable/start-web!` app in development (opt-out via
   `:dev-pin false`, `EC_DEV_PIN=0`, `BL_DEV_PIN=0`, `EC_DEVTOOLS=0`, or
   production/release builds — zero bytes injected in production)."
  (:require [clojure.string :as str]))

(defn- env-get [k]
  (try (ec.sys/env k) (catch _ nil)))

(defn enabled?
  "Opt-out dev gate: true by default in development unless explicitly disabled
   or running in a production / release environment."
  [opts]
  (let [e (or (env-get "EC_ENV") (env-get "BL_ENV") "")
        img (or (env-get "BEAM_LISP_IMAGE") (env-get "ENCHANT_IMAGE") "")]
    (and (not= "release" img)
         (not= "production" e)
         (not= "prod" e)
         (not= "0" (env-get "EC_DEV_PIN"))
         (not= "0" (env-get "BL_DEV_PIN"))
         (not= "0" (env-get "EC_DEVTOOLS"))
         (not= false (:dev-pin opts))
         (not= false (:devtools opts)))))

(def devpin-css
  "High-craft OKLCH glassmorphic CSS for the default Dev Pin pill, X-Ray Halo,
   floating causal HUD, semantic pills/buttons/KPIs, and on-page Ghost Diffs."
  (str
    "/* Enchant Native Dev Pin & Speculative Blast-Radius Design System */\n"
    ":root{\n"
    "  --dp-bg: oklch(15.5% 0.018 265 / 0.90);\n"
    "  --dp-card: oklch(18.5% 0.016 265 / 0.94);\n"
    "  --dp-sunken: oklch(13.5% 0.014 265 / 0.92);\n"
    "  --dp-border: oklch(100% 0 0 / 0.09);\n"
    "  --dp-border-strong: oklch(100% 0 0 / 0.18);\n"
    "  --dp-ink: oklch(96% 0.008 260);\n"
    "  --dp-muted: oklch(70% 0.016 260);\n"
    "  --dp-accent: oklch(69% 0.20 282);\n"
    "  --dp-accent-soft: oklch(69% 0.20 282 / 0.18);\n"
    "  --dp-ok: oklch(75% 0.17 156);\n"
    "  --dp-ok-soft: oklch(75% 0.17 156 / 0.16);\n"
    "  --dp-warn: oklch(80% 0.16 74);\n"
    "  --dp-warn-soft: oklch(80% 0.16 74 / 0.17);\n"
    "  --dp-bad: oklch(68% 0.21 18);\n"
    "  --dp-bad-soft: oklch(68% 0.21 18 / 0.16);\n"
    "  --dp-mono: ui-monospace, 'JetBrains Mono', 'SF Mono', 'DejaVu Sans Mono', monospace;\n"
    "  --dp-sans: Inter, -apple-system, BlinkMacSystemFont, 'Segoe UI', system-ui, sans-serif;\n"
    "}\n"
    "body{\n"
    "  background-image: radial-gradient(ellipse 80% 45% at 50% -10%, oklch(35% 0.12 282 / 0.22), transparent 70%);\n"
    "  background-attachment: fixed;\n"
    "}\n"
    "/* Semantic Pills & Status Badges */\n"
    "[data-ec-pill]{\n"
    "  display:inline-flex !important; align-items:center; gap:5px;\n"
    "  padding:3px 9px !important; border-radius:999px !important;\n"
    "  font:600 10.5px/1.3 var(--dp-mono) !important; letter-spacing:0.03em !important;\n"
    "  white-space:nowrap !important; border:1px solid transparent;\n"
    "}\n"
    "[data-ec-pill='ok']{ background:var(--dp-ok-soft) !important; color:var(--dp-ok) !important; border-color:oklch(75% 0.17 156 / 0.32) !important; }\n"
    "[data-ec-pill='warn']{ background:var(--dp-warn-soft) !important; color:var(--dp-warn) !important; border-color:oklch(80% 0.16 74 / 0.36) !important; }\n"
    "[data-ec-pill='error']{ background:var(--dp-bad-soft) !important; color:var(--dp-bad) !important; border-color:oklch(68% 0.21 18 / 0.36) !important; }\n"
    "[data-ec-pill='accent']{ background:var(--dp-accent-soft) !important; color:oklch(82% 0.15 282) !important; border-color:oklch(69% 0.20 282 / 0.42) !important; }\n"
    "[data-ec-pill='neutral']{ background:oklch(100% 0 0 / 0.06) !important; color:var(--dp-muted) !important; border-color:var(--dp-border) !important; }\n"
    "/* Polished Interactive Buttons & Tabs */\n"
    "[data-ec-btn]{\n"
    "  appearance:none; display:inline-flex !important; align-items:center; justify-content:center; gap:6px;\n"
    "  padding:6px 12px !important; border-radius:8px !important;\n"
    "  font:600 12px/1.2 var(--dp-sans) !important; letter-spacing:-0.005em;\n"
    "  border:1px solid var(--dp-border-strong) !important;\n"
    "  background:oklch(100% 0 0 / 0.045) !important; color:var(--dp-ink) !important;\n"
    "  cursor:pointer; white-space:nowrap; transition:all 120ms ease;\n"
    "}\n"
    "[data-ec-btn]:hover{ background:oklch(100% 0 0 / 0.10) !important; border-color:oklch(100% 0 0 / 0.30) !important; }\n"
    "[data-ec-btn='tab-active']{\n"
    "  background:linear-gradient(180deg, oklch(64% 0.20 282), oklch(54% 0.20 282)) !important;\n"
    "  border-color:oklch(74% 0.18 282 / 0.7) !important; color:#fff !important;\n"
    "  box-shadow:0 4px 16px oklch(60% 0.20 282 / 0.35), inset 0 1px 0 oklch(100% 0 0 / 0.22);\n"
    "}\n"
    "[data-ec-btn='primary-ok']{\n"
    "  background:linear-gradient(180deg, oklch(62% 0.17 156), oklch(52% 0.17 156)) !important;\n"
    "  border-color:oklch(75% 0.17 156 / 0.65) !important; color:#fff !important;\n"
    "  box-shadow:0 4px 14px oklch(60% 0.17 156 / 0.30);\n"
    "}\n"
    "[data-ec-btn='primary-accent']{\n"
    "  background:linear-gradient(180deg, oklch(62% 0.20 282), oklch(52% 0.20 282)) !important;\n"
    "  border-color:oklch(75% 0.18 282 / 0.65) !important; color:#fff !important;\n"
    "  box-shadow:0 4px 14px oklch(60% 0.20 282 / 0.30);\n"
    "}\n"
    "[data-ec-btn='scenario']{\n"
    "  width:100%; justify-content:flex-start !important; padding:7px 10px !important;\n"
    "  font:500 11.5px/1.25 var(--dp-sans) !important; border-radius:8px !important;\n"
    "}\n"
    "[data-ec-btn='scenario-active']{\n"
    "  width:100%; justify-content:flex-start !important; padding:7px 10px !important;\n"
    "  font:600 11.5px/1.25 var(--dp-sans) !important; border-radius:8px !important;\n"
    "  background:var(--dp-accent-soft) !important; border-color:var(--dp-accent) !important; color:#fff !important;\n"
    "  box-shadow:inset 3px 0 0 var(--dp-accent);\n"
    "}\n"
    "[data-ec-btn='danger-soft']{\n"
    "  background:var(--dp-bad-soft) !important; border-color:oklch(68% 0.21 18 / 0.35) !important; color:var(--dp-bad) !important;\n"
    "}\n"
    "/* Tabular KPI Cards */\n"
    "[data-ec-kpi]{\n"
    "  flex:1; min-width:0; padding:10px 12px !important; border-radius:10px !important;\n"
    "  background:var(--dp-sunken) !important; border:1px solid var(--dp-border) !important;\n"
    "  box-shadow:inset 0 1px 0 oklch(100% 0 0 / 0.04);\n"
    "}\n"
    "[data-ec-kpi-val]{\n"
    "  font:700 22px/1.15 var(--dp-mono) !important; font-variant-numeric:tabular-nums !important;\n"
    "}\n"
    "[data-ec-kpi='ok'] [data-ec-kpi-val]{ color:var(--dp-ok) !important; }\n"
    "[data-ec-kpi='error'] [data-ec-kpi-val]{ color:var(--dp-bad) !important; }\n"
    "[data-ec-kpi='warn'] [data-ec-kpi-val]{ color:var(--dp-warn) !important; }\n"
    "[data-ec-kpi='accent'] [data-ec-kpi-val]{ color:oklch(80% 0.17 282) !important; }\n"
    "[data-ec-kpi='muted'] [data-ec-kpi-val]{ color:var(--dp-muted) !important; }\n"
    "/* Selected Entity / Row Highlight */\n"
    "[data-ec-selected='1']{\n"
    "  border-color:oklch(69% 0.20 282 / 0.55) !important;\n"
    "  box-shadow:inset 3px 0 0 var(--dp-accent), 0 0 0 1px oklch(69% 0.20 282 / 0.20) !important;\n"
    "}\n"
    "/* Elevated Cards */\n"
    "[data-ec-card='1']{\n"
    "  box-shadow:0 8px 28px oklch(0% 0 0 / 0.24), inset 0 1px 0 oklch(100% 0 0 / 0.05) !important;\n"
    "  border:1px solid var(--dp-border) !important; border-radius:12px !important;\n"
    "}\n"
    "/* Floating Dev Pin Pill (bottom-left so right drawer CTAs stay 100% unobstructed) */\n"
    "#ec-devpin-pill{\n"
    "  position:fixed; left:22px; bottom:16px; z-index:99990;\n"
    "  display:flex; align-items:center; gap:10px;\n"
    "  padding:7px 10px 7px 14px; border-radius:999px;\n"
    "  background:var(--dp-bg); color:var(--dp-ink);\n"
    "  border:1px solid var(--dp-border-strong);\n"
    "  backdrop-filter:blur(20px) saturate(165%); -webkit-backdrop-filter:blur(20px) saturate(165%);\n"
    "  box-shadow:0 16px 42px oklch(0% 0 0 / 0.52), inset 0 1px 0 oklch(100% 0 0 / 0.12);\n"
    "  font:500 12px/1 var(--dp-sans); letter-spacing:-0.01em;\n"
    "  user-select:none; transition:transform 140ms ease, border-color 140ms ease;\n"
    "}\n"
    "#ec-devpin-pill:hover{ border-color:oklch(69% 0.20 282 / 0.65); }\n"
    ".ec-dp-dot{ width:8px; height:8px; border-radius:999px; flex:none; }\n"
    ".ec-dp-dot.ok{ background:var(--dp-ok); box-shadow:0 0 10px var(--dp-ok); }\n"
    ".ec-dp-dot.warn{ background:var(--dp-warn); box-shadow:0 0 10px var(--dp-warn); animation:ec-dp-pulse 1.8s infinite; }\n"
    ".ec-dp-dot.spec{ background:var(--dp-accent); box-shadow:0 0 12px var(--dp-accent); animation:ec-dp-pulse 1.4s infinite; }\n"
    "@keyframes ec-dp-pulse{ 0%,100%{ opacity:1; transform:scale(1); } 50%{ opacity:.55; transform:scale(1.22); } }\n"
    ".ec-dp-meta{ font:500 11.5px/1 var(--dp-mono); font-variant-numeric:tabular-nums; color:var(--dp-muted); }\n"
    ".ec-dp-meta strong{ color:var(--dp-ink); font-weight:700; letter-spacing:0.04em; }\n"
    ".ec-dp-btn{\n"
    "  appearance:none; border:1px solid var(--dp-border-strong); background:oklch(100% 0 0 / 0.06);\n"
    "  color:var(--dp-ink); border-radius:999px; padding:5px 10px;\n"
    "  font:600 11px/1 var(--dp-sans); cursor:pointer; transition:all 120ms ease;\n"
    "}\n"
    ".ec-dp-btn:hover{ background:var(--dp-accent-soft); border-color:var(--dp-accent); color:#fff; }\n"
    ".ec-dp-btn.active{ background:var(--dp-accent); border-color:var(--dp-accent); color:#fff; box-shadow:0 0 14px oklch(69% 0.20 282 / 0.50); }\n"
    "/* Hover X-Ray Halo & Causal HUD */\n"
    "#ec-xray-halo{\n"
    "  position:fixed; pointer-events:none; z-index:99985; display:none;\n"
    "  border:1.5px solid var(--dp-accent); border-radius:10px;\n"
    "  background:oklch(69% 0.20 282 / 0.08);\n"
    "  box-shadow:0 0 0 3px oklch(69% 0.20 282 / 0.16), 0 10px 30px oklch(0% 0 0 / 0.28);\n"
    "  transition:top 75ms ease-out, left 75ms ease-out, width 75ms ease-out, height 75ms ease-out;\n"
    "}\n"
    "#ec-xray-hud{\n"
    "  position:fixed; pointer-events:none; z-index:99988; display:none; max-width:360px;\n"
    "  padding:11px 14px; border-radius:12px;\n"
    "  background:var(--dp-bg); color:var(--dp-ink);\n"
    "  border:1px solid var(--dp-border-strong);\n"
    "  backdrop-filter:blur(20px); -webkit-backdrop-filter:blur(20px);\n"
    "  box-shadow:0 18px 44px oklch(0% 0 0 / 0.55), inset 0 1px 0 oklch(100% 0 0 / 0.10);\n"
    "  font:500 11.5px/1.5 var(--dp-sans);\n"
    "}\n"
    ".ec-xh-head{ display:flex; align-items:center; justify-content:space-between; gap:10px; margin-bottom:6px; }\n"
    ".ec-xh-title{ font:700 12px/1 var(--dp-mono); color:var(--dp-ink); }\n"
    ".ec-xh-pill{ font:700 10px/1 var(--dp-mono); padding:3px 8px; border-radius:999px; letter-spacing:0.04em; text-transform:uppercase; }\n"
    ".ec-xh-pill.present{ background:var(--dp-ok-soft); color:var(--dp-ok); }\n"
    ".ec-xh-pill.unknown{ background:var(--dp-warn-soft); color:var(--dp-warn); }\n"
    ".ec-xh-meta{ color:var(--dp-muted); font:500 11px/1.55 var(--dp-mono); font-variant-numeric:tabular-nums; }\n"
    ".ec-xh-hint{ margin-top:7px; padding-top:6px; border-top:1px solid var(--dp-border); color:oklch(80% 0.17 282); font-size:11px; font-weight:600; }\n"
    "/* On-Page Speculative Ghost Diff Overlays */\n"
    "[data-ec-ghost='added']{\n"
    "  background:linear-gradient(90deg, oklch(75% 0.17 156 / 0.18), oklch(75% 0.17 156 / 0.04)) !important;\n"
    "  border-color:oklch(75% 0.17 156 / 0.35) !important;\n"
    "  box-shadow:inset 3.5px 0 0 var(--dp-ok) !important;\n"
    "}\n"
    "[data-ec-ghost='removed']{\n"
    "  background:linear-gradient(90deg, oklch(68% 0.21 18 / 0.17), oklch(68% 0.21 18 / 0.03)) !important;\n"
    "  border-color:oklch(68% 0.21 18 / 0.32) !important;\n"
    "  box-shadow:inset 3.5px 0 0 var(--dp-bad) !important;\n"
    "  opacity:0.78;\n"
    "}\n"
    "[data-ec-ghost='removed'] [data-ec-strike='1']{ text-decoration:line-through; }\n"
    "[data-ec-ghost='unknown']{\n"
    "  background:repeating-linear-gradient(-45deg, oklch(80% 0.16 74 / 0.13), oklch(80% 0.16 74 / 0.13) 9px, oklch(80% 0.16 74 / 0.05) 9px, oklch(80% 0.16 74 / 0.05) 18px) !important;\n"
    "  border-color:oklch(80% 0.16 74 / 0.40) !important;\n"
    "  box-shadow:inset 3.5px 0 0 var(--dp-warn) !important;\n"
    "}\n"
    "[data-ec-ghost='principal-only']{\n"
    "  background:linear-gradient(90deg, oklch(69% 0.20 282 / 0.18), oklch(69% 0.20 282 / 0.04)) !important;\n"
    "  border-color:oklch(69% 0.20 282 / 0.38) !important;\n"
    "  box-shadow:inset 3.5px 0 0 var(--dp-accent) !important;\n"
    "}\n"
    "/* Speculative $sandbox Banner & Blocked Side-Effects Tray */\n"
    "[data-ec-sandbox-banner='1']{\n"
    "  background:linear-gradient(100deg, oklch(25% 0.10 282 / 0.94), oklch(20% 0.04 265 / 0.94)) !important;\n"
    "  border:1px solid oklch(69% 0.20 282 / 0.48) !important;\n"
    "  box-shadow:0 10px 30px oklch(60% 0.20 282 / 0.16), inset 0 1px 0 oklch(100% 0 0 / 0.10) !important;\n"
    "}\n"
    "[data-ec-blocked-tray='1']{\n"
    "  background:oklch(22% 0.055 74 / 0.58) !important;\n"
    "  border:1px solid oklch(80% 0.16 74 / 0.42) !important;\n"
    "}\n"))

(def devpin-js
  "Lightweight, zero-dependency browser overlay for the opt-out Enchant Dev Pin
   Pill + Live Hover X-Ray Halo (works on every Enchant portable web app)."
  (str
    "(function(){\n"
    "  if (window.__ecDevPinMounted) return; window.__ecDevPinMounted = true;\n"
    "  var xray = (new URLSearchParams(window.location.search).get('xray') === '1');\n"
    "  var pill = document.createElement('div'); pill.id = 'ec-devpin-pill';\n"
    "  var halo = document.createElement('div'); halo.id = 'ec-xray-halo';\n"
    "  var hud  = document.createElement('div'); hud.id  = 'ec-xray-hud';\n"
    "  function stats(){\n"
    "    var roots = document.querySelectorAll('[data-ec-epistemic-root]');\n"
    "    var anyBasis = document.querySelector('[data-ec-basis]');\n"
    "    var rows  = document.querySelectorAll('[data-ec-row]');\n"
    "    var unk   = document.querySelectorAll('[data-ec-epistemic=\"unknown\"]');\n"
    "    var spec  = document.querySelector('[data-ec-sandbox-banner=\"1\"]');\n"
    "    var basis = (roots[0] && roots[0].getAttribute('data-ec-basis')) || (anyBasis && anyBasis.getAttribute('data-ec-basis')) || 'live';\n"
    "    return {views: roots.length, rows: rows.length, unk: unk.length, basis: basis, spec: !!spec};\n"
    "  }\n"
    ;; The body observer also sees the pill's own child replacements. Compare
    ;; generated markup before writing so the next delivery has no side effects.
    "  var lastPillMarkup;\n"
    "  function renderPill(){\n"
    "    var s = stats();\n"
    "    var dotCls = s.spec ? 'spec' : (s.unk > 0 ? 'warn' : 'ok');\n"
    "    var markup = '<span class=\"ec-dp-dot ' + dotCls + '\"></span>' +\n"
    "      '<span class=\"ec-dp-meta\"><strong>ENCHANT</strong> · t=' + s.basis +\n"
    "      (s.views ? ' · ' + s.views + 'v' : '') +\n"
    "      (s.unk > 0 ? ' · <span style=\"color:var(--dp-warn)\">' + s.unk + ' unknown</span>' : '') +\n"
    "      (s.spec ? ' · <span style=\"color:oklch(82% 0.16 282)\">$sandbox</span>' : '') + '</span>' +\n"
    "      '<button class=\"ec-dp-btn' + (xray ? ' active' : '') + '\" id=\"ec-dp-xray\" title=\"Alt+X\">X-Ray (Alt+X)</button>';\n"
    "    if (markup === lastPillMarkup) return;\n"
    "    pill.innerHTML = markup;\n"
    "    lastPillMarkup = markup;\n"
    "    var xb = pill.querySelector('#ec-dp-xray');\n"
    "    if (xb) xb.onclick = function(){ xray = !xray; if (!xray){ halo.style.display='none'; hud.style.display='none'; } renderPill(); };\n"
    "  }\n"
    "  function showHalo(el){\n"
    "    if (!el || pill.contains(el)) { halo.style.display='none'; hud.style.display='none'; return; }\n"
    "    var r = el.getBoundingClientRect();\n"
    "    halo.style.display='block'; halo.style.top=r.top+'px'; halo.style.left=r.left+'px';\n"
    "    halo.style.width=r.width+'px'; halo.style.height=r.height+'px';\n"
    "    var view = el.getAttribute('data-ec-view') || el.getAttribute('data-key') || el.tagName.toLowerCase();\n"
    "    var epi  = el.getAttribute('data-ec-epistemic') || 'present';\n"
    "    var bas  = el.getAttribute('data-ec-basis') || 'live';\n"
    "    var src  = el.getAttribute('data-ec-source') || '';\n"
    "    var prf  = el.getAttribute('data-ec-proof') || '';\n"
    "    var rsn  = el.getAttribute('data-ec-reasons') || '';\n"
    "    var row  = el.getAttribute('data-ec-row') || '';\n"
    "    hud.innerHTML = '<div class=\"ec-xh-head\"><span class=\"ec-xh-title\">:' + view + '</span>' +\n"
    "      '<span class=\"ec-xh-pill ' + epi + '\">' + epi + '</span></div>' +\n"
    "      '<div class=\"ec-xh-meta\">' +\n"
    "      (row ? 'row: ' + row + '<br>' : '') +\n"
    "      'basis-t: ' + bas +\n"
    "      (src ? '<br>source: ' + src : '') +\n"
    "      (prf ? '<br>proof: ' + prf : '') +\n"
    "      (rsn ? '<br><span style=\"color:var(--dp-warn)\">reason: ' + rsn + '</span>' : '') + '</div>' +\n"
    "      '<div class=\"ec-xh-hint\">Click row → inspect 4-axis $lineage & Speculative Blast Radius</div>';\n"
    "    hud.style.display='block';\n"
    "    var top = (r.bottom + 12 + 135 < window.innerHeight) ? (r.bottom + 10) : Math.max(12, r.top - 135);\n"
    "    var left = Math.min(Math.max(12, r.left), window.innerWidth - 376);\n"
    "    hud.style.top = top + 'px'; hud.style.left = left + 'px';\n"
    "  }\n"
    "  document.addEventListener('mousemove', function(e){\n"
    "    if (!xray && !e.altKey) { if (halo.style.display!=='none'){ halo.style.display='none'; hud.style.display='none'; } return; }\n"
    "    var t = e.target && e.target.closest ? e.target.closest('[data-ec-row],[data-ec-epistemic-root],[data-key]') : null;\n"
    "    showHalo(t);\n"
    "  }, true);\n"
    "  document.addEventListener('keydown', function(e){\n"
    "    if (e.altKey && (e.key === 'x' || e.key === 'X')) { xray = !xray; if (!xray){ halo.style.display='none'; hud.style.display='none'; } renderPill(); }\n"
    "  });\n"
    "  function mount(){\n"
    "    if (!document.body) return;\n"
    "    document.body.appendChild(halo); document.body.appendChild(hud); document.body.appendChild(pill);\n"
    "    renderPill();\n"
    "    if (xray) { var firstRow = document.querySelector('[data-ec-row]'); if (firstRow) showHalo(firstRow); }\n"
    "    new MutationObserver(function(){ renderPill(); }).observe(document.body, {childList:true, subtree:true, attributes:true, attributeFilter:['data-ec-basis','data-ec-epistemic','data-ec-sandbox-banner']});\n"
    "  }\n"
    "  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', mount); else mount();\n"
    "})();\n"))

(defn inject-html
  "Inject the native Enchant Dev Pin CSS + JS tags into an HTML response body."
  [html]
  (if (and (string? html) (not (str/includes? html "/__ec/devpin.js")))
    (let [tags "<link rel=\"stylesheet\" href=\"/__ec/devpin.css\"><script src=\"/__ec/devpin.js\" defer></script>"]
      (cond
        (str/includes? html "</head>") (str/replace-first html "</head>" (str tags "</head>"))
        (str/includes? html "</body>") (str/replace-first html "</body>" (str tags "</body>"))
        :else (str html tags)))
    html))

(defn wrap-handler
  "Wrap an Enchant `ec.http/serve!` handler with opt-out native Dev Pin assets
   and automatic HTML injection in development."
  ([handler] (wrap-handler handler {}))
  ([handler opts]
   (if-not (enabled? opts)
     handler
     (fn [conn]
       (let [p (:path conn)]
         (cond
           (= p "/__ec/devpin.css")
           {:status 200
            :headers {"content-type" "text/css; charset=utf-8" "cache-control" "no-store"}
            :resp-body devpin-css}

           (= p "/__ec/devpin.js")
           {:status 200
            :headers {"content-type" "text/javascript; charset=utf-8" "cache-control" "no-store"}
            :resp-body devpin-js}

           :else
           (let [resp (handler conn)
                 ct (str/lower-case (str (or (get-in resp [:headers "content-type"])
                                             (get-in resp [:headers "Content-Type"])
                                             "")))]
             (if (and (map? resp) (str/includes? ct "text/html") (string? (:resp-body resp)))
               (update resp :resp-body inject-html)
               resp))))))))
