(ns examples.browser-design-mutator.build_static
  (:require [ui.render                               :as ui-app]
            [ui.components.controls                                :as _kit]
            [ui.style                               :as look]
            [ui.style.systems                            :as systems]
            [examples.browser-design-mutator.mutator :as m]
            [examples.browser-design-mutator.client  :as client]))

;; ============================================================================
;; Static Compiler for Browser Design Mutator
;;
;; Compiles a 100% self-contained, zero-server static web application into
;; `examples/browser-design-mutator/dist/`:
;;   - `index.html`           (0 ms SSR initial frame + `data-ec-ws="none"`)
;;   - `loom_base.css`        (precompiled 4-system `ui.style/scoped-sheet` + layout)
;;   - `enchant-browser.wasm` (Enchant browser VM)
;;   - `wasm_abi.js`          (6-syscall DOM/Storage bridge)
;;   - `app.ec`               (bundled Enchant + Loom + Mutator + Client WASM app)
;;   - `llm_worker.js`        (WebGPU Transformers.js v4 + OPFS persistent cache)
;;   - `webgpu_region.js`     (thin `Live.registerRegion("webgpu-llm", ...)` bridge)
;;
;; Deploy `dist/` to GitHub Pages, S3, Cloudflare Pages, or any static file server.
;; ============================================================================

(def ^:private LAYOUT-AND-SHELL-CSS
  "
*,*::before,*::after{box-sizing:border-box}
body{margin:0;padding-bottom:2.5rem;min-height:100vh;background:var(--s-base);color:var(--i-text);font:var(--t-body);transition:background-color .35s ease,color .35s ease}
.bdm-shell{position:relative;min-height:100vh;background:var(--s-base);color:var(--i-text);transition:background-color .35s ease,color .35s ease}
.bdm-bg-pattern{position:fixed;inset:0;pointer-events:none;z-index:0;opacity:.22;transition:opacity .35s ease}
.bdm-shell[data-pattern=none] .bdm-bg-pattern{opacity:0}
.bdm-shell[data-pattern=grid] .bdm-bg-pattern{
  background-image:linear-gradient(to right,var(--l-subtle) 1px,transparent 1px),
                   linear-gradient(to bottom,var(--l-subtle) 1px,transparent 1px);
  background-size:32px 32px}
.bdm-shell[data-pattern=dots] .bdm-bg-pattern{
  background-image:radial-gradient(var(--l-strong) 1.15px,transparent 1.15px);
  background-size:20px 20px}
.bdm-shell[data-pattern=diagonal] .bdm-bg-pattern{
  background-image:repeating-linear-gradient(-45deg,var(--l-subtle) 0,var(--l-subtle) 1px,transparent 1px,transparent 15px)}
.bdm-shell[data-pattern=mesh] .bdm-bg-pattern{
  opacity:.52;
  background:radial-gradient(56% 46% at 12% 10%,var(--p-accent-soft-bg),transparent 70%),
             radial-gradient(48% 50% at 88% 16%,var(--p-info-soft-bg),transparent 72%),
             radial-gradient(54% 44% at 58% 92%,var(--p-accent-soft-bg),transparent 72%)}

.bdm-wrap{position:relative;z-index:1;max-width:1220px;margin:0 auto;padding:clamp(14px,2.4vw,28px);display:flex;flex-direction:column;gap:var(--g-group)}
.bdm-masthead{display:flex;flex-direction:row!important;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:var(--g-related);padding:12px 18px}
.bdm-row{display:flex;flex-wrap:wrap;align-items:center;gap:10px}
.bdm-mark{width:13px;height:13px;border-radius:min(var(--r-control),4px);background:var(--p-accent-solid-bg);display:inline-block;box-shadow:0 0 14px color-mix(in oklch,var(--p-accent-solid-bg) 55%,transparent)}
.bdm-brand{font:var(--t-label);letter-spacing:.14em;text-transform:uppercase;color:var(--i-text)}
.bdm-meta-strong{font:var(--t-heading);color:var(--i-text)}
.bdm-meta-dim{font:var(--t-data);font-size:12px;color:var(--i-text-3)}

/* ── Unified Top Deck Console ── */
.bdm-deck-console{display:flex;flex-direction:column;gap:12px;padding:14px 16px;transition:border-color .25s ease,box-shadow .25s ease}
.bdm-deck-console.is-rewound{border-color:var(--p-accent-solid-bg)!important;box-shadow:0 0 0 1.5px var(--p-accent-solid-bg)}
.bdm-deck-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px}
.bdm-deck-nav{display:flex;flex-wrap:wrap;align-items:center;gap:8px;flex:1;justify-content:flex-end;min-width:200px}
.bdm-deck-nav input[type=range]{flex:1;max-width:260px;min-width:110px;accent-color:var(--p-accent-solid-bg);cursor:pointer}
.bdm-deck-explain{margin:0;font:var(--t-small);color:var(--i-text-2);line-height:1.45}
.bdm-about{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;padding:18px 20px}
.bdm-about-head{grid-column:1/-1;display:flex;flex-wrap:wrap;align-items:baseline;justify-content:space-between;gap:8px;padding-bottom:10px;border-bottom:1px solid var(--l-subtle)}
.bdm-about-head h2{margin:0;font:var(--t-heading);color:var(--i-text)}
.bdm-about-item h3{margin:0 0 6px;font:var(--t-label);letter-spacing:.1em;text-transform:uppercase;color:var(--i-accent)}
.bdm-about-item p{margin:0;font:var(--t-small);color:var(--i-text-2);line-height:1.5}
.bdm-tt-hash{font:var(--t-data);font-size:11px;color:var(--i-text-3);padding:2px 7px;border-radius:min(var(--r-control),6px);background:var(--s-sunken);border:1px solid var(--l-subtle)}
.bdm-history-row{display:flex;align-items:center;gap:8px;padding:8px 10px;border-radius:min(var(--r-surface),10px);background:var(--s-sunken);border:1px solid var(--l-subtle)}
.bdm-history-label{font:var(--t-label);font-size:10.5px;letter-spacing:.12em;text-transform:uppercase;color:var(--i-text-3);white-space:nowrap}
.bdm-tt-strip{display:flex;flex-wrap:nowrap;gap:6px;overflow-x:auto;flex:1;min-width:0;padding-bottom:1px}
.bdm-tt-pill{appearance:none;cursor:pointer;display:inline-flex;align-items:center;gap:6px;padding:4px 9px;border-radius:min(var(--r-surface),9px);border:1.5px solid var(--tp-border,var(--l-normal));background:var(--tp-bg,var(--s-base));color:var(--tp-fg,var(--i-text));font:var(--t-data);font-size:11px;white-space:nowrap;transition:transform .14s ease,box-shadow .14s ease,border-color .14s ease}
.bdm-tt-pill:hover{transform:translateY(-1px);border-color:var(--tp-accent,var(--i-accent))}
.bdm-tt-pill.is-current{box-shadow:0 0 0 2px var(--tp-accent,var(--i-accent));border-color:var(--tp-accent,var(--i-accent));font-weight:700}
.bdm-tt-dot{width:8px;height:8px;border-radius:999px;background:var(--tp-accent);flex-shrink:0}
.bdm-tt-tx{opacity:.7;font-size:10px}
.bdm-deck-grid{display:grid;grid-template-columns:repeat(10,minmax(98px,1fr));gap:8px;overflow-x:auto;padding-bottom:2px}
.bdm-deck-card{appearance:none;text-align:left;cursor:pointer;border:1.5px solid var(--dc-border,var(--l-normal));background:var(--dc-bg,var(--s-sunken));color:var(--dc-fg,var(--i-text));border-radius:min(var(--r-surface),14px);padding:9px 10px;display:flex;flex-direction:column;gap:6px;transition:transform .16s ease,box-shadow .16s ease,border-color .16s ease;position:relative;overflow:hidden;min-height:82px}
.bdm-deck-card:hover{transform:translateY(-2px);box-shadow:var(--d-2);border-color:var(--dc-accent,var(--i-accent))}
.bdm-deck-card.is-next{box-shadow:0 0 0 1.5px var(--dc-accent,var(--i-accent))}
.bdm-deck-top{display:flex;align-items:center;justify-content:space-between;gap:4px}
.bdm-deck-idx{font:var(--t-data);font-size:10px;opacity:.72}
.bdm-deck-dot{width:10px;height:10px;border-radius:999px;background:var(--dc-accent);border:1px solid color-mix(in srgb,var(--dc-fg) 25%,transparent);flex-shrink:0}
.bdm-deck-name{font:var(--t-small);font-size:11.5px;font-weight:700;line-height:1.2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--dc-fg)}
.bdm-deck-sub{font:var(--t-data);font-size:9.5px;opacity:.75;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--dc-fg)}
.bdm-deck-bars{display:flex;gap:3px;margin-top:auto}
.bdm-deck-bars span{height:4px;border-radius:999px;flex:1}
.bdm-deck-slot{border:1px dashed var(--l-normal);border-radius:min(var(--r-surface),14px);min-height:82px;padding:9px 10px;display:flex;flex-direction:column;justify-content:space-between;background:color-mix(in srgb,var(--s-sunken) 65%,transparent);color:var(--i-text-3)}
.bdm-deck-slot.is-minting{border-color:var(--l-accent);animation:bdm-pulse 1.2s infinite ease-in-out}
.bdm-deck-toolbar{display:flex;flex-wrap:wrap;gap:8px;align-items:center;padding-top:10px;border-top:1px solid var(--l-subtle)}
.bdm-deck-toolbar select,.bdm-deck-toolbar input{font:var(--t-data);font-size:12px;padding:7px 10px;border-radius:var(--r-control);border:1px solid var(--l-normal);background:var(--s-field);color:var(--i-text)}
.bdm-deck-toolbar input{flex:1;min-width:170px}
.bdm-deck-status{display:flex;align-items:center;gap:8px;font:var(--t-data);font-size:11.5px;color:var(--i-text-2);min-width:0}

/* ── Main Structural Stage (5 Distinct Layouts) ── */
.bdm-stage{display:grid;grid-template-columns:repeat(12,minmax(0,1fr));gap:var(--g-group);align-items:stretch}
.bdm-shell[data-layout=split-hero] .bdm-hero{grid-column:span 7}
.bdm-shell[data-layout=split-hero] .bdm-specimen{grid-column:span 5}
.bdm-shell[data-layout=split-hero] .bdm-gallery-card{grid-column:span 4}
.bdm-shell[data-layout=editorial] .bdm-wrap{max-width:920px}
.bdm-shell[data-layout=editorial] .bdm-hero{grid-column:span 12;padding-block:36px}
.bdm-shell[data-layout=editorial] .bdm-specimen{grid-column:span 12}
.bdm-shell[data-layout=editorial] .bdm-gallery-card{grid-column:span 12}
.bdm-shell[data-layout=bento] .bdm-hero{grid-column:span 8}
.bdm-shell[data-layout=bento] .bdm-specimen{grid-column:span 4;grid-row:span 2}
.bdm-shell[data-layout=bento] .bdm-gallery-card.g1{grid-column:span 4}
.bdm-shell[data-layout=bento] .bdm-gallery-card.g2{grid-column:span 4}
.bdm-shell[data-layout=bento] .bdm-gallery-card.g3{grid-column:span 12}
.bdm-shell[data-layout=poster] .bdm-hero{grid-column:span 12;text-align:center;padding-block:48px}
.bdm-shell[data-layout=poster] .bdm-hero .bdm-actions,
.bdm-shell[data-layout=poster] .bdm-hero .bdm-chips{justify-content:center}
.bdm-shell[data-layout=poster] .bdm-subcopy{margin-inline:auto}
.bdm-shell[data-layout=poster] .bdm-specimen{grid-column:span 5}
.bdm-shell[data-layout=poster] .bdm-gallery-card.g1{grid-column:span 7}
.bdm-shell[data-layout=poster] .bdm-gallery-card.g2,
.bdm-shell[data-layout=poster] .bdm-gallery-card.g3{grid-column:span 6}
.bdm-shell[data-layout=terminal] .bdm-wrap{max-width:1280px}
.bdm-shell[data-layout=terminal] .bdm-hero{grid-column:span 8}
.bdm-shell[data-layout=terminal] .bdm-specimen{grid-column:span 4}
.bdm-shell[data-layout=terminal] .bdm-gallery-card{grid-column:span 4}

/* ── Hero ── */
.bdm-hero{display:flex;flex-direction:column;justify-content:space-between;gap:14px;padding:clamp(22px,3vw,36px)}
.bdm-kicker{margin:0;font:var(--t-label);letter-spacing:.16em;text-transform:uppercase;color:var(--i-accent)}
.bdm-headline{margin:4px 0 0;font:var(--t-display);font-size:clamp(2rem,4.6vw,3.9rem);line-height:1.03;letter-spacing:var(--tr-display);text-transform:var(--tc-display);color:var(--i-text);text-wrap:balance}
.bdm-subcopy{margin:6px 0 0;max-width:54ch;font:var(--t-body);color:var(--i-text-2)}
.bdm-actions{display:flex;flex-wrap:wrap;gap:10px;margin-top:8px}
.bdm-chips{display:flex;flex-wrap:wrap;gap:6px;padding-top:10px;border-top:1px solid var(--l-subtle)}

/* ── Live Loom Specimen Card ── */
.bdm-specimen{display:flex;flex-direction:column;gap:14px;justify-content:space-between;padding:20px}
.bdm-canvas{position:relative;min-height:210px;border-radius:var(--r-surface);border:var(--bw) solid var(--l-normal);background:radial-gradient(circle at 78% 22%,var(--p-accent-soft-bg),transparent 55%),radial-gradient(circle at 18% 84%,var(--p-info-soft-bg),transparent 52%),var(--s-sunken);overflow:hidden;display:grid;place-items:center}
.bdm-ring{position:absolute;width:154px;height:154px;border-radius:var(--r-pill);border:2px solid var(--p-accent-solid-bg);top:-28px;right:-24px;opacity:.85}
.bdm-block{position:absolute;width:78px;height:78px;border-radius:var(--r-control);background:var(--p-accent-soft-bg);border:1px solid var(--l-accent);bottom:16px;left:16px}
.bdm-accent-bar{position:absolute;height:6px;width:42%;top:22px;left:16px;border-radius:var(--r-pill);background:var(--p-accent-solid-bg);opacity:.78}
.bdm-aa{position:relative;font:var(--t-display);color:var(--i-text);font-size:clamp(3.2rem,5.5vw,4.8rem);line-height:1}
.bdm-swatches{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:8px}
.bdm-swatch{display:flex;align-items:center;gap:7px;font:var(--t-data);font-size:11px;color:var(--i-text-2);background:var(--s-sunken);border:1px solid var(--l-subtle);border-radius:min(var(--r-surface),10px);padding:5px 7px}
.bdm-chip-color{width:14px;height:14px;border-radius:4px;border:1px solid var(--l-strong);flex-shrink:0}

/* ── Living Gallery Cards ── */
.bdm-gallery-card{display:flex;flex-direction:column;gap:12px;padding:20px}
.bdm-card-head{display:flex;align-items:center;justify-content:space-between;gap:8px}
.bdm-num{font:var(--t-label);color:var(--i-accent);letter-spacing:.12em;text-transform:uppercase}
.bdm-type-sample-title{font:var(--t-title);letter-spacing:var(--tr-title);margin:0;color:var(--i-text)}
.bdm-type-sample-body{font:var(--t-body);margin:0;color:var(--i-text-2)}
.bdm-type-sample-data{font:var(--t-data);font-size:12px;color:var(--i-text-3);margin:0}
.bdm-ladder{display:grid;grid-template-columns:repeat(4,1fr);gap:6px}
.bdm-ladder-step{padding:10px 8px;border-radius:min(var(--r-surface),10px);border:1px solid var(--l-subtle);font:var(--t-data);font-size:10.5px;text-align:center;color:var(--i-text-2)}
.bdm-meter{height:8px;border-radius:var(--r-pill);background:var(--s-sunken);border:1px solid var(--l-subtle);overflow:hidden}
.bdm-meter-fill{height:100%;background:var(--p-accent-solid-bg);border-radius:var(--r-pill)}
.bdm-stat-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}
.bdm-stat{padding:9px 10px;border-radius:min(var(--r-surface),10px);background:var(--s-sunken);border:1px solid var(--l-subtle)}
.bdm-stat-k{display:block;font:var(--t-data);font-size:10.5px;color:var(--i-text-3);text-transform:uppercase}
.bdm-stat-v{display:block;font:var(--t-heading);color:var(--i-text);margin-top:2px}

/* ── Inspector & Status Indicators ── */
.bdm-inspector{display:flex;flex-direction:column;gap:14px;padding:12px 4px 4px}
.bdm-inspector-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.bdm-code{margin:0;padding:12px;border-radius:min(var(--r-surface),10px);border:1px solid var(--l-normal);background:var(--s-sunken);color:var(--i-text);font:var(--t-data);font-size:12px;max-height:240px;overflow:auto;white-space:pre-wrap;word-break:break-word}
.bdm-label{display:block;font:var(--t-label);color:var(--i-text-3);margin-bottom:6px}
.bdm-dot{width:9px;height:9px;border-radius:999px;background:var(--p-success-solid-bg);flex-shrink:0}
.bdm-dot[data-state=busy]{background:var(--p-accent-solid-bg);animation:bdm-pulse 1s infinite ease-in-out}
.bdm-dot[data-state=error]{background:var(--p-danger-solid-bg)}
@keyframes bdm-pulse{0%,100%{opacity:1}50%{opacity:.32}}
.bdm-status-text{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.bdm-prog{width:130px;height:6px;border-radius:999px;background:var(--s-sunken);overflow:hidden;border:1px solid var(--l-subtle)}
.bdm-prog-fill{height:100%;background:var(--p-accent-solid-bg);transition:width .2s ease}

@media(max-width:960px){
  .bdm-deck-grid{grid-template-columns:repeat(5,minmax(120px,1fr))}
  .bdm-stage>*{grid-column:span 12!important;grid-row:auto!important}
  .bdm-about{grid-template-columns:1fr}
  .bdm-inspector-grid{grid-template-columns:1fr}
}
")

(def ^:private WEBGPU-WORKER-JS
  "import { env, pipeline, TextStreamer } from 'https://cdn.jsdelivr.net/npm/@huggingface/transformers@4';

const OPFS_DIR = 'bdm-enchant-opfs-v1';
let hadNetworkMiss = false;

async function hashKey(key) {
  const s = typeof key === 'string' ? key : key?.url || String(key);
  const d = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d)).map(b => b.toString(16).padStart(2, '0')).join('');
}

function createOpfsCache() {
  let dirP = null;
  const getDir = () => (dirP ||= (async () => {
    if (!navigator?.storage?.getDirectory) return null;
    try {
      const root = await navigator.storage.getDirectory();
      return await root.getDirectoryHandle(OPFS_DIR, { create: true });
    } catch { return null; }
  })());

  return {
    async match(key) {
      const dir = await getDir();
      if (!dir) return typeof caches !== 'undefined' ? (await caches.open('transformers-cache')).match(key) : undefined;
      const id = await hashKey(key);
      try {
        const meta = JSON.parse(await (await (await dir.getFileHandle(id + '.meta.json')).getFile()).text());
        const file = await (await dir.getFileHandle(id + '.bin')).getFile();
        if (typeof meta.size === 'number' && file.size !== meta.size) return undefined;
        const headers = new Headers(meta.headers || {});
        headers.set('content-length', String(file.size));
        return new Response(file, { status: meta.status || 200, headers });
      } catch { return undefined; }
    },
    async put(key, response) {
      hadNetworkMiss = true;
      const dir = await getDir();
      if (!dir) {
        if (typeof caches !== 'undefined') await (await caches.open('transformers-cache')).put(key, response);
        return;
      }
      const id = await hashKey(key);
      const fh = await dir.getFileHandle(id + '.bin', { create: true });
      let size = 0;
      if (typeof fh.createSyncAccessHandle === 'function') {
        const acc = await fh.createSyncAccessHandle();
        try {
          acc.truncate(0);
          let off = 0;
          if (response.body?.getReader) {
            const reader = response.body.getReader();
            while (true) {
              const { done, value } = await reader.read();
              if (done) break;
              if (value?.byteLength) { acc.write(value, { at: off }); off += value.byteLength; }
            }
          } else {
            const u8 = new Uint8Array(await response.arrayBuffer());
            if (u8.byteLength) { acc.write(u8, { at: 0 }); off = u8.byteLength; }
          }
          acc.flush();
          size = off;
        } finally { acc.close(); }
      } else {
        const w = await fh.createWritable();
        if (response.body?.pipeTo) await response.body.pipeTo(w);
        else { await w.write(await response.arrayBuffer()); await w.close(); }
        size = (await fh.getFile()).size;
      }
      const headers = {};
      response.headers?.forEach((v, k) => { headers[k] = v; });
      headers['content-length'] = String(size);
      const mb = new TextEncoder().encode(JSON.stringify({ key: String(key), size, status: response.status || 200, headers }));
      const mh = await dir.getFileHandle(id + '.meta.json', { create: true });
      if (typeof mh.createSyncAccessHandle === 'function') {
        const ma = await mh.createSyncAccessHandle();
        try { ma.truncate(0); ma.write(mb, { at: 0 }); ma.flush(); } finally { ma.close(); }
      } else {
        const mw = await mh.createWritable();
        await mw.write(mb);
        await mw.close();
      }
    }
  };
}

env.useCustomCache = true;
env.customCache = createOpfsCache();

const MODELS = {
  'qwen3-0.6b':   { id: 'onnx-community/Qwen3-0.6B-ONNX',        gpu: 'q4f16', wasm: 'q4', noThink: true,  single: false, temp: 0.72 },
  'gemma3-270m':  { id: 'onnx-community/gemma-3-270m-it-ONNX',   gpu: 'q4',    wasm: 'q4', noThink: false, single: true,  temp: 0.70 },
  'qwen2.5-0.5b': { id: 'onnx-community/Qwen2.5-0.5B-Instruct',  gpu: 'q4f16', wasm: 'q4', noThink: false, single: false, temp: 0.72 },
  'qwen3-1.7b':   { id: 'onnx-community/Qwen3-1.7B-ONNX',        gpu: 'q4f16', wasm: 'q4', noThink: true,  single: false, temp: 0.75 },
};

let activeKey = null, activeDev = null, pipe = null, loadP = null;

async function detectDev() {
  if (typeof navigator !== 'undefined' && navigator.gpu) {
    try { if (await navigator.gpu.requestAdapter()) return 'webgpu'; } catch {}
  }
  return 'wasm';
}

async function ensureModel(key) {
  const cfg = MODELS[key] || MODELS['qwen3-0.6b'];
  if (pipe && activeKey === key) return { pipe, cfg, dev: activeDev };
  if (loadP && activeKey === key) { await loadP; return { pipe, cfg, dev: activeDev }; }
  activeKey = key; pipe = null; hadNetworkMiss = false;
  const dev = await detectDev();
  activeDev = dev;
  const dtype = dev === 'webgpu' ? cfg.gpu : cfg.wasm;
  self.postMessage({ type: 'status', phase: 'busy', msg: 'Loading ' + cfg.id.split('/')[1] + ' on ' + dev.toUpperCase() + ' (' + dtype + ')…' });
  const bytesMap = new Map();
  const cb = (info) => {
    if (info?.file && info.total > 0) {
      bytesMap.set(info.file, [info.loaded || 0, info.total]);
      let l = 0, t = 0;
      for (const [a, b] of bytesMap.values()) { l += a; t += b; }
      const pct = Math.min(99, Math.round((l / Math.max(1, t)) * 100));
      self.postMessage({ type: 'progress', pct, file: info.file.split('/').pop(), cached: !hadNetworkMiss });
    }
  };
  try {
    loadP = pipeline('text-generation', cfg.id, { device: dev, dtype, progress_callback: cb });
    pipe = await loadP;
  } catch (err) {
    if (dev !== 'webgpu') throw err;
    activeDev = 'wasm';
    loadP = pipeline('text-generation', cfg.id, { device: 'wasm', dtype: cfg.wasm, progress_callback: cb });
    pipe = await loadP;
  }
  return { pipe, cfg, dev: activeDev };
}

self.onmessage = async (ev) => {
  const { req } = ev.data || {};
  if (!req) return;
  try {
    const { pipe: gen, cfg, dev } = await ensureModel(req.model || 'qwen3-0.6b');
    const t0 = performance.now();
    let rawText = '', tokens = 0;
    const slotTag = req.slotLabel ? (' [' + req.slotLabel + ']') : '';
    self.postMessage({ type: 'status', phase: 'busy', msg: 'Minting Loom design' + slotTag + ' on ' + dev.toUpperCase() + '…' });
    const streamer = new TextStreamer(gen.tokenizer, {
      skip_prompt: true,
      skip_special_tokens: true,
      callback_function: (chunk) => {
        rawText += chunk;
        tokens += 1;
        if (tokens % 6 === 0) self.postMessage({ type: 'token', text: rawText });
      }
    });
    let msgs = req.messages || [];
    if (cfg.single) msgs = msgs.filter(m => m.role !== 'system');
    let input = msgs;
    if (cfg.noThink && gen.tokenizer?.apply_chat_template) {
      input = gen.tokenizer.apply_chat_template(msgs, { tokenize: false, add_generation_prompt: true, enable_thinking: false });
    }
    const out = await gen(input, { max_new_tokens: 210, do_sample: true, temperature: cfg.temp, top_p: 0.9, repetition_penalty: 1.04, return_full_text: false, streamer });
    if (!rawText && Array.isArray(out) && out[0]?.generated_text) {
      const g = out[0].generated_text;
      rawText = typeof g === 'string' ? g : (Array.isArray(g) ? g[g.length - 1]?.content || '' : '');
    }
    const durationMs = Math.round(performance.now() - t0);
    const tokPerSec = durationMs > 0 ? Number(((tokens / durationMs) * 1000).toFixed(1)) : 0;
    self.postMessage({ type: 'result', id: req.id, target: req.target, model: cfg.id, device: dev, durationMs, tokPerSec, rawText, vibe: req.vibe || '' });
  } catch (err) {
    self.postMessage({ type: 'error', id: req.id, msg: err?.message || String(err) });
  }
};
")

(def ^:private WEBGPU-REGION-JS
  "(function () {
  const SEP = '\\u001f';
  const MODELS = {
    'qwen3-0.6b':   { id: 'onnx-community/Qwen3-0.6B-ONNX',        gpu: 'q4f16', wasm: 'q4', noThink: true,  single: false, temp: 0.72 },
    'gemma3-270m':  { id: 'onnx-community/gemma-3-270m-it-ONNX',   gpu: 'q4',    wasm: 'q4', noThink: false, single: true,  temp: 0.70 },
    'qwen2.5-0.5b': { id: 'onnx-community/Qwen2.5-0.5B-Instruct',  gpu: 'q4f16', wasm: 'q4', noThink: false, single: false, temp: 0.72 },
    'qwen3-1.7b':   { id: 'onnx-community/Qwen3-1.7B-ONNX',        gpu: 'q4f16', wasm: 'q4', noThink: true,  single: false, temp: 0.75 },
  };

  function bootBridge() {
    if (!window.Live || !window.Live.registerRegion) { setTimeout(bootBridge, 30); return; }
    let worker = null, lastReqId = 0, busy = false, queued = null;
    let useInPage = (location.protocol === 'file:');
    let inPageTf = null, inPageKey = null, inPageDev = null, inPagePipe = null;

    function handleMessage(m, dispatch) {
      if (m.type === 'status') dispatch('llm-status', m.msg || '');
      else if (m.type === 'progress') dispatch('llm-progress', (m.cached ? 'Loading cached ' : 'Downloading ') + m.file + ' (' + m.pct + '%)…|' + m.pct);
      else if (m.type === 'token') dispatch('llm-token', m.text || '');
      else if (m.type === 'result') {
        busy = false;
        const packed = [
          m.target || 'live',
          m.model || 'qwen3-0.6b',
          m.device || 'webgpu',
          String(m.durationMs || 0),
          String(m.tokPerSec || 0),
          m.vibe || '',
          m.rawText || ''
        ].join(SEP);
        dispatch('llm-complete', packed);
        if (queued) { const n = queued; queued = null; run(n, dispatch); }
      } else if (m.type === 'error') {
        busy = false;
        dispatch('llm-error', m.msg || 'WebGPU engine error');
        if (queued) { const n = queued; queued = null; run(n, dispatch); }
      }
    }

    async function runInPage(req, dispatch) {
      try {
        if (!inPageTf) {
          handleMessage({ type: 'status', msg: 'Loading Transformers.js (file:// in-page mode)…' }, dispatch);
          inPageTf = await import('https://cdn.jsdelivr.net/npm/@huggingface/transformers@4');
          inPageTf.env.useBrowserCache = false;
          inPageTf.env.allowLocalModels = false;
        }
        const cfg = MODELS[req.model || 'qwen3-0.6b'] || MODELS['qwen3-0.6b'];
        if (!inPagePipe || inPageKey !== (req.model || 'qwen3-0.6b')) {
          inPageKey = req.model || 'qwen3-0.6b';
          inPagePipe = null;
          let dev = 'wasm';
          if (navigator.gpu) { try { if (await navigator.gpu.requestAdapter()) dev = 'webgpu'; } catch {} }
          inPageDev = dev;
          const dtype = dev === 'webgpu' ? cfg.gpu : cfg.wasm;
          handleMessage({ type: 'status', msg: 'Loading ' + cfg.id.split('/')[1] + ' on ' + dev.toUpperCase() + ' (' + dtype + ', file://)…' }, dispatch);
          const bytesMap = new Map();
          const cb = (info) => {
            if (info?.file && info.total > 0) {
              bytesMap.set(info.file, [info.loaded || 0, info.total]);
              let l = 0, t = 0;
              for (const [a, b] of bytesMap.values()) { l += a; t += b; }
              const pct = Math.min(99, Math.round((l / Math.max(1, t)) * 100));
              handleMessage({ type: 'progress', pct, file: info.file.split('/').pop(), cached: false }, dispatch);
            }
          };
          try {
            inPagePipe = await inPageTf.pipeline('text-generation', cfg.id, { device: dev, dtype, progress_callback: cb });
          } catch (err) {
            if (dev !== 'webgpu') throw err;
            inPageDev = 'wasm';
            inPagePipe = await inPageTf.pipeline('text-generation', cfg.id, { device: 'wasm', dtype: cfg.wasm, progress_callback: cb });
          }
        }
        const t0 = performance.now();
        let rawText = '', tokens = 0;
        const slotTag = req.slotLabel ? (' [' + req.slotLabel + ']') : '';
        handleMessage({ type: 'status', msg: 'Minting Loom design' + slotTag + ' on ' + inPageDev.toUpperCase() + '…' }, dispatch);
        const streamer = new inPageTf.TextStreamer(inPagePipe.tokenizer, {
          skip_prompt: true,
          skip_special_tokens: true,
          callback_function: (chunk) => {
            rawText += chunk;
            tokens += 1;
            if (tokens % 6 === 0) handleMessage({ type: 'token', text: rawText }, dispatch);
          }
        });
        let msgs = req.messages || [];
        if (cfg.single) msgs = msgs.filter(m => m.role !== 'system');
        let input = msgs;
        if (cfg.noThink && inPagePipe.tokenizer?.apply_chat_template) {
          input = inPagePipe.tokenizer.apply_chat_template(msgs, { tokenize: false, add_generation_prompt: true, enable_thinking: false });
        }
        const out = await inPagePipe(input, { max_new_tokens: 210, do_sample: true, temperature: cfg.temp, top_p: 0.9, repetition_penalty: 1.04, return_full_text: false, streamer });
        if (!rawText && Array.isArray(out) && out[0]?.generated_text) {
          const g = out[0].generated_text;
          rawText = typeof g === 'string' ? g : (Array.isArray(g) ? g[g.length - 1]?.content || '' : '');
        }
        const durationMs = Math.round(performance.now() - t0);
        const tokPerSec = durationMs > 0 ? Number(((tokens / durationMs) * 1000).toFixed(1)) : 0;
        handleMessage({ type: 'result', id: req.id, target: req.target, model: cfg.id, device: inPageDev, durationMs, tokPerSec, rawText, vibe: req.vibe || '' }, dispatch);
      } catch (err) {
        handleMessage({ type: 'error', id: req.id, msg: err?.message || String(err) }, dispatch);
      }
    }

    function ensureWorker(dispatch, currentReq) {
      if (worker) return worker;
      const inlineEl = document.getElementById('bdm-llm-worker-src');
      if (inlineEl && inlineEl.textContent) {
        const blobUrl = URL.createObjectURL(new Blob([inlineEl.textContent], { type: 'text/javascript' }));
        worker = new Worker(blobUrl, { type: 'module' });
      } else {
        worker = new Worker('./llm_worker.js', { type: 'module' });
      }
      worker.onmessage = (ev) => handleMessage(ev.data || {}, dispatch);
      worker.onerror = () => {
        if (worker) { try { worker.terminate(); } catch {} worker = null; }
        useInPage = true;
        if (currentReq) runInPage(currentReq, dispatch);
      };
      return worker;
    }

    function run(req, dispatch) {
      if (!req || !req.id || req.id === lastReqId) return;
      if (busy) { queued = req; return; }
      lastReqId = req.id;
      busy = true;
      if (useInPage) {
        runInPage(req, dispatch);
      } else {
        ensureWorker(dispatch, req).postMessage({ req });
      }
    }

    window.Live.registerRegion('webgpu-llm', function (_el, model, ctx) {
      run(model, ctx.dispatch);
      return {
        update(nextModel) { run(nextModel, ctx.dispatch); },
        dispose() {}
      };
    });
  }
  bootBridge();
})();
")

(defn build-base-css []
  (str (look/scoped-sheet systems/all) "\n" LAYOUT-AND-SHELL-CSS))

(defn build-static-app-bundle [initial]
  (let [loom-src (str (ec.io.files/read "packages/ui/src/ui/style/color/tone.ec") "\n\n"
                      (ec.io.files/read "packages/ui/src/ui/style/color.ec") "\n\n"
                      (ec.io.files/read "packages/ui/src/ui/style/systems.ec") "\n\n"
                      (ec.io.files/read "examples/browser-design-mutator/mutator.ec") "\n\n"
                      (ec.io.files/read "examples/browser-design-mutator/client.ec") "\n\n"
                      "(ns app.boot (:require [examples.browser-design-mutator.client :as client]))\n"
                      "(client/boot-app! " (ui-app/serialize-expr initial) ")\n")]
    (ui-app/build-browser-bundle loom-src)))

(defn render-static-html [title initial-tree initial-css]
  (let [body-html (ec.html/render initial-tree)
        root-div  (str "<div id=\"ec-live-root\""
                       " data-ec-wasm=\"./enchant-browser.wasm\""
                       " data-ec-boot=\"./app.ec\""
                       " data-ec-ws=\"none\">"
                       body-html
                       "</div>"
                       "<script src=\"./wasm_abi.js\"></script>")]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<link rel=\"icon\" href=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%2318181b'/%3E%3Ccircle cx='16' cy='16' r='8' fill='%23c73b14'/%3E%3C/svg%3E\">"
         "<link rel=\"stylesheet\" href=\"./loom_base.css\">"
         "<style id=\"ec-live-style\">" (or initial-css "") "</style></head>"
         "<body>" root-div
         "<script src=\"./webgpu_region.js\"></script>"
         "</body></html>")))

(defn- escape-inline-script [s]
  (ec.str/replace (str (or s "")) "</script" "<\\/script"))

(defn- gzip-file-b64 [path fallback-bytes]
  (let [gz-path (str path ".gz")
        gz      (try
                  (do
                    (ec.sys/cmd "gzip" ["-9" "-k" "-f" path])
                    (if (ec.io.files/exists? gz-path)
                      (let [b (ec.io.files/read gz-path)]
                        (ec.io.files/rm gz-path)
                        b)
                      (ec.data.bytes/gzip fallback-bytes)))
                  (catch _ (ec.data.bytes/gzip fallback-bytes)))]
    (ec.io.crypto/b64-encode gz)))

(defn render-single-file-html
  "Compile the entire application into ONE self-contained HTML file (~860 KB):
   gzip-9+base64 `enchant-browser.wasm` + `app.ec` (unpacked via native browser
   `DecompressionStream('gzip')`), inlined precompiled Loom CSS, inlined
   `wasm_abi.js`, inlined `webgpu_region.js`, and Blob-loaded `llm_worker.js`."
  [title initial-tree initial-css base-css wasm-gz-b64 boot-gz-b64 abi-js]
  (let [body-html (ec.html/render initial-tree)]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<link rel=\"icon\" href=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%2318181b'/%3E%3Ccircle cx='16' cy='16' r='8' fill='%23c73b14'/%3E%3C/svg%3E\">"
         "<style id=\"ec-loom-base\">" base-css "</style>"
         "<style id=\"ec-live-style\">" (or initial-css "") "</style></head>"
         "<body>"
         "<div id=\"ec-live-root\""
         " data-ec-wasm=\"#ec-wasm-gz\""
         " data-ec-boot=\"#ec-boot-gz\""
         " data-ec-ws=\"none\">"
         body-html
         "</div>"
         "<script id=\"ec-wasm-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" wasm-gz-b64 "</script>"
         "<script id=\"ec-boot-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" boot-gz-b64 "</script>"
         "<script id=\"bdm-llm-worker-src\" type=\"text/plain\">" (escape-inline-script WEBGPU-WORKER-JS) "</script>"
         "<script>" (escape-inline-script abi-js) "</script>"
         "<script>" (escape-inline-script WEBGPU-REGION-JS) "</script>"
         "</body></html>")))

(defn build!
  "Compile the entire Browser Design Mutator into `out-dir` (both multi-file
   static assets AND a single self-contained `living-loom.html`)."
  ([] (build! "examples/browser-design-mutator/dist"))
  ([out-dir]
   (let [t0       (ec.core.time/monotonic :millisecond)
         _        (ec.io.files/mkdir-p out-dir)
         initial  (m/compile-mutation m/DEFAULT-RECIPE {:source "baseline" :vibe (:vibe (first m/SEED-VIBES))})
         ssr-ctx  {:world     {:design/active {:val initial}
                               :design/queue  {:val []}
                               :design/meta   {:val {:loads 1 :model "qwen3-0.6b" :mode "buffer10" :req-seq 0}}
                               :design/req    {:val nil}}
                   :tx        1
                   :latest-tx 1
                   :as-of     nil
                   :locals    {}
                   :status    nil}
         ssr-tree (client/render-mutator-tree ssr-ctx)
         base-css (build-base-css)
         app-src  (build-static-app-bundle initial)
         html-src (render-static-html "Enchant · Living Loom Mutator (100% Static WASM)" ssr-tree (:css initial))
         wasm-bin (ec.io.files/read "packages/ui/assets/enchant-browser.wasm")
         abi-js   (ec.io.files/read "packages/ui/src/ui/render/wasm_abi.js")
         app-path (str out-dir "/app.ec")
         wsm-path (str out-dir "/enchant-browser.wasm")]
     (ec.io.files/write (str out-dir "/index.html") html-src)
     (ec.io.files/write (str out-dir "/loom_base.css") base-css)
     (ec.io.files/write app-path app-src)
     (ec.io.files/write wsm-path wasm-bin)
     (ec.io.files/write (str out-dir "/wasm_abi.js") abi-js)
     (ec.io.files/write (str out-dir "/llm_worker.js") WEBGPU-WORKER-JS)
     (ec.io.files/write (str out-dir "/webgpu_region.js") WEBGPU-REGION-JS)
     (let [wasm-gz     (gzip-file-b64 wsm-path wasm-bin)
           boot-gz     (gzip-file-b64 app-path app-src)
           single-html (render-single-file-html
                         "Enchant · Living Loom Mutator (Single-File Static WASM)"
                         ssr-tree (:css initial) base-css wasm-gz boot-gz abi-js)]
       (ec.io.files/write (str out-dir "/living-loom.html") single-html)
       (let [elapsed (- (ec.core.time/monotonic :millisecond) t0)]
         (println (str "[build-static] Built static & single-file bundle in " out-dir " (" elapsed " ms):"))
         (println (str "  living-loom.html     " (count single-html) " B (100% self-contained single HTML!)"))
         (println (str "  index.html           " (count html-src) " B"))
         (println (str "  loom_base.css        " (count base-css) " B (precompiled 4-system Loom)"))
         (println (str "  app.ec               " (count app-src) " B (Enchant + Loom + Mutator + Client)"))
         {:out-dir out-dir :elapsed-ms elapsed :initial initial})))))

(when (= (ec.sys/env "BDM_NO_AUTORUN") nil)
  (build! (or (ec.sys/env "BDM_DIST_DIR") "examples/browser-design-mutator/dist")))
