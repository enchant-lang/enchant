(ns design.build
  (:require [ui.render       :as ui-app]
            [ui.style        :as look]
            [ui.style.systems :as systems]
            [design          :as engine]
            [design.client   :as client]))

;; ============================================================================
;; Static Compiler for Enchant Design (Browser WASM + Sign in with ChatGPT)
;;
;; Emits `apps/design/dist/`:
;;   - `index.html`            (0 ms SSR + WASM boot)
;;   - `design.css`            (shell + OKLCH canvas styles)
;;   - `enchant-browser.wasm`  (Enchant VM in WebAssembly)
;;   - `wasm_abi.js`           (6-syscall DOM/Storage bridge)
;;   - `app.ec`                (bundled OKLCH color + design + client)
;;   - `bridge.js`             (seamless Sign in with ChatGPT + /v1/responses SSE)
;;   - `design.html`           (100% self-contained single HTML file)
;; ============================================================================

(def ^:private DESIGN-CSS
  "
*,*::before,*::after{box-sizing:border-box}
:root{
  --ds-bg:#0b0c0f;--ds-panel:#12141a;--ds-sunken:#0e1015;--ds-elev:#181b23;
  --ds-border:rgba(255,255,255,.08);--ds-border-hi:rgba(255,255,255,.15);
  --ds-text:#f3f4f6;--ds-muted:#9ca3af;--ds-accent:#f59e0b;--ds-accent-fg:#111216;
  --ds-ok:#22c55e;--ds-err:#f87171;--ds-blue:#38bdf8;--ds-violet:#a78bfa;
  --ds-font:Inter,ui-sans-serif,system-ui,-apple-system,sans-serif;
  --ds-mono:ui-monospace,'JetBrains Mono','Fira Code',monospace;
}
html,body{margin:0;height:100%;background:var(--ds-bg);color:var(--ds-text);font:14px/1.5 var(--ds-font);-webkit-font-smoothing:antialiased}
.ds-shell{display:flex;flex-direction:column;height:100vh;overflow:hidden;position:relative}

/* ── Single Quiet Top Bar ── */
.ds-topbar{display:grid;grid-template-columns:1fr auto 1fr;align-items:center;gap:12px;height:52px;padding:0 16px;background:var(--ds-panel);border-bottom:1px solid var(--ds-border);flex-shrink:0}
.ds-brand-wrap{display:flex;align-items:center;gap:10px;min-width:0}
.ds-logo-dot{width:9px;height:9px;border-radius:3px;background:var(--ds-accent);flex-shrink:0}
.ds-brand{font:600 14px/1 var(--ds-font);letter-spacing:-0.01em;white-space:nowrap}
.ds-ghost-btn{appearance:none;background:transparent;border:1px solid transparent;color:var(--ds-muted);border-radius:7px;padding:5px 9px;font:500 12.5px/1.2 var(--ds-font);cursor:pointer;white-space:nowrap}
.ds-ghost-btn:hover,.ds-ghost-btn.is-open{background:rgba(255,255,255,.06);color:var(--ds-text);border-color:var(--ds-border)}

.ds-mode-seg{display:inline-flex;align-items:center;background:var(--ds-sunken);border:1px solid var(--ds-border);border-radius:10px;padding:3px;gap:2px}
.ds-mode-btn{appearance:none;background:none;border:none;color:var(--ds-muted);padding:5px 14px;border-radius:7px;font:600 12.5px/1.2 var(--ds-font);cursor:pointer;transition:.12s ease}
.ds-mode-btn:hover{color:var(--ds-text)}
.ds-mode-btn.is-active{background:var(--ds-elev);color:var(--ds-text);box-shadow:0 1px 2px rgba(0,0,0,.35)}

.ds-top-controls{display:flex;align-items:center;justify-content:flex-end;gap:8px}
.ds-select,.ds-input,.ds-textarea{background:var(--ds-sunken);color:var(--ds-text);border:1px solid var(--ds-border-hi);border-radius:10px;font:13px/1.45 var(--ds-font);padding:8px 11px;outline:none}
.ds-select{padding:6px 10px;font-size:12.5px;border-radius:8px}
.ds-select:focus,.ds-input:focus,.ds-textarea:focus{border-color:var(--ds-accent)}

/* ── Sign in with ChatGPT & Account ── */
.ds-chatgpt-btn{display:inline-flex;align-items:center;gap:7px;padding:7px 14px;border-radius:999px;border:none;background:#ffffff;color:#0d0e12;font:600 12.5px/1 var(--ds-font);cursor:pointer;transition:.12s ease}
.ds-chatgpt-btn:hover{background:#f3f4f6}
.ds-account-pill{display:inline-flex;align-items:center;gap:7px;padding:6px 11px;border-radius:999px;border:1px solid var(--ds-border-hi);background:var(--ds-sunken);color:var(--ds-text);font:500 12.5px/1 var(--ds-font);cursor:pointer;transition:.15s ease}
.ds-account-pill:hover{border-color:rgba(255,255,255,.3)}
.ds-dot-live{width:7px;height:7px;border-radius:999px;background:var(--ds-ok)}

/* ── Centered Calm Modal ── */
.ds-modal-backdrop{position:fixed;inset:0;z-index:60;background:rgba(6,7,10,.72);backdrop-filter:blur(8px);display:flex;align-items:center;justify-content:center;padding:20px}
.ds-modal{position:relative;width:100%;max-width:400px;background:var(--ds-elev);border:1px solid var(--ds-border-hi);border-radius:18px;padding:28px 26px 24px;box-shadow:0 28px 80px rgba(0,0,0,.6)}
.ds-modal-close{position:absolute;top:14px;right:14px;width:28px;height:28px;border-radius:999px;border:none;background:transparent;color:var(--ds-muted);font-size:18px;line-height:1;cursor:pointer;display:flex;align-items:center;justify-content:center}
.ds-modal-close:hover{background:rgba(255,255,255,.08);color:var(--ds-text)}
.ds-modal-body{display:flex;flex-direction:column;align-items:center;text-align:center;gap:12px}
.ds-modal-title{margin:0;font:700 19px/1.25 var(--ds-font);letter-spacing:-0.02em}
.ds-modal-sub{margin:0;font:13.5px/1.5 var(--ds-font);color:var(--ds-muted);max-width:320px}
.ds-chatgpt-cta{width:100%;display:inline-flex;align-items:center;justify-content:center;gap:8px;padding:11px 16px;border-radius:11px;border:none;background:#ffffff;color:#0c0d10;font:600 14px/1.2 var(--ds-font);cursor:pointer;margin-top:4px}
.ds-chatgpt-cta:hover{background:#f3f4f6}
.ds-trust-line{font:12px/1.4 var(--ds-font);color:var(--ds-muted)}
.ds-setup-field{width:100%;text-align:left;display:flex;flex-direction:column;gap:5px}
.ds-modal-input{width:100%;padding:9px 12px;border-radius:10px;border:1px solid var(--ds-border-hi);background:var(--ds-sunken);color:var(--ds-text);font:13px/1.3 var(--ds-font);outline:none}
.ds-modal-input:focus{border-color:#ffffff}
.ds-modal-err{width:100%;padding:9px 11px;border-radius:10px;background:rgba(248,113,113,.12);border:1px solid rgba(248,113,113,.35);color:#fecaca;font:12.5px/1.4 var(--ds-font);text-align:left}
.ds-modal-footer{display:flex;align-items:center;justify-content:center;gap:16px;padding-top:4px}
.ds-link-muted{appearance:none;background:none;border:none;color:var(--ds-muted);font:500 12.5px/1.2 var(--ds-font);cursor:pointer;padding:2px 4px}
.ds-link-muted:hover{color:var(--ds-text);text-decoration:underline}
.ds-link-danger{appearance:none;background:none;border:none;color:#fca5a5;font:500 12.5px/1.2 var(--ds-font);cursor:pointer;padding:2px 4px}
.ds-link-danger:hover{text-decoration:underline}
.ds-key-box{width:100%;display:flex;gap:8px;padding-top:4px}
.ds-key-box .ds-modal-input{flex:1}
.ds-account-box{width:100%;background:var(--ds-sunken);border:1px solid var(--ds-border);border-radius:12px;padding:10px 14px;display:flex;flex-direction:column;gap:8px}
.ds-account-row{display:flex;align-items:center;justify-content:space-between;font-size:13px}
.ds-account-k{color:var(--ds-muted)}
.ds-account-v{font-weight:600;color:var(--ds-text)}
.ds-modal-actions{width:100%;display:flex;flex-direction:column;gap:8px;margin-top:4px}

/* ── Popovers (Progressive Disclosure for Theme, Size & History) ── */
.ds-pop-wrap{position:relative}
.ds-popover{position:absolute;top:calc(100% + 6px);z-index:45;min-width:210px;background:var(--ds-elev);border:1px solid var(--ds-border-hi);border-radius:12px;padding:10px;box-shadow:0 18px 44px rgba(0,0,0,.55);display:flex;flex-direction:column;gap:8px}
.ds-pop-right{right:0}
.ds-pop-history{top:56px;left:16px;min-width:260px}
.ds-pop-grid{display:grid;grid-template-columns:1fr 1fr;gap:6px}
.ds-pop-chip{appearance:none;border:1px solid var(--ds-border);background:var(--ds-sunken);color:var(--ds-text);border-radius:8px;padding:7px 9px;font:500 12.5px/1.2 var(--ds-font);cursor:pointer;text-align:left}
.ds-pop-chip.is-cur{border-color:var(--ds-accent);background:rgba(245,158,11,.12)}
.ds-pop-row{padding-top:6px;border-top:1px solid var(--ds-border)}
.ds-pop-list{display:flex;flex-direction:column;gap:4px;max-height:240px;overflow-y:auto}
.ds-pop-item{appearance:none;width:100%;display:flex;align-items:center;justify-content:space-between;gap:8px;border:1px solid transparent;background:transparent;color:var(--ds-text);border-radius:8px;padding:7px 9px;font:500 12.5px/1.2 var(--ds-font);cursor:pointer;text-align:left}
.ds-pop-item:hover{background:rgba(255,255,255,.06)}
.ds-pop-item.is-cur{background:rgba(245,158,11,.12);border-color:rgba(245,158,11,.4)}
.ds-hist-dot{width:7px;height:7px;border-radius:999px;flex-shrink:0}

.ds-toast{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 16px;background:rgba(34,197,94,.12);border-bottom:1px solid rgba(34,197,94,.26);color:#bbf7d0;font:500 13px/1.3 var(--ds-font);flex-shrink:0}
.ds-toast-x{appearance:none;background:none;border:none;color:inherit;font-size:16px;cursor:pointer;line-height:1}

/* ── 2-Column Workspace (Quiet Left Studio | Dominant Right Stage) ── */
.ds-workspace{display:grid;grid-template-columns:380px minmax(0,1fr);flex:1;min-height:0}
.ds-pane{display:flex;flex-direction:column;min-height:0;overflow:hidden}
.ds-left{background:var(--ds-panel);border-right:1px solid var(--ds-border)}
.ds-right{background:#08090c}

.ds-panel-body{display:flex;flex-direction:column;flex:1;min-height:0;padding:16px;gap:12px;overflow:hidden}
.ds-scroll-col{overflow-y:auto;padding-right:12px}
.ds-panel-head{display:flex;flex-direction:column;gap:4px}
.ds-panel-h{margin:0;font:700 17px/1.25 var(--ds-font);letter-spacing:-0.02em}
.ds-section-h{font:600 13px/1.2 var(--ds-font);color:var(--ds-text)}
.ds-muted-sm{font:12.5px/1.4 var(--ds-font);color:var(--ds-muted)}
.ds-row{display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.ds-between{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}

/* ── Calm Welcome State (Zero Dead Space) ── */
.ds-welcome{flex:1;display:flex;flex-direction:column;justify-content:center;gap:14px;padding:8px 2px}
.ds-welcome-h{margin:0;font:700 22px/1.2 var(--ds-font);letter-spacing:-0.025em;color:var(--ds-text)}
.ds-welcome-p{margin:0;font:13.5px/1.55 var(--ds-font);color:var(--ds-muted)}
.ds-example-group{display:flex;flex-direction:column;gap:8px;margin-top:6px}
.ds-example-grid{display:grid;grid-template-columns:1fr 1fr;gap:8px}
.ds-example-chip{appearance:none;border:1px solid var(--ds-border-hi);background:var(--ds-sunken);color:var(--ds-text);border-radius:10px;padding:10px 12px;font:500 13px/1.25 var(--ds-font);cursor:pointer;text-align:left;transition:.12s ease}
.ds-example-chip:hover{border-color:var(--ds-accent);background:rgba(245,158,11,.08)}

/* ── Feed & Inline Style Comparison Tray ── */
.ds-feed{flex:1;min-height:0;overflow-y:auto;display:flex;flex-direction:column;gap:10px;padding-right:4px}
.ds-msg{padding:11px 13px;border-radius:12px;border:1px solid var(--ds-border);background:var(--ds-sunken)}
.ds-msg-user{border-color:rgba(245,158,11,.32);background:rgba(245,158,11,.08)}
.ds-msg-busy{border-color:rgba(56,189,248,.35);background:rgba(56,189,248,.06)}
.ds-msg-txt{font:13.5px/1.5 var(--ds-font)}
.ds-stream-pre{margin:8px 0 0;font:11.5px/1.4 var(--ds-mono);white-space:pre-wrap;word-break:break-word;max-height:140px;overflow:auto;color:#bae6fd}

.ds-compare-tray{display:flex;flex-direction:column;gap:9px;padding:12px;border-radius:12px;background:var(--ds-sunken);border:1px solid var(--ds-border-hi)}
.ds-option-list{display:flex;flex-direction:column;gap:8px}
.ds-option-card{padding:10px 11px;border-radius:10px;background:var(--ds-panel);border:1px solid var(--ds-border);display:flex;flex-direction:column;gap:7px}
.ds-option-card.is-running,.ds-option-card.is-verifying{border-color:rgba(56,189,248,.45)}
.ds-option-card.is-done{border-color:rgba(34,197,94,.28)}
.ds-option-name{font:600 13px/1.2 var(--ds-font)}
.ds-option-meta{font:500 12px/1.2 var(--ds-font);color:var(--ds-muted)}
.ds-option-meta.is-ok{color:#86efac}
.ds-option-actions{display:flex;gap:6px;flex-wrap:wrap}
.ds-steer-row{display:flex;gap:6px;align-items:center}
.ds-steer-in{flex:1;min-width:0;padding:6px 9px;font-size:12.5px}

/* ── Unified Composer ── */
.ds-composer{display:flex;flex-direction:column;gap:9px;flex-shrink:0;padding-top:10px;border-top:1px solid var(--ds-border)}
.ds-sel-chip{display:flex;align-items:center;justify-content:space-between;padding:6px 10px;border-radius:8px;background:rgba(56,189,248,.11);border:1px solid rgba(56,189,248,.32);color:#bae6fd;font-size:12.5px}
.ds-textarea{width:100%;resize:none}
.ds-composer-bar{display:flex;align-items:center;justify-content:space-between;gap:8px}
.ds-inline-signin{appearance:none;background:none;border:none;padding:0;color:var(--ds-muted);font:500 12px/1.3 var(--ds-font);cursor:pointer;text-align:left}
.ds-inline-signin:hover{color:var(--ds-text);text-decoration:underline}

/* ── Buttons (Strictly 1 Primary Visual Accent) ── */
.ds-btn{appearance:none;border:1px solid var(--ds-border-hi);background:var(--ds-sunken);color:var(--ds-text);border-radius:8px;padding:6px 12px;font:500 12.5px/1.2 var(--ds-font);cursor:pointer;white-space:nowrap;transition:.12s ease}
.ds-btn:hover,.ds-btn.is-open{border-color:rgba(255,255,255,.32);background:var(--ds-elev)}
.ds-btn-primary{background:var(--ds-accent);color:var(--ds-accent-fg);border-color:var(--ds-accent);font-weight:600}
.ds-btn-primary:hover{filter:brightness(1.07);background:var(--ds-accent)}
.ds-btn-soft-accent{background:rgba(245,158,11,.14);border-color:rgba(245,158,11,.42);color:#fde68a;font-weight:600}
.ds-btn-blue{background:rgba(56,189,248,.16);border-color:rgba(56,189,248,.5);color:#bae6fd}
.ds-btn-danger{background:rgba(248,113,113,.16);border-color:rgba(248,113,113,.45);color:#fecaca}
.ds-alert-err{padding:9px 11px;border-radius:9px;background:rgba(248,113,113,.12);border:1px solid rgba(248,113,113,.35);color:#fecaca;font:12.5px/1.4 var(--ds-font)}

/* ── Check & Code Cards ── */
.ds-card{background:var(--ds-sunken);border:1px solid var(--ds-border);border-radius:12px;padding:12px;display:flex;flex-direction:column;gap:9px}
.ds-card-ok{border-color:rgba(34,197,94,.32)}
.ds-card-err{border-color:rgba(248,113,113,.42)}
.ds-claim-list{display:flex;flex-direction:column;gap:5px}
.ds-claim-row{display:flex;align-items:center;gap:8px;width:100%;text-align:left;padding:7px 9px;border-radius:8px;border:1px solid var(--ds-border);background:var(--ds-panel);color:var(--ds-text);font:12.5px/1.35 var(--ds-font);cursor:pointer}
.ds-claim-row:hover{border-color:var(--ds-border-hi)}
.ds-claim-row.is-refuted{border-color:rgba(248,113,113,.45);background:rgba(248,113,113,.08)}
.ds-claim-msg{flex:1;min-width:0}
.ds-dot-ok{width:8px;height:8px;border-radius:999px;background:var(--ds-ok);flex-shrink:0}
.ds-dot-err{width:8px;height:8px;border-radius:999px;background:var(--ds-err);flex-shrink:0}
.ds-step-strip{display:flex;flex-direction:column;gap:4px;max-height:200px;overflow-y:auto}
.ds-step-chip{display:flex;align-items:center;gap:9px;text-align:left;padding:7px 9px;border-radius:8px;border:1px solid var(--ds-border);background:var(--ds-panel);color:var(--ds-text);font:12.5px/1.25 var(--ds-font);cursor:pointer}
.ds-step-chip.is-cur{border-color:var(--ds-accent);background:rgba(245,158,11,.13)}
.ds-step-num{font:600 11.5px/1 var(--ds-mono);color:var(--ds-muted);min-width:16px}
.ds-step-txt{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}

/* ── Design Loops (Calm 2x2 Picker + Before/After Review Card) ── */
.ds-loop-grid{display:grid;grid-template-columns:1fr 1fr;gap:7px}
.ds-loop-tile{appearance:none;display:flex;flex-direction:column;align-items:flex-start;gap:2px;min-height:52px;padding:9px 10px;border-radius:9px;border:1px solid var(--ds-border-hi);background:var(--ds-panel);color:var(--ds-text);cursor:pointer;text-align:left;transition:.12s ease}
.ds-loop-tile:hover{border-color:var(--ds-accent);background:rgba(245,158,11,.09)}
.ds-loop-name{font:600 12.5px/1.2 var(--ds-font);color:var(--ds-text)}
.ds-loop-desc{font:400 11.5px/1.3 var(--ds-font);color:#b6beca}
.ds-loop-in{width:100%;padding:7px 10px;font-size:12.5px}
.ds-loop-busy{border-color:rgba(56,189,248,.45);background:rgba(56,189,248,.07)}
.ds-loop-delta{font:700 12px/1 var(--ds-mono);color:var(--ds-muted)}
.ds-loop-delta.is-up{color:#86efac}
.ds-axis-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:6px}
.ds-axis-cell{display:flex;flex-direction:column;gap:2px;padding:7px 8px;border-radius:8px;background:var(--ds-panel);border:1px solid var(--ds-border)}
.ds-axis-k{font:500 11px/1.1 var(--ds-font);color:#b6beca}
.ds-axis-v{font:700 14px/1.1 var(--ds-mono);color:var(--ds-text)}
.ds-turn-list{display:flex;flex-direction:column;gap:4px}
.ds-turn-row{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:6px 8px;border-radius:7px;background:var(--ds-panel);border:1px solid var(--ds-border);font:12px/1.3 var(--ds-font)}
.ds-dial-box{display:flex;flex-direction:column;gap:6px;padding:8px 9px;border-radius:9px;background:var(--ds-panel);border:1px solid var(--ds-border)}
.ds-dial-row{display:flex;align-items:center;justify-content:space-between;gap:8px}
.ds-dial-seg{display:inline-flex;gap:3px;padding:2px;border-radius:7px;background:var(--ds-sunken);border:1px solid var(--ds-border)}
.ds-dial-btn{appearance:none;border:none;background:transparent;color:var(--ds-muted);font:500 11.5px/1 var(--ds-font);padding:5px 8px;border-radius:5px;cursor:pointer}
.ds-dial-btn.is-on{background:rgba(245,158,11,.18);color:#fde68a;font-weight:600}
.ds-guard-strip{display:flex;flex-wrap:wrap;align-items:center;gap:6px;padding:6px 8px;border-radius:7px;background:rgba(34,197,94,.08);border:1px solid rgba(34,197,94,.22);font:11.5px/1.2 var(--ds-font);color:#bbf7d0}
.ds-finding-row{display:flex;align-items:flex-start;gap:7px;padding:6px 8px;border-radius:7px;background:var(--ds-panel);border:1px solid var(--ds-border);font:12px/1.35 var(--ds-font)}
.ds-finding-row.is-tradeoff{border-color:rgba(245,158,11,.35);background:rgba(245,158,11,.06)}
.ds-lens-tag{flex-shrink:0;font:600 10.5px/1.1 var(--ds-font);padding:3px 6px;border-radius:5px;background:rgba(56,189,248,.14);color:#bae6fd}

.ds-code-editor{flex:1;min-height:0;width:100%;resize:none;background:var(--ds-sunken);color:#e5e7eb;border:1px solid var(--ds-border-hi);border-radius:10px;padding:12px;font:12.5px/1.5 var(--ds-mono);outline:none;tab-size:2}
.ds-code-editor:focus{border-color:var(--ds-accent)}
.ds-splice-card{background:rgba(56,189,248,.07);border:1px solid rgba(56,189,248,.28);border-radius:10px;padding:10px;display:flex;flex-direction:column;gap:7px;flex-shrink:0}
.ds-splice-editor{width:100%;resize:vertical;background:var(--ds-sunken);color:#bae6fd;border:1px solid var(--ds-border-hi);border-radius:8px;padding:8px;font:12px/1.4 var(--ds-mono);outline:none}
.ds-state-drawer{display:flex;flex-direction:column;gap:7px;flex-shrink:0}
.ds-inspect-pre{margin:0;padding:10px;border-radius:9px;background:var(--ds-sunken);border:1px solid var(--ds-border);font:12px/1.45 var(--ds-mono);white-space:pre-wrap;word-break:break-word;max-height:170px;overflow:auto;color:#cbd5e1}

/* ── Quiet Stage Header + Single Contextual Strip + Dominant Canvas ── */
.ds-canvas-bar{display:flex;align-items:center;justify-content:space-between;gap:10px;height:46px;padding:0 18px;background:transparent;border-bottom:1px solid var(--ds-border);flex-shrink:0}
.ds-side-bar{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 18px;background:rgba(139,92,246,.14);border-bottom:1px solid rgba(167,139,250,.35);flex-shrink:0}
.ds-side-title{font:600 13px/1.2 var(--ds-font);color:#ede9fe}
.ds-sel-bar{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 18px;background:rgba(56,189,248,.1);border-bottom:1px solid rgba(56,189,248,.3);flex-shrink:0}
.ds-sel-label{font:600 13px/1.2 var(--ds-font);color:#bae6fd}
.ds-replay-bar{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 18px;background:rgba(245,158,11,.13);border-bottom:1px solid rgba(245,158,11,.38);color:#fde68a;font:600 13px/1.2 var(--ds-font);flex-shrink:0}

.ds-stage-wrap{flex:1;min-height:0;overflow:auto;padding:28px;display:flex;justify-content:center;align-items:flex-start;background:#08090c}
.design-canvas{width:100%;max-width:920px;min-height:460px;border-radius:16px;padding:24px;background:var(--s-base,#141418);color:var(--i-text,#f5f5f7);border:1px solid var(--l-normal,rgba(255,255,255,.12));box-shadow:0 24px 64px rgba(0,0,0,.45);transition:max-width .2s ease,background-color .25s ease,color .25s ease}
.design-canvas.ds-vp-tablet{max-width:680px}
.design-canvas.ds-vp-mobile{max-width:390px}
.design-canvas.is-inspecting [data-design-path]{cursor:crosshair}
.design-canvas.is-inspecting [data-design-path]:hover{outline:2px dashed rgba(56,189,248,.85);outline-offset:2px}
.design-canvas .ds-selected-node{outline:2px solid #38bdf8!important;outline-offset:3px;box-shadow:0 0 0 4px rgba(56,189,248,.16)}

/* ── Scoped Enchant Canvas Components (Themed by Live OKLCH Variables!) ── */
.design-canvas .app-root{display:flex;flex-direction:column;gap:16px}
.design-canvas .app-head{display:flex;align-items:flex-start;justify-content:space-between;gap:12px;flex-wrap:wrap}
.design-canvas .app-title{font-size:22px;font-weight:800;letter-spacing:-0.02em;color:var(--i-text)}
.design-canvas .app-sub{font-size:13px;color:var(--i-text-2);margin-top:2px}
.design-canvas .app-kpis{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}
.design-canvas .app-kpi{background:var(--s-raised);border:1px solid var(--l-subtle);border-radius:12px;padding:12px 14px}
.design-canvas .app-kpi-lbl{font-size:11px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:var(--i-text-3)}
.design-canvas .app-kpi-val{font-size:24px;font-weight:800;letter-spacing:-0.02em;margin-top:4px;color:var(--i-text)}
.design-canvas .app-grid-2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}
.design-canvas .app-grid-3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px}
.design-canvas .app-card{background:var(--s-raised);border:1px solid var(--l-subtle);border-radius:12px;padding:14px 16px;display:flex;flex-direction:column;gap:10px}
.design-canvas .app-card-title{font-size:13.5px;font-weight:700;color:var(--i-text)}
.design-canvas .app-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.design-canvas .app-between{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}
.design-canvas .app-stack{display:flex;flex-direction:column;gap:8px}
.design-canvas .app-btn{appearance:none;border-radius:8px;padding:7px 12px;font:600 12.5px/1.2 var(--ds-font);cursor:pointer;border:1px solid var(--l-normal);background:var(--s-sunken);color:var(--i-text);transition:.12s ease}
.design-canvas .app-btn:hover{transform:translateY(-1px)}
.design-canvas .app-btn-solid{background:var(--p-accent-solid-bg);color:var(--p-accent-solid-fg);border-color:var(--p-accent-solid-bg)}
.design-canvas .app-btn-soft{background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg);border-color:transparent}
.design-canvas .app-btn-danger{background:var(--p-danger-soft-bg);color:var(--p-danger-soft-fg);border-color:transparent}
.design-canvas .app-pill{appearance:none;border-radius:999px;padding:4px 10px;font:600 11.5px/1.2 var(--ds-font);cursor:pointer;border:1px solid var(--l-subtle);background:var(--s-sunken);color:var(--i-text-2)}
.design-canvas .app-pill-active{background:var(--p-accent-solid-bg);color:var(--p-accent-solid-fg);border-color:var(--p-accent-solid-bg)}
.design-canvas .app-badge{display:inline-flex;align-items:center;padding:3px 8px;border-radius:999px;font:600 11px/1.2 var(--ds-mono);background:var(--s-sunken);color:var(--i-text-2);border:1px solid var(--l-subtle)}
.design-canvas .app-badge-ok{background:var(--p-success-soft-bg);color:var(--p-success-soft-fg);border-color:transparent}
.design-canvas .app-badge-warn{background:var(--p-warning-soft-bg);color:var(--p-warning-soft-fg);border-color:transparent}
.design-canvas .app-badge-err{background:var(--p-danger-soft-bg);color:var(--p-danger-soft-fg);border-color:transparent}
.design-canvas .app-input{flex:1;min-width:120px;padding:7px 10px;border-radius:8px;border:1px solid var(--l-normal);background:var(--s-field,var(--s-sunken));color:var(--i-text);font:13px/1.3 var(--ds-font);outline:none}
.design-canvas .app-input:focus{border-color:var(--p-accent-solid-bg)}
.design-canvas .app-bar{height:9px;border-radius:999px;background:var(--s-sunken);overflow:hidden;border:1px solid var(--l-subtle)}
.design-canvas .app-bar-fill{height:100%;border-radius:999px;background:var(--p-accent-solid-bg);transition:width .2s ease}
.design-canvas .app-list-item{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 11px;border-radius:9px;background:var(--s-sunken);border:1px solid var(--l-subtle)}
.design-canvas .app-muted{font-size:12px;color:var(--i-text-3)}
.design-canvas .app-mono{font-family:var(--ds-mono)}
.design-canvas .app-pad{appearance:none;height:36px;border-radius:8px;border:1px solid var(--l-normal);background:var(--s-sunken);color:var(--i-text-3);font:700 11px/1 var(--ds-mono);cursor:pointer}
.design-canvas .app-pad-on{background:var(--p-accent-solid-bg);color:var(--p-accent-solid-fg);border-color:var(--p-accent-solid-bg);box-shadow:0 0 14px color-mix(in oklch,var(--p-accent-solid-bg) 45%,transparent)}

@media(max-width:960px){
  .ds-topbar{grid-template-columns:auto 1fr auto;height:auto;min-height:48px;padding:6px 10px;gap:8px;overflow-x:auto}
  .ds-workspace{grid-template-columns:1fr;overflow:auto}
  .ds-canvas-bar{height:auto;padding:8px 12px;flex-wrap:wrap}
  .ds-stage-wrap{padding:14px}
  .design-canvas .app-grid-3,.design-canvas .app-grid-2,.design-canvas .app-kpis{grid-template-columns:1fr}
}
@media(max-width:640px){
  .ds-brand{display:none}
}
")

(def ^:private BRIDGE-JS
  "
(function () {
  'use strict';

  const AUTH_ENDPOINT  = 'https://auth.openai.com/api/accounts/authorize';
  const TOKEN_ENDPOINT = 'https://auth.openai.com/api/accounts/oauth/token';
  const RESPONSES_URL  = 'https://api.openai.com/v1/responses';
  const MODELS_URL     = 'https://api.openai.com/v1/models';
  const RESOURCE_URI   = 'https://api.openai.com/v1';
  const PLAN_SCOPES    = 'openid profile email offline_access resource.invoke chatgpt.tokens.use.direct';

  const KEY_OAUTH      = 'enchant_design_oauth_v1';
  const KEY_PENDING    = 'enchant_design_pending_v1';
  const KEY_TOKEN      = 'enchant_design_token_v1';
  const KEY_CLIENT_ID  = 'enchant_design_client_id_v1';
  const KEY_HOST_ID    = 'enchant_design_host_id_v1';
  const KEY_MODELS     = 'enchant_design_models_v1';
  const KEY_MODEL_SEL  = 'enchant_design_selected_model_v1';
  const KEY_ORIGIN     = 'enchant_design_return_origin_v1';
  const DYNAMIC_CLIENT = 'dynamic_agent_client';

  function isLoopbackHost() {
    return location.hostname === '127.0.0.1' || location.hostname === 'localhost' || location.hostname === '[::1]';
  }

  function getOrCreateHostId() {
    let hid = localStorage.getItem(KEY_HOST_ID);
    if (!hid) {
      hid = 'urn:uuid:' + (crypto.randomUUID ? crypto.randomUUID() : randomString(16));
      localStorage.setItem(KEY_HOST_ID, hid);
    }
    return hid;
  }

  let serverAvailable = false;
  let serverConnected = false;
  let serverLabel = null;
  let serverClientId = null;
  let lastReqId = null;
  let lastAuthCmdId = null;
  let lastExportCmdId = null;
  let lastModelsCmdId = null;
  let lastAgentCmdId = null;
  let lastLoopCmdId = null;
  let lastCraftCmdId = null;
  let pollTimer = null;
  let agentPollTimer = null;
  const agentCache = new Map();
  let dispatchFn = null;

  function isTextModelId(id) {
    const s = String(id || '').toLowerCase();
    return s && !/(embedding|whisper|tts|transcribe|moderation|dall-e|gpt-image|sora|realtime|audio|babbage|davinci)/.test(s);
  }

  function modelRank(id) {
    const s = String(id || '').toLowerCase();
    if (s.startsWith('gpt-6.3')) return 0;
    if (s.startsWith('gpt-6.2')) return 1;
    if (s.startsWith('gpt-6.1')) return 2;
    if (s.startsWith('gpt-6')) return 3;
    if (s.startsWith('gpt-5')) return 4;
    if (s.startsWith('o4')) return 5;
    if (s.startsWith('o3')) return 6;
    if (s.startsWith('gpt-4')) return 7;
    return 8;
  }

  function pushModels(items) {
    if (!dispatchFn || !Array.isArray(items) || items.length === 0) return;
    const savedSel = localStorage.getItem(KEY_MODEL_SEL) || '';
    const encoded = items.map(it => {
      if (typeof it === 'string') return it + '\\x1e' + it;
      return (it.id || '') + '\\x1e' + (it.label || it.id || '');
    }).filter(Boolean);
    dispatchFn('models-loaded', [savedSel, ...encoded].join('\\x1f'));
  }

  function loadCachedModels() {
    try {
      const cached = JSON.parse(localStorage.getItem(KEY_MODELS) || 'null');
      if (Array.isArray(cached) && cached.length > 0) pushModels(cached);
    } catch (_) {}
  }

  async function refreshModels(forceToast) {
    try {
      let items = null;
      if (serverAvailable && serverConnected) {
        const r = await fetch('/api/models', { headers: { Accept: 'application/json' } });
        if (r.ok) {
          const j = await r.json();
          if (Array.isArray(j.models) && j.models.length > 0) items = j.models;
        }
      } else {
        const tok = await getFreshBrowserToken();
        if (tok) {
          const r = await fetch(MODELS_URL, {
            headers: { 'Authorization': 'Bearer ' + tok.token, 'Accept': 'application/json' }
          });
          if (r.ok) {
            const j = await r.json();
            const rows = Array.isArray(j.models) ? j.models : (Array.isArray(j.data) ? j.data : []);
            const hasVis = rows.some(x => x && typeof x.visibility === 'string');
            items = rows
              .filter(x => {
                const id = x && (x.slug || x.id);
                return id && isTextModelId(id) && x.supported_in_api !== false && (!hasVis || !x.visibility || x.visibility === 'list');
              })
              .sort((a, b) => {
                const aid = a.slug || a.id, bid = b.slug || b.id;
                const ap = typeof a.priority === 'number' ? a.priority : (100 + modelRank(aid));
                const bp = typeof b.priority === 'number' ? b.priority : (100 + modelRank(bid));
                return (ap - bp) || ((b.created || 0) - (a.created || 0)) || aid.localeCompare(bid);
              })
              .map(x => ({ id: x.slug || x.id, label: x.display_name || x.slug || x.id }));
          }
        }
      }
      if (items && items.length > 0) {
        localStorage.setItem(KEY_MODELS, JSON.stringify(items));
        pushModels(items);
        if (forceToast) pushAuth(null, 'Loaded ' + items.length + ' available models from OpenAI.');
      }
    } catch (_) {}
  }

  function stopAuthPolling() {
    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  }

  function startAuthPolling() {
    stopAuthPolling();
    let ticks = 0;
    pollTimer = setInterval(async () => {
      ticks++;
      if (ticks > 120) { stopAuthPolling(); return; }
      await probeServer();
      if (serverConnected) {
        stopAuthPolling();
        pushAuth(null, 'Signed in with ChatGPT — ready to design.');
        refreshModels(false);
      }
    }, 1200);
  }

  function b64url(bytes) {
    let bin = '';
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    return btoa(bin).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
  }

  function randomString(nBytes) {
    const arr = new Uint8Array(nBytes);
    crypto.getRandomValues(arr);
    return b64url(arr);
  }

  async function pkceChallenge(verifier) {
    if (!crypto.subtle) throw new Error('Browser sign-in requires HTTPS or localhost');
    const data = new TextEncoder().encode(verifier);
    const hash = await crypto.subtle.digest('SHA-256', data);
    return b64url(new Uint8Array(hash));
  }

  function decodeJwtPayload(jwt) {
    try {
      const part = String(jwt || '').split('.')[1];
      if (!part) return null;
      const padded = part.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((part.length + 3) % 4);
      return JSON.parse(atob(padded));
    } catch (_) { return null; }
  }

  function loadOAuth() {
    try { return JSON.parse(localStorage.getItem(KEY_OAUTH) || 'null'); } catch (_) { return null; }
  }

  function saveOAuth(obj) {
    if (!obj) localStorage.removeItem(KEY_OAUTH);
    else localStorage.setItem(KEY_OAUTH, JSON.stringify(obj));
  }

  function currentAuthSnapshot(errMsg, toastMsg) {
    const manualTok = sessionStorage.getItem(KEY_TOKEN);
    const oauth = loadOAuth();
    const savedCid = localStorage.getItem(KEY_CLIENT_ID) || serverClientId || '';
    if (serverAvailable && serverConnected) {
      return { mode: 'server', connected: true, server: true, label: serverLabel || 'ChatGPT', client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    if (oauth && oauth.access_token) {
      return { mode: 'browser-oauth', connected: true, server: serverAvailable, label: oauth.email || 'ChatGPT', client_id: oauth.client_id || savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    if (manualTok) {
      return { mode: 'token', connected: true, server: serverAvailable, label: 'API Key', client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    return { mode: serverAvailable ? 'server' : 'offline', connected: false, server: serverAvailable, label: null, client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
  }

  function pushAuth(errMsg, toastMsg) {
    if (!dispatchFn) return;
    const s = currentAuthSnapshot(errMsg, toastMsg);
    const payload = [
      s.mode || 'offline',
      s.connected ? '1' : '0',
      s.server ? '1' : '0',
      s.label || '',
      s.client_id || '',
      s.error || '',
      s.toast || ''
    ].join('\\x1f');
    dispatchFn('auth-state', payload);
  }

  async function probeServer() {
    if (location.protocol === 'file:') return;
    try {
      const r = await fetch('/api/auth/status', { headers: { Accept: 'application/json' } });
      if (r.ok) {
        const j = await r.json();
        serverAvailable = true;
        serverConnected = !!j.connected;
        serverLabel = j.label || null;
        serverClientId = j.client_id || null;
      }
    } catch (_) { serverAvailable = false; }
  }

  async function handleReturnFromAuth() {
    const params = new URLSearchParams(location.search);
    const authFlag = params.get('auth');
    if (authFlag) {
      history.replaceState(null, '', location.pathname);
      if (authFlag === 'connected') {
        pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      } else if (authFlag === 'declined') {
        pushAuth(null, 'Sign-in cancelled — you can keep designing in preview mode.');
      } else {
        pushAuth('Could not finish signing in with ChatGPT. Please try again.', null);
      }
      return true;
    }

    const code = params.get('code');
    const state = params.get('state');
    const err = params.get('error');
    if (!code && !err) return false;
    const rawPending = sessionStorage.getItem(KEY_PENDING);
    if (!rawPending) return false;
    sessionStorage.removeItem(KEY_PENDING);
    history.replaceState(null, '', location.pathname);
    if (err) {
      pushAuth(null, 'Sign-in cancelled — you can keep designing in preview mode.');
      return true;
    }
    const pend = JSON.parse(rawPending);
    if (pend.state !== state) {
      pushAuth('Sign-in session expired — please try again.', null);
      return true;
    }
    try {
      const issuedCid = params.get('client_id') || pend.client_id;
      const body = new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: issuedCid,
        code: code,
        code_verifier: pend.verifier,
        redirect_uri: pend.redirect_uri,
        resource: RESOURCE_URI
      });
      const resp = await fetch(TOKEN_ENDPOINT, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: body.toString()
      });
      const data = await resp.json();
      if (!resp.ok || !data.access_token) {
        pushAuth('Could not finish signing in (' + (data.error_description || data.error || resp.status) + ').', null);
        return true;
      }
      const claims = decodeJwtPayload(data.id_token);
      const audCid = claims && (Array.isArray(claims.aud) ? claims.aud[0] : claims.aud);
      const permCid = [data.client_id, issuedCid, audCid].find(c => c && c !== DYNAMIC_CLIENT) || issuedCid;
      if (permCid && permCid !== DYNAMIC_CLIENT) localStorage.setItem(KEY_CLIENT_ID, permCid);
      saveOAuth({
        client_id: permCid,
        access_token: data.access_token,
        refresh_token: data.refresh_token || null,
        expires_at: Date.now() + ((data.expires_in || 3600) * 1000),
        scope: data.scope || PLAN_SCOPES,
        email: claims && (claims.email || claims.name) || 'ChatGPT'
      });
      pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      return true;
    } catch (e) {
      pushAuth('Could not complete sign-in: ' + String(e), null);
      return true;
    }
  }

  async function getFreshBrowserToken() {
    const manualTok = sessionStorage.getItem(KEY_TOKEN);
    const oauth = loadOAuth();
    if (oauth && oauth.access_token) {
      if (oauth.expires_at && Date.now() > (oauth.expires_at - 60000) && oauth.refresh_token) {
        const body = new URLSearchParams({
          grant_type: 'refresh_token',
          client_id: oauth.client_id,
          refresh_token: oauth.refresh_token
        });
        const resp = await fetch(TOKEN_ENDPOINT, {
          method: 'POST',
          headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
          body: body.toString()
        });
        const data = await resp.json();
        if (resp.ok && data.access_token) {
          oauth.access_token = data.access_token;
          if (data.refresh_token) oauth.refresh_token = data.refresh_token;
          oauth.expires_at = Date.now() + ((data.expires_in || 3600) * 1000);
          saveOAuth(oauth);
        }
      }
      return { token: oauth.access_token, via: 'ChatGPT' };
    }
    if (manualTok) return { token: manualTok, via: 'OpenAI' };
    return null;
  }

  async function startOAuthFlow() {
    localStorage.setItem(KEY_ORIGIN, location.origin);
    if (serverAvailable) {
      if (isLoopbackHost()) {
        location.href = '/oauth/chatgpt/start?return_to=' + encodeURIComponent(location.origin);
        return;
      }
      // Accessed from tailnet / another origin: tell the server our real origin so
      // when 127.0.0.1 callback fires it bounces right back to this tailnet host,
      // AND poll /api/auth/status + offer instant callback-URL paste for remote devices.
      try {
        const r = await fetch('/api/auth/begin', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ return_origin: location.origin })
        });
        const j = await r.json();
        if (!r.ok || !j.url) {
          pushAuth('Could not start Sign in with ChatGPT: ' + (j.error || r.status));
          return;
        }
        window.open(j.url, '_blank', 'noopener');
        startAuthPolling();
        if (dispatchFn) dispatchFn('oauth-awaiting', '1');
      } catch (e) {
        pushAuth('Could not start sign-in: ' + String(e));
      }
      return;
    }
    if (!isLoopbackHost()) {
      pushAuth('Zero-setup Sign in with ChatGPT requires running on 127.0.0.1/localhost or via the Enchant server.');
      return;
    }
    try {
      const savedCid = localStorage.getItem(KEY_CLIENT_ID);
      const cid = (savedCid && savedCid !== DYNAMIC_CLIENT) ? savedCid : DYNAMIC_CLIENT;
      const verifier = randomString(32);
      const challenge = await pkceChallenge(verifier);
      const state = randomString(24);
      const redirectUri = location.origin + location.pathname;
      sessionStorage.setItem(KEY_PENDING, JSON.stringify({ client_id: cid, verifier, state, redirect_uri: redirectUri }));
      const params = {
        client_id: cid,
        redirect_uri: redirectUri,
        response_type: 'code',
        scope: PLAN_SCOPES,
        resource: RESOURCE_URI,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        state: state,
        ext_agent_host_id: getOrCreateHostId()
      };
      if (cid === DYNAMIC_CLIENT) params.agent_name_hint = 'Enchant Design';
      location.href = AUTH_ENDPOINT + '?' + new URLSearchParams(params).toString();
    } catch (e) {
      pushAuth(String(e));
    }
  }

  async function completeRemoteCallback(callbackUrl) {
    const raw = String(callbackUrl || '').trim();
    if (!raw) {
      pushAuth('Paste the full 127.0.0.1 redirect URL from your browser address bar.');
      return;
    }
    try {
      const r = await fetch('/api/auth/complete', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ callback_url: raw })
      });
      const j = await r.json();
      if (!r.ok || !j.ok) {
        pushAuth(j.error || 'Could not complete sign-in. Please try again.');
        return;
      }
      stopAuthPolling();
      serverConnected = true;
      serverLabel = j.label || 'ChatGPT';
      pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      refreshModels(false);
    } catch (e) {
      pushAuth('Sign-in failed: ' + String(e));
    }
  }

  async function runGenerate(model, req) {
    const userMsg = req.current_code
      ? ('Current Enchant UI source:\\n' + req.current_code + '\\n\\nUser request: ' + req.prompt + '\\nReturn the complete updated Enchant UI map `{...}`.')
      : ('User request: ' + req.prompt + '\\nReturn the complete Enchant UI map `{...}`.');

    try {
      if (serverAvailable && serverConnected) {
        const r = await fetch('/api/generate', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            model: req.model || model.model || 'gpt-6.2-sol',
            instructions: model.system_prompt,
            prompt: userMsg
          })
        });
        const j = await r.json();
        if (!r.ok || j.error) {
          dispatchFn('llm-error', typeof j.error === 'string' ? j.error : JSON.stringify(j.error || r.status));
          return;
        }
        dispatchFn('llm-done', [req.prompt, req.model || 'gpt-6.2-sol', 'ChatGPT', j.text || ''].join('\\x1f'));
        return;
      }

      const tok = await getFreshBrowserToken();
      if (!tok) {
        dispatchFn('llm-error', 'Sign in with ChatGPT to generate with live models.');
        return;
      }

      const resp = await fetch(RESPONSES_URL, {
        method: 'POST',
        headers: {
          'Authorization': 'Bearer ' + tok.token,
          'Content-Type': 'application/json',
          'Accept': 'text/event-stream'
        },
        body: JSON.stringify({
          model: req.model || model.model || 'gpt-6.2-sol',
          instructions: model.system_prompt,
          input: [{ role: 'user', content: userMsg }],
          stream: true,
          store: false
        })
      });

      if (!resp.ok) {
        const errText = await resp.text();
        dispatchFn('llm-error', 'OpenAI ' + resp.status + ': ' + errText.slice(0, 220));
        return;
      }

      const reader = resp.body.getReader();
      const dec = new TextDecoder();
      let buf = '';
      let acc = '';
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
        const lines = buf.split('\\n');
        buf = lines.pop() || '';
        for (const rawLine of lines) {
          const line = rawLine.trim();
          if (!line.startsWith('data:')) continue;
          const payload = line.slice(5).trim();
          if (!payload || payload === '[DONE]') continue;
          try {
            const ev = JSON.parse(payload);
            if (ev.type === 'response.output_text.delta' && ev.delta) {
              acc += ev.delta;
              dispatchFn('llm-delta', acc);
            } else if ((ev.type === 'response.failed' || ev.type === 'error') && ev.error) {
              dispatchFn('llm-error', JSON.stringify(ev.error));
              return;
            }
          } catch (_) {}
        }
      }
      dispatchFn('llm-done', [req.prompt, req.model || 'gpt-6.2-sol', tok.via, acc].join('\\x1f'));
    } catch (e) {
      dispatchFn('llm-error', String(e));
    }
  }

  function handleExport(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastExportCmdId) return;
    lastExportCmdId = cmd.id;
    if (cmd.op === 'copy' && navigator.clipboard) {
      navigator.clipboard.writeText(cmd.code || '').catch(() => {});
    } else if (cmd.op === 'download') {
      const slug = String(cmd.title || 'enchant_app').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const fileContent = ';; Built with Enchant Design\\n(ns ' + slug + ')\\n\\n(def app\\n' + (cmd.code || '{}') + ')\\n';
      const blob = new Blob([fileContent], { type: 'text/plain;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.ec';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } else if (cmd.op === 'download-html') {
      const slug = String(cmd.title || 'scenario_certificate').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const blob = new Blob([cmd.code || ''], { type: 'text/html;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.html';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } else if (cmd.op === 'download-org') {
      const slug = String(cmd.title || 'design_loop').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const blob = new Blob([cmd.code || ''], { type: 'text/plain;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.ec.org';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    }
  }

  function sanitizeField(v) {
    return String(v == null ? '' : v).replace(/[\\x1d\\x1e\\x1f]/g, ' ');
  }

  async function fetchAgentsOnce() {
    if (!serverAvailable || !dispatchFn) return;
    try {
      const r = await fetch('/api/agents', { headers: { Accept: 'application/json' } });
      if (!r.ok) return;
      const j = await r.json();
      const runs = Array.isArray(j.runs) ? j.runs : [];
      for (const run of runs) {
        if (run && run.id) agentCache.set(run.id, run);
      }
      const roles = (j.choreography && Array.isArray(j.choreography.roles)) ? j.choreography.roles.join(',') : '';
      const hdr = [String(j.active || 0), roles].join('\\x1f');
      const rows = runs.map(run => [
        sanitizeField(run.id),
        sanitizeField(run.role),
        sanitizeField(run.title),
        sanitizeField(run.status),
        sanitizeField(run.compiled_title),
        sanitizeField(run.verdict),
        String(run.proven || 0),
        String(run.refuted || 0),
        String(run.steps || 0),
        String(run.elapsed_ms || 0),
        String(run.turn || 1),
        run.merged ? '1' : '0',
        sanitizeField(run.harness_doc),
        sanitizeField(run.error),
        sanitizeField(run.target_tag),
        sanitizeField(run.target_line),
        sanitizeField(run.partial)
      ].join('\\x1f')).join('\\x1e');
      dispatchFn('agents-sync', hdr + '\\x1d' + rows);
      if ((j.active || 0) === 0 && agentPollTimer) {
        clearInterval(agentPollTimer);
        agentPollTimer = null;
      }
    } catch (_) {}
  }

  function ensureAgentPolling(shouldPoll) {
    if (shouldPoll && !agentPollTimer && serverAvailable) {
      fetchAgentsOnce();
      agentPollTimer = setInterval(fetchAgentsOnce, 750);
    } else if (!shouldPoll && agentPollTimer) {
      clearInterval(agentPollTimer);
      agentPollTimer = null;
    }
  }

  async function handleAgentCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastAgentCmdId) return;
    lastAgentCmdId = cmd.id;
    if (!serverAvailable) {
      if (dispatchFn) dispatchFn('llm-error', 'Parallel agent coordinator requires the Enchant Design server.');
      return;
    }
    try {
      if (cmd.op === 'refresh') {
        await fetchAgentsOnce();
      } else if (cmd.op === 'spawn') {
        await fetch('/api/agents/spawn', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            preset: cmd.preset || 'variants',
            prompt: cmd.prompt || '',
            current_code: cmd['current-code'] || cmd.current_code || '',
            model: cmd.model || 'gpt-6.2-sol',
            base_rev: cmd['base-rev'] || cmd.base_rev || 1,
            target: cmd.target || null
          })
        });
        ensureAgentPolling(true);
        await fetchAgentsOnce();
      } else if (cmd.op === 'steer') {
        await fetch('/api/agents/steer', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: cmd['run-id'] || cmd.run_id, note: cmd.note || '' })
        });
        ensureAgentPolling(true);
        await fetchAgentsOnce();
      } else if (cmd.op === 'cancel') {
        await fetch('/api/agents/cancel', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: cmd['run-id'] || cmd.run_id })
        });
        await fetchAgentsOnce();
      } else if (cmd.op === 'clear') {
        agentCache.clear();
        await fetch('/api/agents/clear', { method: 'POST' });
        await fetchAgentsOnce();
      } else if (cmd.op === 'preview') {
        const rid = cmd['run-id'] || cmd.run_id;
        let run = agentCache.get(rid);
        if (!run || !run.source) { await fetchAgentsOnce(); run = agentCache.get(rid); }
        if (run && run.source && dispatchFn) {
          const payload = [run.id, run.role || 'Agent', run.verdict || '', run.source].join('\\x1f');
          setTimeout(() => { if (dispatchFn) dispatchFn('agent-preview-ready', payload); }, 0);
        }
      } else if (cmd.op === 'merge') {
        const rid = cmd['run-id'] || cmd.run_id;
        const r = await fetch('/api/agents/merge', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: rid, current_rev: cmd['current-rev'] || cmd.current_rev || 1 })
        });
        if (r.ok) {
          const j = await r.json();
          if (j.source && dispatchFn) {
            dispatchFn('agent-merge-ready', [j.role || 'Agent', j.source].join('\\x1f'));
          }
          await fetchAgentsOnce();
        }
      }
    } catch (_) {}
  }

  async function handleAuthCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastAuthCmdId) return;
    lastAuthCmdId = cmd.id;
    if (cmd.op === 'oauth-start') {
      await startOAuthFlow();
    } else if (cmd.op === 'oauth-complete') {
      await completeRemoteCallback(cmd['callback-url'] || cmd.callback_url);
    } else if (cmd.op === 'set-token') {
      const t = String(cmd.token || '').trim();
      if (t) sessionStorage.setItem(KEY_TOKEN, t);
      else sessionStorage.removeItem(KEY_TOKEN);
      pushAuth(null, null);
      if (t) refreshModels(false);
    } else if (cmd.op === 'disconnect') {
      stopAuthPolling();
      saveOAuth(null);
      sessionStorage.removeItem(KEY_TOKEN);
      localStorage.removeItem(KEY_MODELS);
      if (serverAvailable) {
        try { await fetch('/api/auth/disconnect', { method: 'POST' }); serverConnected = false; } catch (_) {}
      }
      pushAuth(null, null);
    }
  }

  function handleModelsCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastModelsCmdId) return;
    lastModelsCmdId = cmd.id;
    if (cmd.op === 'save-model' && cmd.model) {
      localStorage.setItem(KEY_MODEL_SEL, String(cmd.model));
    } else if (cmd.op === 'refresh') {
      refreshModels(true);
    }
  }

  async function handleCraftCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastCraftCmdId) return;
    lastCraftCmdId = cmd.id;
    if (!serverAvailable) return;
    try {
      await fetch('/api/craft/event', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          id: String(cmd.id),
          kind: cmd.kind || 'taste.saved',
          taste_kind: cmd['taste-kind'] || cmd.taste_kind || 'prefer',
          rule: cmd.rule || '',
          tag: cmd.tag || 'element',
          line: cmd.line || 1,
          snippet: cmd.snippet || '',
          check_id: cmd['check-id'] || cmd.check_id || '',
          label: cmd.label || ''
        })
      });
    } catch (_) {}
  }

  async function handleLoopCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastLoopCmdId) return;
    lastLoopCmdId = cmd.id;
    if (!serverAvailable) {
      if (dispatchFn) dispatchFn('loop-error', 'Design loops need the local Enchant Design server.');
      return;
    }
    try {
      if (cmd.op === 'run') {
        const r = await fetch('/api/loops/run', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            loop_id: cmd['loop-id'] || cmd.loop_id || 'inner-repair',
            code: cmd.code || '',
            prompt: cmd.prompt || '',
            note: cmd.note || '',
            step_n: cmd['step-n'] != null ? cmd['step-n'] : (cmd.step_n != null ? cmd.step_n : null),
            target: cmd.target || null,
            contracts: Array.isArray(cmd.contracts) ? cmd.contracts : [],
            dials: cmd.dials || null,
            taste_rules: Array.isArray(cmd['taste-rules']) ? cmd['taste-rules'] : (Array.isArray(cmd.taste_rules) ? cmd.taste_rules : []),
            locked_spans: Array.isArray(cmd['locked-spans']) ? cmd['locked-spans'] : (Array.isArray(cmd.locked_spans) ? cmd.locked_spans : []),
            waivers: Array.isArray(cmd.waivers) ? cmd.waivers : [],
            allow_browser: !!(cmd['allow-browser'] || cmd.allow_browser),
            model: cmd.model || 'gpt-6.2-sol'
          })
        });
        const j = await r.json();
        if (dispatchFn) {
          if (r.ok && j.ok) {
            const ax = j.after_axes || {};
            const hdr = [
              sanitizeField(j.id),
              sanitizeField(j.loop_id),
              sanitizeField(j.loop_label),
              sanitizeField(j.title),
              sanitizeField(j.org_state || 'AWAITING_HUMAN'),
              String(j.before_score || 0),
              String(j.after_score || 0),
              String(j.delta || 0),
              String(ax.functional || 0),
              String(ax.clarity || 0),
              String(ax.ergonomics || 0),
              String(ax.efficiency || 0),
              String(j.contracts_kept || 0),
              String(j.contracts_total || 0),
              String(j.ratchet_floor || 85),
              j.ratchet_ok === false ? '0' : '1',
              sanitizeField(j.champion_role || ''),
              String(j.spans_touched || 0),
              String(j.locked_violations || 0),
              j.oscillation_halted ? '1' : '0',
              String(j.elapsed_ms || 0)
            ].join('\\x1f');
            const vps = (Array.isArray(j.viewports) ? j.viewports : []).map(v =>
              [sanitizeField(v.viewport), sanitizeField(v.size), String(v.score || 0)].join('\\x1f')
            ).join('\\x1e');
            const cands = (Array.isArray(j.candidates) ? j.candidates : []).map(c =>
              [sanitizeField(c.id), sanitizeField(c.role), String(c.overall || 0)].join('\\x1f')
            ).join('\\x1e');
            const turns = (Array.isArray(j.turns) ? j.turns : []).map(t =>
              [String(t.turn || 0), sanitizeField(t.phase), String(t.score || 0), sanitizeField(t.summary)].join('\\x1f')
            ).join('\\x1e');
            const chks = (Array.isArray(j.check_results) ? j.check_results : []).map(c =>
              [sanitizeField(c.id), sanitizeField(c.label), c.ok ? '1' : '0', c.waived ? '1' : '0'].join('\\x1f')
            ).join('\\x1e');
            const finds = (Array.isArray(j.critique_findings) ? j.critique_findings : []).map(f =>
              [sanitizeField(f.lens), sanitizeField(f.severity), sanitizeField(f.issue)].join('\\x1f')
            ).join('\\x1e');
            const trds = (Array.isArray(j.tradeoffs) ? j.tradeoffs : []).map(t =>
              [sanitizeField(t.axis), sanitizeField(t.option_a), sanitizeField(t.option_b)].join('\\x1f')
            ).join('\\x1e');
            const payload = [hdr, vps, cands, turns, chks, String(j.source || ''), String(j.certificate_html || ''), finds, trds].join('\\x1d');
            dispatchFn('loop-result', payload);
          } else {
            dispatchFn('loop-error', j.error || ('Loop failed (HTTP ' + r.status + ')'));
          }
        }
      } else if (cmd.op === 'approve') {
        await fetch('/api/loops/approve', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            id: cmd['loop-id'] || cmd.loop_id || '',
            override_reason: cmd['override-reason'] || cmd.override_reason || ''
          })
        });
      }
    } catch (e) {
      if (dispatchFn) dispatchFn('loop-error', String(e && e.message ? e.message : e));
    }
  }

  function syncModel(model) {
    if (!model) return;
    const authCmd = model['auth-cmd'] || model.auth_cmd;
    const exportCmd = model['export-cmd'] || model.export_cmd;
    const modelsCmd = model['models-cmd'] || model.models_cmd;
    const agentCmd = model['agent-cmd'] || model.agent_cmd;
    const loopCmd = model['loop-cmd'] || model.loop_cmd;
    const craftCmd = model['craft-cmd'] || model.craft_cmd;
    const agentsPoll = !!(model['agents-poll'] || model.agents_poll);
    const req = model.req;
    const normModel = { model: model.model, system_prompt: model['system-prompt'] || model.system_prompt };
    if (authCmd) handleAuthCmd(authCmd);
    if (exportCmd) handleExport(exportCmd);
    if (modelsCmd) handleModelsCmd(modelsCmd);
    if (agentCmd) handleAgentCmd(agentCmd);
    if (loopCmd) handleLoopCmd(loopCmd);
    if (craftCmd) handleCraftCmd(craftCmd);
    ensureAgentPolling(agentsPoll);
    if (req && req.id && req.id !== lastReqId) {
      lastReqId = req.id;
      runGenerate(normModel, {
        id: req.id,
        prompt: req.prompt,
        current_code: req['current-code'] || req.current_code,
        model: req.model
      });
    }
  }

  let bootPromise = null;
  let stickyToast = null;

  async function loadLoopTemplates() {
    if (!serverAvailable || !dispatchFn) return;
    try {
      const r = await fetch('/api/loops/playbook', { headers: { Accept: 'application/json' } });
      if (!r.ok) return;
      const j = await r.json();
      const list = Array.isArray(j.loops) ? j.loops : [];
      if (!list.length) return;
      const rows = list.map(t => [
        sanitizeField(t.id),
        sanitizeField(t.label),
        sanitizeField(t.summary),
        t.needs_note ? '1' : '0',
        t.allow_browser ? '1' : '0'
      ].join('\\x1f')).join('\\x1e');
      dispatchFn('loops-templates-loaded', rows);
    } catch (_) {}
  }

  function register() {
    if (!window.Live || !window.Live.registerRegion) {
      setTimeout(register, 20);
      return;
    }
    window.Live.registerRegion('design-bridge', function (_el, model, ctx) {
      dispatchFn = ctx.dispatch;
      if (!bootPromise) {
        bootPromise = (async () => {
          await probeServer();
          const params = new URLSearchParams(location.search);
          const f = params.get('auth');
          if (f === 'connected') stickyToast = 'Signed in with ChatGPT — ready to design.';
          else if (f === 'declined') stickyToast = 'Sign-in cancelled — you can keep designing in preview mode.';
          const handled = await handleReturnFromAuth();
          if (!handled) pushAuth(null, stickyToast);
          loadCachedModels();
          loadLoopTemplates();
          if (currentAuthSnapshot(null, null).connected) refreshModels(false);
        })();
      } else {
        bootPromise.then(() => {
          pushAuth(null, stickyToast);
          loadCachedModels();
          loadLoopTemplates();
        });
      }
      bootPromise.then(() => syncModel(model));
      return {
        update(nextModel) { syncModel(nextModel); },
        dispose() {}
      };
    });
  }
  register();
})();
")

(defn build-base-css []
  (str (look/scoped-sheet systems/all) "\n" DESIGN-CSS))

(defn build-app-bundle []
  (let [src (str "(ns datom)\n(defn db [x] x)\n\n"
                 "(ns scenario.ux)\n(defn score-run [_] nil)\n\n"
                 "(ns ui.style.protocols)\n"
                 "(defn color-expr->css\n"
                 "  ([c] (color-expr->css c nil))\n"
                 "  ([c resolve-role]\n"
                 "   (cond (nil? c) \"transparent\" (string? c) c\n"
                 "         (keyword? c) (cond (= c :transparent) \"transparent\" (= c :current) \"currentColor\"\n"
                 "                            resolve-role (resolve-role c) :else (str \"var(--i-\" (name c) \")\"))\n"
                 "         (vector? c) (case (first c)\n"
                 "                       :surface (if (= :none (second c)) \"transparent\" (str \"var(--s-\" (name (second c)) \")\"))\n"
                 "                       :ink (str \"var(--i-\" (name (second c)) \")\")\n"
                 "                       :line (str \"var(--l-\" (name (second c)) \")\")\n"
                 "                       :paint (str \"var(--p-\" (name (nth c 1)) \"-\" (name (nth c 2)) \"-\" (name (or (nth c 3) :bg)) \")\")\n"
                 "                       \"currentColor\")\n"
                 "         :else (str c))))\n\n"
                 (ec.io.files/read "packages/dev/src/source/change.ec") "\n\n"
                 (ec.io.files/read "packages/dev/src/source/selection.ec") "\n\n"
                 (ec.io.files/read "packages/scenario/src/scenario.ec") "\n\n"
                 (ec.io.files/read "packages/scenario/src/certificate.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/color/tone.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/color.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/systems.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/sourcemap.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/verify.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/client.ec") "\n\n"
                 "(ns app.boot (:require [design.client :as client]))\n"
                 "(client/boot-app!)\n")]
    (ui-app/build-browser-bundle src)))

(defn- escape-inline-script [s]
  (ec.str/replace (str (or s "")) "</script" "<\\/script"))

(defn- gzip-file-b64 [path fallback-bytes]
  (let [gz-path (str path ".gz")
        gz (try
             (do
               (ec.sys/cmd "gzip" ["-9" "-k" "-f" path])
               (if (ec.io.files/exists? gz-path)
                 (let [b (ec.io.files/read gz-path)]
                   (ec.io.files/rm gz-path)
                   b)
                 (ec.data.bytes/gzip fallback-bytes)))
             (catch _ (ec.data.bytes/gzip fallback-bytes)))]
    (ec.io.crypto/b64-encode gz)))

(defn render-static-html [title ssr-tree canvas-css]
  (let [body-html (ec.html/render ssr-tree)]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<link rel=\"stylesheet\" href=\"./design.css\">"
         "<style id=\"ec-live-style\">" (or canvas-css "") "</style></head>"
         "<body>"
         "<div id=\"ec-live-root\" data-ec-wasm=\"./enchant-browser.wasm\" data-ec-boot=\"./app.ec\" data-ec-ws=\"none\">"
         body-html
         "</div>"
         "<script src=\"./wasm_abi.js\"></script>"
         "<script src=\"./bridge.js\"></script>"
         "</body></html>")))

(defn render-single-file-html [title ssr-tree canvas-css base-css wasm-gz-b64 boot-gz-b64 abi-js]
  (let [body-html (ec.html/render ssr-tree)]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<style id=\"ec-design-base\">" base-css "</style>"
         "<style id=\"ec-live-style\">" (or canvas-css "") "</style></head>"
         "<body>"
         "<div id=\"ec-live-root\" data-ec-wasm=\"#ec-wasm-gz\" data-ec-boot=\"#ec-boot-gz\" data-ec-ws=\"none\">"
         body-html
         "</div>"
         "<script id=\"ec-wasm-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" wasm-gz-b64 "</script>"
         "<script id=\"ec-boot-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" boot-gz-b64 "</script>"
         "<script>" (escape-inline-script abi-js) "</script>"
         "<script>" (escape-inline-script BRIDGE-JS) "</script>"
         "</body></html>")))

(defn build!
  ([] (build! "apps/design/dist"))
  ([out-dir]
   (let [t0 (ec.core.time/monotonic :millisecond)
         _ (ec.io.files/mkdir-p out-dir)
         init-prompt (second (first engine/STARTER-PROMPTS))
         init-src (engine/synthesize-for-prompt init-prompt)
         init-comp (:ok (engine/compile-ui-source init-src nil))
         ssr-ctx {:world {:design/code {:val (:source init-comp)}
                          :design/prompt {:val init-prompt}
                          :design/app-state {:val (:init-state init-comp)}
                          :design/meta {:val {:title (:title init-comp)
                                              :tagline (:tagline init-comp)
                                              :system (:system init-comp)
                                              :mode (:mode init-comp)
                                              :accent-hue (:accent-hue init-comp)
                                              :accent-css (get-in init-comp [:theme :accent-css])
                                              :source-kind "Starter"
                                              :model "gpt-6.2-sol"}}
                          :design/messages {:val [{:id 1 :role :assistant :source "Enchant Design"
                                                   :text "Describe what you want to build below, or pick any element on the preview to change it."}]}
                          :design/req {:val nil}}
                  :tx 1 :latest-tx 1 :as-of nil :locals {}}
         ssr-tree (client/render-design ssr-ctx)
         canvas-css (get-in init-comp [:theme :css])
         base-css (build-base-css)
         app-src (build-app-bundle)
         html-src (render-static-html "Enchant Design" ssr-tree canvas-css)
         wasm-bin (ec.io.files/read "packages/ui/assets/enchant-browser.wasm")
         abi-js (ec.io.files/read "packages/ui/src/render/wasm_abi.js")
         app-path (str out-dir "/app.ec")
         wasm-path (str out-dir "/enchant-browser.wasm")]
     (ec.io.files/write (str out-dir "/index.html") html-src)
     (ec.io.files/write (str out-dir "/design.css") base-css)
     (ec.io.files/write app-path app-src)
     (ec.io.files/write wasm-path wasm-bin)
     (ec.io.files/write (str out-dir "/wasm_abi.js") abi-js)
     (ec.io.files/write (str out-dir "/bridge.js") BRIDGE-JS)
     (let [wasm-gz (gzip-file-b64 wasm-path wasm-bin)
           boot-gz (gzip-file-b64 app-path app-src)
           single (render-single-file-html
                    "Enchant Design"
                    ssr-tree canvas-css base-css wasm-gz boot-gz abi-js)]
       (ec.io.files/write (str out-dir "/design.html") single)
       (let [elapsed (- (ec.core.time/monotonic :millisecond) t0)]
         (println (str "[design] Built browser WASM bundle in " out-dir " (" elapsed " ms):"))
         (println (str "  design.html          " (count single) " B (self-contained single HTML)"))
         (println (str "  index.html           " (count html-src) " B"))
         (println (str "  app.ec               " (count app-src) " B"))
         {:out-dir out-dir :elapsed-ms elapsed :single-bytes (count single)})))))

(when (= (ec.sys/env "DESIGN_NO_AUTORUN") nil)
  (build! (or (ec.sys/env "DESIGN_DIST_DIR") "apps/design/dist")))
