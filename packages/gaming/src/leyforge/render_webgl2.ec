(ns gaming.leyforge.render-webgl2
  "LEYFORGE: THE ARCANE AUTOMATON — Cel-Shaded 3D WebGL2 Fantasy Factorio Client.

   Features:
   - True 3-Band Quantized Cel-Shading + Inverted-Hull Warm-Ink Outlines (Wind Waker / Ghibli / Tunic)
   - Interactive 3D Factory Building (raycast placement, R rotate, right-click remove, live Harmonic preview)
   - All 4 Novel Mechanics Live in 3D: Harmonic Tuning Fork Chords, Dissonance Condensers,
     Parabolic 3D Sky-Catapults launching glowing items over the turquoise river, 4 Tidal Ley-Seasons,
     Flux Silos, Chrono-Looms, and Zero-Copy `datom.db.multiverse` Forecast (`T`)!
   - Live 4-Hour Z3 5.1.0 Thrill Proof & Flow-Channel Certificate Lab (`L`)!"
  (:require [gaming.leyforge.world :as lw]
            [gaming.leyforge.cel-shaders :as csh]
            [gaming.leyforge.factory-meshes-js :as fmjs]
            [gaming.render.meshes-js :as base-mjs]
            [ui.style :as look]
            [ec.data.json :as json]))

(def ^:private hud-style-rules
  {".hud" {:motion {:props ["opacity"] :speed :slow}}
   ".hud.hidden" {:opacity 0 :pointer-events :none}
   ".top-left" {:position :fixed :top 16 :left 18 :z 10 :max-w 87.5}
   ".panel" {:surface "rgba(16,22,38,0.82)" :material :frosted-glass :line {:w 2 :color "#2b2338"}
             :radius 16 :pad [3 3.75] :css "box-shadow:0 6px 0 rgba(14,10,24,0.65),0 12px 30px rgba(0,0,0,0.4)"}
   ".eyebrow" {:letter-spacing "0.22em" :text-transform :uppercase :ink "#ffd873" :font-weight 800 :css "font-size:10px"}
   ".mtitle" {:font-weight 900 :ink "#fffef9" :margin [0.5 0 0] :css "font-size:18px"}
   ".mlore" {:ink "#dbe4f3" :margin [0.75 0 0] :css "font-size:11.5px;line-height:1.35"}
   ".req-list" {:flow :wrap :gap 2 :margin [2.25 0 0]}
   ".req-pill" {:pad [1 2.5] :radius :pill :surface "rgba(255,255,255,0.08)" :line {:w 1.5 :color "rgba(255,224,148,0.35)"}
                :font-weight 800 :flow :row :align :center :gap 1.25 :css "font-size:11.5px"}
   ".dot" {:w 2.25 :h 2.25 :radius :pill :line {:w 1.5 :color "#1b1526"} :css "display:inline-block"}
   ".top-mid" {:position :fixed :top 16 :left 380 :z 10 :flow :row :gap 1.75 :align :center}
   ".season-pill" {:pad [1.75 3.25] :radius :pill :surface "rgba(16,22,38,0.86)" :line {:w 2 :color "#ffd873"}
                   :ink "#fff8e4" :font-weight 800 :cursor :pointer :flow :row :align :center :gap 1.5
                   :css "font-size:11.5px;box-shadow:0 4px 0 rgba(14,10,24,0.65)"}
   ".ess-pill" {:pad [1.75 3] :radius :pill :surface "rgba(16,22,38,0.86)" :line {:w 2 :color "#38bdf8"}
                :ink "#e0f2fe" :font-weight 800 :css "font-size:11.5px;box-shadow:0 4px 0 rgba(14,10,24,0.65)"}
   ".top-right" {:position :fixed :top 16 :right 16 :z 10 :flow :wrap :gap 1.5 :justify :end}
   ".chip" {:pad [1.75 2.75] :radius :pill :surface "rgba(16,22,38,0.86)" :line {:w 2 :color "rgba(255,232,178,0.42)"}
            :ink "#fff9ec" :font-weight 800 :cursor :pointer :motion ["transform"]
            :css "font-size:11px;box-shadow:0 4px 0 rgba(14,10,24,0.65)"}
   ".dock" {:position :fixed :bottom 14 :left "50%" :z 10 :flow :stack :align :center :gap 1.75 :max-w "96vw" :css "transform:translateX(-50%)"}
   ".toolbar" {:flow :wrap :gap 1.5 :pad [1.75 2.5] :radius 16 :surface "rgba(16,22,38,0.88)" :material :frosted-glass
               :line {:w 2 :color "#2b2338"} :justify :center :css "box-shadow:0 6px 0 rgba(14,10,24,0.7)"}
   ".tool" {:pad [1.5 2.5] :radius 11 :surface "rgba(255,255,255,0.06)" :line {:w 1.5 :color "rgba(255,255,255,0.14)"}
            :ink "#f8f4ea" :font-weight 800 :cursor :pointer :flow :stack :align :center :min-w 18.5 :motion ["all"] :css "font-size:11px"}
   ".hover-tip" {:pad [1.25 3.5] :radius :pill :surface "rgba(16,22,38,0.82)" :line {:w 1.5 :color "rgba(255,224,148,0.34)"}
                 :font-weight 700 :ink "#fff6e0" :css "font-size:11.5px"}
   ".fc-toast" {:position :fixed :top 68 :right 18 :z 12 :w 77.5 :flow :none}
   ".title-ov" {:position :fixed :inset 0 :z 30 :flow :stack :align :center :justify :center :motion {:props ["opacity"] :speed :slow}
                :css "background:radial-gradient(circle at 50% 45%,rgba(12,20,40,0.14),rgba(8,12,26,0.68))"}
   ".title-ov.hidden" {:opacity 0 :pointer-events :none}})

(defn- js-str [s] (json/encode s))

(defn- serialize-world-data [world-map proof]
  {:width (:width world-map)
   :height (:height world-map)
   :spire (:spire world-map)
   :river (:river world-map)
   :trees (:trees world-map)
   :veins (mapv (fn [[[x z] it]] {:x x :z z :item (name it)}) (:veins world-map))
   :seasons (mapv #(update % :id name) lw/seasons)
   :items (into {} (map (fn [[k v]] [(name k) (update v :element name)]) lw/items))
   :recipes (into {} (map (fn [[k v]]
                            [(name k)
                             {:inputs (into {} (map (fn [[ik q]] [(name ik) q]) (:inputs v)))
                              :ticks (:ticks v)
                              :machine (name (:machine v))
                              :element (name (:element v))}])
                          lw/recipes))
   :machines (mapv (fn [k]
                     (let [m (get lw/machines k)]
                       (assoc (update m :element name) :id (name k))))
                   [:belt :extractor :crucible :splitter :tuning-pylon :condenser :catapult :catcher :silo :chrono-loom])
   :milestones (mapv (fn [m]
                       {:id (name (:id m)) :act (:act m) :act-name (:act-name m)
                        :title (:title m) :lore (:lore m) :est-min (:est-min m)
                        :requires (into {} (map (fn [[ik q]] [(name ik) q]) (:requires m)))})
                     lw/milestones)
   :proof proof})

(defn render-html
  "Render the self-contained HTML5 + Cel-Shaded WebGL2 client for LEYFORGE."
  [world-map proof]
  (let [data-json (json/encode (serialize-world-data world-map proof))]
    (str
      "<!doctype html><html lang='en'><head><meta charset='utf-8'>"
      "<meta name='viewport' content='width=device-width,initial-scale=1'>"
      "<title>LEYFORGE: THE ARCANE AUTOMATON · Gaming Engine (Pure Enchant)</title>"
      "<style>"
      "*{box-sizing:border-box;margin:0;padding:0;user-select:none}"
      "html,body{width:100%;height:100%;overflow:hidden;background:#0e1b33;font-family:'Inter',system-ui,-apple-system,sans-serif;color:#fffbf2}"
      "canvas{position:fixed;inset:0;width:100vw;height:100vh;display:block}"
      (look/css-for hud-style-rules)
      ".req-pill.done{background:rgba(16,185,129,0.22);border-color:#6ee7b7;color:#d1fae5}"
      ".season-pill:hover{transform:translateY(-1px)}"
      ".chip:hover{transform:translateY(-1px);border-color:#ffd873}"
      ".chip.gold{background:linear-gradient(135deg,#ffe07d,#ee942d);color:#1d1206;border-color:#2b2338}"
      ".chip.teal{background:linear-gradient(135deg,#38e8d0,#0ea5e9);color:#061c24;border-color:#2b2338}"
      ".tool:hover{background:rgba(255,220,130,0.16);border-color:#ffd873}"
      ".tool.active{background:linear-gradient(135deg,#ffe07d,#ee942d);color:#1a1005;border-color:#fff5d6;transform:translateY(-3px)}"
      ".tool small{font-size:9.5px;opacity:0.75;font-weight:700}"
      ".fc-toast.show{display:block}"
      ".t-logo{font-size:66px;font-weight:900;letter-spacing:0.04em;text-align:center;color:#ffe68a;text-shadow:0 5px 0 #1e142c,0 9px 28px rgba(0,0,0,0.65)}"
      ".t-sub{font-size:15px;font-weight:700;color:#ffe6a3;margin-top:4px;text-shadow:0 2px 8px rgba(0,0,0,0.75);letter-spacing:0.12em;text-transform:uppercase}"
      ".t-desc{font-size:13.5px;color:#eef4ff;margin-top:10px;max-width:580px;text-align:center;line-height:1.45;text-shadow:0 2px 10px rgba(0,0,0,0.7)}"
      ".t-proof-badge{margin-top:14px;padding:7px 16px;border-radius:999px;background:rgba(16,185,129,0.22);border:2px solid #6ee7b7;color:#d1fae5;font-size:12px;font-weight:800;box-shadow:0 4px 0 rgba(10,16,28,0.6)}"
      ".t-btns{display:flex;gap:10px;margin-top:22px;flex-wrap:wrap;justify-content:center}"
      ".t-btn{padding:13px 22px;border-radius:999px;font-weight:900;font-size:13.5px;cursor:pointer;border:2.5px solid #221730;box-shadow:0 5px 0 #221730;transition:transform .14s}"
      ".t-btn:hover{transform:translateY(-2px)}"
      ".t-btn.pri{background:linear-gradient(135deg,#ffe27a,#f0942e);color:#1d1105}"
      ".t-btn.sec{background:rgba(18,26,46,0.9);color:#fff9ec}"
      ".t-btn.teal{background:linear-gradient(135deg,#45f0d8,#0ea5e9);color:#061a24}"
      ".modal{position:fixed;inset:0;z-index:40;display:none;align-items:center;justify-content:center;background:rgba(6,10,22,0.68);backdrop-filter:blur(8px);padding:18px}"
      ".modal.show{display:flex}"
      ".mcard{width:920px;max-width:96vw;max-height:90vh;overflow:auto;padding:22px 24px;border-radius:20px;background:linear-gradient(160deg,rgba(18,24,44,0.96),rgba(10,14,28,0.98));border:2.5px solid #ffd873;box-shadow:0 10px 0 #181024,0 24px 60px rgba(0,0,0,0.7)}"
      ".mhdr{display:flex;justify-content:space-between;align-items:center;margin-bottom:14px;padding-bottom:10px;border-bottom:1px solid rgba(255,255,255,0.12)}"
      ".lgrid{display:grid;grid-template-columns:1.15fr 1fr;gap:14px}"
      "@media(max-width:780px){.lgrid{grid-template-columns:1fr}}"
      ".lbox{padding:13px;border-radius:14px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.10)}"
      ".lh{font-size:10.5px;letter-spacing:0.16em;text-transform:uppercase;color:#ffd873;font-weight:800;margin-bottom:7px}"
      ".mono{font-family:ui-monospace,monospace;font-size:11.5px;line-height:1.55;color:#dbe4f3}"
      ".ok{color:#6ee7b7;font-weight:800}"
      "</style></head><body>"
      "<canvas id='gl'></canvas>"

      "<div class='title-ov' id='titleOv'>"
      "  <div class='t-sub'>GAMING ENGINE · PURE ENCHANT · CEL-SHADED FANTASY FACTORIO</div>"
      "  <div class='t-logo'>LEYFORGE</div>"
      "  <div class='t-desc'>Build harmonic cel-shaded arcane factories across a floating river valley. Tune Resonance Chords, harvest Dissonance into Void-Glass, arc items over rivers with Sky-Catapults, weather 4 Tidal Seasons, and fork timelines with zero-copy Multiverse Forecasts!</div>"
      "  <div class='t-proof-badge' id='tProofBadge'>&#10003; Z3 5.1.0 PROVEN · 4.15 HOURS CONTINUOUS THRILL</div>"
      "  <div class='t-btns'>"
      "    <button class='t-btn pri' id='btnStart'>&#9654; Play Starter Valley</button>"
      "    <button class='t-btn teal' id='btnDemoMega'>&#9889; Load Act III Sky-Catapult Factory</button>"
      "    <button class='t-btn sec' id='btnOpenProof'>&#10022; 4-Hour Z3 Thrill Proof Lab</button>"
      "  </div>"
      "</div>"

      "<div class='hud hidden' id='gameHud'>"
      "  <div class='top-left'><div class='panel'>"
      "    <div class='eyebrow' id='mAct'>ACT I · AWAKENING FORGE</div>"
      "    <div class='mtitle' id='mTitle'>1. First Solar Spark</div>"
      "    <div class='mlore' id='mLore'></div>"
      "    <div class='req-list' id='mReqs'></div>"
      "  </div></div>"
      "  <div class='top-mid'>"
      "    <button class='season-pill' id='btnSeason' title='Click to cycle Tidal Ley-Season'>&#9728; Golden Dawn · Solar +60%</button>"
      "    <div class='ess-pill' id='essPill'>&#10022; 80 Essence</div>"
      "  </div>"
      "  <div class='top-right'>"
      "    <button class='chip teal' id='btnForecast'>T · Multiverse Forecast</button>"
      "    <button class='chip gold' id='btnProofHud'>L · 4.15h Z3 Proof</button>"
      "    <button class='chip' id='btnLoadMega'>Load Sky-Catapult Demo</button>"
      "    <button class='chip' id='btnSound'>Sound: On</button>"
      "    <button class='chip' id='btnMenu'>Menu</button>"
      "  </div>"
      "  <div class='fc-toast panel' id='fcToast'>"
      "    <div class='eyebrow'>DATOM.DB.MULTIVERSE · 60s FORECAST</div>"
      "    <div class='mono' id='fcBody' style='margin-top:6px'></div>"
      "  </div>"
      "  <div class='dock'>"
      "    <div class='hover-tip' id='hoverTip'>Left-Click: Place · R: Rotate · Right-Click: Remove · WASD: Pan · Q/E: Orbit · T: Multiverse Forecast</div>"
      "    <div class='toolbar' id='toolbar'></div>"
      "  </div>"
      "</div>"

      "<div class='modal' id='proofModal'><div class='mcard'>"
      "  <div class='mhdr'><div><div style='font-size:21px;font-weight:900;color:#fffdf6'>3-Tier Efficient 4-Hour Thrill Proof Ecosystem</div><div style='font-size:12px;color:#cbd5e1;margin-top:2px' id='proofSub'></div></div><button class='chip' onclick='closeProof()'>Close</button></div>"
      "  <div class='lgrid'>"
      "    <div class='lbox'><div class='lh'>249-Minute (4.15h) Thrill &amp; Csikszentmihalyi Flow Curve</div><div id='proofCurveSvg'></div><div class='mono' id='proofMeta' style='margin-top:8px'></div></div>"
      "    <div class='lbox'><div class='lh'>Z3 5.1.0 Formal Proof &amp; 5 Bounded MTL Laws</div><div class='mono' id='proofLaws'></div></div>"
      "  </div>"
      "  <div class='lgrid' style='margin-top:12px'>"
      "    <div class='lbox'><div class='lh'>Tier 1 Recipe-DAG &amp; Tier 2 Interval-Arithmetic Seasonal Bounds</div><div class='mono' id='proofTier12'></div></div>"
      "    <div class='lbox'><div class='lh'>Tier 3 Concrete datom.db.multiverse Spot-Checks</div><div class='mono' id='proofTier3'></div></div>"
      "  </div>"
      "</div></div>"

      "<script>\n"
      "const DATA = " data-json ";\n"
      "const SH_SHADOW_VS = " (js-str csh/shadow-vs) ";\n"
      "const SH_SHADOW_FS = " (js-str csh/shadow-fs) ";\n"
      "const SH_OUTLINE_VS = " (js-str csh/outline-vs) ";\n"
      "const SH_OUTLINE_FS = " (js-str csh/outline-fs) ";\n"
      "const SH_SKY_VS = " (js-str csh/sky-vs) ";\n"
      "const SH_SKY_FS = " (js-str csh/sky-fs) ";\n"
      "const SH_TOON_VS = " (js-str csh/toon-vs) ";\n"
      "const SH_TOON_FS = " (js-str csh/toon-fs) ";\n"
      "const SH_POST_VS = " (js-str csh/post-vs) ";\n"
      "const SH_BLOOM_EXT = " (js-str csh/bloom-extract-fs) ";\n"
      "const SH_BLOOM_BLUR = " (js-str csh/bloom-blur-fs) ";\n"
      "const SH_COMP_FS = " (js-str csh/composite-fs) ";\n"
      base-mjs/math-and-meshes-js
      fmjs/factory-meshes-js
      "
// ── WebGL2 Cel-Shaded Pipeline Setup ────────────────────────────────────────
const canvas = document.getElementById('gl');
const gl = canvas.getContext('webgl2', {antialias:false, alpha:false, preserveDrawingBuffer:true});
if(!gl) { document.body.innerHTML='<div style=\"padding:40px;font-size:20px\">WebGL2 required.</div>'; throw new Error('No WebGL2'); }

function compileProg(vsSrc, fsSrc) {
  const mk=(t,s)=>{ const o=gl.createShader(t); gl.shaderSource(o,s); gl.compileShader(o);
    if(!gl.getShaderParameter(o,gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(o)); return o; };
  const p=gl.createProgram(); gl.attachShader(p,mk(gl.VERTEX_SHADER,vsSrc)); gl.attachShader(p,mk(gl.FRAGMENT_SHADER,fsSrc));
  gl.linkProgram(p); if(!gl.getProgramParameter(p,gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p));
  const u={}; const n=gl.getProgramParameter(p,gl.ACTIVE_UNIFORMS);
  for(let i=0;i<n;i++){ const info=gl.getActiveUniform(p,i); u[info.name.replace(/\\[0\\]$/,'')]=gl.getUniformLocation(p,info.name); }
  return {p, u};
}

const PROG = {
  shadow:  compileProg(SH_SHADOW_VS, SH_SHADOW_FS),
  outline: compileProg(SH_OUTLINE_VS, SH_OUTLINE_FS),
  sky:     compileProg(SH_SKY_VS, SH_SKY_FS),
  toon:    compileProg(SH_TOON_VS, SH_TOON_FS),
  bExt:    compileProg(SH_POST_VS, SH_BLOOM_EXT),
  bBlur:   compileProg(SH_POST_VS, SH_BLOOM_BLUR),
  comp:    compileProg(SH_POST_VS, SH_COMP_FS)
};
const EMPTY_VAO = gl.createVertexArray();
const FM = buildFactoryMeshes(gl);
const SFX = new FactoryAudio();

const SHADOW_RES = 2048;
const shadowTex = gl.createTexture();
gl.bindTexture(gl.TEXTURE_2D, shadowTex);
gl.texImage2D(gl.TEXTURE_2D,0,gl.DEPTH_COMPONENT24,SHADOW_RES,SHADOW_RES,0,gl.DEPTH_COMPONENT,gl.UNSIGNED_INT,null);
gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST);
gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST);
gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
const shadowFbo = gl.createFramebuffer();
gl.bindFramebuffer(gl.FRAMEBUFFER, shadowFbo);
gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.DEPTH_ATTACHMENT,gl.TEXTURE_2D,shadowTex,0);
gl.drawBuffers([gl.NONE]); gl.readBuffer(gl.NONE);
gl.bindFramebuffer(gl.FRAMEBUFFER,null);

const hasFloatFBO = !!gl.getExtension('EXT_color_buffer_float');
let sceneFbo=null, sceneCol=null, sceneDepth=null, bloomFbos=[], bloomTexs=[], fbW=0, fbH=0;
function resizeFBOs(w,h) {
  if(w===fbW && h===fbH && sceneFbo) return;
  fbW=Math.max(2,w); fbH=Math.max(2,h);
  const intFmt=hasFloatFBO?gl.RGBA16F:gl.RGBA8, pixType=hasFloatFBO?gl.HALF_FLOAT:gl.UNSIGNED_BYTE;
  const mk=(tw,th)=>{ const t=gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D,t);
    gl.texImage2D(gl.TEXTURE_2D,0,intFmt,tw,th,0,gl.RGBA,pixType,null);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE); return t; };
  if(sceneFbo){ gl.deleteFramebuffer(sceneFbo); gl.deleteTexture(sceneCol); gl.deleteRenderbuffer(sceneDepth); }
  bloomFbos.forEach(f=>gl.deleteFramebuffer(f)); bloomTexs.forEach(t=>gl.deleteTexture(t));
  sceneCol=mk(fbW,fbH);
  sceneDepth=gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER,sceneDepth);
  gl.renderbufferStorage(gl.RENDERBUFFER,gl.DEPTH_COMPONENT24,fbW,fbH);
  sceneFbo=gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER,sceneFbo);
  gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,sceneCol,0);
  gl.framebufferRenderbuffer(gl.FRAMEBUFFER,gl.DEPTH_ATTACHMENT,gl.RENDERBUFFER,sceneDepth);
  bloomFbos=[]; bloomTexs=[];
  const bw=Math.max(2,fbW>>1), bh=Math.max(2,fbH>>1);
  for(let i=0;i<2;i++){ const t=mk(bw,bh), f=gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER,f); gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,t,0);
    bloomFbos.push(f); bloomTexs.push(t); }
  gl.bindFramebuffer(gl.FRAMEBUFFER,null);
}

// ── Build Static Cel-Shaded Floating Fantasy Valley ─────────────────────────
const riverSet = new Set(DATA.river.map(p=>p[0]+','+p[1]));
const veinMap = {}; for(const v of DATA.veins) veinMap[v.x+','+v.z] = v.item;

function buildValleyMeshes() {
  const solidMB=new MeshBuilder(), folMB=new MeshBuilder(), waterMB=new MeshBuilder(), fallMB=new MeshBuilder();
  const grassA=[0.30,0.74,0.36], grassB=[0.36,0.80,0.40], dirt=[0.66,0.46,0.32], cliff=[0.42,0.34,0.36];
  const wat=[0.12,0.76,0.86], bark=[0.44,0.28,0.18], fol1=[0.20,0.74,0.38], fol2=[0.42,0.88,0.42];
  for(let z=0;z<DATA.height;z++) {
    for(let x=0;x<DATA.width;x++) {
      const fx=x+0.5, fz=z+0.5, key=x+','+z;
      const isRiv = riverSet.has(key);
      const checker = ((x+z)%2===0);
      if(isRiv) {
        solidMB.addBox(fx,-0.24,fz, 1.0,0.12,1.0, [0.22,0.46,0.54]);
        waterMB.addQuad([fx-0.5,-0.08,fz+0.5],[fx+0.5,-0.08,fz+0.5],[fx+0.5,-0.08,fz-0.5],[fx-0.5,-0.08,fz-0.5], wat);
        if(z===0) {
          fallMB.addQuad([fx-0.5,-4.5,0],[fx+0.5,-4.5,0],[fx+0.5,-0.08,0],[fx-0.5,-0.08,0], wat);
          fallMB.addQuad([fx+0.5,-4.5,0],[fx-0.5,-4.5,0],[fx-0.5,-0.08,0],[fx+0.5,-0.08,0], wat);
        }
        if(z===DATA.height-1) {
          fallMB.addQuad([fx-0.5,-4.5,DATA.height],[fx+0.5,-4.5,DATA.height],[fx+0.5,-0.08,DATA.height],[fx-0.5,-0.08,DATA.height], wat);
          fallMB.addQuad([fx+0.5,-4.5,DATA.height],[fx-0.5,-4.5,DATA.height],[fx-0.5,-0.08,DATA.height],[fx+0.5,-0.08,DATA.height], wat);
        }
      } else {
        const gCol = checker ? grassA : grassB;
        solidMB.addBevelSlab(fx,-0.24,fz, 0.985,0.24,0.985, 0.03, gCol, dirt);
      }
      // Sculpted floating island underside cliffs around perimeter & deep core
      const edge = (x===0||z===0||x===DATA.width-1||z===DATA.height-1);
      if(edge || ((x+z)%2===0)) {
        const seed = Math.abs(Math.sin(x*12.7+z*31.3));
        const d = edge ? (1.4+seed*1.2) : (2.2+seed*1.4);
        solidMB.addFrustum(fx,-0.24-d,fz, 0.14+seed*0.2, 0.72, d, 6, cliff, cliff, seed*3.1);
      }
    }
  }
  // Lush Ghibli Cel-Shaded Trees around perimeter!
  for(const [tx,tz] of DATA.trees) {
    const fx=tx+0.5, fz=tz+0.5, sc=0.95+Math.abs(Math.sin(tx*7+tz*13))*0.35;
    solidMB.addFrustum(fx,0,fz, 0.13*sc,0.08*sc,0.90*sc, 6, bark, bark);
    folMB.addGeoSphere(fx, 1.15*sc, fz, 0.56*sc,0.48*sc,0.56*sc, fol1, 4,7, 0.4);
    folMB.addGeoSphere(fx+0.25*sc, 1.48*sc, fz+0.15*sc, 0.40*sc,0.36*sc,0.40*sc, fol2, 4,6, 0.4);
    folMB.addGeoSphere(fx-0.22*sc, 1.05*sc, fz-0.18*sc, 0.36*sc,0.30*sc,0.36*sc, fol2, 3,6, 0.4);
  }
  return {solid:solidMB.upload(gl), foliage:folMB.upload(gl), water:waterMB.upload(gl), falls:fallMB.upload(gl)};
}
const VALLEY = buildValleyMeshes();

// ── Live Factory Simulation State ───────────────────────────────────────────
const DIR_D = {n:[0,-1], e:[1,0], s:[0,1], w:[-1,0]};
const DIR_ROT = {e:0, s:-Math.PI*0.5, w:Math.PI, n:Math.PI*0.5};
const TURN_L = {n:'w', w:'s', s:'e', e:'n'}, TURN_R = {n:'e', e:'s', s:'w', w:'n'};
const DIRS = ['e','s','w','n'];

let inTitle = true;
let selectedTool = 'belt';
let buildDirIdx = 0;
let hoverTile = null;
let seasonIdxOverride = null;
let forecastBeacons = [];
let particles = [];
let camera = { tx: 9.5, tz: 6.5, yaw: 0.34, pitch: 0.62, dist: 21.5 };
const keysDown = new Set();

let fac = { tick:0, essence:120, delivered:{}, mIdx:0, grid:{}, airborne:[] };

function putM(kind, x, z, dir='e', recipe=null) {
  const key = x+','+z;
  if(x<0||x>=DATA.width||z<0||z>=DATA.height||riverSet.has(key)) return false;
  if(x===DATA.spire[0] && z===DATA.spire[1] && kind!=='spire') return false;
  fac.grid[key] = {kind, x, z, dir, progress:0, inv:{}, out:null, splitIdx:0, debt:0, recipe};
  return true;
}

function loadStarterFactory() {
  fac = { tick:0, essence:120, delivered:{}, mIdx:0, grid:{}, airborne:[] };
  forecastBeacons = [];
  putM('spire', DATA.spire[0], DATA.spire[1], 'e');
  // Live Starter Solar Line + Tuning Fork Resonance Chord!
  putM('extractor', 3, 4, 'e');
  putM('belt', 4, 4, 'e'); putM('belt', 5, 4, 's'); putM('belt', 5, 5, 's'); putM('belt', 5, 6, 'e');
  putM('crucible', 6, 6, 'e', 'sun-ingot');
  putM('tuning-pylon', 6, 5, 'e');
  putM('belt', 7, 6, 'e');
  updateMilestoneHUD();
}

function loadAct3Megafactory() {
  loadStarterFactory();
  fac.essence = 420;
  // 2nd Solar Extractor + Lunar Mooniron Line -> Astral Gear Crucible!
  putM('extractor', 3, 3, 's');
  putM('extractor', 3, 9, 'e');
  putM('belt', 4, 9, 'e'); putM('crucible', 5, 9, 'e', 'moon-plate');
  putM('tuning-pylon', 5, 10, 'e');
  putM('belt', 6, 9, 'n'); putM('belt', 6, 8, 'n'); putM('belt', 6, 7, 'e');
  putM('crucible', 7, 7, 'e', 'astral-gear');
  putM('belt', 8, 7, 'n');
  // Aether Blossom Line -> Mana Thread!
  putM('extractor', 7, 2, 's'); putM('crucible', 7, 3, 's', 'mana-thread');
  putM('tuning-pylon', 6, 3, 'e');
  putM('belt', 7, 4, 's'); putM('belt', 7, 5, 'e'); putM('belt', 8, 5, 's');
  // Across the River: Obsidian -> Dissonance Condenser -> SKY-CATAPULT ARC OVER TURQUOISE RIVER -> Catcher Bowl!
  putM('extractor', 14, 3, 'w');
  putM('condenser', 13, 3, 'w', 'void-glass');
  putM('catapult', 12, 3, 'w');
  putM('catcher', 8, 3, 's');
  putM('belt', 8, 4, 's');
  // Starlight -> Chrono-Loom + 2nd Sky-Catapult across southern river!
  putM('extractor', 16, 9, 'w');
  putM('chrono-loom', 15, 9, 'w', 'sun-ingot');
  putM('belt', 14, 9, 'w');
  putM('catapult', 13, 9, 'w');
  putM('catcher', 9, 9, 'n');
  putM('silo', 9, 8, 'n');
  putM('belt', 9, 7, 'n'); putM('belt', 9, 6, 'w');
  // Warm up 120 ticks so glowing items & airborne Sky-Catapult arcs are ALREADY flying!
  for(let i=0;i<120;i++) stepFactory();
  updateMilestoneHUD();
}

function getSeason() {
  const idx = seasonIdxOverride !== null ? seasonIdxOverride : (Math.floor(fac.tick / 900) % DATA.seasons.length);
  return DATA.seasons[idx];
}

function elemOf(m) {
  if(m.kind==='extractor') { const v=veinMap[m.x+','+m.z]; return v ? DATA.items[v].element : 'solar'; }
  if(m.recipe && DATA.recipes[m.recipe]) return DATA.recipes[m.recipe].element;
  const md = DATA.machines.find(x=>x.id===m.kind);
  return md ? md.element : 'aether';
}

function harmonyAt(m) {
  let bonus=0, chords=0, diss=0;
  const myEl = elemOf(m);
  for(const [dx,dz] of [[0,-1],[1,0],[0,1],[-1,0]]) {
    const nb = fac.grid[(m.x+dx)+','+(m.z+dz)];
    if(!nb) continue;
    const ne = elemOf(nb);
    if(nb.kind==='tuning-pylon') { bonus+=0.55; chords++; }
    else if((myEl==='solar'&&ne==='aether')||(myEl==='lunar'&&ne==='aether')||(myEl==='aether'&&(ne==='solar'||ne==='lunar'))||ne==='chrono') { bonus+=0.25; chords++; }
    else if((myEl==='solar'&&ne==='lunar')||(myEl==='lunar'&&ne==='solar')||myEl==='void'||ne==='void') { bonus=Math.max(-0.25,bonus-0.12); diss++; }
  }
  return {bonus, chords, diss};
}

function matchRecipe(kind, inv, pref) {
  const ok = (rk) => { const r=DATA.recipes[rk]; return r && Object.entries(r.inputs).every(([k,q])=>(inv[k]||0)>=q); };
  if(pref && ok(pref)) return pref;
  for(const [rk, rv] of Object.entries(DATA.recipes)) {
    if((rv.machine===kind || (kind==='crucible'&&rv.machine==='crucible')) && ok(rk)) return rk;
  }
  return null;
}

function pushItem(tx, tz, item, season) {
  const dst = fac.grid[tx+','+tz];
  if(!dst) return false;
  if(dst.kind==='spire') {
    fac.delivered[item] = (fac.delivered[item]||0) + 1;
    fac.essence += Math.round((DATA.items[item]?.essence||1) * season['essence-mult']);
    spawnP(tx+0.5, 2.3, tz+0.5, 0, 1.5, 0, DATA.items[item]?.color||[1,0.9,0.4], 0.08, 0.7);
    return true;
  }
  if(dst.kind==='belt'||dst.kind==='splitter'||dst.kind==='catapult'||dst.kind==='catcher') {
    if(!dst.out) { dst.out=item; dst.progress=0; return true; }
    return false;
  }
  if(dst.kind==='crucible'||dst.kind==='condenser'||dst.kind==='chrono-loom') {
    if((dst.inv[item]||0) < 4) { dst.inv[item]=(dst.inv[item]||0)+1; return true; }
    return false;
  }
  if(dst.kind==='silo') {
    const tot = Object.values(dst.inv).reduce((a,b)=>a+b,0);
    if(tot < 32) { dst.inv[item]=(dst.inv[item]||0)+1; return true; }
    return false;
  }
  return false;
}

function spawnP(x,y,z, vx,vy,vz, col, size, life) {
  if(particles.length > 260) particles.shift();
  particles.push({x,y,z, vx,vy,vz, col, size, life, maxLife:life});
}

function stepFactory() {
  const season = getSeason();
  // 1. Advance airborne parabolic Sky-Catapult items!
  const nextAir = [];
  for(const ab of fac.airborne) {
    ab.t += 0.045 * season['belt-mult'];
    if(ab.t >= 1.0) {
      if(!pushItem(ab.to[0], ab.to[1], ab.item, season)) { ab.t = 0.99; nextAir.push(ab); }
    } else {
      const fx=ab.from[0]+0.5+(ab.to[0]-ab.from[0])*ab.t;
      const fz=ab.from[1]+0.5+(ab.to[1]-ab.from[1])*ab.t;
      const fy=0.45+Math.sin(ab.t*Math.PI)*2.4;
      if(fac.tick % 2 === 0) spawnP(fx,fy,fz, 0,0.2,0, DATA.items[ab.item]?.color||[1,0.8,0.3], 0.05, 0.35);
      nextAir.push(ab);
    }
  }
  fac.airborne = nextAir;

  // 2. Step machines
  for(const m of Object.values(fac.grid)) {
    const [dx,dz] = DIR_D[m.dir||'e'], tx=m.x+dx, tz=m.z+dz;
    const h = harmonyAt(m), hMult = Math.max(0.5, 1 + h.bonus);
    if(m.kind==='extractor') {
      const v = veinMap[m.x+','+m.z]; if(!v) continue;
      const vel = DATA.items[v].element;
      const sMult = vel==='solar'?season['solar-mult']:(vel==='lunar'?season['lunar-mult']:1.0);
      m.progress += 0.045 * sMult * hMult;
      if(m.progress >= 1.0) {
        if(pushItem(tx, tz, v, season)) m.progress -= 1.0; else m.progress = 1.0;
      }
    } else if(m.kind==='belt') {
      if(m.out) {
        m.progress += 0.095 * season['belt-mult'];
        if(m.progress >= 1.0) {
          if(pushItem(tx, tz, m.out, season)) { m.out=null; m.progress=0; } else m.progress=1.0;
        }
      }
    } else if(m.kind==='splitter') {
      if(m.out) {
        const ds=[m.dir, TURN_L[m.dir], TURN_R[m.dir]], si=m.splitIdx%3;
        for(let k=0;k<3;k++) {
          const d=ds[(si+k)%3], [odx,odz]=DIR_D[d];
          if(pushItem(m.x+odx, m.z+odz, m.out, season)) { m.out=null; m.splitIdx++; break; }
        }
      }
    } else if(m.kind==='catapult') {
      if(m.out) {
        let target=null;
        for(let dist=2;dist<=7;dist++) {
          const c=fac.grid[(m.x+dx*dist)+','+(m.z+dz*dist)];
          if(c && c.kind==='catcher') { target=[c.x,c.z]; break; }
        }
        if(target) { fac.airborne.push({item:m.out, from:[m.x,m.z], to:target, t:0}); m.out=null; }
      }
    } else if(m.kind==='catcher') {
      if(m.out && pushItem(tx, tz, m.out, season)) m.out=null;
    } else if(m.kind==='silo') {
      const ent = Object.entries(m.inv).find(([,q])=>q>0);
      if(ent && pushItem(tx, tz, ent[0], season)) m.inv[ent[0]]--;
    } else if(m.kind==='crucible'||m.kind==='condenser'||m.kind==='chrono-loom') {
      if(m.out) { if(pushItem(tx, tz, m.out, season)) m.out=null; continue; }
      const rk = matchRecipe(m.kind, m.inv, m.recipe);
      if(rk) {
        const r = DATA.recipes[rk];
        const mult = m.kind==='condenser' ? ((1+0.45*h.diss)*season['void-mult']) : (m.kind==='chrono-loom' ? hMult*1.4 : hMult);
        m.progress += (1.0 / r.ticks) * mult;
        if(m.progress >= 1.0) {
          for(const [ik,iq] of Object.entries(r.inputs)) m.inv[ik]-=iq;
          m.progress = 0;
          if(m.kind==='chrono-loom') { pushItem(tx, tz, rk, season); m.out=rk; m.debt++; }
          else m.out = rk;
        }
      }
    }
  }

  // 3. Milestone progression
  const curM = DATA.milestones[fac.mIdx];
  if(curM && Object.entries(curM.requires).every(([k,q])=>(fac.delivered[k]||0)>=q)) {
    fac.mIdx = Math.min(DATA.milestones.length-1, fac.mIdx+1);
    SFX.milestone();
    updateMilestoneHUD();
  }
  fac.tick++;
}

// ── HUD, Toolbar & Live 4-Hour Z3 Proof Lab ─────────────────────────────────
function updateMilestoneHUD() {
  const m = DATA.milestones[fac.mIdx] || DATA.milestones[DATA.milestones.length-1];
  document.getElementById('mAct').textContent = m['act-name'].toUpperCase();
  document.getElementById('mTitle').textContent = m.title;
  document.getElementById('mLore').textContent = m.lore;
  document.getElementById('mReqs').innerHTML = Object.entries(m.requires).map(([k,q])=>{
    const have = fac.delivered[k]||0, it = DATA.items[k]||{name:k,color:[1,1,1]};
    const c = `rgb(${Math.round(it.color[0]*255)},${Math.round(it.color[1]*255)},${Math.round(it.color[2]*255)})`;
    return `<div class='req-pill ${have>=q?'done':''}'><span class='dot' style='background:${c}'></span>${it.name}: ${have}/${q}</div>`;
  }).join('');
  const s = getSeason();
  document.getElementById('btnSeason').innerHTML = `&#10022; ${s.name}`;
  document.getElementById('essPill').innerHTML = `&#10022; ${fac.essence}e`;
}

function renderToolbar() {
  document.getElementById('toolbar').innerHTML = DATA.machines.map(m =>
    `<button class='tool ${selectedTool===m.id?'active':''}' onclick='selectTool(\"${m.id}\")' title='${m.desc}'><span>${m.name}</span><small>[${m.key}] ${m.cost}e</small></button>`
  ).join('');
}
function selectTool(id) { selectedTool=id; renderToolbar(); }

function openProofModal() {
  const p = DATA.proof, t1 = p['tier1-dag'], t2 = p['tier2-horizon'], t3 = p['tier3-multiverse'], z3 = t2['z3-proof'];
  document.getElementById('proofSub').textContent =
    `Proven in ${p['total-proof-ms']} ms · ${p['duration-hours']}h (${p['duration-minutes']} min) · SHA-256: ${p['certificate-sha256']}`;
  // 18-Milestone 249-Minute Thrill & Flow Curve SVG
  const pts = t2.curve.map((c,i)=>({x:26+i*22, y:168-(c.thrill/100)*136, t:c.thrill, act:c.act}));
  const poly = pts.map(q=>`${q.x},${q.y.toFixed(1)}`).join(' ');
  const floorY = (168-(65/100)*136).toFixed(1);
  const dots = pts.map((q,i)=>`<circle cx='${q.x}' cy='${q.y.toFixed(1)}' r='3.8' fill='#ffe07d' stroke='#221730' stroke-width='1.5'/>`).join('');
  document.getElementById('proofCurveSvg').innerHTML =
    `<svg viewBox='0 0 430 190' style='width:100%;max-height:195px'>` +
    `<line x1='20' y1='${floorY}' x2='415' y2='${floorY}' stroke='#6ee7b7' stroke-dasharray='4 3' stroke-width='1.2'/>` +
    `<text x='24' y='${Number(floorY)+12}' fill='#6ee7b7' font-size='9'>MTL Thrill Floor (>= 65.0)</text>` +
    `<polyline points='${poly}' fill='none' stroke='#ffd873' stroke-width='2.8'/>${dots}` +
    `<text x='24' y='184' fill='#94a3b8' font-size='9'>0m (Act I)</text><text x='195' y='184' fill='#94a3b8' font-size='9'>125m (Act IV)</text><text x='355' y='184' fill='#94a3b8' font-size='9'>249m (4.15h)</text></svg>`;
  document.getElementById('proofMeta').innerHTML =
    `Min Thrill: <b class='ok'>${p['min-thrill']}</b> · Avg Thrill: <b class='ok'>${p['avg-thrill']}</b> · Max Flow Gap: <b>${t2['max-flow-gap']}</b> (<=0.65)`;
  document.getElementById('proofLaws').innerHTML =
    `<div class='ok'>&#10003; Z3 5.1.0 (${z3.solver}): ${z3.result.toUpperCase()} (${z3.obligations} obligations in ${(z3['elapsed-us']/1000).toFixed(1)} ms)</div><br>` +
    t2['mtl-laws'].map(l=>`<span class='ok'>&#10003;</span> <b>${l.id}</b><br>&nbsp;&nbsp;${l.formula} &rarr; <b>${l.value}</b>`).join('<br>');
  const sb = t2['seasonal-bounds'];
  document.getElementById('proofTier12').innerHTML =
    `<b>Tier 1 DAG (${(t1['elapsed-us']/1000).toFixed(2)} ms):</b> ${t1['total-items']} items, ${t1['total-recipes']} recipes, depth ${t1['max-dag-depth']}, ${t1['distinct-mechanics']} mechanics.<br>` +
    `1 Sovereign Crown = <b>${t1['sovereign-crown-total-raw']}</b> raw ores across all 5 veins.<br><br>` +
    `<b>Tier 2 Interval-Arithmetic Seasonal Bounds:</b><br>` +
    `Unbuffered Solar: [${sb['unbuffered-solar'][0]}, ${sb['unbuffered-solar'][1]}] &rarr; Silo-Buffered: <b class='ok'>[${sb['silo-buffered-solar'][0]}, ${sb['silo-buffered-solar'][1]}]</b> (${sb['variance-reduction-pct']}% variance crushed!)`;
  document.getElementById('proofTier3').innerHTML =
    `<b>Concrete datom.db.multiverse Verification (${(t3['elapsed-us']/1000).toFixed(0)} ms):</b><br>` +
    `<span class='ok'>&#10003;</span> Harmonic Chord Boost: ${t3['harmonic-chord-boost']['base-ingots']} &rarr; <b>${t3['harmonic-chord-boost']['chord-ingots']}</b> ingots (${t3['harmonic-chord-boost'].ratio}x)<br>` +
    `<span class='ok'>&#10003;</span> Sky-Catapult River Crossing: <b>${t3['sky-catapult-river']['void-glass-delivered']}</b> Void-Glass arced across river!<br>` +
    `<span class='ok'>&#10003;</span> Chrono-Loom Duplication: <b>${t3['chrono-loom-duplication']['sun-ingots-yielded']}</b> future-duplicated ingots!`;
  document.getElementById('proofModal').classList.add('show');
}
function closeProof() { document.getElementById('proofModal').classList.remove('show'); }

async function runForecast() {
  SFX.forecast();
  const toast = document.getElementById('fcToast'), body = document.getElementById('fcBody');
  toast.classList.add('show'); body.textContent = 'Forking datom.db.multiverse & simulating 240 ticks ahead...';
  try {
    const r = await fetch('/api/forecast', {
      method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify({machines: Object.values(fac.grid)})
    });
    const d = await r.json();
    forecastBeacons = d.hotspots || [];
    const rates = Object.entries(d['projected-per-min']||{}).map(([k,v])=>`• ${DATA.items[k]?.name||k}: <b>${v.toFixed(0)}/min</b>`).join('<br>') || '• No spire deliveries yet';
    const hs = forecastBeacons.length ? `<br><span style='color:#fca5a5'>Bottlenecks (${forecastBeacons.length}):</span><br>` + forecastBeacons.slice(0,4).map(h=>`• (${h.x},${h.z}) ${h.kind}`).join('<br>') : '<br><span class=\"ok\">✓ Zero bottlenecks!</span>';
    body.innerHTML = `Solved in <b>${(d['elapsed-us']/1000).toFixed(1)} ms</b> (zero-copy fork)<br>${rates}${hs}`;
  } catch(e) { body.textContent = 'Forecast unavailable: '+e; }
}

// ── Rendering (Inverted-Hull Ink Outlines + 3-Band Cel-Shading!) ────────────
let curVP = M4.id(), curInvVP = M4.id(), curCamPos = [0,10,10];

function drawMesh(prog, mesh, model, matMode=0, tint=[1,1,1,1], emissive=[0,0,0]) {
  if(!mesh || mesh.count===0) return;
  const u = prog.u;
  gl.uniformMatrix4fv(u.uModel, false, model);
  if(u.uMatMode !== undefined) gl.uniform1i(u.uMatMode, matMode);
  if(u.uTint !== undefined) gl.uniform4fv(u.uTint, tint);
  if(u.uEmissive !== undefined) gl.uniform3fv(u.uEmissive, emissive);
  gl.bindVertexArray(mesh.vao);
  gl.drawElements(gl.TRIANGLES, mesh.count, mesh.type, 0);
}

function drawHeroGeometry(prog, t, mode) {
  // mode: 'shadow' | 'outline' | 'toon'
  const isOut = (mode==='outline'), isSh = (mode==='shadow');
  const idM = M4.id();
  if(!isOut) drawMesh(prog, VALLEY.solid, idM, 0);
  drawMesh(prog, VALLEY.foliage, idM, 1);

  // 5 Elemental Crystal Veins
  for(const v of DATA.veins) {
    const it = DATA.items[v.item];
    drawMesh(prog, FM.vein, M4.trs(v.x+0.5, 0, v.z+0.5, 0, (v.x*1.7+v.z), 0, 1,1,1), 0, [it.color[0],it.color[1],it.color[2],1], [it.color[0]*0.25,it.color[1]*0.25,it.color[2]*0.25]);
  }

  // All 11 Placed Animated Fantasy Machines!
  for(const m of Object.values(fac.grid)) {
    const fx=m.x+0.5, fz=m.z+0.5, rot=DIR_ROT[m.dir||'e']||0;
    if(m.kind==='spire') {
      const hSc = 1.0 + Math.min(0.6, fac.mIdx * 0.04);
      drawMesh(prog, FM.spire, M4.trs(fx,0,fz, 0,0,0, 1,hSc,1), 0);
      if(!isOut && !isSh) {
        drawMesh(prog, FM.itemGem, M4.trs(fx, 2.75*hSc+Math.sin(t*2.6)*0.12, fz, 0,t*1.5,0, 1.9,1.9,1.9), 5, [1.5,1.25,0.45,1], [0.4,0.3,0.1]);
        drawMesh(prog, FM.haloRing, M4.trs(fx, 2.75*hSc, fz, t*0.8,t*1.1,0.4, 1.1,1.1,1.1), 5, [1.3,1.0,0.38,1]);
      }
    } else if(m.kind==='belt') {
      drawMesh(prog, FM.belt, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      if(!isOut && !isSh) {
        const sh = ((t*1.5)%1)*0.36 - 0.18;
        const [dx,dz]=DIR_D[m.dir||'e'];
        drawMesh(prog, FM.beltChevron, M4.trs(fx+dx*sh, 0.01, fz+dz*sh, 0,rot,0, 1,1,1), 5, [0.35,1.5,1.4,1]);
      }
    } else if(m.kind==='extractor') {
      drawMesh(prog, FM.extractor, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      drawMesh(prog, FM.drill, M4.trs(fx, 0.08+Math.sin(t*12+m.x)*0.07, fz, 0,t*5,0, 1,1,1), 0);
    } else if(m.kind==='crucible') {
      drawMesh(prog, FM.crucible, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      if(!isOut && !isSh) drawMesh(prog, FM.brew, M4.trs(fx, Math.sin(t*6+m.x)*0.02, fz, 0,0,0, 1,1,1), 5, [1.6,1.15,0.38,1]);
    } else if(m.kind==='splitter') {
      drawMesh(prog, FM.splitter, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
    } else if(m.kind==='tuning-pylon') {
      drawMesh(prog, FM.pylon, M4.trs(fx,0,fz, 0,t*0.6,0, 1,1,1), 0);
      if(!isOut && !isSh) {
        const ps = 0.92 + 0.08*Math.sin(t*4.5+m.x);
        drawMesh(prog, FM.chordRing, M4.trs(fx, 0.08, fz, 0,t*1.2,0, ps,1,ps), 5, [0.35,1.75,1.65,0.85]);
      }
    } else if(m.kind==='condenser') {
      drawMesh(prog, FM.condenser, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      drawMesh(prog, FM.voidPrism, M4.trs(fx, 1.15+Math.sin(t*3.8)*0.10, fz, 0,t*2.4,0, 1,1,1), isOut?0:5, [1.4,0.45,2.2,1]);
    } else if(m.kind==='catapult') {
      drawMesh(prog, FM.catapultBase, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      const kick = Math.abs(Math.sin(t*3.5+m.x))*0.55;
      drawMesh(prog, FM.catapultArm, M4.trs(fx+0.12, 0.56, fz, 0,rot,-kick, 1,1,1), 0);
    } else if(m.kind==='catcher') {
      drawMesh(prog, FM.catcher, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
    } else if(m.kind==='silo') {
      drawMesh(prog, FM.silo, M4.trs(fx,0,fz, 0,0,0, 1,1,1), 0);
    } else if(m.kind==='chrono-loom') {
      drawMesh(prog, FM.chronoLoom, M4.trs(fx,0,fz, 0,rot,0, 1,1,1), 0);
      if(!isOut && !isSh) drawMesh(prog, FM.haloRing, M4.trs(fx, 1.28, fz, t*1.8,t*1.4,0, 0.72,0.72,0.72), 5, [1.8,1.5,0.5,1]);
    }

    // Moving 3D Glowing Arcane Items gliding along belts & machines!
    if(m.out) {
      const it = DATA.items[m.out] || {color:[1,0.8,0.3]};
      const [dx,dz]=DIR_D[m.dir||'e'], off=(m.kind==='belt' ? (m.progress-0.5)*0.85 : 0);
      const iy = m.kind==='belt' ? 0.36 : 0.92;
      drawMesh(prog, FM.itemGem, M4.trs(fx+dx*off, iy, fz+dz*off, 0,t*2.5,0, 1.15,1.15,1.15), isOut?0:5,
               [it.color[0]*1.35,it.color[1]*1.35,it.color[2]*1.35,1]);
    }
  }

  // Airborne Parabolic 3D Items SOARING OVER THE TURQUOISE RIVER from Sky-Catapults!!
  for(const ab of fac.airborne) {
    const it = DATA.items[ab.item] || {color:[1,0.85,0.35]};
    const fx = ab.from[0]+0.5 + (ab.to[0]-ab.from[0])*ab.t;
    const fz = ab.from[1]+0.5 + (ab.to[1]-ab.from[1])*ab.t;
    const fy = 0.55 + Math.sin(ab.t*Math.PI) * 2.65;
    drawMesh(prog, FM.itemGem, M4.trs(fx, fy, fz, t*5,t*6,0, 1.45,1.45,1.45), isOut?0:5,
             [it.color[0]*1.55,it.color[1]*1.55,it.color[2]*1.55,1]);
  }
}

// ── Main Frame Loop ─────────────────────────────────────────────────────────
let lastT = performance.now(), simAcc = 0, fCount = 0;
function frame(now) {
  requestAnimationFrame(frame);
  const dt = Math.min(0.05, (now-lastT)*0.001); lastT = now; const t = now*0.001; fCount++;
  const dpr = Math.min(window.devicePixelRatio||1, 2);
  const cw = Math.floor(window.innerWidth*dpr), ch = Math.floor(window.innerHeight*dpr);
  if(canvas.width!==cw || canvas.height!==ch) { canvas.width=cw; canvas.height=ch; }
  resizeFBOs(cw, ch);

  // Camera Pan (WASD) & Orbit (Q/E)
  if(!inTitle) {
    const pSpd = 10.0 * dt;
    const fwdX=-Math.sin(camera.yaw), fwdZ=-Math.cos(camera.yaw), rgtX=Math.cos(camera.yaw), rgtZ=-Math.sin(camera.yaw);
    if(keysDown.has('KeyW')||keysDown.has('ArrowUp'))    { camera.tx+=fwdX*pSpd; camera.tz+=fwdZ*pSpd; }
    if(keysDown.has('KeyS')||keysDown.has('ArrowDown'))  { camera.tx-=fwdX*pSpd; camera.tz-=fwdZ*pSpd; }
    if(keysDown.has('KeyD')||keysDown.has('ArrowRight')) { camera.tx+=rgtX*pSpd; camera.tz+=rgtZ*pSpd; }
    if(keysDown.has('KeyA')||keysDown.has('ArrowLeft'))  { camera.tx-=rgtX*pSpd; camera.tz-=rgtZ*pSpd; }
    if(keysDown.has('KeyQ')) camera.yaw -= 1.2*dt;
    if(keysDown.has('KeyE')) camera.yaw += 1.2*dt;
    camera.tx = Math.max(1, Math.min(DATA.width-1, camera.tx));
    camera.tz = Math.max(1, Math.min(DATA.height-1, camera.tz));
  } else {
    camera.yaw = 0.34 + Math.sin(t*0.16)*0.36;
  }

  // Step Factory at 15 Hz simulation cadence
  simAcc += dt;
  while(simAcc >= 1/15) { stepFactory(); simAcc -= 1/15; }
  if(fCount % 15 === 0) updateMilestoneHUD();

  // Particles
  for(let i=particles.length-1;i>=0;i--) {
    const p=particles[i]; p.x+=p.vx*dt; p.y+=p.vy*dt; p.z+=p.vz*dt; p.life-=dt;
    if(p.life<=0) particles.splice(i,1);
  }

  const camPos = [
    camera.tx + Math.sin(camera.yaw)*Math.cos(camera.pitch)*camera.dist,
    Math.sin(camera.pitch)*camera.dist + 0.5,
    camera.tz + Math.cos(camera.yaw)*Math.cos(camera.pitch)*camera.dist
  ];
  curCamPos = camPos;
  const viewM = M4.lookAt(camPos, [camera.tx, 0.2, camera.tz], [0,1,0]);
  const projM = M4.persp(38*Math.PI/180, cw/ch, 0.2, 180.0);
  curVP = M4.mul(projM, viewM); curInvVP = M4.inv(curVP);

  const sunN = [-0.52, 0.62, -0.58];
  const lightVP = M4.mul(M4.ortho(-16,16,-16,16,2,65), M4.lookAt([10+sunN[0]*28, sunN[1]*28, 7+sunN[2]*28],[10,0,7],[0,1,0]));
  const season = getSeason();

  // PASS 1: 2048x2048 Shadow Map
  gl.bindFramebuffer(gl.FRAMEBUFFER, shadowFbo); gl.viewport(0,0,SHADOW_RES,SHADOW_RES); gl.clear(gl.DEPTH_BUFFER_BIT);
  gl.enable(gl.DEPTH_TEST); gl.enable(gl.CULL_FACE); gl.cullFace(gl.FRONT);
  gl.useProgram(PROG.shadow.p);
  gl.uniformMatrix4fv(PROG.shadow.u.uLightVP, false, lightVP);
  gl.uniform1f(PROG.shadow.u.uTime, t);
  drawHeroGeometry(PROG.shadow, t, 'shadow');
  gl.cullFace(gl.BACK);

  // PASS 2: Cel-Shaded Scene + Inverted-Hull Ink Outlines!
  gl.bindFramebuffer(gl.FRAMEBUFFER, sceneFbo); gl.viewport(0,0,fbW,fbH);
  gl.clearColor(0,0,0,1); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);

  // 2a. Stylized Cel-Banded Sky Dome
  gl.disable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE);
  gl.useProgram(PROG.sky.p);
  gl.uniformMatrix4fv(PROG.sky.u.uInvVP, false, curInvVP);
  gl.uniform3fv(PROG.sky.u.uCamPos, camPos);
  gl.uniform3fv(PROG.sky.u.uSkyTop, season['sky-top']);
  gl.uniform3fv(PROG.sky.u.uSkyHorizon, season['sky-horizon']);
  gl.uniform3fv(PROG.sky.u.uSunCol, season['sun-col']);
  gl.uniform1f(PROG.sky.u.uTime, t);
  gl.bindVertexArray(EMPTY_VAO); gl.drawArrays(gl.TRIANGLES, 0, 3);

  // 2b. 3-Band Quantized Cel-Shaded Toon Pass (with crisp silhouette comic ink contours!)
  gl.enable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE);
  gl.useProgram(PROG.toon.p);
  const tu = PROG.toon.u;
  gl.uniformMatrix4fv(tu.uVP, false, curVP);
  gl.uniformMatrix4fv(tu.uLightVP, false, lightVP);
  gl.uniform3fv(tu.uCamPos, camPos);
  gl.uniform3fv(tu.uSunDir, sunN);
  gl.uniform3fv(tu.uSunCol, season['sun-col']);
  gl.uniform3fv(tu.uShadowTint, season['shadow-tint']);
  gl.uniform3fv(tu.uFogCol, season['sky-horizon']);
  gl.uniform1f(tu.uTime, t);
  gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, shadowTex); gl.uniform1i(tu.uShadowMap, 0);
  drawHeroGeometry(PROG.toon, t, 'toon');

  // Transparent Water, Waterfalls, Hover Cursor, Bottleneck Beacons & Particles
  gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); gl.depthMask(false);
  drawMesh(PROG.toon, VALLEY.water, M4.id(), 2, [1,1,1,0.92]);
  drawMesh(PROG.toon, VALLEY.falls, M4.id(), 3, [1,1,1,0.85]);

  if(!inTitle && hoverTile) {
    const ok = !riverSet.has(hoverTile.x+','+hoverTile.z);
    drawMesh(PROG.toon, FM.cursor, M4.trs(hoverTile.x+0.5, 0.04, hoverTile.z+0.5, 0, Math.PI*0.25, 0, 1.05,1,1.05),
             5, ok?[1.6,1.35,0.42,0.9]:[2.0,0.25,0.25,0.9]);
  }
  for(const b of forecastBeacons) {
    const c = b.kind==='starved' ? [2.2,0.3,0.3,0.92] : [2.2,1.4,0.25,0.92];
    drawMesh(PROG.toon, FM.beacon, M4.trs(b.x+0.5, 1.65+Math.sin(t*7)*0.18, b.z+0.5, 0,t*3,0, 1,1,1), 5, c);
  }
  for(const p of particles) {
    const k=Math.max(0,p.life/p.maxLife), s=p.size*(0.4+0.6*k);
    drawMesh(PROG.toon, FM.particle, M4.trs(p.x,p.y,p.z, t*4,t*5,0, s,s,s), 5, [p.col[0]*1.4,p.col[1]*1.4,p.col[2]*1.4,k]);
  }
  gl.depthMask(true); gl.disable(gl.BLEND);

  // PASS 3: Subtle HDR Bloom + Crisp Storybook Tone Map
  gl.disable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE);
  const bw=Math.max(2,fbW>>1), bh=Math.max(2,fbH>>1);
  gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[0]); gl.viewport(0,0,bw,bh);
  gl.useProgram(PROG.bExt.p); gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, sceneCol);
  gl.uniform1i(PROG.bExt.u.uScene, 0); gl.bindVertexArray(EMPTY_VAO); gl.drawArrays(gl.TRIANGLES, 0, 3);
  gl.useProgram(PROG.bBlur.p); gl.uniform1i(PROG.bBlur.u.uTex, 0);
  for(let pass=0;pass<2;pass++) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[1]); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[0]);
    gl.uniform2f(PROG.bBlur.u.uDir, 1.6, 0); gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[0]); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[1]);
    gl.uniform2f(PROG.bBlur.u.uDir, 0, 1.6); gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0,0,cw,ch);
  gl.useProgram(PROG.comp.p);
  gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, sceneCol); gl.uniform1i(PROG.comp.u.uScene, 0);
  gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[0]); gl.uniform1i(PROG.comp.u.uBloom, 1);
  gl.drawArrays(gl.TRIANGLES, 0, 3);
}

// ── Ray-Plane Ground Picking & Interactive Controls ─────────────────────────
function pickTile(clientX, clientY) {
  const rect = canvas.getBoundingClientRect();
  const nx = ((clientX - rect.left)/rect.width)*2 - 1;
  const ny = 1 - ((clientY - rect.top)/rect.height)*2;
  const pNear = [nx, ny, -1, 1], pFar = [nx, ny, 1, 1];
  const unproj = (v) => {
    const m=curInvVP;
    const x=m[0]*v[0]+m[4]*v[1]+m[8]*v[2]+m[12]*v[3], y=m[1]*v[0]+m[5]*v[1]+m[9]*v[2]+m[13]*v[3],
          z=m[2]*v[0]+m[6]*v[1]+m[10]*v[2]+m[14]*v[3], w=m[3]*v[0]+m[7]*v[1]+m[11]*v[2]+m[15]*v[3];
    return [x/w, y/w, z/w];
  };
  const a=unproj(pNear), b=unproj(pFar), dy=b[1]-a[1];
  if(Math.abs(dy) < 1e-5) return null;
  const t = -a[1]/dy; if(t < 0) return null;
  const gx = Math.floor(a[0] + (b[0]-a[0])*t), gz = Math.floor(a[2] + (b[2]-a[2])*t);
  if(gx<0||gx>=DATA.width||gz<0||gz>=DATA.height) return null;
  return {x:gx, z:gz};
}

let isPlacing = false;
canvas.addEventListener('contextmenu', e => e.preventDefault());
canvas.addEventListener('mousemove', e => {
  hoverTile = pickTile(e.clientX, e.clientY);
  if(hoverTile && !inTitle) {
    const vein = veinMap[hoverTile.x+','+hoverTile.z];
    const ex = fac.grid[hoverTile.x+','+hoverTile.z];
    const dirName = DIRS[buildDirIdx].toUpperCase();
    document.getElementById('hoverTip').textContent =
      `(${hoverTile.x},${hoverTile.z}) ${vein?'['+DATA.items[vein].name+' Vein] ':''}${ex?'['+ex.kind+'] ':''}· Tool: ${selectedTool} (${dirName}) · R Rotate · Right-Click Erase · T Forecast`;
    if(isPlacing && selectedTool==='belt') {
      if(putM('belt', hoverTile.x, hoverTile.z, DIRS[buildDirIdx])) SFX.place();
    }
  }
});
canvas.addEventListener('mousedown', e => {
  SFX.unlock();
  if(inTitle) return;
  const tile = pickTile(e.clientX, e.clientY); if(!tile) return;
  if(e.button === 2) {
    if(!(tile.x===DATA.spire[0]&&tile.z===DATA.spire[1])) { delete fac.grid[tile.x+','+tile.z]; SFX.remove(); }
  } else if(e.button === 0) {
    isPlacing = true;
    if(putM(selectedTool, tile.x, tile.z, DIRS[buildDirIdx])) SFX.place();
  }
});
window.addEventListener('mouseup', ()=> isPlacing=false);
canvas.addEventListener('wheel', e => { camera.dist = Math.max(9, Math.min(38, camera.dist + e.deltaY*0.015)); }, {passive:true});

window.addEventListener('keydown', e => {
  SFX.unlock();
  keysDown.add(e.code);
  if(e.code==='KeyR' && !e.repeat) buildDirIdx = (buildDirIdx+1)%4;
  if(e.code==='KeyT' && !e.repeat) runForecast();
  if(e.code==='KeyL' && !e.repeat) openProofModal();
  if(e.code==='Escape' && !e.repeat) closeProof();
  const mHit = DATA.machines.find(m=>m.key === e.key);
  if(mHit) selectTool(mHit.id);
});
window.addEventListener('keyup', e => keysDown.delete(e.code));

function enterValley(mega=false) {
  inTitle = false;
  document.getElementById('titleOv').classList.add('hidden');
  document.getElementById('gameHud').classList.remove('hidden');
  if(mega) loadAct3Megafactory();
}
document.getElementById('btnStart').onclick = () => enterValley(false);
document.getElementById('btnDemoMega').onclick = () => enterValley(true);
document.getElementById('btnOpenProof').onclick = openProofModal;
document.getElementById('btnProofHud').onclick = openProofModal;
document.getElementById('btnForecast').onclick = runForecast;
document.getElementById('btnLoadMega').onclick = () => { loadAct3Megafactory(); SFX.milestone(); };
document.getElementById('btnSound').onclick = () => { SFX.muted=!SFX.muted; document.getElementById('btnSound').textContent=SFX.muted?'Sound: Off':'Sound: On'; };
document.getElementById('btnMenu').onclick = () => { inTitle=true; document.getElementById('titleOv').classList.remove('hidden'); document.getElementById('gameHud').classList.add('hidden'); };
document.getElementById('btnSeason').onclick = () => {
  seasonIdxOverride = seasonIdxOverride===null ? 1 : (seasonIdxOverride+1)%DATA.seasons.length;
  updateMilestoneHUD();
};

// Boot
document.getElementById('tProofBadge').innerHTML =
  `&#10003; Z3 5.1.0 PROVEN (${DATA.proof['tier2-horizon']['z3-proof'].result.toUpperCase()}) · ${DATA.proof['duration-hours']} HOURS CONTINUOUS THRILL · AVG ${DATA.proof['avg-thrill']}/100`;
renderToolbar();
loadStarterFactory();

// URL Query Modes (`?play=1`, `?mega=1`, `?proof=1`, `?season=N`) for direct testing & screenshots!
const params = new URLSearchParams(location.search);
if(params.has('season')) seasonIdxOverride = parseInt(params.get('season'), 10) % DATA.seasons.length;
if(params.get('mega') === '1') enterValley(true);
else if(params.get('play') === '1') enterValley(false);
if(params.get('proof') === '1') openProofModal();
updateMilestoneHUD();
requestAnimationFrame(frame);
</script></body></html>")))
