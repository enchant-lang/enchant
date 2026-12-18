(ns gaming.hd2d.viewport
  "SUNFORGE VALLEY — Razor-Thin HD-2D Normal-Mapped Dynamic-Lighting WebGL2 Viewport.

   ZERO duplicate simulation logic in JavaScript!
   Pure Enchant (`gaming.hd2d.engine`) owns 100% of world state, routing, undo,
   forecasting, and AI playtesting, streaming compact 20 Hz frames over native
   WebSockets (`ec.ws/upgrade`). This viewport strictly:
     1. Loads our 10 hand-painted gouache sprites + 10 tangent-space normal maps
        (`/assets/hd2d/*.png`) into WebGL2 textures.
     2. Renders real-time multi-light 2D normal-mapped dynamic lighting (interactive
        Golden Dawn -> Sunlit Meadow -> Amber Sunset -> Enchanted Twilight sun
        plus up to 16 flickering hearth/pylon/spire point lights!).
     3. Renders isometric meadow, floating earthen cliffs, animated Wind-Waker
        turquoise river + waterfalls, auto-cornering cobblestone/brass Rune-Belts,
        brass manipulator arms, parabolic Sky-Catapult arcs, Harmonic Chords, and
        ambient pollen/embers/fireflies.
     4. Forwards thin user intents (`place`, `drag-belt`, `remove`, `undo`,
        `forecast`, `swarm`, `load-preset`, `set-sun`) to Pure Enchant.")

(def ^:private css-source
  "
  :root {
    --ink: #241911;
    --parch: rgba(252, 245, 232, 0.90);
    --parch-dark: rgba(28, 22, 26, 0.86);
    --brass: #c89643;
    --brass-hi: #f4d27c;
    --teal: #2dd4bf;
    --ember: #f97316;
    --shadow: 0 10px 30px rgba(18, 12, 8, 0.34);
  }
  * { box-sizing: border-box; user-select: none; -webkit-user-select: none; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden;
    background: #141824;
    font-family: 'Inter', 'Segoe UI', system-ui, -apple-system, sans-serif;
    color: #f8f2e6;
  }
  #gl {
    position: fixed; inset: 0; width: 100vw; height: 100vh; display: block;
    cursor: crosshair;
  }
  .hud {
    position: fixed; inset: 0; pointer-events: none;
    display: flex; flex-direction: column; justify-content: space-between;
    padding: 14px 16px;
  }
  .top-row {
    display: flex; align-items: flex-start; justify-content: space-between; gap: 12px;
  }
  .card {
    pointer-events: auto;
    background: linear-gradient(160deg, rgba(32, 25, 29, 0.88), rgba(20, 17, 23, 0.92));
    border: 1px solid rgba(224, 180, 104, 0.42);
    border-radius: 14px;
    box-shadow: var(--shadow), inset 0 1px 0 rgba(255, 236, 194, 0.14);
    backdrop-filter: blur(10px);
    -webkit-backdrop-filter: blur(10px);
  }
  .contract-card {
    width: 312px; padding: 12px 14px;
  }
  .kicker {
    display: flex; align-items: center; justify-content: space-between;
    font-size: 10px; font-weight: 700; letter-spacing: 0.12em; text-transform: uppercase;
    color: var(--brass-hi); margin-bottom: 4px;
  }
  .contract-title {
    font-family: Georgia, 'Times New Roman', serif;
    font-size: 16px; font-weight: 700; color: #fff8ea; margin: 0 0 4px 0;
  }
  .contract-desc {
    font-size: 12px; line-height: 1.38; color: rgba(246, 236, 218, 0.80); margin: 0 0 9px 0;
  }
  .req-row { display: flex; flex-wrap: wrap; gap: 6px; }
  .pill {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 4px 9px; border-radius: 999px; font-size: 11px; font-weight: 700;
    background: rgba(255, 245, 224, 0.08);
    border: 1px solid rgba(236, 198, 128, 0.28);
    color: #fff5e1;
  }
  .pill.done {
    background: rgba(45, 212, 191, 0.18);
    border-color: rgba(45, 212, 191, 0.65);
    color: #99f6e4;
  }
  .dot { width: 8px; height: 8px; border-radius: 50%; display: inline-block; }

  .center-bar {
    padding: 8px 14px; display: flex; align-items: center; gap: 14px;
  }
  .brand {
    font-family: Georgia, 'Times New Roman', serif;
    font-size: 14px; font-weight: 700; letter-spacing: 0.04em; color: var(--brass-hi);
    white-space: nowrap;
  }
  .essence {
    display: inline-flex; align-items: center; gap: 5px;
    padding: 4px 10px; border-radius: 999px;
    background: rgba(244, 210, 124, 0.15);
    border: 1px solid rgba(244, 210, 124, 0.42);
    font-size: 12px; font-weight: 800; color: #fde68a;
  }
  .sun-wrap {
    display: flex; align-items: center; gap: 8px; font-size: 11px; color: rgba(255,244,224,0.85);
    white-space: nowrap;
  }
  .sun-wrap input[type=range] {
    width: 108px; accent-color: #f4c152; cursor: pointer;
  }
  .ws-pill {
    font-size: 10px; font-weight: 700; letter-spacing: 0.08em;
    padding: 3px 8px; border-radius: 999px;
    background: rgba(45, 212, 191, 0.16);
    border: 1px solid rgba(45, 212, 191, 0.45);
    color: #5eead4; white-space: nowrap;
  }

  .actions {
    padding: 7px 9px; display: flex; align-items: center; gap: 6px;
  }
  .btn {
    pointer-events: auto; cursor: pointer;
    appearance: none; border: 1px solid rgba(228, 186, 114, 0.34);
    background: rgba(255, 246, 228, 0.07); color: #fdf5e6;
    border-radius: 9px; padding: 6px 10px;
    font-size: 11px; font-weight: 700; letter-spacing: 0.02em;
    transition: transform 0.1s ease, background 0.15s ease, border-color 0.15s ease;
    white-space: nowrap;
  }
  .btn:hover { background: rgba(244, 210, 124, 0.18); border-color: rgba(244, 210, 124, 0.72); }
  .btn:active { transform: translateY(1px); }
  .btn.active {
    background: rgba(45, 212, 191, 0.22);
    border-color: rgba(45, 212, 191, 0.85); color: #ccfbf1;
  }
  .btn.gold {
    background: linear-gradient(180deg, rgba(228, 174, 78, 0.32), rgba(186, 126, 40, 0.26));
    border-color: rgba(244, 210, 124, 0.72); color: #fef3c7;
  }

  .bottom-wrap {
    display: flex; flex-direction: column; align-items: center; gap: 7px;
  }
  .tip-bar {
    pointer-events: none;
    padding: 4px 12px; border-radius: 999px;
    background: rgba(20, 17, 23, 0.78);
    border: 1px solid rgba(232, 194, 124, 0.26);
    font-size: 11px; color: rgba(255, 244, 224, 0.88);
    backdrop-filter: blur(6px);
  }
  .dock {
    padding: 7px 10px; display: flex; align-items: center; gap: 7px;
  }
  .tool-btn {
    pointer-events: auto; cursor: pointer; position: relative;
    width: 72px; padding: 6px 4px 5px 4px;
    border-radius: 11px; border: 1px solid rgba(228, 186, 114, 0.26);
    background: rgba(255, 246, 228, 0.05); color: #f8eedc;
    display: flex; flex-direction: column; align-items: center; gap: 3px;
    transition: transform 0.12s ease, border-color 0.15s ease, background 0.15s ease;
  }
  .tool-btn:hover { background: rgba(244, 210, 124, 0.14); border-color: rgba(244, 210, 124, 0.65); transform: translateY(-2px); }
  .tool-btn.selected {
    background: linear-gradient(180deg, rgba(244, 200, 102, 0.28), rgba(196, 134, 46, 0.22));
    border-color: #f4d27c; box-shadow: 0 0 16px rgba(244, 200, 102, 0.28);
    transform: translateY(-2px);
  }
  .tool-btn img { width: 34px; height: 34px; object-fit: contain; filter: drop-shadow(0 2px 4px rgba(0,0,0,0.5)); }
  .tool-belt-icon {
    width: 34px; height: 34px; display: flex; align-items: center; justify-content: center;
    font-size: 20px; color: #5eead4; text-shadow: 0 0 10px rgba(45, 212, 191, 0.65);
  }
  .tool-name { font-size: 10px; font-weight: 700; letter-spacing: 0.02em; }
  .tool-key {
    position: absolute; top: 4px; left: 6px; font-size: 9px; font-weight: 800;
    color: rgba(244, 210, 124, 0.85);
  }
  .dock-sep { width: 1px; height: 42px; background: rgba(228, 186, 114, 0.25); margin: 0 2px; }

  .forecast-badge {
    position: fixed; left: 16px; bottom: 106px; pointer-events: auto;
    padding: 10px 13px; width: 268px; display: none;
  }
  .forecast-badge.show { display: block; }
  .forecast-row {
    display: flex; justify-content: space-between; font-size: 12px; padding: 2px 0;
    color: rgba(255, 245, 226, 0.9);
  }

  .modal-bg {
    position: fixed; inset: 0; background: rgba(10, 11, 18, 0.68);
    backdrop-filter: blur(7px); display: none; align-items: center; justify-content: center;
    z-index: 40; pointer-events: auto;
  }
  .modal-bg.open { display: flex; }
  .modal {
    width: min(740px, 92vw); padding: 20px 22px;
    background: linear-gradient(165deg, rgba(30, 24, 30, 0.96), rgba(18, 16, 24, 0.98));
    border: 1px solid rgba(244, 210, 124, 0.55); border-radius: 18px;
    box-shadow: 0 24px 64px rgba(0,0,0,0.65);
  }
  .modal-head {
    display: flex; justify-content: space-between; align-items: center; margin-bottom: 12px;
  }
  .modal-head h2 {
    margin: 0; font-family: Georgia, serif; font-size: 20px; color: #fef3c7;
  }
  .metrics-grid {
    display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px; margin-bottom: 14px;
  }
  .metric {
    background: rgba(255, 246, 228, 0.06); border: 1px solid rgba(228, 186, 114, 0.26);
    border-radius: 11px; padding: 10px 12px;
  }
  .metric-label { font-size: 10px; text-transform: uppercase; letter-spacing: 0.1em; color: rgba(244, 210, 124, 0.8); }
  .metric-val { font-size: 22px; font-weight: 800; color: #fff8ea; margin-top: 2px; }
  table.swarm-tbl { width: 100%; border-collapse: collapse; font-size: 12px; }
  table.swarm-tbl th {
    text-align: left; padding: 7px 8px; color: var(--brass-hi);
    border-bottom: 1px solid rgba(228, 186, 114, 0.3); font-size: 11px; text-transform: uppercase; letter-spacing: 0.06em;
  }
  table.swarm-tbl td {
    padding: 8px; border-bottom: 1px solid rgba(255, 245, 224, 0.08); color: #f6ecd8;
  }
  .badge-ok { color: #5eead4; font-weight: 800; }
  .badge-no { color: #fb7185; font-weight: 800; }
  .toast {
    position: fixed; top: 76px; left: 50%; transform: translateX(-50%);
    padding: 8px 16px; border-radius: 999px;
    background: rgba(26, 20, 22, 0.92); border: 1px solid rgba(244, 210, 124, 0.65);
    color: #fef3c7; font-size: 12px; font-weight: 700; letter-spacing: 0.03em;
    opacity: 0; transition: opacity 0.25s ease; pointer-events: none; z-index: 30;
  }
  .toast.show { opacity: 1; }
  ")

(def ^:private html-body
  "
  <canvas id=\"gl\"></canvas>
  <div class=\"hud\">
    <div class=\"top-row\">
      <div class=\"card contract-card\" id=\"contract-card\">
        <div class=\"kicker\"><span id=\"contract-stage\">CONTRACT 1 / 4</span><span id=\"contract-status\">LIVE</span></div>
        <h3 class=\"contract-title\" id=\"contract-title\">I · Ignite the Sunforge</h3>
        <p class=\"contract-desc\" id=\"contract-desc\">Connecting to Pure Enchant...</p>
        <div class=\"req-row\" id=\"contract-reqs\"></div>
      </div>

      <div class=\"card center-bar\">
        <span class=\"brand\">✦ Sunforge Valley</span>
        <span class=\"essence\">✦ <span id=\"essence-val\">0</span></span>
        <label class=\"sun-wrap\" title=\"Drag to test real-time 2D Normal-Mapped Dynamic Lighting!\">
          <span id=\"sun-label\">☀ Golden Day</span>
          <input id=\"sun-slider\" type=\"range\" min=\"0\" max=\"100\" value=\"28\" />
        </label>
        <span class=\"ws-pill\" id=\"ws-pill\">ENCHANT WS</span>
      </div>

      <div class=\"card actions\">
        <button class=\"btn\" id=\"btn-undo\" title=\"Infinite datom.db.multiverse Undo (Ctrl+Z)\">↶ Undo <span id=\"undo-count\"></span></button>
        <button class=\"btn\" id=\"btn-forecast\" title=\"Zero-Copy Multiverse Forecast (T)\">⚡ Forecast</button>
        <button class=\"btn gold\" id=\"btn-swarm\" title=\"Empirical 4-Persona AI Playtester Swarm (P)\">✦ AI Swarm</button>
        <button class=\"btn\" id=\"btn-preset\" title=\"Toggle Showcase / Starter Valley\">◈ Showcase</button>
        <button class=\"btn\" id=\"btn-mute\" title=\"Toggle WebAudio Foley\">♪</button>
      </div>
    </div>

    <div class=\"bottom-wrap\">
      <div class=\"tip-bar\" id=\"tip-bar\">Drag to lay auto-cornering Rune-Belts · R to rotate · Right-Click to remove · Scroll to zoom · WASD / Middle-drag to pan</div>
      <div class=\"card dock\" id=\"tool-dock\">
        <button class=\"tool-btn selected\" data-tool=\"belt\"><span class=\"tool-key\">1</span><div class=\"tool-belt-icon\">➤</div><span class=\"tool-name\">Rune-Belt</span></button>
        <button class=\"tool-btn\" data-tool=\"extractor\"><span class=\"tool-key\">2</span><img src=\"/assets/hd2d/extractor.png\" alt=\"\"/><span class=\"tool-name\">Extractor</span></button>
        <button class=\"tool-btn\" data-tool=\"crucible\"><span class=\"tool-key\">3</span><img src=\"/assets/hd2d/crucible.png\" alt=\"\"/><span class=\"tool-name\">Crucible</span></button>
        <button class=\"tool-btn\" data-tool=\"pylon\"><span class=\"tool-key\">4</span><img src=\"/assets/hd2d/pylon.png\" alt=\"\"/><span class=\"tool-name\">Pylon</span></button>
        <button class=\"tool-btn\" data-tool=\"catapult\"><span class=\"tool-key\">5</span><img src=\"/assets/hd2d/catapult.png\" alt=\"\"/><span class=\"tool-name\">Catapult</span></button>
        <button class=\"tool-btn\" data-tool=\"catcher\"><span class=\"tool-key\">6</span><img src=\"/assets/hd2d/catcher.png\" alt=\"\"/><span class=\"tool-name\">Catcher</span></button>
        <div class=\"dock-sep\"></div>
        <button class=\"btn\" id=\"btn-rot\" title=\"Rotate placement (R)\">↻ Dir: <span id=\"dir-label\">E</span></button>
      </div>
    </div>
  </div>

  <div class=\"card forecast-badge\" id=\"forecast-card\">
    <div class=\"kicker\"><span>⚡ ZERO-COPY FORECAST (+12s)</span><span id=\"fc-us\">0 µs</span></div>
    <div id=\"fc-body\"></div>
  </div>

  <div class=\"toast\" id=\"toast\"></div>

  <div class=\"modal-bg\" id=\"swarm-modal\">
    <div class=\"modal\">
      <div class=\"modal-head\">
        <h2>✦ Empirical 4-Persona AI Playtester Swarm</h2>
        <div style=\"display:flex;gap:8px;\">
          <button class=\"btn gold\" id=\"btn-swarm-rerun\">↻ Re-Run Live in Enchant</button>
          <button class=\"btn\" id=\"btn-swarm-close\">✕ Close</button>
        </div>
      </div>
      <p style=\"margin:0 0 14px 0;font-size:12px;color:rgba(255,245,224,0.78);\">
        Zero spreadsheet estimates: Pure Enchant spawns 4 isolated <code>datom.db.multiverse</code> worlds,
        builds real factories tile-by-tile via <code>place!</code> &amp; <code>drag-belt!</code>, and measures emergent telemetry.
      </p>
      <div class=\"metrics-grid\" id=\"swarm-metrics\"></div>
      <table class=\"swarm-tbl\">
        <thead>
          <tr><th>Persona</th><th>Cleared</th><th>Contracts</th><th>1st Reward</th><th>Full Clear</th><th>Bottleneck</th><th>Machines</th></tr>
        </thead>
        <tbody id=\"swarm-tbody\"></tbody>
      </table>
    </div>
  </div>
  ")

(def ^:private client-js
  "
(function(){
  'use strict';

  const params = new URLSearchParams(location.search);
  const canvas = document.getElementById('gl');
  const gl = canvas.getContext('webgl2', { alpha: false, antialias: true, preserveDrawingBuffer: true });
  if (!gl) {
    document.body.innerHTML = '<div style=\"padding:40px;color:#fff;font:16px sans-serif;\">WebGL2 required for Sunforge Valley HD-2D.</div>';
    return;
  }

  // ---- Isometric Geometry Constants ----
  const TILE_W = 112, TILE_H = 56;
  const HALF_W = TILE_W * 0.5, HALF_H = TILE_H * 0.5;
  const GRID_W = 16, GRID_H = 12;

  function gridToIso(gx, gz) {
    return [(gx - gz) * HALF_W, (gx + gz) * HALF_H];
  }
  function isoToGrid(ix, iz) {
    const a = ix / HALF_W;
    const b = iz / HALF_H;
    return [Math.floor((a + b) * 0.5), Math.floor((b - a) * 0.5)];
  }

  // ---- Camera ----
  const cam = { x: 112, y: 392, zoom: 0.94, targetZoom: 0.94 };
  function screenToWorld(sx, sy) {
    const w = canvas.clientWidth, h = canvas.clientHeight;
    return [
      (sx - w * 0.5) / cam.zoom + cam.x,
      (sy - h * 0.5) / cam.zoom + cam.y
    ];
  }

  // ---- WebGL2 Shaders (Normal-Mapped HD-2D Sprites + Painterly World Primitives) ----
  const VS_SPRITE = `#version 300 es
  precision highp float;
  layout(location=0) in vec2 aPos;
  layout(location=1) in vec2 aUV;
  uniform vec2 uRes;
  uniform vec2 uCam;
  uniform float uZoom;
  uniform vec4 uRect;      // world x, y, w, h
  uniform vec4 uUVRect;    // u0, v0, u1, v1
  uniform vec2 uWorldPos;  // tile center world x, z for 3D-like point light distance
  uniform float uTilt;     // sway shear
  uniform float uIsGround;
  out vec2 vUV;
  out vec2 vTilePos;
  out vec2 vLocal;
  void main() {
    vec2 p = aPos;
    p.x += (1.0 - p.y) * uTilt;
    vec2 wp = uRect.xy + p * uRect.zw;
    vec2 sp = (wp - uCam) * uZoom + uRes * 0.5;
    vec2 ndc = (sp / uRes) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    gl_Position = vec4(ndc, 0.0, 1.0);
    if (uIsGround > 0.5) {
      vUV = wp / 360.0;
      vTilePos = uWorldPos + vec2(aPos.x - 0.5, aPos.y - 0.5);
    } else {
      vUV = mix(uUVRect.xy, uUVRect.zw, aUV);
      vTilePos = uWorldPos + vec2((aPos.x - 0.5) * 1.1, (aPos.y - 0.85) * 0.9);
    }
    vLocal = aPos;
  }`;

  const FS_SPRITE = `#version 300 es
  precision highp float;
  precision highp int;
  in vec2 vUV;
  in vec2 vTilePos;
  in vec2 vLocal;
  uniform sampler2D uAlbedo;
  uniform sampler2D uNormal;
  uniform vec4 uTint;
  uniform float uIsGround;
  uniform float uEmissive;
  uniform float uSunPhase;
  uniform vec3 uSunDir;
  uniform vec3 uSunColor;
  uniform vec3 uAmbSky;
  uniform vec3 uAmbGround;
  uniform int uLightCount;
  uniform vec4 uLightPosRad[16]; // x, z, radius, intensity
  uniform vec3 uLightCol[16];
  uniform float uTime;
  out vec4 fragColor;

  vec3 acesFilm(vec3 x) {
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
  }

  void main() {
    vec4 alb = texture(uAlbedo, vUV);
    if (alb.a < 0.03) discard;
    // Slight sRGB-to-linear curve so hand-painted colors stay rich and deep under dynamic light!
    vec3 col = pow(alb.rgb * uTint.rgb, vec3(1.18));

    // Decode tangent-space normal map
    vec3 n = texture(uNormal, vUV).rgb * 2.0 - 1.0;
    n.y = -n.y;
    if (uIsGround > 0.5) {
      n = normalize(vec3(n.x * 0.45, n.y * 0.45, 1.0));
    } else {
      n = normalize(vec3(n.x * 1.25, n.y * 1.25, max(0.32, n.z)));
    }

    // Painterly wrapped directional sunlight + hemisphere ambient
    vec3 sDir = normalize(uSunDir);
    float ndl = dot(n, sDir);
    float wrapSun = clamp((ndl + 0.28) / 1.28, 0.0, 1.0);
    float rim = pow(clamp(1.0 - max(n.z, 0.0), 0.0, 1.0), 2.5) * (0.10 + 0.16 * (1.0 - uSunPhase));
    vec3 hemi = mix(uAmbGround, uAmbSky, clamp(n.y * 0.5 + 0.52, 0.0, 1.0));
    vec3 lightAcc = hemi + uSunColor * wrapSun + uSunColor * rim * 0.35;

    // Subtle metallic catchlight on brass/gold edges
    float luma = dot(alb.rgb, vec3(0.299, 0.587, 0.114));
    vec3 halfV = normalize(sDir + vec3(0.0, 0.20, 0.96));
    float spec = pow(max(dot(n, halfV), 0.0), 28.0) * smoothstep(0.55, 0.92, luma) * (1.0 - uIsGround);
    lightAcc += uSunColor * spec * 0.22;

    // Real-time 2D Tangent-Space Normal-Mapped Point Lights (energy-conserved so colors NEVER blow out!)
    float nightBoost = mix(0.11, 0.62, smoothstep(0.32, 0.84, uSunPhase));
    vec3 ptAcc = vec3(0.0);
    for (int i = 0; i < 16; i++) {
      if (i >= uLightCount) break;
      vec2 dTile = uLightPosRad[i].xy - vTilePos;
      float dist = length(dTile);
      float rad = uLightPosRad[i].z;
      if (dist < rad) {
        float att = 1.0 - dist / rad;
        att = att * att * uLightPosRad[i].w * nightBoost;
        vec2 isoD = vec2(dTile.x - dTile.y, -(dTile.x + dTile.y) * 0.5);
        vec3 lDir = normalize(vec3(isoD, 0.95));
        float pNdl = clamp((dot(n, lDir) + 0.35) / 1.35, 0.0, 1.0);
        ptAcc += uLightCol[i] * att * (0.22 + 0.85 * pNdl);
      }
    }
    // Soft knee compression on overlapping point lights so nearby Crucibles + Pylons + Spire stay jewel-rich!
    ptAcc = ptAcc / (vec3(1.0) + ptAcc * 0.55);
    lightAcc += ptAcc;

    vec3 lit = col * lightAcc;

    // Warm self-luminous accents ONLY on saturated glowing crystal/fire pixels (keeps twilight alive!)
    float sat = max(alb.r, max(alb.g, alb.b)) - min(alb.r, min(alb.g, alb.b));
    float hotMask = smoothstep(0.62, 0.92, max(alb.r, max(alb.g, alb.b))) * smoothstep(0.18, 0.55, sat) * uEmissive;
    lit += col * hotMask * mix(0.08, 0.48, smoothstep(0.35, 0.85, uSunPhase));

    // Filmic ACES tone-mapping + gentle gamma restore
    lit = pow(acesFilm(lit * 1.18), vec3(0.92));
    fragColor = vec4(lit, alb.a * uTint.a);
  }`;

  const VS_POLY = `#version 300 es
  precision highp float;
  layout(location=0) in vec2 aWorld;
  layout(location=1) in vec4 aCol;
  uniform vec2 uRes;
  uniform vec2 uCam;
  uniform float uZoom;
  out vec4 vCol;
  void main() {
    vec2 sp = (aWorld - uCam) * uZoom + uRes * 0.5;
    vec2 ndc = (sp / uRes) * 2.0 - 1.0;
    ndc.y = -ndc.y;
    gl_Position = vec4(ndc, 0.0, 1.0);
    vCol = aCol;
  }`;

  const FS_POLY = `#version 300 es
  precision highp float;
  in vec4 vCol;
  out vec4 fragColor;
  void main() { fragColor = vCol; }`;

  const VS_SKY = `#version 300 es
  precision highp float;
  layout(location=0) in vec2 aPos;
  out vec2 vUV;
  void main() {
    vUV = aPos * 0.5 + 0.5;
    gl_Position = vec4(aPos, 0.0, 1.0);
  }`;

  const FS_SKY = `#version 300 es
  precision highp float;
  in vec2 vUV;
  uniform float uSunPhase;
  uniform float uTime;
  out vec4 fragColor;

  float hash(vec2 p) {
    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
  }
  float noise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + vec2(1,0)), f.x),
               mix(hash(i + vec2(0,1)), hash(i + vec2(1,1)), f.x), f.y);
  }
  void main() {
    float y = vUV.y;
    // 4-stop painterly sky: Dawn -> Sunlit Ghibli -> Sunset -> Enchanted Twilight
    vec3 topDay = vec3(0.32, 0.62, 0.86), botDay = vec3(0.84, 0.93, 0.96);
    vec3 topSun = vec3(0.34, 0.24, 0.48), botSun = vec3(0.96, 0.58, 0.34);
    vec3 topNit = vec3(0.06, 0.09, 0.20), botNit = vec3(0.16, 0.21, 0.36);

    vec3 topC = uSunPhase < 0.55
      ? mix(topDay, topSun, smoothstep(0.28, 0.58, uSunPhase))
      : mix(topSun, topNit, smoothstep(0.55, 0.84, uSunPhase));
    vec3 botC = uSunPhase < 0.55
      ? mix(botDay, botSun, smoothstep(0.28, 0.58, uSunPhase))
      : mix(botSun, botNit, smoothstep(0.55, 0.84, uSunPhase));

    vec3 sky = mix(botC, topC, pow(y, 0.72));

    // Soft drifting painterly cumulus clouds
    vec2 cuv = vec2(vUV.x * 3.6 + uTime * 0.008, vUV.y * 2.4);
    float c = noise(cuv) * 0.65 + noise(cuv * 2.1 + 3.7) * 0.35;
    float cloudMask = smoothstep(0.54, 0.78, c) * smoothstep(0.08, 0.55, y);
    vec3 cloudCol = mix(vec3(1.0, 0.98, 0.93), vec3(1.0, 0.72, 0.48), smoothstep(0.30, 0.60, uSunPhase));
    cloudCol = mix(cloudCol, vec3(0.26, 0.31, 0.48), smoothstep(0.58, 0.85, uSunPhase));
    sky = mix(sky, cloudCol, cloudMask * 0.42);

    // Crisp pinpoint twilight stars (circular anti-aliased)
    float starAmt = smoothstep(0.60, 0.86, uSunPhase);
    if (starAmt > 0.01) {
      vec2 sc = vUV * vec2(260.0, 146.0);
      vec2 sg = floor(sc);
      vec2 sf = fract(sc) - 0.5;
      float h = hash(sg);
      if (h > 0.986) {
        float d = length(sf);
        float pt = smoothstep(0.32, 0.05, d);
        float tw = 0.55 + 0.45 * sin(uTime * 2.4 + h * 90.0);
        sky += vec3(0.95, 0.93, 1.0) * starAmt * tw * pt * smoothstep(0.18, 0.72, y) * 0.95;
      }
    }
    fragColor = vec4(sky, 1.0);
  }`;

  function compileShader(type, src) {
    const s = gl.createShader(type);
    gl.shaderSource(s, src);
    gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
      console.error('Shader error:', gl.getShaderInfoLog(s));
    }
    return s;
  }
  function makeProgram(vs, fs) {
    const p = gl.createProgram();
    gl.attachShader(p, compileShader(gl.VERTEX_SHADER, vs));
    gl.attachShader(p, compileShader(gl.FRAGMENT_SHADER, fs));
    gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
      console.error('Program error:', gl.getProgramInfoLog(p));
    }
    return p;
  }

  const progSky = makeProgram(VS_SKY, FS_SKY);
  const progSprite = makeProgram(VS_SPRITE, FS_SPRITE);
  const progPoly = makeProgram(VS_POLY, FS_POLY);

  // Fullscreen quad for sky
  const skyVao = gl.createVertexArray();
  gl.bindVertexArray(skyVao);
  const skyBuf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, skyBuf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 1,-1, -1,1, -1,1, 1,-1, 1,1]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

  // Unit quad for sprites
  const quadVao = gl.createVertexArray();
  gl.bindVertexArray(quadVao);
  const quadBuf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, quadBuf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([
    0,0, 0,0,  1,0, 1,0,  0,1, 0,1,
    0,1, 0,1,  1,0, 1,0,  1,1, 1,1
  ]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 16, 0);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 2, gl.FLOAT, false, 16, 8);

  // Isometric diamond VAO for normal-mapped meadow tiles
  const isoVao = gl.createVertexArray();
  gl.bindVertexArray(isoVao);
  const isoBuf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, isoBuf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([
    0.5, 0.0, 0.5, 0.0,
    1.0, 0.5, 1.0, 0.5,
    0.5, 1.0, 0.5, 1.0,
    0.5, 0.0, 0.5, 0.0,
    0.5, 1.0, 0.5, 1.0,
    0.0, 0.5, 0.0, 0.5
  ]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 16, 0);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 2, gl.FLOAT, false, 16, 8);

  // Dynamic polygon batcher (cliffs, river, belts, shadows, arcs, items, particles, glow)
  const MAX_POLY_VERTS = 48000;
  const polyData = new Float32Array(MAX_POLY_VERTS * 6);
  let polyCount = 0;
  const polyVao = gl.createVertexArray();
  gl.bindVertexArray(polyVao);
  const polyBuf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, polyBuf);
  gl.bufferData(gl.ARRAY_BUFFER, polyData.byteLength, gl.DYNAMIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 24, 0);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 4, gl.FLOAT, false, 24, 8);

  function pushVert(x, y, r, g, b, a) {
    if (polyCount >= MAX_POLY_VERTS) return;
    const o = polyCount * 6;
    polyData[o] = x; polyData[o+1] = y;
    polyData[o+2] = r; polyData[o+3] = g; polyData[o+4] = b; polyData[o+5] = a;
    polyCount++;
  }
  function pushTri(x0,y0, x1,y1, x2,y2, r,g,b,a) {
    pushVert(x0,y0,r,g,b,a); pushVert(x1,y1,r,g,b,a); pushVert(x2,y2,r,g,b,a);
  }
  function pushQuad(x0,y0, x1,y1, x2,y2, x3,y3, r,g,b,a) {
    pushTri(x0,y0, x1,y1, x2,y2, r,g,b,a);
    pushTri(x0,y0, x2,y2, x3,y3, r,g,b,a);
  }
  function pushEllipse(cx, cy, rx, ry, r, g, b, a, segs) {
    const n = segs || 16;
    for (let i = 0; i < n; i++) {
      const a0 = (i / n) * Math.PI * 2;
      const a1 = ((i + 1) / n) * Math.PI * 2;
      pushTri(cx, cy,
              cx + Math.cos(a0) * rx, cy + Math.sin(a0) * ry,
              cx + Math.cos(a1) * rx, cy + Math.sin(a1) * ry,
              r, g, b, a);
    }
  }
  function pushSoftGlow(cx, cy, rx, ry, r, g, b, a) {
    const n = 18;
    for (let i = 0; i < n; i++) {
      const a0 = (i / n) * Math.PI * 2;
      const a1 = ((i + 1) / n) * Math.PI * 2;
      pushVert(cx, cy, r, g, b, a);
      pushVert(cx + Math.cos(a0) * rx, cy + Math.sin(a0) * ry, r, g, b, 0.0);
      pushVert(cx + Math.cos(a1) * rx, cy + Math.sin(a1) * ry, r, g, b, 0.0);
    }
  }
  function pushThickLine(x0, y0, x1, y1, halfW, r, g, b, a) {
    const dx = x1 - x0, dy = y1 - y0;
    const len = Math.hypot(dx, dy) || 1;
    const nx = (-dy / len) * halfW, ny = (dx / len) * halfW;
    pushQuad(x0+nx, y0+ny, x1+nx, y1+ny, x1-nx, y1-ny, x0-nx, y0-ny, r, g, b, a);
  }
  function flushPoly(additive) {
    if (polyCount === 0) return;
    gl.useProgram(progPoly);
    gl.uniform2f(gl.getUniformLocation(progPoly, 'uRes'), canvas.clientWidth, canvas.clientHeight);
    gl.uniform2f(gl.getUniformLocation(progPoly, 'uCam'), cam.x, cam.y);
    gl.uniform1f(gl.getUniformLocation(progPoly, 'uZoom'), cam.zoom);
    gl.bindVertexArray(polyVao);
    gl.bindBuffer(gl.ARRAY_BUFFER, polyBuf);
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, polyData.subarray(0, polyCount * 6));
    if (additive) gl.blendFunc(gl.SRC_ALPHA, gl.ONE);
    else gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
    gl.drawArrays(gl.TRIANGLES, 0, polyCount);
    polyCount = 0;
  }

  // ---- Load All 10 Hand-Painted Sprites + 10 Tangent-Space Normal Maps ----
  const ASSET_NAMES = ['spire', 'extractor', 'crucible', 'pylon', 'catapult', 'catcher', 'tree', 'vein_sun', 'vein_moon', 'grass'];
  const sprites = {};
  let assetsLoaded = 0;

  function makePlaceholderTex(r, g, b, a) {
    const t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([r,g,b,a]));
    return t;
  }
  const flatNormal = makePlaceholderTex(128, 128, 255, 255);

  function loadTex(url, isRepeat, cb) {
    const t = makePlaceholderTex(0, 0, 0, 0);
    const img = new Image();
    img.crossOrigin = 'anonymous';
    img.onload = () => {
      gl.bindTexture(gl.TEXTURE_2D, t);
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, img);
      gl.generateMipmap(gl.TEXTURE_2D);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, isRepeat ? gl.REPEAT : gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, isRepeat ? gl.REPEAT : gl.CLAMP_TO_EDGE);
      assetsLoaded++;
      if (cb) cb(img.width, img.height);
    };
    img.src = url;
    return t;
  }

  for (const name of ASSET_NAMES) {
    const rep = (name === 'grass');
    sprites[name] = {
      albedo: loadTex('/assets/hd2d/' + name + '.png', rep),
      normal: loadTex('/assets/hd2d/' + name + '_n.png', rep)
    };
  }

  // ---- Pure-Enchant World State (Strictly Mirror of Server DTO!) ----
  let valley = null;
  let riverSet = new Set();
  let veinMap = new Map();
  let treeList = [];
  let curFrame = null;
  let prevFrame = null;
  let lastFrameAt = performance.now();
  let sunPhase = params.has('sun') ? Math.max(0, Math.min(1, parseFloat(params.get('sun')))) : 0.26;
  let activePreset = params.get('preset') || 'showcase';
  let selectedTool = 'belt';
  let placeDir = 'e';
  let hoverTile = null;
  let dragPath = null;
  let isPanning = false;
  let panStart = [0, 0], camStart = [0, 0];
  let forecastData = null;
  let forecastVisible = false;
  let muted = false;

  const keysDown = new Set();
  const particles = [];

  // Seed ambient sunlit pollen / twilight fireflies
  for (let i = 0; i < 42; i++) {
    particles.push({
      kind: 'ambient',
      gx: Math.random() * GRID_W,
      gz: Math.random() * GRID_H,
      h: 22 + Math.random() * 88,
      ph: Math.random() * Math.PI * 2,
      spd: 0.25 + Math.random() * 0.45
    });
  }

  // ---- WebAudio Procedural Storybook Foley ----
  let audioCtx = null;
  function playTone(freq, dur, vol, type, slide) {
    if (muted) return;
    try {
      if (!audioCtx) audioCtx = new (window.AudioContext || window.webkitAudioContext)();
      const o = audioCtx.createOscillator();
      const g = audioCtx.createGain();
      o.type = type || 'triangle';
      const now = audioCtx.currentTime;
      o.frequency.setValueAtTime(freq, now);
      if (slide) o.frequency.exponentialRampToValueAtTime(slide, now + dur);
      g.gain.setValueAtTime(0.0001, now);
      g.gain.exponentialRampToValueAtTime(vol || 0.06, now + 0.015);
      g.gain.exponentialRampToValueAtTime(0.0001, now + dur);
      o.connect(g); g.connect(audioCtx.destination);
      o.start(now); o.stop(now + dur + 0.02);
    } catch (_) {}
  }

  // ---- Pure-Enchant WebSocket + HTTP Fallback ----
  let ws = null;
  let wsReady = false;
  const wsPill = document.getElementById('ws-pill');

  function applyValley(v) {
    if (!v) return;
    valley = v;
    riverSet = new Set((v.river || []).map(p => p[0] + ',' + p[1]));
    veinMap = new Map();
    for (const vn of (v.veins || [])) veinMap.set(vn.x + ',' + vn.z, vn.kind);
    treeList = v.trees || [];
  }

  function applyFrame(f) {
    if (!f) return;
    prevFrame = curFrame;
    curFrame = f;
    lastFrameAt = performance.now();
    if (typeof f['sun-phase'] === 'number' && !params.has('sun')) {
      // Keep client slider responsive while honoring server updates
    }
    // Spawn foley & juice from Pure-Enchant events
    if (Array.isArray(f.events)) {
      for (const ev of f.events) {
        if (ev.kind === 'place') {
          playTone(340, 0.09, 0.05, 'triangle', 520);
          spawnBurst(ev.x, ev.z, 1.0, 0.88, 0.55, 8);
        } else if (ev.kind === 'deliver') {
          playTone(587, 0.14, 0.045, 'sine', 880);
          spawnBurst(7, 5, 1.0, 0.86, 0.35, 10);
        } else if (ev.kind === 'launch') {
          playTone(220, 0.12, 0.04, 'triangle', 480);
        } else if (ev.kind === 'contract-cleared') {
          playTone(523, 0.28, 0.07, 'triangle', 784);
          setTimeout(() => playTone(784, 0.35, 0.07, 'sine', 1046), 120);
          showToast('✦ Contract Complete! Sunforge Resonance Rising!');
        } else if (ev.kind === 'undo') {
          playTone(440, 0.10, 0.05, 'sine', 290);
          showToast('↶ Multiverse Rewound');
        }
      }
    }
    updateHUD();
  }

  function spawnBurst(gx, gz, r, g, b, count) {
    for (let i = 0; i < count; i++) {
      const ang = (i / count) * Math.PI * 2 + Math.random() * 0.4;
      particles.push({
        kind: 'spark', gx: gx + 0.5, gz: gz + 0.5,
        vx: Math.cos(ang) * (0.4 + Math.random() * 0.7),
        vz: Math.sin(ang) * (0.4 + Math.random() * 0.7),
        h: 22 + Math.random() * 14, vh: 28 + Math.random() * 34,
        r, g, b, life: 1.0
      });
    }
  }

  function sendIntent(msg) {
    if (ws && ws.readyState === 1) {
      ws.send(JSON.stringify(msg));
    } else {
      fetch('/api/intent', {
        method: 'POST', headers: {'content-type': 'application/json'},
        body: JSON.stringify(msg)
      }).then(r => r.json()).then(d => {
        if (d.frame) applyFrame(d.frame);
      }).catch(() => {});
    }
  }

  function connectWS() {
    const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
    ws = new WebSocket(proto + location.host + '/ws');
    ws.onopen = () => {
      wsReady = true;
      wsPill.textContent = 'ENCHANT WS · 20Hz';
      if (params.has('preset')) {
        sendIntent({ op: 'load-preset', mode: params.get('preset') });
      }
    };
    ws.onmessage = (e) => {
      try {
        const msg = JSON.parse(e.data);
        if (msg.valley) applyValley(msg.valley);
        if (msg.frame) applyFrame(msg.frame);
        else if (typeof msg.tick === 'number') applyFrame(msg);
      } catch (_) {}
    };
    ws.onclose = () => {
      wsReady = false;
      wsPill.textContent = 'RECONNECTING...';
      setTimeout(connectWS, 900);
    };
  }

  // Immediate HTTP bootstrap so first frame paints instantly
  if (params.get('swarm') === '1') openSwarmModal(false);
  fetch('/api/state' + (params.has('preset') ? ('?preset=' + encodeURIComponent(params.get('preset'))) : ''))
    .then(r => r.json())
    .then(d => {
      if (d.valley) applyValley(d.valley);
      if (d.frame) applyFrame(d.frame);
      connectWS();
    }).catch(() => connectWS());

  // ---- HUD Wiring ----
  const ITEM_META = {
    'sunstone':    { label: 'Sunstone',    col: '#f5b83d' },
    'mooniron':    { label: 'Mooniron',    col: '#70b8ff' },
    'sun-ingot':   { label: 'Solar Ingot', col: '#ff8a24' },
    'moon-plate':  { label: 'Lunar Plate', col: '#b8dcff' },
    'astral-gear': { label: 'Astral Gear', col: '#5eead4' }
  };

  function showToast(txt) {
    const el = document.getElementById('toast');
    el.textContent = txt;
    el.classList.add('show');
    clearTimeout(showToast._t);
    showToast._t = setTimeout(() => el.classList.remove('show'), 2200);
  }

  function updateHUD() {
    if (!curFrame) return;
    document.getElementById('essence-val').textContent = curFrame.essence || 0;
    const ud = curFrame['undo-depth'] || 0;
    document.getElementById('undo-count').textContent = ud > 0 ? '(' + ud + ')' : '';

    const c = curFrame.contract || {};
    const cidx = curFrame['contract-idx'] || 0;
    const doneAll = !!curFrame['all-cleared?'];
    document.getElementById('contract-stage').textContent = doneAll ? 'VERTICAL SLICE COMPLETE' : ('CONTRACT ' + (cidx + 1) + ' / 4');
    document.getElementById('contract-status').textContent = doneAll ? '★ MASTERED' : ('TICK ' + curFrame.tick);
    document.getElementById('contract-title').textContent = doneAll ? '✦ Sunforge Valley Awakened!' : (c.title || '');
    document.getElementById('contract-desc').textContent = doneAll ? 'All 4 contracts forged! Experiment freely or run the AI Playtester Swarm.' : (c.desc || '');

    const reqEl = document.getElementById('contract-reqs');
    const del = curFrame.delivered || {};
    const reqs = c.requires || {};
    reqEl.innerHTML = Object.keys(reqs).map(k => {
      const have = del[k] || 0, need = reqs[k];
      const meta = ITEM_META[k] || { label: k, col: '#fde68a' };
      const ok = have >= need;
      return '<span class=\"pill' + (ok ? ' done' : '') + '\"><span class=\"dot\" style=\"background:' + meta.col + '\"></span>'
        + meta.label + ' ' + Math.min(have, need) + '/' + need + '</span>';
    }).join('');
  }

  function sunLabelText(p) {
    if (p < 0.16) return '☀ Dawn';
    if (p < 0.44) return '☀ Golden Day';
    if (p < 0.70) return '◐ Sunset';
    return '☾ Twilight';
  }

  const sunSlider = document.getElementById('sun-slider');
  sunSlider.value = Math.round(sunPhase * 100);
  document.getElementById('sun-label').textContent = sunLabelText(sunPhase);
  sunSlider.addEventListener('input', () => {
    sunPhase = parseInt(sunSlider.value, 10) / 100;
    document.getElementById('sun-label').textContent = sunLabelText(sunPhase);
    sendIntent({ op: 'set-sun', phase: sunPhase });
  });

  function setTool(t) {
    selectedTool = t;
    document.querySelectorAll('.tool-btn').forEach(b => b.classList.toggle('selected', b.dataset.tool === t));
    const tips = {
      belt: 'Click & drag across tiles to paint Smart Auto-Cornering Rune-Belts (auto-snaps to Crucibles & Spire!)',
      extractor: 'Place on Sunstone (gold) or Mooniron (blue) crystal veins to mine raw ore.',
      crucible: 'Smelts Sunstone→Solar Ingot, Mooniron→Lunar Plate, or BOTH→Astral Gear! Place Pylons beside for +75% speed.',
      pylon: 'Harmonic Tuning Fork: resonates with adjacent Crucibles & Extractors (+75% speed per Pylon!).',
      catapult: 'Launches items in a luminous parabolic arc over the turquoise river to any Catcher 2–6 tiles ahead!',
      catcher: 'Catches airborne Sky-Catapult artifacts and feeds them directly into the tile ahead.'
    };
    document.getElementById('tip-bar').textContent = tips[t] || '';
  }
  document.querySelectorAll('.tool-btn').forEach(b => b.addEventListener('click', () => setTool(b.dataset.tool)));

  const DIRS = ['e', 's', 'w', 'n'];
  function rotateDir() {
    placeDir = DIRS[(DIRS.indexOf(placeDir) + 1) % 4];
    document.getElementById('dir-label').textContent = placeDir.toUpperCase();
    playTone(480, 0.05, 0.03, 'sine');
  }
  document.getElementById('btn-rot').addEventListener('click', rotateDir);
  document.getElementById('btn-undo').addEventListener('click', () => sendIntent({ op: 'undo' }));
  document.getElementById('btn-mute').addEventListener('click', (e) => {
    muted = !muted;
    e.currentTarget.textContent = muted ? '✕' : '♪';
  });
  document.getElementById('btn-preset').addEventListener('click', (e) => {
    activePreset = activePreset === 'showcase' ? 'starter' : 'showcase';
    e.currentTarget.textContent = activePreset === 'showcase' ? '◈ Showcase' : '◈ Starter';
    sendIntent({ op: 'load-preset', mode: activePreset });
    showToast(activePreset === 'showcase' ? '◈ Loaded Showcase Valley' : '◈ Loaded Starter Valley');
  });

  function toggleForecast() {
    forecastVisible = !forecastVisible;
    document.getElementById('btn-forecast').classList.toggle('active', forecastVisible);
    const card = document.getElementById('forecast-card');
    if (!forecastVisible) { card.classList.remove('show'); forecastData = null; return; }
    fetch('/api/forecast').then(r => r.json()).then(d => {
      forecastData = d;
      card.classList.add('show');
      document.getElementById('fc-us').textContent = Math.round(d['elapsed-us'] || 0) + ' µs';
      const rates = d['projected-per-min'] || {};
      const keys = Object.keys(rates);
      const rows = keys.length
        ? keys.map(k => '<div class=\"forecast-row\"><span>' + (ITEM_META[k]?.label || k) + '</span><b>' + rates[k] + '/min</b></div>').join('')
        : '<div class=\"forecast-row\"><span>No Spire deliveries projected yet</span></div>';
      const hs = (d.hotspots || []).length;
      document.getElementById('fc-body').innerHTML = rows
        + '<div class=\"forecast-row\" style=\"margin-top:6px;border-top:1px solid rgba(255,255,255,0.1);padding-top:5px;\"><span>Bottleneck Beacons</span><b style=\"color:' + (hs ? '#fbbf24' : '#5eead4') + '\">' + hs + '</b></div>';
    });
  }
  document.getElementById('btn-forecast').addEventListener('click', toggleForecast);

  function openSwarmModal(fresh) {
    const m = document.getElementById('swarm-modal');
    m.classList.add('open');
    document.getElementById('swarm-metrics').innerHTML = '<div class=\"metric\"><div class=\"metric-label\">Running...</div><div class=\"metric-val\">4 AI</div></div>';
    document.getElementById('swarm-tbody').innerHTML = '<tr><td colspan=\"7\">Simulating 4 independent datom.db.multiverse factories in Pure Enchant...</td></tr>';
    fetch('/api/swarm' + (fresh ? '?fresh=1' : '')).then(r => r.json()).then(d => {
      document.getElementById('swarm-metrics').innerHTML =
        '<div class=\"metric\"><div class=\"metric-label\">Empirical Thrill</div><div class=\"metric-val\" style=\"color:#fde68a\">' + d['empirical-thrill'] + '/100</div></div>' +
        '<div class=\"metric\"><div class=\"metric-label\">Layout Diversity</div><div class=\"metric-val\" style=\"color:#5eead4\">' + d['layout-diversity-bits'] + ' bits</div></div>' +
        '<div class=\"metric\"><div class=\"metric-label\">Avg 1st Reward</div><div class=\"metric-val\">' + d['avg-first-reward-sec'] + 's</div></div>' +
        '<div class=\"metric\"><div class=\"metric-label\">Wall Time (4x)</div><div class=\"metric-val\">' + d['elapsed-ms'] + 'ms</div></div>';
      document.getElementById('swarm-tbody').innerHTML = (d.personas || []).map(p =>
        '<tr>' +
        '<td><b>' + p.persona + '</b></td>' +
        '<td class=\"' + (p['cleared?'] ? 'badge-ok' : 'badge-no') + '\">' + (p['cleared?'] ? '✓ CLEARED' : '✗ STUCK') + '</td>' +
        '<td>' + p['contracts-done'] + ' / 4</td>' +
        '<td>' + p['first-reward-sec'] + 's</td>' +
        '<td>' + p['clear-sec'] + 's</td>' +
        '<td>' + p['bottleneck-ratio'] + '%</td>' +
        '<td>' + p.machines + '</td>' +
        '</tr>'
      ).join('');
    });
  }
  document.getElementById('btn-swarm').addEventListener('click', () => openSwarmModal(false));
  document.getElementById('btn-swarm-rerun').addEventListener('click', () => openSwarmModal(true));
  document.getElementById('btn-swarm-close').addEventListener('click', () => document.getElementById('swarm-modal').classList.remove('open'));

  // ---- Input Handling (Smart Click-Drag Belts, Pan, Zoom, Shortcuts) ----
  canvas.addEventListener('contextmenu', e => e.preventDefault());

  canvas.addEventListener('pointerdown', (e) => {
    const [wx, wy] = screenToWorld(e.clientX, e.clientY);
    const [gx, gz] = isoToGrid(wx, wy);
    if (e.button === 1 || (e.button === 0 && e.shiftKey)) {
      isPanning = true; panStart = [e.clientX, e.clientY]; camStart = [cam.x, cam.y];
      return;
    }
    if (e.button === 2) {
      if (gx >= 0 && gx < GRID_W && gz >= 0 && gz < GRID_H) {
        sendIntent({ op: 'remove', x: gx, z: gz });
        playTone(220, 0.08, 0.04, 'sawtooth', 140);
      }
      return;
    }
    if (e.button === 0 && gx >= 0 && gx < GRID_W && gz >= 0 && gz < GRID_H) {
      if (selectedTool === 'belt') {
        dragPath = [[gx, gz]];
      } else {
        sendIntent({ op: 'place', kind: selectedTool, x: gx, z: gz, dir: placeDir });
      }
    }
  });

  window.addEventListener('pointermove', (e) => {
    if (isPanning) {
      cam.x = camStart[0] - (e.clientX - panStart[0]) / cam.zoom;
      cam.y = camStart[1] - (e.clientY - panStart[1]) / cam.zoom;
      return;
    }
    const [wx, wy] = screenToWorld(e.clientX, e.clientY);
    const [gx, gz] = isoToGrid(wx, wy);
    hoverTile = (gx >= 0 && gx < GRID_W && gz >= 0 && gz < GRID_H) ? [gx, gz] : null;
    if (dragPath && hoverTile) {
      const last = dragPath[dragPath.length - 1];
      if (last[0] !== gx || last[1] !== gz) {
        // Orthogonal Bresenham interpolation so fast drags never leave gaps!
        let cx = last[0], cz = last[1];
        while (cx !== gx || cz !== gz) {
          if (Math.abs(gx - cx) >= Math.abs(gz - cz)) cx += Math.sign(gx - cx);
          else cz += Math.sign(gz - cz);
          dragPath.push([cx, cz]);
        }
      }
    }
  });

  window.addEventListener('pointerup', () => {
    isPanning = false;
    if (dragPath && dragPath.length > 0) {
      sendIntent({ op: 'drag-belt', path: dragPath });
      dragPath = null;
    }
  });

  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    const factor = e.deltaY < 0 ? 1.1 : 0.91;
    cam.targetZoom = Math.max(0.55, Math.min(1.85, cam.targetZoom * factor));
  }, { passive: false });

  window.addEventListener('keydown', (e) => {
    keysDown.add(e.key.toLowerCase());
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'z') {
      e.preventDefault(); sendIntent({ op: 'undo' }); return;
    }
    if (e.key === '1') setTool('belt');
    else if (e.key === '2') setTool('extractor');
    else if (e.key === '3') setTool('crucible');
    else if (e.key === '4') setTool('pylon');
    else if (e.key === '5') setTool('catapult');
    else if (e.key === '6') setTool('catcher');
    else if (e.key.toLowerCase() === 'r') rotateDir();
    else if (e.key.toLowerCase() === 't') toggleForecast();
    else if (e.key.toLowerCase() === 'p') openSwarmModal();
    else if (e.key === 'Escape') document.getElementById('swarm-modal').classList.remove('open');
  });
  window.addEventListener('keyup', e => keysDown.delete(e.key.toLowerCase()));

  // ---- Dynamic Lighting Calculator (Energy-Conserved Dawn -> Day -> Sunset -> Twilight) ----
  function computeLighting(phase, t) {
    const ang = -0.85 + phase * 2.4;
    const sunDir = [Math.cos(ang) * 0.72, -0.42 - Math.sin(phase * Math.PI) * 0.32, 0.62];
    let sunCol, ambSky, ambGnd;
    if (phase < 0.30) {
      const k = phase / 0.30;
      sunCol = [0.80, 0.66 + 0.12 * k, 0.48 + 0.18 * k];
      ambSky = [0.28 + 0.08 * k, 0.30 + 0.09 * k, 0.38 + 0.08 * k];
      ambGnd = [0.18 + 0.04 * k, 0.17 + 0.05 * k, 0.15 + 0.04 * k];
    } else if (phase < 0.65) {
      const k = (phase - 0.30) / 0.35;
      sunCol = [0.80 + 0.14 * k, 0.78 - 0.36 * k, 0.66 - 0.44 * k];
      ambSky = [0.36 - 0.12 * k, 0.39 - 0.18 * k, 0.46 - 0.08 * k];
      ambGnd = [0.22 - 0.08 * k, 0.22 - 0.11 * k, 0.19 - 0.04 * k];
    } else {
      const k = (phase - 0.65) / 0.35;
      sunCol = [0.94 - 0.78 * k, 0.42 - 0.22 * k, 0.22 + 0.16 * k];
      ambSky = [0.24 - 0.12 * k, 0.21 - 0.07 * k, 0.38 - 0.10 * k];
      ambGnd = [0.14 - 0.07 * k, 0.11 - 0.04 * k, 0.15 - 0.02 * k];
    }
    return { sunDir, sunCol, ambSky, ambGnd };
  }

  // ---- Sprite Uniform Helper ----
  const spLoc = {};
  ['uRes','uCam','uZoom','uRect','uUVRect','uWorldPos','uTilt','uAlbedo','uNormal',
   'uTint','uIsGround','uEmissive','uSunPhase','uSunDir','uSunColor','uAmbSky','uAmbGround',
   'uLightCount','uLightPosRad','uLightCol','uTime'].forEach(k => {
    spLoc[k] = gl.getUniformLocation(progSprite, k);
  });

  function bindSpriteShader(lighting, lightPosRad, lightCol, lightCount, timeSec) {
    gl.useProgram(progSprite);
    gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
    gl.uniform2f(spLoc.uRes, canvas.clientWidth, canvas.clientHeight);
    gl.uniform2f(spLoc.uCam, cam.x, cam.y);
    gl.uniform1f(spLoc.uZoom, cam.zoom);
    gl.uniform1f(spLoc.uSunPhase, sunPhase);
    gl.uniform3fv(spLoc.uSunDir, lighting.sunDir);
    gl.uniform3fv(spLoc.uSunColor, lighting.sunCol);
    gl.uniform3fv(spLoc.uAmbSky, lighting.ambSky);
    gl.uniform3fv(spLoc.uAmbGround, lighting.ambGnd);
    gl.uniform1i(spLoc.uLightCount, lightCount);
    gl.uniform4fv(spLoc.uLightPosRad, lightPosRad);
    gl.uniform3fv(spLoc.uLightCol, lightCol);
    gl.uniform1f(spLoc.uTime, timeSec);
    gl.uniform1i(spLoc.uAlbedo, 0);
    gl.uniform1i(spLoc.uNormal, 1);
  }

  function drawSpriteQuad(name, wx, wy, w, h, tileX, tileZ, tint, emissive, tilt, isGround, uvRect) {
    const sp = sprites[name];
    if (!sp) return;
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, sp.albedo);
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, sp.normal || flatNormal);
    gl.bindVertexArray(isGround ? isoVao : quadVao);
    gl.uniform4f(spLoc.uRect, wx, wy, w, h);
    if (uvRect) gl.uniform4f(spLoc.uUVRect, uvRect[0], uvRect[1], uvRect[2], uvRect[3]);
    else gl.uniform4f(spLoc.uUVRect, 0, 0, 1, 1);
    gl.uniform2f(spLoc.uWorldPos, tileX, tileZ);
    gl.uniform4f(spLoc.uTint, tint[0], tint[1], tint[2], tint[3]);
    gl.uniform1f(spLoc.uIsGround, isGround ? 1.0 : 0.0);
    gl.uniform1f(spLoc.uEmissive, emissive || 0.0);
    gl.uniform1f(spLoc.uTilt, tilt || 0.0);
    gl.drawArrays(gl.TRIANGLES, 0, 6);
  }

  const DIR_VEC = { e: [1, 0], w: [-1, 0], s: [0, 1], n: [0, -1] };

  function drawItemGlyph(itemKind, ix, iy, scale) {
    const s = scale || 1.0;
    if (itemKind === 'sunstone') {
      pushEllipse(ix, iy + 2*s, 8*s, 5*s, 0.14, 0.08, 0.04, 0.45, 10);
      pushQuad(ix, iy-10*s, ix+8*s, iy-2*s, ix, iy+5*s, ix-8*s, iy-2*s, 1.0, 0.78, 0.18, 1.0);
      pushTri(ix, iy-10*s, ix+8*s, iy-2*s, ix, iy-2*s, 1.0, 0.95, 0.65, 1.0);
    } else if (itemKind === 'mooniron') {
      pushEllipse(ix, iy + 2*s, 8*s, 5*s, 0.06, 0.10, 0.20, 0.45, 10);
      pushQuad(ix, iy-10*s, ix+8*s, iy-2*s, ix, iy+5*s, ix-8*s, iy-2*s, 0.44, 0.76, 1.0, 1.0);
      pushTri(ix, iy-10*s, ix+8*s, iy-2*s, ix, iy-2*s, 0.82, 0.94, 1.0, 1.0);
    } else if (itemKind === 'sun-ingot') {
      pushEllipse(ix, iy + 3*s, 10*s, 5.5*s, 0.16, 0.08, 0.02, 0.5, 10);
      pushQuad(ix-9*s, iy-2*s, ix, iy-7*s, ix+9*s, iy-2*s, ix, iy+3*s, 1.0, 0.58, 0.12, 1.0);
      pushQuad(ix-7*s, iy-5*s, ix, iy-9*s, ix+7*s, iy-5*s, ix, iy-1*s, 1.0, 0.86, 0.38, 1.0);
    } else if (itemKind === 'moon-plate') {
      pushEllipse(ix, iy + 3*s, 10*s, 5.5*s, 0.05, 0.08, 0.18, 0.5, 10);
      pushQuad(ix-9*s, iy-1*s, ix, iy-6*s, ix+9*s, iy-1*s, ix, iy+4*s, 0.56, 0.78, 0.98, 1.0);
      pushQuad(ix-7*s, iy-3*s, ix, iy-7*s, ix+7*s, iy-3*s, ix, iy+1*s, 0.86, 0.94, 1.0, 1.0);
    } else {
      // Astral Gear — gleaming golden ring + cyan astral core!
      pushEllipse(ix, iy + 3*s, 11*s, 6*s, 0.06, 0.14, 0.18, 0.52, 12);
      pushEllipse(ix, iy - 2*s, 10*s, 6.5*s, 0.98, 0.78, 0.24, 1.0, 14);
      pushEllipse(ix, iy - 3*s, 6.5*s, 4.2*s, 0.22, 0.96, 0.90, 1.0, 12);
      pushEllipse(ix, iy - 3.5*s, 3.0*s, 2.0*s, 1.0, 1.0, 0.96, 1.0, 8);
    }
  }

  // ---- Main 60 FPS Render Loop ----
  function render(nowMs) {
    requestAnimationFrame(render);
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const cw = Math.max(1, Math.floor(canvas.clientWidth * dpr));
    const ch = Math.max(1, Math.floor(canvas.clientHeight * dpr));
    if (canvas.width !== cw || canvas.height !== ch) {
      canvas.width = cw; canvas.height = ch;
    }
    gl.viewport(0, 0, cw, ch);

    // Smooth camera pan & zoom
    const panSpd = 7.5 / cam.zoom;
    if (keysDown.has('w') || keysDown.has('arrowup')) cam.y -= panSpd;
    if (keysDown.has('s') || keysDown.has('arrowdown')) cam.y += panSpd;
    if (keysDown.has('a') || keysDown.has('arrowleft')) cam.x -= panSpd;
    if (keysDown.has('d') || keysDown.has('arrowright')) cam.x += panSpd;
    cam.zoom += (cam.targetZoom - cam.zoom) * 0.18;

    const timeSec = nowMs * 0.001;
    const interp = Math.min(1.0, (nowMs - lastFrameAt) / 50.0);
    const lighting = computeLighting(sunPhase, timeSec);
    const dayDim = 1.0 - smoothstepJS(0.50, 0.90, sunPhase) * 0.58;

    // 1. Painterly Sky Backdrop
    gl.disable(gl.BLEND);
    gl.useProgram(progSky);
    gl.uniform1f(gl.getUniformLocation(progSky, 'uSunPhase'), sunPhase);
    gl.uniform1f(gl.getUniformLocation(progSky, 'uTime'), timeSec);
    gl.bindVertexArray(skyVao);
    gl.drawArrays(gl.TRIANGLES, 0, 6);

    gl.enable(gl.BLEND);

    // Pack Dynamic Point Lights from Pure Enchant + subtle hearth flicker + airborne glows
    const lightPosRad = new Float32Array(16 * 4);
    const lightCol = new Float32Array(16 * 3);
    let lightCount = 0;
    const rawLights = (curFrame && curFrame.lights) ? curFrame.lights : [];
    for (let i = 0; i < rawLights.length && lightCount < 14; i++) {
      const L = rawLights[i];
      const flick = 0.92 + 0.11 * Math.sin(timeSec * 6.5 + L.x * 2.1 + L.z * 3.7);
      lightPosRad[lightCount*4+0] = L.x;
      lightPosRad[lightCount*4+1] = L.z;
      lightPosRad[lightCount*4+2] = L.rad;
      lightPosRad[lightCount*4+3] = L.i * flick;
      lightCol[lightCount*3+0] = L.r;
      lightCol[lightCount*3+1] = L.g;
      lightCol[lightCount*3+2] = L.b;
      lightCount++;
    }
    const airborne = (curFrame && curFrame.airborne) ? curFrame.airborne : [];
    for (let i = 0; i < airborne.length && lightCount < 16; i++) {
      const ab = airborne[i];
      const t = Math.min(1.0, ab.t + interp * 0.055);
      const ax = ab.from[0] + (ab.to[0] - ab.from[0]) * t + 0.5;
      const az = ab.from[1] + (ab.to[1] - ab.from[1]) * t + 0.5;
      lightPosRad[lightCount*4+0] = ax;
      lightPosRad[lightCount*4+1] = az;
      lightPosRad[lightCount*4+2] = 3.2;
      lightPosRad[lightCount*4+3] = 1.65;
      lightCol[lightCount*3+0] = 1.0;
      lightCol[lightCount*3+1] = 0.78;
      lightCol[lightCount*3+2] = 0.28;
      lightCount++;
    }

    // 2. Floating Storybook Island Cliff Skirt (SE & SW front edges)
    const cliffH = 54;
    for (let z = 0; z < GRID_H; z++) {
      const [ix, iy] = gridToIso(GRID_W - 1, z);
      const xR = ix + HALF_W, yR = iy + HALF_H;
      const xB = ix, yB = iy + TILE_H;
      const shade = dayDim * (0.86 + 0.06 * Math.sin(z * 1.9));
      pushQuad(xR, yR, xB, yB, xB, yB + cliffH, xR, yR + cliffH, 0.42*shade, 0.30*shade, 0.22*shade, 1.0);
      pushQuad(xR, yR, xB, yB, xB, yB + 11, xR, yR + 11, 0.34*shade, 0.48*shade, 0.24*shade, 1.0);
    }
    for (let x = 0; x < GRID_W; x++) {
      const [ix, iy] = gridToIso(x, GRID_H - 1);
      const xL = ix - HALF_W, yL = iy + HALF_H;
      const xB = ix, yB = iy + TILE_H;
      const isWater = riverSet.has(x + ',' + (GRID_H - 1));
      const shade = dayDim * (0.72 + 0.05 * Math.cos(x * 1.7));
      pushQuad(xL, yL, xB, yB, xB, yB + cliffH, xL, yL + cliffH, 0.34*shade, 0.24*shade, 0.19*shade, 1.0);
      if (isWater) {
        // Cascading turquoise waterfall off the floating cliff edge!
        const shimmer = 0.85 + 0.15 * Math.sin(timeSec * 5.0);
        pushQuad(xL+8, yL+6, xB-8, yB+6, xB-8, yB + cliffH + 26, xL+8, yL + cliffH + 26,
                 0.22*dayDim*shimmer, 0.78*dayDim*shimmer, 0.84*dayDim*shimmer, 0.88);
        const foamY = ((timeSec * 42) % 44);
        pushThickLine(xL+14, yL+12+foamY, xB-14, yB+12+foamY, 2.5, 0.92, 0.99, 1.0, 0.65 * dayDim);
        pushSoftGlow((xL+xB)*0.5, yB + cliffH + 14, 28, 12, 0.88, 0.97, 1.0, 0.35 * dayDim);
      } else {
        pushQuad(xL, yL, xB, yB, xB, yB + 11, xL, yL + 11, 0.28*shade, 0.42*shade, 0.21*shade, 1.0);
      }
    }
    flushPoly(false);

    // 3. Hand-Painted Normal-Mapped Isometric Meadow Tiles (World-Continuous Seamless UVs!)
    bindSpriteShader(lighting, lightPosRad, lightCol, lightCount, timeSec);
    for (let z = 0; z < GRID_H; z++) {
      for (let x = 0; x < GRID_W; x++) {
        if (riverSet.has(x + ',' + z)) continue;
        const [ix, iy] = gridToIso(x, z);
        // Gentle organic sunlight variation across the hillside (zero tile-grid checkerboard!)
        const swell = 0.96 + 0.05 * Math.sin(x * 0.45 + z * 0.35);
        const tint = [swell, swell * 1.01, swell * 0.98, 1.0];
        drawSpriteQuad('grass', ix - HALF_W, iy, TILE_W + 1.0, TILE_H + 1.0, x + 0.5, z + 0.5,
                       tint, 0.0, 0.0, true);
      }
    }

    // 4. Continuous Animated Wind-Waker Turquoise River (Zero Internal Bank Seams!)
    for (let z = 0; z < GRID_H; z++) {
      for (let x = 0; x < GRID_W; x++) {
        if (!riverSet.has(x + ',' + z)) continue;
        const [ix, iy] = gridToIso(x, z);
        const drop = 7;
        const hasN = riverSet.has(x + ',' + (z - 1));
        const hasW = riverSet.has((x - 1) + ',' + z);
        const hasE = riverSet.has((x + 1) + ',' + z);
        const hasS = riverSet.has(x + ',' + (z + 1));

        // Only draw recessed earth banks along LAND-facing upper edges!
        if (!hasN) {
          pushQuad(ix, iy, ix+HALF_W, iy+HALF_H, ix+HALF_W, iy+HALF_H+drop, ix, iy+drop,
                   0.42*dayDim, 0.32*dayDim, 0.22*dayDim, 1.0);
        }
        if (!hasW) {
          pushQuad(ix, iy, ix-HALF_W, iy+HALF_H, ix-HALF_W, iy+HALF_H+drop, ix, iy+drop,
                   0.34*dayDim, 0.26*dayDim, 0.18*dayDim, 1.0);
        }

        // Seamless sparkling Wind-Waker turquoise water diamond (1px overlap removes seams!)
        const wave = Math.sin(timeSec * 2.2 + x * 0.7 + z * 0.6);
        const wr = (0.11 + 0.03 * wave) * (0.42 + 0.58 * dayDim);
        const wg = (0.62 + 0.07 * wave) * (0.40 + 0.60 * dayDim);
        const wb = (0.74 + 0.05 * wave) * (0.48 + 0.52 * dayDim);
        pushQuad(ix, iy+drop-0.8, ix+HALF_W+0.8, iy+HALF_H+drop, ix, iy+TILE_H+drop+0.8, ix-HALF_W-0.8, iy+HALF_H+drop,
                 wr, wg, wb, 0.98);

        // Soft luminous turquoise shoreline foam on land-facing banks
        const foamA = (0.38 + 0.16 * wave) * dayDim;
        if (!hasN) pushThickLine(ix+2, iy+drop+1, ix+HALF_W-2, iy+HALF_H+drop+1, 2.2, 0.76, 0.96, 0.98, foamA);
        if (!hasW) pushThickLine(ix-2, iy+drop+1, ix-HALF_W+2, iy+HALF_H+drop+1, 2.2, 0.76, 0.96, 0.98, foamA);
        if (!hasE) pushThickLine(ix+HALF_W-2, iy+HALF_H+drop-1, ix+2, iy+TILE_H+drop-1, 1.8, 0.62, 0.92, 0.96, foamA*0.75);
        if (!hasS) pushThickLine(ix-HALF_W+2, iy+HALF_H+drop-1, ix-2, iy+TILE_H+drop-1, 1.8, 0.62, 0.92, 0.96, foamA*0.75);

        // Animated Wind-Waker white-cyan flowing water ribbons & specular glints
        const flow = ((timeSec * 0.42 + z * 0.37 + x * 0.19) % 1.0);
        const fy = iy + drop + 12 + flow * 30;
        const fx = ix + Math.sin(flow * 6.28 + z) * 10;
        pushThickLine(fx - 9, fy - 4, fx + 9, fy + 4, 1.6, 0.88, 0.99, 1.0, (0.42 + 0.22 * wave) * dayDim);
        pushEllipse(fx + 12, fy + 5, 2.8, 1.4, 1.0, 1.0, 1.0, 0.50 * dayDim, 8);
      }
    }

    // Hover & Click-Drag Belt Preview Highlight
    if (hoverTile) {
      const [hx, hz] = hoverTile;
      const [ix, iy] = gridToIso(hx, hz);
      const bad = riverSet.has(hx + ',' + hz) || (hx === 7 && hz === 5);
      const hc = bad ? [1.0, 0.35, 0.35] : [1.0, 0.88, 0.44];
      pushThickLine(ix, iy+2, ix+HALF_W-2, iy+HALF_H, 1.8, hc[0], hc[1], hc[2], 0.85);
      pushThickLine(ix+HALF_W-2, iy+HALF_H, ix, iy+TILE_H-2, 1.8, hc[0], hc[1], hc[2], 0.85);
      pushThickLine(ix, iy+TILE_H-2, ix-HALF_W+2, iy+HALF_H, 1.8, hc[0], hc[1], hc[2], 0.85);
      pushThickLine(ix-HALF_W+2, iy+HALF_H, ix, iy+2, 1.8, hc[0], hc[1], hc[2], 0.85);
      // Direction indicator chevron for machine placement
      if (!bad && selectedTool !== 'belt' && selectedTool !== 'pylon') {
        const dv = DIR_VEC[placeDir] || [1, 0];
        const [tx, ty] = gridToIso(hx + dv[0]*0.55, hz + dv[1]*0.55);
        pushThickLine(ix, iy + HALF_H, tx, ty + HALF_H, 2.4, 0.36, 0.96, 0.88, 0.92);
      }
    }
    if (dragPath && dragPath.length > 0) {
      for (let i = 0; i < dragPath.length; i++) {
        const [bx, bz] = dragPath[i];
        const [ix, iy] = gridToIso(bx, bz);
        pushQuad(ix, iy+4, ix+HALF_W-6, iy+HALF_H, ix, iy+TILE_H-4, ix-HALF_W+6, iy+HALF_H,
                 0.30, 0.94, 0.86, 0.28);
        if (i + 1 < dragPath.length) {
          const [nx, nz] = dragPath[i+1];
          const [nix, niy] = gridToIso(nx, nz);
          pushThickLine(ix, iy+HALF_H, nix, niy+HALF_H, 3.2, 1.0, 0.88, 0.38, 0.9);
        }
      }
    }

    // 5. Cobblestone & Brass Auto-Cornering Rune-Belts (Ground Layer)
    const machines = (curFrame && curFrame.machines) ? curFrame.machines : [];
    const machByTile = new Map();
    for (const m of machines) machByTile.set(m.x + ',' + m.z, m);
    const prevByTile = new Map();
    if (prevFrame && prevFrame.machines) {
      for (const m of prevFrame.machines) prevByTile.set(m.x + ',' + m.z, m);
    }

    for (const m of machines) {
      if (m.k !== 'belt') continue;
      const [ix, iy] = gridToIso(m.x, m.z);
      const cx = ix, cy = iy + HALF_H;
      const dv = DIR_VEC[m.d] || [1, 0];
      const [ox, oy] = gridToIso(m.x + dv[0]*0.5, m.z + dv[1]*0.5);
      // Find incoming neighbor feeding this belt for seamless auto-cornering!
      let inDx = -dv[0], inDz = -dv[1];
      for (const [dx, dz, needDir] of [[-1,0,'e'], [1,0,'w'], [0,-1,'s'], [0,1,'n']]) {
        const nb = machByTile.get((m.x + dx) + ',' + (m.z + dz));
        if (nb && nb.d === needDir && (nb.k === 'belt' || nb.k === 'extractor' || nb.k === 'crucible' || nb.k === 'catcher')) {
          inDx = dx; inDz = dz; break;
        }
      }
      const [inx, iny] = gridToIso(m.x + inDx*0.5, m.z + inDz*0.5);

      const bs = 0.45 + 0.55 * dayDim;
      // Brass outer rail & dark carved slate belt bed (rounded caps eliminate corner notches!)
      pushThickLine(inx, iny + HALF_H, cx, cy, 15, 0.72*bs, 0.54*bs, 0.28*bs, 0.96);
      pushThickLine(cx, cy, ox, oy + HALF_H, 15, 0.72*bs, 0.54*bs, 0.28*bs, 0.96);
      pushEllipse(cx, cy, 15, 8.2, 0.72*bs, 0.54*bs, 0.28*bs, 0.96, 12);
      pushEllipse(inx, iny + HALF_H, 14.5, 7.8, 0.72*bs, 0.54*bs, 0.28*bs, 0.96, 10);
      pushEllipse(ox, oy + HALF_H, 14.5, 7.8, 0.72*bs, 0.54*bs, 0.28*bs, 0.96, 10);

      pushThickLine(inx, iny + HALF_H, cx, cy, 11.5, 0.22*bs, 0.21*bs, 0.24*bs, 0.98);
      pushThickLine(cx, cy, ox, oy + HALF_H, 11.5, 0.22*bs, 0.21*bs, 0.24*bs, 0.98);
      pushEllipse(cx, cy, 11.5, 6.4, 0.22*bs, 0.21*bs, 0.24*bs, 0.98, 12);
      pushEllipse(inx, iny + HALF_H, 11.0, 6.0, 0.22*bs, 0.21*bs, 0.24*bs, 0.98, 10);
      pushEllipse(ox, oy + HALF_H, 11.0, 6.0, 0.22*bs, 0.21*bs, 0.24*bs, 0.98, 10);

      // Animated luminous turquoise/gold rune chevrons gliding along the belt
      const flow = (timeSec * 1.45) % 1.0;
      for (let k = 0; k < 2; k++) {
        const u = (flow + k * 0.5) % 1.0;
        const px = u < 0.5 ? inx + (cx - inx) * (u * 2) : cx + (ox - cx) * ((u - 0.5) * 2);
        const py = u < 0.5 ? (iny + HALF_H) + (cy - (iny + HALF_H)) * (u * 2) : cy + ((oy + HALF_H) - cy) * ((u - 0.5) * 2);
        pushEllipse(px, py, 4.2, 2.2, 0.34, 0.96, 0.90, 0.78, 8);
      }
    }

    // 6. Harmonic Resonance Chord Energy Arcs (Between Pylons & Boosted Machines!)
    const chords = (curFrame && curFrame.chords) ? curFrame.chords : [];
    for (const ch of chords) {
      const [ax, ay] = gridToIso(ch[0], ch[1]);
      const [bx, by] = gridToIso(ch[2], ch[3]);
      const x0 = ax, y0 = ay + HALF_H - 22;
      const x1 = bx, y1 = by + HALF_H - 28;
      const segs = 10;
      for (let s = 0; s < segs; s++) {
        const t0 = s / segs, t1 = (s + 1) / segs;
        const w0 = Math.sin(t0 * Math.PI) * Math.sin(timeSec * 8.0 + t0 * 6.28) * 5.0;
        const w1 = Math.sin(t1 * Math.PI) * Math.sin(timeSec * 8.0 + t1 * 6.28) * 5.0;
        pushThickLine(
          x0 + (x1 - x0)*t0, y0 + (y1 - y0)*t0 + w0 - Math.sin(t0*Math.PI)*12,
          x0 + (x1 - x0)*t1, y0 + (y1 - y0)*t1 + w1 - Math.sin(t1*Math.PI)*12,
          2.2, 0.32, 0.98, 0.92, 0.72
        );
      }
    }
    flushPoly(false);

    // 7. Depth-Sorted (`x + z`) Render Queue: Veins, Trees, Machines, Shadows, Belt Items!
    const drawList = [];
    for (const [key, vKind] of veinMap.entries()) {
      const [vx, vz] = key.split(',').map(Number);
      drawList.push({ sort: vx + vz - 0.15, type: 'vein', x: vx, z: vz, kind: vKind });
    }
    for (const tr of treeList) {
      drawList.push({ sort: tr[0] + tr[1] + 0.05, type: 'tree', x: tr[0], z: tr[1] });
    }
    for (const m of machines) {
      if (m.k === 'belt') {
        if (m.o) drawList.push({ sort: m.x + m.z + 0.02, type: 'belt-item', m });
      } else {
        drawList.push({ sort: m.x + m.z + 0.08, type: 'machine', m });
      }
    }
    drawList.sort((a, b) => a.sort - b.sort);

    // Contact shadows first (soft warm indigo ambient occlusion!)
    for (const entry of drawList) {
      if (entry.type === 'belt-item') continue;
      const gx = entry.type === 'machine' ? entry.m.x : entry.x;
      const gz = entry.type === 'machine' ? entry.m.z : entry.z;
      const [ix, iy] = gridToIso(gx, gz);
      const sx = ix + (sunPhase - 0.3) * 14;
      const sy = iy + HALF_H + 5;
      if (entry.type === 'tree') {
        pushEllipse(sx, sy, 36, 17, 0.09, 0.11, 0.18, 0.36, 16);
      } else if (entry.type === 'vein') {
        pushEllipse(sx, sy, 28, 13, 0.10, 0.09, 0.16, 0.30, 14);
      } else if (entry.m.k === 'spire') {
        pushEllipse(sx, sy + 2, 54, 25, 0.10, 0.08, 0.16, 0.44, 18);
      } else {
        pushEllipse(sx, sy, 34, 16, 0.09, 0.08, 0.15, 0.38, 16);
      }
    }
    flushPoly(false);

    // Now render each depth-sorted item/sprite cleanly in painter's order!
    const SPRITE_SCALE = {
      spire:     { w: 176, h: 176, oy: 12, em: 0.78 },
      extractor: { w: 124, h: 124, oy: 8,  em: 0.35 },
      crucible:  { w: 128, h: 128, oy: 10, em: 0.88 },
      pylon:     { w: 118, h: 118, oy: 8,  em: 0.92 },
      catapult:  { w: 122, h: 122, oy: 9,  em: 0.30 },
      catcher:   { w: 112, h: 112, oy: 8,  em: 0.65 },
      tree:      { w: 150, h: 150, oy: 10, em: 0.02 },
      vein_sun:  { w: 106, h: 106, oy: 8,  em: 0.85 },
      vein_moon: { w: 106, h: 106, oy: 8,  em: 0.85 }
    };

    for (const entry of drawList) {
      if (entry.type === 'belt-item') {
        const m = entry.m;
        const pm = prevByTile.get(m.x + ',' + m.z);
        let p = m.p || 0;
        if (pm && pm.o === m.o && pm.p <= m.p) p = pm.p + (m.p - pm.p) * interp;
        const dv = DIR_VEC[m.d] || [1, 0];
        const [ix, iy] = gridToIso(m.x + (p - 0.5) * dv[0], m.z + (p - 0.5) * dv[1]);
        drawItemGlyph(m.o, ix, iy + HALF_H - 4, 1.0);
        flushPoly(false);
        continue;
      }

      if (entry.type === 'vein') {
        const spName = entry.kind === 'sunstone' ? 'vein_sun' : 'vein_moon';
        const cfg = SPRITE_SCALE[spName];
        const [ix, iy] = gridToIso(entry.x, entry.z);
        bindSpriteShader(lighting, lightPosRad, lightCol, lightCount, timeSec);
        drawSpriteQuad(spName, ix - cfg.w*0.5, iy + HALF_H - cfg.h + cfg.oy, cfg.w, cfg.h,
                       entry.x + 0.5, entry.z + 0.5, [1,1,1,1], cfg.em, 0, false);
        continue;
      }

      if (entry.type === 'tree') {
        const cfg = SPRITE_SCALE.tree;
        const [ix, iy] = gridToIso(entry.x, entry.z);
        const sway = Math.sin(timeSec * 1.4 + entry.x * 1.3 + entry.z * 0.9) * 0.028;
        const tint = [0.95 + ((entry.x*3)%4)*0.025, 0.98, 0.96, 1.0];
        bindSpriteShader(lighting, lightPosRad, lightCol, lightCount, timeSec);
        drawSpriteQuad('tree', ix - cfg.w*0.5, iy + HALF_H - cfg.h + cfg.oy, cfg.w, cfg.h,
                       entry.x + 0.5, entry.z + 0.5, tint, cfg.em, sway, false);
        continue;
      }

      // Machine sprite!
      const m = entry.m;
      const cfg = SPRITE_SCALE[m.k];
      if (!cfg) continue;
      const [ix, iy] = gridToIso(m.x, m.z);

      // Tactile placement bounce!
      const age = curFrame ? (curFrame.tick - (m.pa || 0)) : 99;
      let sx = 1.0, sy = 1.0, bob = 0.0;
      if (age >= 0 && age < 10) {
        const u = (age + interp) / 10.0;
        const b = Math.sin(u * Math.PI * 2.2) * (1.0 - u) * 0.22;
        sx = 1.0 - b * 0.7; sy = 1.0 + b;
      }
      if (m.k === 'pylon') {
        bob = Math.sin(timeSec * 2.6 + m.x + m.z) * 3.2;
      }
      if (m.k === 'crucible' && m.p > 0.02) {
        const pulse = Math.sin(timeSec * 12.0 + m.x) * 0.022;
        sx += pulse; sy -= pulse;
      }
      const w = cfg.w * sx, h = cfg.h * sy;
      bindSpriteShader(lighting, lightPosRad, lightCol, lightCount, timeSec);
      drawSpriteQuad(m.k, ix - w*0.5, iy + HALF_H - h + cfg.oy - bob, w, h,
                     m.x + 0.5, m.z + 0.5, [1,1,1,1], cfg.em, 0, false);

      // Animated Brass Manipulator Arm on active Crucibles!
      if (m.k === 'crucible' && m.a > 0.05) {
        const dv = DIR_VEC[m.d] || [1, 0];
        const [ox, oy] = gridToIso(m.x + dv[0]*0.55, m.z + dv[1]*0.55);
        const swing = Math.sin(m.a * Math.PI);
        const ax = ix + (ox - ix) * (1.0 - m.a);
        const ay = (iy + HALF_H - 26) + ((oy + HALF_H - 10) - (iy + HALF_H - 26)) * (1.0 - m.a) - swing * 18;
        pushThickLine(ix, iy + HALF_H - 22, ax, ay, 3.0, 0.92, 0.72, 0.30, 0.96);
        pushEllipse(ax, ay, 4.5, 4.5, 1.0, 0.88, 0.46, 1.0, 10);
      }

      // Crisp micro progress bar on active Crucibles
      if (m.k === 'crucible' && m.p > 0.02) {
        const bw = 32, bx = ix - bw*0.5, by = iy + HALF_H + 10;
        pushQuad(bx-1, by-1, bx+bw+1, by-1, bx+bw+1, by+4, bx-1, by+4, 0.10, 0.08, 0.12, 0.82);
        pushQuad(bx, by, bx + bw * Math.min(1, m.p), by, bx + bw * Math.min(1, m.p), by+3, bx, by+3,
                 1.0, 0.72, 0.24, 0.96);
      }

      // Harmonic Pylon concentric ground resonance pulse
      if (m.k === 'pylon') {
        const rPhase = (timeSec * 0.75 + m.x * 0.2) % 1.0;
        const rr = 14 + rPhase * 42;
        const ra = (1.0 - rPhase) * 0.42;
        for (let s = 0; s < 16; s++) {
          const a0 = (s/16)*Math.PI*2, a1 = ((s+1)/16)*Math.PI*2;
          pushThickLine(ix + Math.cos(a0)*rr, iy + HALF_H + Math.sin(a0)*rr*0.5,
                        ix + Math.cos(a1)*rr, iy + HALF_H + Math.sin(a1)*rr*0.5,
                        1.4, 0.30, 0.98, 0.92, ra);
        }
      }

      // Rising warm hearth embers from working Crucibles
      if (m.k === 'crucible' && m.p > 0.05 && Math.random() < 0.24) {
        particles.push({
          kind: 'ember', gx: m.x + 0.45 + (Math.random()-0.5)*0.25, gz: m.z + 0.45 + (Math.random()-0.5)*0.25,
          vx: (Math.random()-0.5)*0.18, vz: (Math.random()-0.5)*0.18,
          h: 48, vh: 22 + Math.random()*18, r: 1.0, g: 0.64, b: 0.20, life: 1.0
        });
      }
      flushPoly(false);
    }

    // 8. Parabolic Sky-Catapult Airborne Artifacts (with River Ground Shadows & Glittering Trails!)
    for (const ab of airborne) {
      const t = Math.min(1.0, ab.t + interp * 0.055);
      const gx = ab.from[0] + (ab.to[0] - ab.from[0]) * t;
      const gz = ab.from[1] + (ab.to[1] - ab.from[1]) * t;
      const [ix, iy] = gridToIso(gx, gz);
      const arcH = 132 * 4.0 * t * (1.0 - t);

      // Ground shadow gliding across the turquoise river
      const shScale = 1.0 - 0.45 * Math.sin(t * Math.PI);
      pushEllipse(ix, iy + HALF_H + 4, 14 * shScale, 7 * shScale, 0.05, 0.08, 0.14, 0.36, 12);

      // Dotted golden parabolic trajectory preview arc
      for (let k = 0; k < 10; k++) {
        const u = Math.max(0, t - k * 0.032);
        const tx = ab.from[0] + (ab.to[0] - ab.from[0]) * u;
        const tz = ab.from[1] + (ab.to[1] - ab.from[1]) * u;
        const [tix, tiy] = gridToIso(tx, tz);
        const th = 132 * 4.0 * u * (1.0 - u);
        pushEllipse(tix, tiy + HALF_H - th, 3.6*(1-k/11), 3.6*(1-k/11), 1.0, 0.86, 0.42, (1-k/10)*0.72, 8);
      }
      drawItemGlyph(ab.item, ix, iy + HALF_H - arcH, 1.25);
    }
    flushPoly(false);

    // 9. Zero-Copy Multiverse Forecast Bottleneck Beacons (`T`)
    if (forecastVisible && forecastData && Array.isArray(forecastData.hotspots)) {
      const pulse = 0.55 + 0.45 * Math.sin(timeSec * 6.0);
      for (const hs of forecastData.hotspots) {
        const [ix, iy] = gridToIso(hs.x, hs.z);
        const col = hs.kind === 'backed-up' ? [1.0, 0.45, 0.20] : [1.0, 0.84, 0.24];
        for (let s = 0; s < 18; s++) {
          const a0 = (s/18)*Math.PI*2, a1 = ((s+1)/18)*Math.PI*2;
          pushThickLine(ix + Math.cos(a0)*34, iy + HALF_H + Math.sin(a0)*17,
                        ix + Math.cos(a1)*34, iy + HALF_H + Math.sin(a1)*17,
                        2.6, col[0], col[1], col[2], 0.55 + 0.4 * pulse);
        }
      }
      flushPoly(false);
    }

    // 10. Subtle Jewel-Like HDR Bloom Halos + Sunlit Pollen / Twilight Fireflies / Hearth Embers
    const glowBoost = 0.055 + smoothstepJS(0.36, 0.86, sunPhase) * 0.16;
    for (let i = 0; i < lightCount; i++) {
      const lx = lightPosRad[i*4+0] - 0.5, lz = lightPosRad[i*4+1] - 0.5;
      const [ix, iy] = gridToIso(lx, lz);
      const rad = lightPosRad[i*4+2] * 15;
      pushSoftGlow(ix, iy + HALF_H - 30, rad, rad * 0.62,
                   lightCol[i*3+0], lightCol[i*3+1], lightCol[i*3+2], glowBoost);
    }

    const dt = 0.016;
    for (let i = particles.length - 1; i >= 0; i--) {
      const pt = particles[i];
      if (pt.kind === 'ambient') {
        pt.gx = (pt.gx + Math.sin(timeSec * 0.35 + pt.ph) * 0.008 + GRID_W) % GRID_W;
        pt.gz = (pt.gz + Math.cos(timeSec * 0.28 + pt.ph) * 0.006 + GRID_H) % GRID_H;
        const [ix, iy] = gridToIso(pt.gx, pt.gz);
        const fy = iy + HALF_H - pt.h - Math.sin(timeSec * pt.spd + pt.ph) * 10;
        const tw = 0.45 + 0.55 * Math.sin(timeSec * 3.1 + pt.ph);
        const isNight = sunPhase > 0.55;
        const pr = isNight ? 0.58 : 1.0, pg = isNight ? 1.0 : 0.94, pb = isNight ? 0.82 : 0.64;
        pushSoftGlow(ix, fy, isNight ? 11 : 6.5, isNight ? 11 : 6.5, pr, pg, pb, tw * (isNight ? 0.72 : 0.38));
      } else {
        pt.gx += pt.vx * dt; pt.gz += pt.vz * dt; pt.h += pt.vh * dt;
        pt.life -= dt * (pt.kind === 'ember' ? 1.1 : 1.8);
        if (pt.life <= 0) { particles.splice(i, 1); continue; }
        const [ix, iy] = gridToIso(pt.gx, pt.gz);
        pushSoftGlow(ix, iy + HALF_H - pt.h, 7 * pt.life, 7 * pt.life, pt.r, pt.g, pt.b, pt.life * 0.85);
      }
    }
    flushPoly(true);
  }

  function smoothstepJS(e0, e1, x) {
    const t = Math.max(0, Math.min(1, (x - e0) / (e1 - e0)));
    return t * t * (3 - 2 * t);
  }

  requestAnimationFrame(render);
})();
  ")

(defn render-html
  "Render the razor-thin HD-2D Normal-Mapped WebGL2 HTML shell for Sunforge Valley."
  []
  (str "<!doctype html><html lang=\"en\"><head>"
       "<meta charset=\"utf-8\">"
       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
       "<title>Sunforge Valley — Pure-Enchant HD-2D</title>"
       "<style>" css-source "</style>"
       "</head><body>"
       html-body
       "<script>" client-js "</script>"
       "</body></html>"))
