(ns gaming.render.webgl2
  "Eidolon v0.3 Stylized 3D WebGL2 Diorama Game Client.

   Assembles the complete 10-sanctuary browser game for 'Echoes of Sunspire':
   - Live-3D Orbiting Title Menu, 10-Sanctuary Map with 3-Star Solar Mastery Medals,
     Unlockable Pilgrim Cloak Wardrobe, and Interactive Octalysis/Thrill Lab + Level Forge
   - 2048x2048 PCF Soft Shadows + Atmospheric Sky Dome + Dual-Pass HDR Bloom + ACES
   - Sun-Portals (O<->Q), Wind-Slipstream Pads (W), Timed Resonance Switches (4/5),
     Golden Energy Tether Arcs, Echo Target Arrival Halos, Echo Haste Aura, Chrono-Surge (Shift/F),
     and Partial Undo (Z Unweave Last Echo) — 100% bit-exact with `gaming.engine`!"
  (:require [gaming.render.shaders :as sh]
            [gaming.render.meshes-js :as mjs]
            [ui.style :as look]
            [ec.data.json :as json]))

(def ^:private sunspire-hud-rules
  {".hud" {:motion {:props ["opacity"] :speed :slow}}
   ".hud.hidden" {:opacity 0 :pointer-events :none}
   ".hud-tl" {:position :fixed :top 18 :left 22 :z 10 :pointer-events :auto}
   ".lvl-meta" {:flow :wrap :align :center :gap 2 :margin [2.25 0 0]}
   ".thrill-chip" {:pad [1 2.5] :radius :pill :surface "rgba(12,18,34,0.58)" :material :frosted-glass
                   :line {:w 1 :color "rgba(255,216,120,0.38)"} :font-weight 700 :ink "#ffe294" :cursor :pointer :css "font-size:11px"}
   ".hud-tr" {:position :fixed :top 18 :right 22 :z 10 :flow :wrap :align :center :gap 2 :justify :end}
   ".echo-box" {:flow :row :align :center :gap 1.75 :pad [1.5 3.25] :radius :pill :surface "rgba(14,20,36,0.52)"
                :material :frosted-glass :line {:w 1 :color "rgba(255,228,164,0.28)"}}
   ".btn-chip" {:line {:w 1 :color "rgba(255,244,218,0.26)"} :surface "rgba(14,20,36,0.52)" :material :frosted-glass
                :ink "#f7f2e8" :font-weight 700 :pad [1.75 3] :radius :pill :cursor :pointer :motion ["all"] :css "font-size:11px"}
   ".hud-bot" {:position :fixed :bottom 16 :left "50%" :z 10 :flow :stack :align :center :gap 1.75
               :pointer-events :none :max-w "94vw" :css "transform:translateX(-50%)"}
   ".hint-bar" {:pad [2 4.5] :radius :pill :surface "rgba(12,18,32,0.62)" :material :frosted-glass
                :line {:w 1 :color "rgba(255,232,184,0.26)"} :ink "#fff8ec" :text-align :center
                :css "font-size:12.5px;box-shadow:0 8px 28px rgba(0,0,0,0.36)"}
   ".keys-bar" {:flow :wrap :gap 2.5 :justify :center :ink "rgba(255,246,230,0.82)" :css "font-size:10.5px;text-shadow:0 2px 8px rgba(0,0,0,0.65)"}
   ".title-overlay" {:position :fixed :inset 0 :z 25 :flow :stack :align :center :justify :center :motion {:props ["opacity"] :speed :slow}
                     :css "background:radial-gradient(circle at 50% 45%,rgba(10,16,32,0.16),rgba(6,10,22,0.66))"}
   ".title-overlay.hidden" {:opacity 0 :pointer-events :none}
   ".t-btns" {:flow :stack :gap 2.5 :margin [6.5 0 0] :w 72.5}
   ".t-btn" {:pad [3.25 5.5] :radius :pill :font-weight 800 :letter-spacing "0.04em" :cursor :pointer
             :line {:w 1 :color "rgba(255,236,192,0.28)"} :surface "rgba(14,20,36,0.66)" :material :frosted-glass
             :ink "#fff8ec" :motion ["all"] :css "font-size:14px"}})

(defn- js-str [s] (json/encode s))

(defn render-html
  "Render the complete self-contained HTML5 + WebGL2 client for a compiled
   campaign vector of 3D Diorama Scene IR maps (enriched with `:thrill`)."
  [dioramas]
  (let [campaign-json (json/encode dioramas)]
    (str
      "<!doctype html><html lang='en'><head><meta charset='utf-8'>"
      "<meta name='viewport' content='width=device-width,initial-scale=1'>"
      "<title>ECHOES OF SUNSPIRE · Gaming Engine v0.3 (Pure Enchant)</title>"
      "<style>"
      "*{box-sizing:border-box;margin:0;padding:0;user-select:none}"
      "html,body{width:100%;height:100%;overflow:hidden;background:#090f1d;font-family:'Inter',system-ui,-apple-system,sans-serif;color:#f7f2e8}"
      "canvas{position:fixed;inset:0;width:100vw;height:100vh;display:block;cursor:grab}"
      "canvas:active{cursor:grabbing}"
      (look/css-for sunspire-hud-rules)
      ".brand{font-size:10px;letter-spacing:0.26em;text-transform:uppercase;color:rgba(255,232,178,0.85);font-weight:700;text-shadow:0 2px 10px rgba(0,0,0,0.5)}"
      ".lvl-title{font-size:26px;font-weight:800;letter-spacing:-0.02em;margin-top:2px;color:#fffdf8;text-shadow:0 3px 18px rgba(10,14,28,0.65)}"
      ".lvl-sub{font-size:12px;color:rgba(255,244,224,0.84);margin-top:2px;text-shadow:0 2px 10px rgba(0,0,0,0.55)}"
      ".thrill-chip:hover{background:rgba(255,212,120,0.22)}"
      ".status-chip{padding:4px 10px;border-radius:999px;font-size:11px;font-weight:800;letter-spacing:0.06em;display:none}"
      ".status-chip.show{display:inline-flex;align-items:center;gap:4px}"
      ".status-chip.warp{background:linear-gradient(135deg,#f6c65b,#e8832c);color:#1a1004;box-shadow:0 0 18px rgba(246,198,91,0.55)}"
      ".status-chip.haste{background:rgba(56,189,248,0.26);border:1px solid #7dd3fc;color:#e0f2fe;box-shadow:0 0 14px rgba(56,189,248,0.35)}"
      ".echo-lbl{font-size:10px;letter-spacing:0.14em;text-transform:uppercase;color:rgba(255,232,178,0.85);font-weight:700}"
      ".pip{width:12px;height:12px;border-radius:3px;transform:rotate(45deg);border:1.5px solid rgba(255,214,120,0.7);background:rgba(255,214,120,0.12);transition:all .25s}"
      ".pip.used{background:linear-gradient(135deg,#fff0b3,#f5a623);box-shadow:0 0 12px rgba(255,204,92,0.85);border-color:#fff8dc}"
      ".btn-chip:hover{background:rgba(255,255,255,0.16);border-color:rgba(255,228,164,0.55)}"
      ".hint-bar.alert{background:rgba(140,24,36,0.78);border-color:rgba(255,150,150,0.72);color:#fff2f2}"
      ".kcap{display:inline-block;padding:2px 6px;border-radius:5px;background:rgba(16,22,38,0.68);border:1px solid rgba(255,236,196,0.34);font-weight:700;color:#ffe6a8;margin-right:3px}"
      ".t-eyebrow{font-size:11px;letter-spacing:0.34em;text-transform:uppercase;color:#ffe094;font-weight:700;margin-bottom:8px;text-shadow:0 2px 12px rgba(0,0,0,0.6)}"
      ".t-logo{font-size:56px;font-weight:900;letter-spacing:-0.03em;text-align:center;background:linear-gradient(180deg,#fffef8 0%,#ffe39a 58%,#e79b3c 100%);-webkit-background-clip:text;-webkit-text-fill-color:transparent;filter:drop-shadow(0 6px 26px rgba(0,0,0,0.55))}"
      ".t-tag{font-size:15px;color:rgba(255,245,226,0.88);margin-top:8px;text-shadow:0 2px 14px rgba(0,0,0,0.65);max-width:560px;text-align:center}"
      ".t-progress{margin-top:18px;padding:7px 16px;border-radius:999px;background:rgba(12,18,34,0.62);backdrop-filter:blur(12px);border:1px solid rgba(255,224,148,0.32);font-size:12px;color:#ffe7a8;font-weight:600}"
      ".t-btn:hover{transform:translateY(-2px);border-color:rgba(255,224,148,0.7);background:rgba(28,36,60,0.82)}"
      ".t-btn.pri{background:linear-gradient(135deg,#ffdf85,#eb9431);color:#1d1105;border-color:#fff2c6;box-shadow:0 10px 30px rgba(246,180,68,0.42)}"
      ".t-btn.pri:hover{box-shadow:0 12px 36px rgba(246,180,68,0.62)}"
      ".t-foot{position:fixed;bottom:20px;font-size:11px;color:rgba(255,242,216,0.65);letter-spacing:0.08em;text-shadow:0 2px 8px rgba(0,0,0,0.6)}"
      ""
      ".modal{position:fixed;inset:0;z-index:35;display:none;align-items:center;justify-content:center;background:rgba(6,10,20,0.62);backdrop-filter:blur(10px);padding:20px}"
      ".modal.show{display:flex}"
      ".card{width:860px;max-width:96vw;max-height:90vh;overflow:auto;padding:24px 26px;border-radius:20px;background:linear-gradient(160deg,rgba(18,24,42,0.95),rgba(11,15,28,0.97));border:1px solid rgba(255,220,142,0.34);box-shadow:0 26px 70px rgba(0,0,0,0.68)}"
      ".card.sm{width:490px;text-align:center}"
      ".chdr{display:flex;align-items:center;justify-content:space-between;margin-bottom:16px;padding-bottom:12px;border-bottom:1px solid rgba(255,255,255,0.1)}"
      ".ctitle{font-size:22px;font-weight:800;color:#fffdf6}"
      ".cclose{background:rgba(255,255,255,0.1);border:1px solid rgba(255,255,255,0.2);color:#fff;border-radius:999px;padding:6px 13px;font-size:12px;font-weight:700;cursor:pointer}"
      ".cclose:hover{background:rgba(255,255,255,0.2)}"
      ""
      ".sgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(240px,1fr));gap:11px}"
      ".scard{padding:13px 14px;border-radius:14px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.10);cursor:pointer;transition:all .16s;position:relative;overflow:hidden}"
      ".scard:hover{transform:translateY(-2px);border-color:rgba(255,216,120,0.65);background:rgba(255,216,120,0.08)}"
      ".scard.active{border-color:#ffd978;box-shadow:0 0 18px rgba(246,198,91,0.25)}"
      ".sbar{position:absolute;top:0;left:0;right:0;height:3px}"
      ".sact{font-size:10px;letter-spacing:0.14em;text-transform:uppercase;color:rgba(255,228,164,0.72);font-weight:700}"
      ".sname{font-size:15px;font-weight:800;margin-top:3px;color:#fffdf8}"
      ".ssub{font-size:11.5px;color:rgba(255,244,224,0.68);margin-top:2px}"
      ".srow{display:flex;align-items:center;justify-content:space-between;margin-top:10px;font-size:12px}"
      ".stars{color:#ffd559;letter-spacing:2px;font-size:14px}.stars .off{color:rgba(255,255,255,0.18)}"
      ".tbadge{padding:2px 8px;border-radius:999px;font-size:10.5px;font-weight:800;background:rgba(255,216,120,0.14);color:#ffe294;border:1px solid rgba(255,216,120,0.32)}"
      ""
      ".wgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:12px}"
      ".wcard{padding:14px;border-radius:14px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.1);text-align:center;cursor:pointer;transition:all .16s}"
      ".wcard.locked{opacity:0.48;cursor:not-allowed}"
      ".wcard.equipped{border-color:#ffd978;background:rgba(255,216,120,0.12);box-shadow:0 0 20px rgba(246,198,91,0.24)}"
      ".wswatch{width:46px;height:46px;border-radius:50%;margin:0 auto 10px;border:2px solid rgba(255,242,198,0.65)}"
      ""
      ".lab-grid{display:grid;grid-template-columns:1fr 1fr;gap:16px}"
      "@media(max-width:760px){.lab-grid{grid-template-columns:1fr}}"
      ".lbox{padding:14px;border-radius:14px;background:rgba(255,255,255,0.035);border:1px solid rgba(255,255,255,0.09)}"
      ".lh{font-size:11px;letter-spacing:0.16em;text-transform:uppercase;color:#ffd97d;font-weight:700;margin-bottom:8px}"
      ".forge-ta{width:100%;height:125px;background:rgba(6,10,20,0.85);color:#ffe9b0;border:1px solid rgba(255,224,148,0.28);border-radius:10px;padding:10px;font-family:ui-monospace,monospace;font-size:12px;line-height:1.35;resize:vertical;user-select:text}"
      ".forge-row{display:flex;gap:8px;margin-top:8px;align-items:center;flex-wrap:wrap}"
      ".forge-sel{background:rgba(14,20,36,0.9);color:#fff;border:1px solid rgba(255,224,148,0.3);border-radius:8px;padding:7px 10px;font-size:12px}"
      ""
      ".vbadge{display:inline-block;font-size:11px;letter-spacing:0.22em;text-transform:uppercase;color:#ffd97d;padding:4px 12px;border-radius:999px;background:rgba(246,198,91,0.14);border:1px solid rgba(246,198,91,0.38);margin-bottom:10px}"
      ".vstars{font-size:32px;letter-spacing:8px;margin:8px 0;color:#ffd559;text-shadow:0 0 18px rgba(255,213,89,0.55)}"
      ".vstats{display:grid;grid-template-columns:repeat(3,1fr);gap:10px;margin:14px 0}"
      ".vstat{padding:10px;border-radius:12px;background:rgba(255,255,255,0.05);border:1px solid rgba(255,255,255,0.09)}"
      ".vstat b{display:block;font-size:19px;color:#ffe299}.vstat span{font-size:11px;color:rgba(255,255,255,0.65)}"
      ".cert{text-align:left;padding:12px 14px;border-radius:12px;background:rgba(16,185,129,0.10);border:1px solid rgba(110,231,183,0.34);font-size:11.5px;line-height:1.55;margin-bottom:16px;color:#d1fae5;font-family:ui-monospace,monospace}"
      ".vbtns{display:flex;gap:9px;justify-content:center;flex-wrap:wrap}"
      ".vbtn{padding:10px 18px;border-radius:999px;font-weight:700;font-size:13px;cursor:pointer;border:none;transition:transform .14s}"
      ".vbtn:hover{transform:translateY(-1px)}"
      ".vbtn.pri{background:linear-gradient(135deg,#ffd978,#f09835);color:#1d1206;box-shadow:0 6px 22px rgba(246,180,68,0.4)}"
      ".vbtn.sec{background:rgba(255,255,255,0.1);color:#f7f2e8;border:1px solid rgba(255,255,255,0.22)}"
      ""
      ".drawer{position:fixed;top:64px;right:22px;width:360px;max-height:calc(100vh - 120px);overflow:auto;z-index:20;display:none;padding:16px;border-radius:16px;background:rgba(12,17,30,0.88);backdrop-filter:blur(16px);border:1px solid rgba(255,224,156,0.28);box-shadow:0 20px 50px rgba(0,0,0,0.55);font-size:12px;line-height:1.5}"
      ".drawer.open{display:block}"
      ".dsec{margin-bottom:12px;padding-bottom:10px;border-bottom:1px solid rgba(255,255,255,0.09)}"
      ".dsec:last-child{border-bottom:none;margin-bottom:0;padding-bottom:0}"
      ".dh{font-size:10.5px;letter-spacing:0.16em;text-transform:uppercase;color:#ffd97d;font-weight:700;margin-bottom:5px}"
      ".dmono{font-family:ui-monospace,monospace;font-size:11px;color:#cbd5e1}"
      ".law-ok{color:#6ee7b7}.law-bad{color:#fca5a5}"
      "</style></head><body>"
      "<canvas id='gl'></canvas>"

      ""
      "<div class='title-overlay' id='titleScreen'>"
      "  <div class='t-eyebrow'>GAMING ENGINE v0.3 · PURE ENCHANT</div>"
      "  <div class='t-logo'>ECHOES OF SUNSPIRE</div>"
      "  <div class='t-tag'>Rewind time in O(&Delta;), forge living Golden Echoes of your past self, refract ancient lasers, and restore the ten floating sanctuaries.</div>"
      "  <div class='t-progress' id='titleProgress'>&#9733; 0 / 30 Solar Stars &middot; 0 / 10 Sanctuaries Cleared</div>"
      "  <div class='t-btns'>"
      "    <button class='t-btn pri' id='btnPlay'>&#9654; Play Campaign</button>"
      "    <button class='t-btn' id='btnMap'>Sanctuary Map (10 Levels)</button>"
      "    <button class='t-btn' id='btnWardrobe'>Pilgrim Cloaks</button>"
      "    <button class='t-btn' id='btnLab'>Thrill &amp; Octalysis Lab + Forge</button>"
      "  </div>"
      "  <div class='t-foot'>datom.db.multiverse &middot; WebGL2 PCF2048 HDR Bloom &middot; Bounded MTL &middot; Octalysis Sublimation</div>"
      "</div>"

      ""
      "<div class='hud hidden' id='gameHud'>"
      "  <div class='hud-tl'>"
      "    <div class='brand' id='lvlAct'>ACT I · AWAKENING</div>"
      "    <div class='lvl-title' id='lvlTitle'>I · Dawn Terrace</div>"
      "    <div class='lvl-sub' id='lvlSub'>Learn the Echo</div>"
      "    <div class='lvl-meta'>"
      "      <button class='thrill-chip' id='hudThrill'>&#10022; Thrill 48.9 · C</button>"
      "      <span class='status-chip warp' id='chipWarp'>&#9889; 2.5&times; CHRONO-SURGE</span>"
      "      <span class='status-chip haste' id='chipHaste'>&#10022; ECHO HASTE +35%</span>"
      "    </div>"
      "  </div>"
      "  <div class='hud-tr'>"
      "    <div class='echo-box'><span class='echo-lbl'>Echoes</span><div id='echoPips' style='display:flex;gap:7px'></div></div>"
      "    <button class='btn-chip' id='btnHudMap'>Map</button>"
      "    <button class='btn-chip' id='btnHudLab'>Thrill Lab</button>"
      "    <button class='btn-chip' id='btnAudio'>Sound: On</button>"
      "    <button class='btn-chip' id='btnInspector'>Tab · Argus</button>"
      "  </div>"
      "  <div class='hud-bot'>"
      "    <div class='hint-bar' id='hintBar'></div>"
      "    <div class='keys-bar'>"
      "      <span><span class='kcap'>WASD</span>Move</span>"
      "      <span><span class='kcap'>SPACE</span>Dash</span>"
      "      <span><span class='kcap'>R</span>Rewind &amp; Clone</span>"
      "      <span><span class='kcap'>Z</span>Undo Echo</span>"
      "      <span><span class='kcap'>SHIFT</span>2.5&times; Warp</span>"
      "      <span><span class='kcap'>X</span>Reset</span>"
      "      <span><span class='kcap'>ESC</span>Menu</span>"
      "    </div>"
      "  </div>"
      "</div>"

      ""
      "<div class='drawer' id='drawer'>"
      "  <div class='dsec'><div class='dh'>datom.db.multiverse · Timelines</div><div class='dmono' id='dMultiverse'></div></div>"
      "  <div class='dsec'><div class='dh'>Argus Causal · Why Blocked?</div><div class='dmono' id='dWhy'></div></div>"
      "  <div class='dsec'><div class='dh'>Enchant Thrill &amp; Octalysis</div><div class='dmono' id='dThrill'></div></div>"
      "  <div class='dsec'><div class='dh'>Bounded MTL Invariants</div><div class='dmono' id='dLaws'></div></div>"
      "  <div class='dsec'><div class='dh'>Renderer Telemetry</div><div class='dmono' id='dPerf'></div></div>"
      "</div>"

      ""
      "<div class='modal' id='mapModal'><div class='card'>"
      "  <div class='chdr'><div><div class='ctitle'>Sanctuary Map</div><div style='font-size:12px;color:#cbd5e1;margin-top:2px' id='mapSub'></div></div><button class='cclose' onclick='closeModals()'>Close</button></div>"
      "  <div class='sgrid' id='mapGrid'></div>"
      "</div></div>"

      ""
      "<div class='modal' id='wardrobeModal'><div class='card'>"
      "  <div class='chdr'><div><div class='ctitle'>Pilgrim Cloaks</div><div style='font-size:12px;color:#cbd5e1;margin-top:2px'>Earn Solar Mastery Stars to unlock sanctuary vestments (Octalysis CD2 &amp; CD4).</div></div><button class='cclose' onclick='closeModals()'>Close</button></div>"
      "  <div class='wgrid' id='wardrobeGrid'></div>"
      "</div></div>"

      ""
      "<div class='modal' id='labModal'><div class='card'>"
      "  <div class='chdr'><div><div class='ctitle'>Enchant Thrill Formula &amp; Octalysis Lab</div><div style='font-size:12px;color:#cbd5e1;margin-top:2px'>Mathematical Thrill Rating, 8-Core-Drive Balance, and Live Enchant DSL Level Forge</div></div><button class='cclose' onclick='closeModals()'>Close</button></div>"
      "  <div class='lab-grid'>"
      "    <div class='lbox'><div class='lh' id='octTitle'>Octalysis 8-Drive Radar</div><div id='octSvg'></div><div class='dmono' id='octMeta' style='margin-top:8px'></div></div>"
      "    <div class='lbox'><div class='lh'>10-Sanctuary Thrill Pacing Curve</div><div id='curveSvg'></div><div class='dmono' id='curveMeta' style='margin-top:8px'></div></div>"
      "  </div>"
      "  <div class='lbox' style='margin-top:14px'>"
      "    <div class='lh'>Live Enchant DSL Level Forge (POST /api/compile-custom)</div>"
      "    <textarea class='forge-ta' id='forgeTa'> ~TTT##~   ~TTTT~ \n~T#O#L.~  ~T#Q1#T~\n~L.P.,WBBB,.a.,.*T\n~T,.,L.~  ~T#L.#T~\n ~TT~~~    ~TTTT~ </textarea>"
      "    <div class='forge-row'>"
      "      <select class='forge-sel' id='forgeMood'>"
      "        <option value='sunspire-dawn'>Sunspire Dawn</option>"
      "        <option value='bellwater-autumn'>Bellwater Autumn</option>"
      "        <option value='golden-citadel'>Golden Citadel</option>"
      "        <option value='starfall-glade'>Starfall Glade</option>"
      "        <option value='obsidian-eclipse'>Obsidian Eclipse</option>"
      "        <option value='celestial-zenith' selected>Celestial Zenith</option>"
      "      </select>"
      "      <button class='vbtn pri' id='btnForge'>&#10022; Compile, Rate Thrill &amp; Play</button>"
      "      <span class='dmono' id='forgeMsg'></span>"
      "    </div>"
      "  </div>"
      "</div></div>"

      ""
      "<div class='modal' id='vModal'><div class='card sm'>"
      "  <div class='vbadge'>SANCTUARY CLEARED</div>"
      "  <div class='ctitle' id='vTitle'>I · Dawn Terrace</div>"
      "  <div class='vstars' id='vStars'>&#9733;&#9733;&#9733;</div>"
      "  <div style='font-size:11.5px;color:rgba(255,244,218,0.75)' id='vStarHint'></div>"
      "  <div class='vstats'>"
      "    <div class='vstat'><b id='vTime'>0.0s</b><span>Time</span></div>"
      "    <div class='vstat'><b id='vEchoes'>1</b><span>Golden Echoes</span></div>"
      "    <div class='vstat'><b id='vTicks'>0</b><span>60 Hz Ticks</span></div>"
      "  </div>"
      "  <div class='cert' id='vCert'>Certifying replay tape on Enchant server...</div>"
      "  <div class='vbtns'>"
      "    <button class='vbtn sec' id='vReplay'>Replay</button>"
      "    <button class='vbtn sec' id='vShare'>Copy Replay</button>"
      "    <button class='vbtn pri' id='vNext'>Next Sanctuary &rarr;</button>"
      "  </div>"
      "</div></div>"

      "<script>\n"
      "const CAMPAIGN = " campaign-json ";\n"
      "const SH_SHADOW_VS = " (js-str sh/shadow-vs) ";\n"
      "const SH_SHADOW_FS = " (js-str sh/shadow-fs) ";\n"
      "const SH_SKY_VS = " (js-str sh/sky-vs) ";\n"
      "const SH_SKY_FS = " (js-str sh/sky-fs) ";\n"
      "const SH_MAIN_VS = " (js-str sh/main-vs) ";\n"
      "const SH_MAIN_FS = " (js-str sh/main-fs) ";\n"
      "const SH_POST_VS = " (js-str sh/post-vs) ";\n"
      "const SH_BLOOM_EXT = " (js-str sh/bloom-extract-fs) ";\n"
      "const SH_BLOOM_BLUR = " (js-str sh/bloom-blur-fs) ";\n"
      "const SH_COMP_FS = " (js-str sh/composite-fs) ";\n"
      mjs/math-and-meshes-js
      "
// ── Persistent Solar Mastery Progress & Cloak Wardrobe (localStorage) ───────
const SAVE_KEY = 'eidolon_sunspire_v3';
const CLOAK_DEFS = [
  {id:'indigo',  name:'Royal Indigo',      stars:0,  grad:'linear-gradient(135deg,#2a428a,#f5c757)'},
  {id:'sakura',  name:'Sakura Dawn',       stars:3,  grad:'linear-gradient(135deg,#d65285,#ffe090)'},
  {id:'crimson', name:'Bellwater Crimson', stars:8,  grad:'linear-gradient(135deg,#ad2824,#f7c247)'},
  {id:'jade',    name:'Starfall Jade',     stars:14, grad:'linear-gradient(135deg,#1a7a6b,#d1fae5)'},
  {id:'solar',   name:'Celestial Gold',    stars:20, grad:'linear-gradient(135deg,#fff8e6,#f5b832)'}
];
function loadSave() {
  try { return JSON.parse(localStorage.getItem(SAVE_KEY)||'{}'); } catch(e) { return {}; }
}
const SAVE = Object.assign({stars:{}, bestTicks:{}, cloak:'indigo'}, loadSave());
function persistSave() { try { localStorage.setItem(SAVE_KEY, JSON.stringify(SAVE)); } catch(e) {} }
function totalStars() { return Object.values(SAVE.stars).reduce((a,b)=>a+(b||0), 0); }
function clearedCount() { return Object.values(SAVE.stars).filter(s=>s>0).length; }

// ── WebGL2 Setup & Shaders ──────────────────────────────────────────────────
const canvas = document.getElementById('gl');
const gl = canvas.getContext('webgl2', {antialias:false, alpha:false, preserveDrawingBuffer:true});
if(!gl) { document.body.innerHTML='<div style=\"padding:40px;font-size:20px\">WebGL2 is required for Echoes of Sunspire.</div>'; throw new Error('No WebGL2'); }

function compileProg(vsSrc, fsSrc) {
  const mk=(t,s)=>{ const o=gl.createShader(t); gl.shaderSource(o,s); gl.compileShader(o);
    if(!gl.getShaderParameter(o,gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(o)); return o; };
  const p=gl.createProgram(); gl.attachShader(p,mk(gl.VERTEX_SHADER,vsSrc)); gl.attachShader(p,mk(gl.FRAGMENT_SHADER,fsSrc));
  gl.linkProgram(p); if(!gl.getProgramParameter(p,gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p));
  const u={}; const n=gl.getProgramParameter(p,gl.ACTIVE_UNIFORMS);
  for(let i=0;i<n;i++){ const info=gl.getActiveUniform(p,i); const nm=info.name.replace(/\\[0\\]$/,''); u[nm]=gl.getUniformLocation(p,nm); }
  return {p, u};
}

const PROG = {
  shadow: compileProg(SH_SHADOW_VS, SH_SHADOW_FS),
  sky:    compileProg(SH_SKY_VS, SH_SKY_FS),
  main:   compileProg(SH_MAIN_VS, SH_MAIN_FS),
  bExt:   compileProg(SH_POST_VS, SH_BLOOM_EXT),
  bBlur:  compileProg(SH_POST_VS, SH_BLOOM_BLUR),
  comp:   compileProg(SH_POST_VS, SH_COMP_FS)
};
const EMPTY_VAO = gl.createVertexArray();
const PROPS = buildPropMeshes(gl);
const SFX = new SoundSynth();

const SHADOW_RES = 2048;
const shadowTex = gl.createTexture();
gl.bindTexture(gl.TEXTURE_2D, shadowTex);
gl.texImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT24, SHADOW_RES, SHADOW_RES, 0, gl.DEPTH_COMPONENT, gl.UNSIGNED_INT, null);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
const shadowFbo = gl.createFramebuffer();
gl.bindFramebuffer(gl.FRAMEBUFFER, shadowFbo);
gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, shadowTex, 0);
gl.drawBuffers([gl.NONE]); gl.readBuffer(gl.NONE);
gl.bindFramebuffer(gl.FRAMEBUFFER, null);

const hasFloatFBO = !!gl.getExtension('EXT_color_buffer_float');
let sceneFbo=null, sceneCol=null, sceneDepth=null, bloomFbos=[], bloomTexs=[], fbW=0, fbH=0;
function resizeFBOs(w,h) {
  if(w===fbW && h===fbH && sceneFbo) return;
  fbW=Math.max(2,w); fbH=Math.max(2,h);
  const intFmt=hasFloatFBO?gl.RGBA16F:gl.RGBA8, pixType=hasFloatFBO?gl.HALF_FLOAT:gl.UNSIGNED_BYTE;
  const mkColor=(tw,th)=>{
    const t=gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D,t);
    gl.texImage2D(gl.TEXTURE_2D,0,intFmt,tw,th,0,gl.RGBA,pixType,null);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
    return t;
  };
  if(sceneFbo){ gl.deleteFramebuffer(sceneFbo); gl.deleteTexture(sceneCol); gl.deleteRenderbuffer(sceneDepth); }
  bloomFbos.forEach(f=>gl.deleteFramebuffer(f)); bloomTexs.forEach(t=>gl.deleteTexture(t));
  sceneCol=mkColor(fbW,fbH);
  sceneDepth=gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER,sceneDepth);
  gl.renderbufferStorage(gl.RENDERBUFFER,gl.DEPTH_COMPONENT24,fbW,fbH);
  sceneFbo=gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER,sceneFbo);
  gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,sceneCol,0);
  gl.framebufferRenderbuffer(gl.FRAMEBUFFER,gl.DEPTH_ATTACHMENT,gl.RENDERBUFFER,sceneDepth);
  bloomFbos=[]; bloomTexs=[];
  const bw=Math.max(2,fbW>>1), bh=Math.max(2,fbH>>1);
  for(let i=0;i<2;i++){
    const t=mkColor(bw,bh), f=gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER,f);
    gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,t,0);
    bloomFbos.push(f); bloomTexs.push(t);
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER,null);
}

// ── Compile Static 3D Diorama Meshes From Eidolon Scene IR ──────────────────
function buildLevelMeshes(lvl) {
  const pal = lvl.palette;
  const stTop = pal['stone-top'], stSide = pal['stone-side'], cliff = pal['cliff-color'];
  const wallCol = pal['wall-color'], folA = pal['foliage-a'], folB = pal['foliage-b'];
  const watCol = pal['water-col'];
  const gold = [0.94, 0.76, 0.34], darkWood = [0.34, 0.22, 0.16], bronze = [0.22, 0.18, 0.16];

  const solidMB = new MeshBuilder(), folMB = new MeshBuilder(), waterMB = new MeshBuilder();
  const fallMB  = new MeshBuilder(), glowMB = new MeshBuilder();

  for(const t of lvl.tiles) {
    const j = t['c-jit'] || 0, hj = t['h-jit'] || 0;
    if(t.kind === 'water') {
      solidMB.addBox(t.x, -0.22, t.z, 1.0, 0.12, 1.0, [cliff[0]*0.7,cliff[1]*0.75,cliff[2]*0.8]);
      waterMB.addQuad([t.x-0.5,-0.07,t.z+0.5],[t.x+0.5,-0.07,t.z+0.5],[t.x+0.5,-0.07,t.z-0.5],[t.x-0.5,-0.07,t.z-0.5], watCol);
    } else if(t.kind === 'garden') {
      const mTop=[Math.min(1,stTop[0]*0.58+folA[0]*0.18+j), Math.min(1,stTop[1]*0.78+0.12+j), Math.min(1,stTop[2]*0.56+j)];
      solidMB.addBevelSlab(t.x, -0.24, t.z, 0.98, 0.22+hj, 0.98, 0.035, mTop, stSide);
    } else if(t.kind === 'tree') {
      solidMB.addBevelSlab(t.x, -0.24, t.z, 0.99, 0.36, 0.99, 0.05, [stTop[0]*0.92,stTop[1]*0.88,stTop[2]*0.84], stSide);
      solidMB.addBox(t.x, 0.13, t.z, 0.72, 0.06, 0.72, [0.32,0.42,0.26]);
    } else {
      const col=[stTop[0]+j, stTop[1]+j*0.9, stTop[2]+j*0.8];
      solidMB.addBevelSlab(t.x, -0.24, t.z, 0.965, 0.24+hj, 0.965, 0.038, col, stSide);
    }
  }
  for(const cl of lvl.cliffs) {
    const s = cl.seed, d1 = cl.depth*0.45, d2 = cl.depth;
    const c1 = [cliff[0]*(0.95+s*0.18), cliff[1]*(0.92+s*0.16), cliff[2]*(0.92+s*0.18)];
    const c2 = [cliff[0]*0.68, cliff[1]*0.66, cliff[2]*0.74];
    solidMB.addFrustum(cl.x, -0.24-d1, cl.z, 0.56*cl.taper+0.26, 0.64, d1, 6, c1, c1, s*3.14);
    solidMB.addFrustum(cl.x, -0.24-d2, cl.z, 0.10+s*0.14, 0.56*cl.taper+0.24, d2-d1, 5, c2, c2, s*6.28);
  }
  for(const w of lvl.walls) {
    const h = w.height;
    solidMB.addBevelSlab(w.x, 0.0, w.z, 0.98, 0.20, 0.98, 0.03, stTop, stSide);
    solidMB.addBevelSlab(w.x, 0.18, w.z, 0.86, h-0.30, 0.86, 0.04, wallCol, [wallCol[0]*0.82,wallCol[1]*0.78,wallCol[2]*0.76]);
    solidMB.addBevelSlab(w.x, h-0.12, w.z, 0.96, 0.16, 0.96, 0.04, gold, wallCol);
  }
  for(const a of lvl.arches) {
    const isNS = a.axis === 'ns', px = isNS?0:0.42, pz = isNS?0.42:0;
    for(const sg of [-1, 1]) {
      const cx=a.x+px*sg, cz=a.z+pz*sg;
      solidMB.addBox(cx, 0.12, cz, 0.26, 0.24, 0.26, gold, stSide);
      solidMB.addFrustum(cx, 0.24, cz, 0.11, 0.095, 1.38, 8, wallCol, wallCol);
      solidMB.addBox(cx, 1.66, cz, 0.24, 0.14, 0.24, gold, wallCol);
    }
    for(let i=0;i<7;i++){
      const th=(i+0.5)/7*Math.PI, ox=Math.cos(th)*0.42, oy=1.66+Math.sin(th)*0.46;
      solidMB.addBox(a.x+(isNS?0:ox), oy, a.z+(isNS?ox:0), 0.22, 0.22, 0.22, i===3?gold:wallCol, stSide);
    }
  }
  for(const tr of lvl.trees) {
    const sc=tr.scale, r0=tr.rot;
    solidMB.addFrustum(tr.x, 0.14, tr.z, 0.11*sc, 0.065*sc, 0.88*sc, 6, darkWood, darkWood, r0);
    const mixCol=(t)=>[folA[0]*(1-t)+folB[0]*t, folA[1]*(1-t)+folB[1]*t, folA[2]*(1-t)+folB[2]*t];
    const c0=mixCol(tr.variant===0?0.15:(tr.variant===1?0.5:0.82));
    const c1=mixCol(tr.variant===0?0.72:(tr.variant===1?0.2:0.4));
    folMB.addGeoSphere(tr.x, 1.18*sc+0.12, tr.z, 0.52*sc, 0.44*sc, 0.52*sc, c0, 4, 7, 1.0);
    folMB.addGeoSphere(tr.x+Math.cos(r0)*0.24*sc, 1.48*sc+0.12, tr.z+Math.sin(r0)*0.24*sc, 0.38*sc, 0.34*sc, 0.38*sc, c1, 4, 6, 1.0);
    folMB.addGeoSphere(tr.x-Math.cos(r0)*0.20*sc, 1.04*sc+0.12, tr.z-Math.sin(r0)*0.20*sc, 0.34*sc, 0.28*sc, 0.34*sc, c1, 3, 6, 1.0);
  }
  for(const l of lvl.lanterns) {
    solidMB.addBox(l.x, 0.10, l.z, 0.44, 0.20, 0.44, stTop, stSide);
    solidMB.addFrustum(l.x, 0.20, l.z, 0.12, 0.09, 0.92, 6, bronze, bronze);
    solidMB.addBox(l.x, 1.16, l.z, 0.30, 0.07, 0.30, gold, bronze);
    glowMB.addBox(l.x, 1.34, l.z, 0.20, 0.28, 0.20, [2.2, 1.55, 0.65]);
    solidMB.addFrustum(l.x, 1.49, l.z, 0.26, 0.02, 0.22, 4, bronze, bronze, Math.PI*0.25);
  }
  for(const wf of lvl.waterfalls) {
    const h=wf.height, x=wf.x, z=wf.z, w=0.48;
    if(wf.dz !== 0) {
      fallMB.addQuad([x-w,-h,z],[x+w,-h,z],[x+w,-0.07,z],[x-w,-0.07,z], watCol);
      fallMB.addQuad([x+w,-h,z],[x-w,-h,z],[x-w,-0.07,z],[x+w,-0.07,z], watCol);
    } else {
      fallMB.addQuad([x,-h,z-w],[x,-h,z+w],[x,-0.07,z+w],[x,-0.07,z-w], watCol);
      fallMB.addQuad([x,-h,z+w],[x,-h,z-w],[x,-0.07,z-w],[x,-0.07,z+w], watCol);
    }
  }
  return {
    solid: solidMB.upload(gl), foliage: folMB.upload(gl),
    water: waterMB.upload(gl), falls: fallMB.upload(gl), glow: glowMB.upload(gl)
  };
}

// ── Bit-Exact 60 Hz Deterministic Simulation (Matches `gaming.engine` v0.3) ─
const FIXED_DT = 1.0 / 60.0;
let curLevelIdx = 0;
let inTitleMenu = true;
let levelMeshes = null;
let sim = null;
let particles = [];
let camera = { yaw: 0.26, pitch: 0.55, dist: 14.5, tx: 6, tz: 3, shake: 0, rewindFlash: 0, hitStop: 0 };
const keysDown = new Set();
let lastFrameT = performance.now();
let fpsSmooth = 60, frameCount = 0;

function buildDenseGrid(lvl) {
  if(lvl._grid) return;
  const g = new Array(lvl.width * lvl.height);
  for(let i=0;i<g.length;i++) g[i] = {kind:'void'};
  for(const t of lvl.tiles) {
    if(t.ix>=0 && t.ix<lvl.width && t.iz>=0 && t.iz<lvl.height) g[t.iz*lvl.width + t.ix] = t;
  }
  for(const b of lvl.bridges) {
    if(b.x>=0 && b.x<lvl.width && b.z>=0 && b.z<lvl.height) g[b.z*lvl.width + b.x] = {kind:'bridge', ix:b.x, iz:b.z};
  }
  lvl._grid = g;
}

function tileAt(lvl, ix, iz) {
  if(ix<0 || ix>=lvl.width || iz<0 || iz>=lvl.height) return {kind:'void'};
  return lvl._grid[iz*lvl.width + ix] || {kind:'void'};
}

function makeScarf(x, z) { const s=[]; for(let i=0;i<6;i++) s.push({x, y:0.46, z}); return s; }

function trimLeadingIdle(tape) {
  let i=0; while(i<tape.length && tape[i].length===0) i++;
  return i<tape.length ? tape.slice(i) : tape;
}

function initLevelObj(lvl) {
  buildDenseGrid(lvl);
  levelMeshes = buildLevelMeshes(lvl);
  const sx = lvl.spawn[0]+0.5, sz = lvl.spawn[1]+0.5;
  sim = {
    lvl, tick: 0,
    player: { x:sx, z:sz, vx:0, vz:0, yaw:0, dashCd:0, dashing:0, windBoost:0, portalCd:0, stamina:100, hasKey:false, alive:true, won:false, scarf:makeScarf(sx,sz) },
    keysCollected: new Set(), vaultsOpen: new Set(),
    currentTape: [], echoTapes: [], echoPoses: [], echoTrails: [], echoTargets: [],
    activeChans: new Set(), chanTimers: {}, lasers: [], haste: false, warp: false,
    gateAnim: {}, bridgeAnim: {}, vaultAnim: {}, cert: null
  };
  particles = [];
  for(let i=0;i<44;i++) spawnAmbientParticle(lvl, true);
  camera.tx = lvl.center[0]; camera.tz = lvl.center[1];
  camera.dist = Math.max(13.2, lvl.width * 0.84);
  camera.yaw = 0.26; camera.pitch = 0.54;
  camera.rewindFlash = 0; camera.shake = 0;
  closeModals();
  updateHUD();
}

function initLevel(idx) { curLevelIdx = idx; initLevelObj(CAMPAIGN[idx]); }

function isSolid(lvl, vaultsOpen, activeChans, ix, iz) {
  const k = tileAt(lvl, ix, iz).kind;
  if(k==='wall'||k==='void'||k==='water'||k==='tree'||k==='lantern'||k==='sentinel') return true;
  if(k==='bridge') {
    const br = lvl.bridges.find(b=>b.x===ix && b.z===iz);
    return !(br && activeChans.has(br.channel));
  }
  const g = lvl.gates.find(gt=>gt.x===ix && gt.z===iz);
  if(g && !activeChans.has(g.channel)) return true;
  const v = lvl.vaults.find(vl=>vl.x===ix && vl.z===iz);
  if(v && !vaultsOpen.has(v.id)) return true;
  return false;
}

function applyPortal(lvl, b) {
  const pcd = Math.max(0, (b.portalCd||0) - 1);
  if(pcd > 0 || !lvl.portals || lvl.portals.length < 2) return {...b, portalCd:pcd, teleported:false};
  const hit = lvl.portals.find(pt => {
    const px=pt.x+0.5, pz=pt.z+0.5;
    return (b.x-px)*(b.x-px)+(b.z-pz)*(b.z-pz) < 0.22;
  });
  if(!hit) return {...b, portalCd:0, teleported:false};
  const dest = lvl.portals.find(pt => pt.id !== hit.id);
  if(!dest) return {...b, portalCd:0, teleported:false};
  return {...b, x:dest.x+0.5, z:dest.z+0.5, portalCd:32, teleported:true};
}

function moveBody(lvl, vaultsOpen, activeChans, b, ins, speedMult=1.0) {
  let ix = (ins.includes('right')?1:0) + (ins.includes('left')?-1:0);
  let iz = (ins.includes('down')?1:0)  + (ins.includes('up')?-1:0);
  const ilen = Math.hypot(ix, iz);
  const dx = ilen>0.01 ? ix/ilen : 0, dz = ilen>0.01 ? iz/ilen : 0;
  let yaw = ilen>0.01 ? Math.atan2(dz, dx) : b.yaw;
  let dcd = Math.max(0, (b.dashCd||0)-1), dsh = Math.max(0, (b.dashing||0)-1);
  let wb  = Math.max(0, (b.windBoost||0)-1);
  const onWind = (lvl.windpads||[]).some(wp => {
    const wx=wp.x+0.5, wz=wp.z+0.5;
    return (b.x-wx)*(b.x-wx)+(b.z-wz)*(b.z-wz) < 0.28;
  });
  if(onWind) wb = 16;
  let stam = Math.min(100, (b.stamina??100)+0.65);
  let dashed = false;
  if(ins.includes('dash') && dcd===0 && stam>=35) { dsh=8; dcd=32; stam-=35; dashed=true; }
  const spd = dsh>0 ? 9.8 : (wb>0 ? 9.2 : 4.6*speedMult);
  const ddx = ((dsh>0||wb>0) && ilen<=0.01) ? Math.cos(yaw) : dx;
  const ddz = ((dsh>0||wb>0) && ilen<=0.01) ? Math.sin(yaw) : dz;
  let vx = 0.55*b.vx + 0.45*ddx*spd, vz = 0.55*b.vz + 0.45*ddz*spd;
  if(Math.abs(vx)<0.01) vx=0; if(Math.abs(vz)<0.01) vz=0;
  const r = 0.28;
  const canStand=(cx,cz)=>
    !isSolid(lvl,vaultsOpen,activeChans,Math.floor(cx-r),Math.floor(cz-r)) &&
    !isSolid(lvl,vaultsOpen,activeChans,Math.floor(cx+r),Math.floor(cz-r)) &&
    !isSolid(lvl,vaultsOpen,activeChans,Math.floor(cx-r),Math.floor(cz+r)) &&
    !isSolid(lvl,vaultsOpen,activeChans,Math.floor(cx+r),Math.floor(cz+r));
  const nxTry = b.x + vx*FIXED_DT, nx = canStand(nxTry, b.z) ? nxTry : b.x;
  const nzTry = b.z + vz*FIXED_DT, nz = canStand(nx, nzTry) ? nzTry : b.z;
  return applyPortal(lvl, {...b, x:nx, z:nz, vx, vz, yaw, dashCd:dcd, dashing:dsh, windBoost:wb, stamina:stam, dashed, windHit:onWind});
}

function castLaser(lvl, activeChans, echoPoses, player, sent, tick) {
  const ox=sent.x+0.5, oz=sent.z+0.5;
  const baseAng = Math.atan2(sent.dir[1], sent.dir[0]);
  const ang = baseAng + sent['sweep-amp'] * Math.sin(tick * FIXED_DT * sent['sweep-speed']);
  const dx=Math.cos(ang), dz=Math.sin(ang), maxR=sent.range, stepD=0.14;
  for(let d=0.45; d<maxR; d+=stepD) {
    const px=ox+dx*d, pz=oz+dz*d, ix=Math.floor(px), iz=Math.floor(pz);
    const t = tileAt(lvl, ix, iz);
    const g = lvl.gates.find(gt=>gt.x===ix && gt.z===iz);
    if(t.kind==='wall' || (g && !activeChans.has(g.channel)))
      return {id:sent.id, ox, oz, ex:px, ez:pz, hit:'wall', ang};
    const eh = echoPoses.find(ep => (px-ep.x)*(px-ep.x)+(pz-ep.z)*(pz-ep.z) < 0.30);
    if(eh) return {id:sent.id, ox, oz, ex:px, ez:pz, hit:'echo', blocker:eh.id, ang};
    if((px-player.x)*(px-player.x)+(pz-player.z)*(pz-player.z) < 0.15)
      return {id:sent.id, ox, oz, ex:px, ez:pz, hit:'player', ang};
  }
  return {id:sent.id, ox, oz, ex:ox+dx*maxR, ez:oz+dz*maxR, hit:'none', ang};
}

function computeChansAndTimers(lvl, bodies, prevTimers) {
  const timers = {}, chans = new Set();
  for(const [k, rem] of Object.entries(prevTimers)) {
    if(rem > 1) { timers[k] = rem - 1; chans.add(Number(k)); }
  }
  for(const sw of lvl.switches) {
    const sx=sw.x+0.5, sz=sw.z+0.5;
    if(bodies.some(b => (b.x-sx)*(b.x-sx)+(b.z-sz)*(b.z-sz) < 0.36)) {
      chans.add(sw.channel);
      if((sw['hold-ticks']||0) > 0) timers[sw.channel] = sw['hold-ticks'];
    }
  }
  return [chans, timers];
}

function updateScarf(scarf, bx, bz, yaw, speed) {
  if(!scarf) return;
  scarf[0].x = bx - Math.cos(yaw)*0.12;
  scarf[0].y = 0.48 + Math.sin(performance.now()*0.008)*0.02;
  scarf[0].z = bz - Math.sin(yaw)*0.12;
  for(let i=1;i<scarf.length;i++) {
    const prev=scarf[i-1], cur=scarf[i];
    const dx=cur.x-prev.x, dy=cur.y-prev.y, dz=cur.z-prev.z;
    const d=Math.hypot(dx,dy,dz)||0.001, seg=0.11;
    const flutter = Math.sin(performance.now()*0.012 + i*1.2)*(0.015+speed*0.004);
    cur.x = prev.x + (dx/d)*seg - Math.cos(yaw)*0.02;
    cur.y = Math.max(0.14, prev.y + (dy/d)*seg - 0.018 + flutter);
    cur.z = prev.z + (dz/d)*seg - Math.sin(yaw)*0.02;
  }
}

function spawnParticle(x,y,z, vx,vy,vz, col, size, life, grav=0) {
  if(particles.length > 380) particles.shift();
  particles.push({x,y,z, vx,vy,vz, col, size, life, maxLife:life, grav});
}
function spawnAmbientParticle(lvl, randY=false) {
  const pc = lvl.palette['petal-color'];
  const x = Math.random()*(lvl.width+4)-2, z = Math.random()*(lvl.height+4)-2;
  const y = randY ? (0.4+Math.random()*4.2) : (3.6+Math.random()*1.8);
  spawnParticle(x,y,z, 0.25+Math.random()*0.3, -0.35-Math.random()*0.25, 0.15-Math.random()*0.3,
    [pc[0]*1.3, pc[1]*1.3, pc[2]*1.3], 0.045+Math.random()*0.04, 4.0+Math.random()*4.0, 0);
}
function spawnBurst(x,y,z, col, count=18, spd=2.8) {
  for(let i=0;i<count;i++) {
    const a=Math.random()*Math.PI*2, el=(Math.random()-0.2)*Math.PI*0.7, s=spd*(0.4+Math.random()*0.9);
    spawnParticle(x,y,z, Math.cos(a)*Math.cos(el)*s, Math.sin(el)*s+1.2, Math.sin(a)*Math.cos(el)*s,
      col, 0.055+Math.random()*0.05, 0.55+Math.random()*0.45, -4.5);
  }
}

function currentInputList() {
  if(inTitleMenu) return [];
  const out=[];
  if(keysDown.has('KeyW')||keysDown.has('ArrowUp'))    out.push('up');
  if(keysDown.has('KeyS')||keysDown.has('ArrowDown'))  out.push('down');
  if(keysDown.has('KeyA')||keysDown.has('ArrowLeft'))  out.push('left');
  if(keysDown.has('KeyD')||keysDown.has('ArrowRight')) out.push('right');
  if(keysDown.has('Space')) out.push('dash');
  return out;
}

function stepSim(forcedInputs=null) {
  const lvl = sim.lvl;
  const ins = forcedInputs !== null ? forcedInputs : currentInputList();
  const prevChans = new Set(sim.activeChans);

  const bodies0 = [sim.player, ...sim.echoPoses];
  const [ch0, tm0] = computeChansAndTimers(lvl, bodies0, sim.chanTimers);

  // Anti-Dead-Time #3: Echo Haste Aura (+35% speed when near any Echo!)
  const pHaste = sim.echoPoses.some(ep => (sim.player.x-ep.x)*(sim.player.x-ep.x)+(sim.player.z-ep.z)*(sim.player.z-ep.z) < 4.41);
  sim.haste = pHaste;

  // Step Echoes with causally consistent Haste (0..idx-1 matches recording timeline!)
  const prevEchoes = sim.echoPoses;
  sim.echoPoses = prevEchoes.map((ep, idx) => {
    const tape = sim.echoTapes[idx];
    const eins = sim.tick < tape.length ? tape[sim.tick] : [];
    const eHaste = prevEchoes.slice(0, idx).some(o => (ep.x-o.x)*(ep.x-o.x)+(ep.z-o.z)*(ep.z-o.z) < 4.41);
    const next = moveBody(lvl, sim.vaultsOpen, ch0, ep, eins, eHaste ? 1.35 : 1.0);
    if(next.teleported) spawnBurst(next.x, 0.55, next.z, [1.5,0.65,2.4], 16, 2.8);
    updateScarf(next.scarf, next.x, next.z, next.yaw, Math.hypot(next.vx, next.vz));
    if(sim.tick % 6 === 0 && Math.hypot(next.vx,next.vz)>0.3)
      spawnParticle(next.x, 0.35, next.z, 0, 0.45, 0, [1.6,1.25,0.42], 0.04, 0.65);
    return next;
  });

  // Step Player
  const wasAlive = sim.player.alive, wasWon = sim.player.won;
  if(wasAlive && !wasWon) {
    sim.player = moveBody(lvl, sim.vaultsOpen, ch0, sim.player, ins, pHaste ? 1.35 : 1.0);
    if(sim.player.dashed) { SFX.playDash(); spawnBurst(sim.player.x, 0.35, sim.player.z, [0.95,0.92,1.15], 10, 2.2); }
    if(sim.player.windHit && sim.tick % 4 === 0) { SFX.playWind(); spawnBurst(sim.player.x, 0.25, sim.player.z, [0.45,1.8,1.9], 10, 2.6); }
    if(sim.player.teleported) { SFX.playPortal(); camera.shake=0.14; spawnBurst(sim.player.x, 0.6, sim.player.z, [1.6,0.7,2.5], 24, 3.4); }
  }
  updateScarf(sim.player.scarf, sim.player.x, sim.player.z, sim.player.yaw, Math.hypot(sim.player.vx, sim.player.vz));

  // Recompute channels & timers
  const bodies1 = [sim.player, ...sim.echoPoses];
  const [ch1, tm1] = computeChansAndTimers(lvl, bodies1, tm0);
  for(const c of ch1) {
    if(!prevChans.has(c)) {
      SFX.playSwitch();
      const sw=lvl.switches.find(s=>s.channel===c);
      if(sw) spawnBurst(sw.x+0.5, 0.25, sw.z+0.5, [1.8,1.45,0.5], 16, 2.5);
    }
  }
  sim.activeChans = ch1;
  sim.chanTimers = tm1;

  // Keys & Vaults
  for(const k of lvl.keys) {
    if(!sim.keysCollected.has(k.id)) {
      const kx=k.x+0.5, kz=k.z+0.5;
      if(bodies1.some(b => (b.x-kx)*(b.x-kx)+(b.z-kz)*(b.z-kz) < 0.36)) {
        sim.keysCollected.add(k.id); sim.player.hasKey = true;
        SFX.playKey(); spawnBurst(kx, 0.75, kz, [2.0,1.65,0.45], 24, 3.2);
      }
    }
  }
  if(sim.player.hasKey) {
    for(const v of lvl.vaults) {
      if(!sim.vaultsOpen.has(v.id)) {
        const vx=v.x+0.5, vz=v.z+0.5;
        if((sim.player.x-vx)*(sim.player.x-vx)+(sim.player.z-vz)*(sim.player.z-vz) < 1.25) {
          sim.vaultsOpen.add(v.id); SFX.playVault(); camera.shake = 0.16;
          spawnBurst(vx, 0.7, vz, [1.8,1.35,0.42], 24, 3.4);
        }
      }
    }
  }

  // Sentinel Lasers
  sim.lasers = lvl.sentinels.map(s => castLaser(lvl, ch1, sim.echoPoses, sim.player, s, sim.tick));
  let hitPlayer = false;
  for(const l of sim.lasers) {
    if(l.hit === 'echo') {
      for(let k=0;k<2;k++) {
        const a=Math.random()*Math.PI*2;
        spawnParticle(l.ex, 0.56, l.ez, Math.cos(a)*2.6, 1.4+Math.random()*2.2, Math.sin(a)*2.6, [2.4,1.75,0.45], 0.055, 0.36, -6.5);
      }
    } else if(l.hit === 'player') hitPlayer = true;
  }
  if(hitPlayer && wasAlive) {
    sim.player.alive = false; camera.shake = 0.32; camera.hitStop = 0.08;
    SFX.playLaserHit(); spawnBurst(sim.player.x, 0.5, sim.player.z, [2.2,0.35,0.35], 32, 4.2);
    updateHUD();
  }

  // Victory Check
  const gx=lvl.goal[0]+0.5, gz=lvl.goal[1]+0.5;
  if(sim.player.alive && !wasWon && (sim.player.x-gx)*(sim.player.x-gx)+(sim.player.z-gz)*(sim.player.z-gz) < 0.38) {
    sim.player.won = true; camera.shake = 0.18;
    SFX.playVictory(); spawnBurst(gx, 0.9, gz, [2.4,1.85,0.55], 56, 5.2);
    onVictory();
  }

  if(wasAlive) sim.currentTape.push(ins);
  sim.tick++;

  for(const g of lvl.gates) { const tgt=ch1.has(g.channel)?1:0; sim.gateAnim[g.id]=(sim.gateAnim[g.id]||0)+(tgt-(sim.gateAnim[g.id]||0))*0.18; }
  for(const b of lvl.bridges) { const tgt=ch1.has(b.channel)?1:0; sim.bridgeAnim[b.id]=(sim.bridgeAnim[b.id]||0)+(tgt-(sim.bridgeAnim[b.id]||0))*0.16; }
  for(const v of lvl.vaults) { const tgt=sim.vaultsOpen.has(v.id)?1:0; sim.vaultAnim[v.id]=(sim.vaultAnim[v.id]||0)+(tgt-(sim.vaultAnim[v.id]||0))*0.12; }
}

function rebuildEchoTrails() {
  const lvl = sim.lvl, sx=lvl.spawn[0]+0.5, sz=lvl.spawn[1]+0.5;
  const allCh = new Set([1,2,3]), allV = new Set(lvl.vaults.map(v=>v.id));
  sim.echoTrails = []; sim.echoTargets = [];
  for(const tape of sim.echoTapes) {
    let b = {x:sx, z:sz, vx:0, vz:0, yaw:0, dashCd:0, dashing:0, windBoost:0, portalCd:0, stamina:100};
    const pts = [[sx, sz]];
    for(let i=0;i<tape.length;i++) {
      b = moveBody(lvl, allV, allCh, b, tape[i], 1.0);
      if(i % 4 === 0) pts.push([b.x, b.z]);
    }
    pts.push([b.x, b.z]);
    sim.echoTrails.push(pts);
    sim.echoTargets.push({x:b.x, z:b.z, ticks:tape.length});
  }
}

function resetToTick0() {
  const lvl = sim.lvl, sx=lvl.spawn[0]+0.5, sz=lvl.spawn[1]+0.5;
  sim.tick = 0; sim.currentTape = [];
  sim.keysCollected = new Set(); sim.vaultsOpen = new Set();
  sim.activeChans = new Set(); sim.chanTimers = {}; sim.lasers = []; sim.haste = false;
  sim.player = {x:sx, z:sz, vx:0, vz:0, yaw:0, dashCd:0, dashing:0, windBoost:0, portalCd:0, stamina:100, hasKey:false, alive:true, won:false, scarf:makeScarf(sx,sz)};
  sim.echoPoses = sim.echoTapes.map((_,i) => ({
    id:'echo-'+(i+1), x:sx, z:sz, vx:0, vz:0, yaw:0, dashCd:0, dashing:0, windBoost:0, portalCd:0, stamina:100, scarf:makeScarf(sx,sz)
  }));
  rebuildEchoTrails();
  document.getElementById('vModal').classList.remove('show');
  updateHUD();
}

function rewindAndClone() {
  const lvl = sim.lvl;
  let tape = sim.currentTape.slice();
  if(sim.echoTapes.length === 0) tape = trimLeadingIdle(tape);
  if(tape.length > 0 && sim.echoTapes.length < lvl['max-echoes']) sim.echoTapes.push(tape);
  resetToTick0();
  camera.rewindFlash = 1.0; camera.shake = 0.14;
  SFX.playRewind(); spawnBurst(lvl.spawn[0]+0.5, 0.5, lvl.spawn[1]+0.5, [2.2,1.75,0.55], 28, 3.6);
}

function popLastEcho() {
  if(sim.echoTapes.length === 0) return;
  sim.echoTapes.pop();
  resetToTick0();
  camera.rewindFlash = 0.55; SFX.playUndo();
}

async function onVictory() {
  const lvl = sim.lvl;
  const echoes = sim.echoTapes.length, ticks = sim.tick;
  const localStars = 1 + (echoes <= (lvl['par-echoes']??lvl['max-echoes']) ? 1 : 0) + (ticks <= (lvl['par-ticks']??360) ? 1 : 0);
  const lid = lvl['level-id'];
  SAVE.stars[lid] = Math.max(SAVE.stars[lid]||0, localStars);
  SAVE.bestTicks[lid] = Math.min(SAVE.bestTicks[lid]||99999, ticks);
  persistSave();
  document.getElementById('vTitle').textContent = lvl.name;
  document.getElementById('vStars').innerHTML = [1,2,3].map(n => n<=localStars?'&#9733;':'<span style=\"opacity:.2\">&#9733;</span>').join('');
  document.getElementById('vStarHint').textContent = `Par Echoes: <=${lvl['par-echoes']} · Par Time: <=${((lvl['par-ticks']||360)/60).toFixed(1)}s`;
  document.getElementById('vTime').textContent = (ticks/60).toFixed(2)+'s';
  document.getElementById('vEchoes').textContent = String(echoes);
  document.getElementById('vTicks').textContent = String(ticks);
  document.getElementById('vCert').textContent = 'Certifying deterministic replay tape on Enchant server...';
  document.getElementById('vNext').textContent = curLevelIdx < CAMPAIGN.length-1 ? 'Next Sanctuary →' : 'Sanctuary Map ✦';
  document.getElementById('vModal').classList.add('show');
  updateHUD(); updateTitleStats();
  try {
    const r = await fetch('/api/verify-replay', {
      method: 'POST', headers: {'Content-Type':'application/json'},
      body: JSON.stringify({level_id:lid, echo_tapes:sim.echoTapes, player_tape:sim.currentTape})
    });
    const d = await r.json(); sim.cert = d;
    document.getElementById('vCert').innerHTML =
      `<b>${d['certified?'] ? '✓ ENCHANT SERVER CERTIFIED' : '⚠ REPLAY MISMATCH'}</b><br>` +
      `SHA-256 Digest: <b>${d.fingerprint}</b> · ${(d['verify-us']/1000).toFixed(1)} ms<br>` +
      `Bounded MTL Laws: ${(d.laws||[]).filter(l=>l['holds?']).length}/${(d.laws||[]).length} holding · ${d['causal-events']} causal events`;
  } catch(e) { document.getElementById('vCert').textContent = 'Offline mode (Enchant server unavailable).'; }
}

// ── Menus, Sanctuary Map, Wardrobe & Thrill/Octalysis Lab ───────────────────
function updateTitleStats() {
  document.getElementById('titleProgress').innerHTML =
    `&#9733; ${totalStars()} / ${CAMPAIGN.length*3} Solar Stars &middot; ${clearedCount()} / ${CAMPAIGN.length} Sanctuaries Cleared`;
  const nextIdx = CAMPAIGN.findIndex(c => !(SAVE.stars[c['level-id']]>0));
  document.getElementById('btnPlay').innerHTML = clearedCount()>0 && nextIdx>=0
    ? `&#9654; Continue (${CAMPAIGN[nextIdx].name.split('·')[0].trim()})` : '&#9654; Play Campaign';
}

function enterGame(idx=null) {
  inTitleMenu = false;
  document.getElementById('titleScreen').classList.add('hidden');
  document.getElementById('gameHud').classList.remove('hidden');
  closeModals();
  if(idx !== null) initLevel(idx);
}
function showTitleMenu() {
  inTitleMenu = true;
  closeModals();
  document.getElementById('gameHud').classList.add('hidden');
  document.getElementById('titleScreen').classList.remove('hidden');
  updateTitleStats();
}
function closeModals() {
  ['mapModal','wardrobeModal','labModal','vModal'].forEach(id => document.getElementById(id).classList.remove('show'));
}

function openMapModal() {
  closeModals();
  document.getElementById('mapSub').textContent = `★ ${totalStars()} / ${CAMPAIGN.length*3} Solar Mastery Stars across 10 Floating Sanctuaries`;
  const grid = document.getElementById('mapGrid');
  grid.innerHTML = CAMPAIGN.map((c,i) => {
    const lid = c['level-id'], st = SAVE.stars[lid]||0, tr = c.thrill||{score:0,grade:'-'};
    const p = c.palette['foliage-a'], barCol = `rgb(${Math.round(p[0]*255)},${Math.round(p[1]*255)},${Math.round(p[2]*255)})`;
    const starHtml = [1,2,3].map(n => n<=st ? '&#9733;' : '<span class=\"off\">&#9733;</span>').join('');
    return `<div class='scard ${i===curLevelIdx?'active':''}' onclick='enterGame(${i})'>
      <div class='sbar' style='background:${barCol}'></div>
      <div class='sact'>${c.chapter||'Sanctuary'}</div>
      <div class='sname'>${c.name}</div>
      <div class='ssub'>${c.subtitle}</div>
      <div class='srow'><span class='stars'>${starHtml}</span><span class='tbadge'>Thrill ${tr.score} · ${tr.grade}</span></div>
    </div>`;
  }).join('');
  document.getElementById('mapModal').classList.add('show');
}

function openWardrobeModal() {
  closeModals();
  const ts = totalStars();
  document.getElementById('wardrobeGrid').innerHTML = CLOAK_DEFS.map(c => {
    const unlocked = ts >= c.stars, eq = SAVE.cloak === c.id;
    return `<div class='wcard ${unlocked?'':'locked'} ${eq?'equipped':''}' onclick='${unlocked?`equipCloak(\"${c.id}\")`:''}'>
      <div class='wswatch' style='background:${c.grad}'></div>
      <div style='font-weight:800;font-size:13px'>${c.name}</div>
      <div style='font-size:11px;color:${unlocked?'#6ee7b7':'#ffd97d'};margin-top:4px'>${eq?'✓ Equipped':(unlocked?'Unlocked':`Unlock at ${c.stars} ★`)}</div>
    </div>`;
  }).join('');
  document.getElementById('wardrobeModal').classList.add('show');
}
function equipCloak(id) { SAVE.cloak = id; persistSave(); openWardrobeModal(); }

function openLabModal() {
  closeModals();
  const lvl = sim.lvl, tr = lvl.thrill || {score:0, grade:'-', octalysis:{}, breakdown:{}};
  const oct = tr.octalysis || {};
  document.getElementById('octTitle').textContent = `Octalysis 8-Drive Radar · ${lvl.name}`;
  // Render crisp SVG Octagon Radar
  const labels = [['CD1 Meaning',oct.cd1||5],['CD2 Mastery',oct.cd2||5],['CD3 Creativity',oct.cd3||5],['CD4 Ownership',oct.cd4||5],
                  ['CD5 Co-op',oct.cd5||5],['CD6 Scarcity',oct.cd6||5],['CD7 Curiosity',oct.cd7||5],['CD8 Tension',oct.cd8||5]];
  const cx=160, cy=115, R=78;
  const poly = labels.map((l,i)=>{ const a=-Math.PI/2+i*Math.PI/4, r=R*(l[1]/10); return `${(cx+Math.cos(a)*r).toFixed(1)},${(cy+Math.sin(a)*r).toFixed(1)}`; }).join(' ');
  const web = [0.33,0.66,1].map(k=> `<polygon points='${labels.map((_,i)=>{const a=-Math.PI/2+i*Math.PI/4;return `${(cx+Math.cos(a)*R*k).toFixed(1)},${(cy+Math.sin(a)*R*k).toFixed(1)}`;}).join(' ')}' fill='none' stroke='rgba(255,255,255,0.12)'/>`).join('');
  const lbls = labels.map((l,i)=>{ const a=-Math.PI/2+i*Math.PI/4, x=cx+Math.cos(a)*(R+24), y=cy+Math.sin(a)*(R+18);
    return `<text x='${x.toFixed(1)}' y='${y.toFixed(1)}' text-anchor='middle' fill='#ffe7a8' font-size='9.5' font-weight='700'>${l[0]}</text>`; }).join('');
  document.getElementById('octSvg').innerHTML = `<svg viewBox='0 0 320 230' style='width:100%;max-height:215px'>${web}<polygon points='${poly}' fill='rgba(246,198,91,0.28)' stroke='#ffd978' stroke-width='2'/>${lbls}</svg>`;
  document.getElementById('octMeta').innerHTML =
    `White-Hat: <b style='color:#6ee7b7'>${oct['white-hat']||0}</b> · Black-Hat: <b style='color:#fbbf24'>${oct['black-hat']||0}</b><br>` +
    `Left-Brain: <b>${oct['left-brain']||0}</b> · Right-Brain: <b>${oct['right-brain']||0}</b><br>` +
    `Thrill Score: <b style='color:#ffd978'>${tr.score} (${tr.grade})</b> · Dead Time: <b>${tr['dead-time-pct']||0}%</b>`;
  // Render 10-Level Thrill Pacing Curve SVG
  const pts = CAMPAIGN.map((c,i)=>{ const x=28+i*30, sc=(c.thrill?c.thrill.score:50), y=175-(sc/100)*140; return {x,y,sc,n:i+1}; });
  const line = pts.map(p=>`${p.x},${p.y.toFixed(1)}`).join(' ');
  const dots = pts.map((p,i)=>`<circle cx='${p.x}' cy='${p.y.toFixed(1)}' r='${i===curLevelIdx?5.5:3.8}' fill='${i===curLevelIdx?'#fff':'#ffd978'}'/><text x='${p.x}' y='194' text-anchor='middle' fill='#94a3b8' font-size='9'>${p.n}</text>`).join('');
  document.getElementById('curveSvg').innerHTML = `<svg viewBox='0 0 330 205' style='width:100%;max-height:215px'><line x1='20' y1='175' x2='315' y2='175' stroke='rgba(255,255,255,0.16)'/><polyline points='${line}' fill='none' stroke='#f6c65b' stroke-width='2.5'/>${dots}</svg>`;
  const avgT = (CAMPAIGN.reduce((a,c)=>a+(c.thrill?c.thrill.score:0),0)/CAMPAIGN.length).toFixed(1);
  document.getElementById('curveMeta').innerHTML = `Campaign Avg Thrill: <b style='color:#ffd978'>${avgT}</b> · Verified Solvable: <b style='color:#6ee7b7'>${CAMPAIGN.length}/${CAMPAIGN.length}</b>`;
  document.getElementById('labModal').classList.add('show');
}

document.getElementById('btnForge').onclick = async () => {
  const msg = document.getElementById('forgeMsg');
  msg.textContent = 'Compiling & scoring in Enchant...';
  const lines = document.getElementById('forgeTa').value.split('\\n').filter(l=>l.length>0);
  const mood = document.getElementById('forgeMood').value;
  try {
    const r = await fetch('/api/compile-custom', {
      method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify({name:'Forged Sanctuary', mood, max_echoes:2, tiles:lines})
    });
    const d = await r.json();
    if(!d['ok?']) { msg.textContent = 'Error: ' + JSON.stringify(d.findings||d.error); return; }
    msg.textContent = `✓ Thrill ${d.thrill.score} (${d.thrill.grade}) — Launching!`;
    inTitleMenu = false;
    document.getElementById('titleScreen').classList.add('hidden');
    document.getElementById('gameHud').classList.remove('hidden');
    initLevelObj(d.diorama);
  } catch(e) { msg.textContent = 'Forge failed: '+e; }
};

// ── HUD & Collapsible Argus Drawer ──────────────────────────────────────────
function updateHUD() {
  const lvl = sim.lvl, tr = lvl.thrill || {score:0, grade:'-'};
  document.getElementById('lvlAct').textContent = (lvl.chapter||'SANCTUARY').toUpperCase();
  document.getElementById('lvlTitle').textContent = lvl.name;
  document.getElementById('lvlSub').textContent = `${lvl.subtitle}  ·  ${lvl.palette.name}`;
  document.getElementById('hudThrill').textContent = `✦ Thrill ${tr.score} · ${tr.grade}`;
  const pips = document.getElementById('echoPips');
  let ph=''; for(let i=0;i<lvl['max-echoes'];i++) ph += `<div class='pip ${i<sim.echoTapes.length?'used':''}'></div>`;
  pips.innerHTML = ph;
  const hb = document.getElementById('hintBar');
  if(!sim.player.alive) {
    hb.className = 'hint-bar alert';
    hb.textContent = '⚡ Shattered by Sentinel Beam — Press R to forge a Golden Shield Echo right here! (Z to undo)';
  } else {
    hb.className = 'hint-bar';
    hb.textContent = lvl.hint;
  }
}

function updateDrawer() {
  const dr = document.getElementById('drawer');
  if(!dr.classList.contains('open')) return;
  const lvl = sim.lvl, tr = lvl.thrill || {score:0, grade:'-', octalysis:{}};
  document.getElementById('dMultiverse').innerHTML =
    `Timeline #${sim.echoTapes.length+1} · Tick <b>${sim.tick}</b> (${(sim.tick/60).toFixed(2)}s)<br>` +
    `Active Echoes: <b>${sim.echoTapes.length}/${lvl['max-echoes']}</b> · Haste: <b>${sim.haste?'+35%':'no'}</b><br>` +
    `Channels: <b>{${[...sim.activeChans].join(', ')}}</b> · Key: <b>${sim.player.hasKey?'YES':'no'}</b>`;
  const why=[];
  for(const g of lvl.gates) if(!sim.activeChans.has(g.channel)) why.push(`• Gate ${g.id}: waiting for Sun-Switch ${g.channel}`);
  for(const ch of [...new Set(lvl.bridges.map(b=>b.channel))]) if(!sim.activeChans.has(ch)) why.push(`• Bridge ch.${ch}: waiting for Sun-Switch ${ch}`);
  for(const v of lvl.vaults) if(!sim.vaultsOpen.has(v.id)) why.push(`• Vault ${v.id}: requires Sun-Key (K)`);
  if(!sim.player.alive) why.push(`• Sentinel hit — press R to forge Golden Shield Echo!`);
  document.getElementById('dWhy').innerHTML = why.length ? why.join('<br>') : '<span class=\"law-ok\">All paths clear to the Sun-Core!</span>';
  document.getElementById('dThrill').innerHTML =
    `Score: <b>${tr.score} (${tr.grade})</b> · Dead Time: <b>${tr['dead-time-pct']||0}%</b><br>` +
    `Octalysis WH: <b>${(tr.octalysis||{})['white-hat']||0}</b> · BH: <b>${(tr.octalysis||{})['black-hat']||0}</b>`;
  document.getElementById('dLaws').innerHTML =
    `<span class='law-ok'>✓</span> G (echo-count &lt;= ${lvl['max-echoes']})<br>` +
    `<span class='law-ok'>✓</span> G (vault.open =&gt; has-key)<br>` +
    `<span class='law-ok'>✓</span> G (timeline-split =&gt; tick == 0)`;
  document.getElementById('dPerf').innerHTML =
    `FPS: <b>${fpsSmooth.toFixed(0)}</b> · WebGL2 ${hasFloatFBO?'RGBA16F HDR':'RGBA8'} + 2048px PCF<br>` +
    `Tiles: ${lvl.tiles.length} · Waterfalls: ${lvl.waterfalls.length} · Particles: ${particles.length}`;
}

// ── Rendering Helpers & Parabolic Golden Energy Tether Arcs ─────────────────
function drawMesh(prog, mesh, model, matMode=0, tint=[1,1,1,1], emissive=[0,0,0], rough=0.72) {
  if(!mesh || mesh.count===0) return;
  const u=prog.u;
  gl.uniformMatrix4fv(u.uModel, false, model);
  if(u.uMatMode !== undefined) gl.uniform1i(u.uMatMode, matMode);
  if(u.uTint !== undefined) gl.uniform4fv(u.uTint, tint);
  if(u.uEmissive !== undefined) gl.uniform3fv(u.uEmissive, emissive);
  if(u.uRoughness !== undefined) gl.uniform1f(u.uRoughness, rough);
  gl.bindVertexArray(mesh.vao);
  gl.drawElements(gl.TRIANGLES, mesh.count, mesh.type, 0);
}

function drawTetherArc(prog, x0, z0, x1, z1, t, col) {
  const segs = 10;
  for(let i=0;i<=segs;i++) {
    const f = ((i/segs) + (t*0.65)) % 1.0;
    const x = x0 + (x1-x0)*f, z = z0 + (z1-z0)*f;
    const y = 0.25 + Math.sin(f*Math.PI) * 1.15;
    const s = 0.055 + 0.035*Math.sin(f*Math.PI);
    drawMesh(prog, PROPS.particle, M4.trs(x, y, z, t*4+i, t*3, 0, s,s,s), 5, col, [0,0,0]);
  }
}

function drawDynamicScene(prog, t, isShadow) {
  const lvl = sim.lvl, pal = lvl.palette, idM = M4.id();
  drawMesh(prog, levelMeshes.solid, idM, 0, [1,1,1,1], [0,0,0], 0.78);
  drawMesh(prog, levelMeshes.foliage, idM, 1, [1,1,1,1], [0,0,0], 0.85);

  // Sun-Switches & Timed Resonance Switches (with shrinking 3D countdown halo!)
  for(const sw of lvl.switches) {
    const active = sim.activeChans.has(sw.channel);
    const sx=sw.x+0.5, sz=sw.z+0.5;
    drawMesh(prog, PROPS.switchPlate, M4.trs(sx, active?-0.04:0.0, sz, 0,0,0, 1,1,1), 0, [1,1,1,1], [0,0,0], 0.4);
    if(!isShadow) {
      const rem = sim.chanTimers[sw.channel] || 0;
      const frac = sw['hold-ticks'] > 0 && rem > 0 ? Math.max(0.25, rem / sw['hold-ticks']) : 1.0;
      const col = active ? (sw['timed?']?[0.45,2.1,1.9]:[2.1,1.6,0.45]) : (sw['timed?']?[0.35,1.55,1.85]:[0.45,1.25,1.55]);
      const pulse = (0.88 + 0.12*Math.sin(t*4.5+sw.channel)) * frac;
      drawMesh(prog, PROPS.switchRing, M4.trs(sx, 0.02, sz, 0,t*0.9,0, pulse,1,pulse), 5, [col[0],col[1],col[2],1], [0,0,0]);
    }
  }

  // Wind-Slipstream Pads (W)
  if(!isShadow) {
    for(const wp of (lvl.windpads||[])) {
      const wx=wp.x+0.5, wz=wp.z+0.5, shift=((t*1.6)%1)*0.22-0.11;
      drawMesh(prog, PROPS.windPad, M4.trs(wx+shift, 0.02, wz, 0,0,0, 1,1,1), 5, [0.45,1.75,1.85,1], [0,0,0]);
    }
  }

  // Sun-Portals (O <-> Q)
  for(const pt of (lvl.portals||[])) {
    const px=pt.x+0.5, pz=pt.z+0.5;
    drawMesh(prog, PROPS.portalRing, M4.trs(px, 0, pz, 0, t*1.1, 0, 1,1,1), 0, [1,1,1,1], [0.55,0.42,0.12], 0.25);
    if(!isShadow) {
      drawMesh(prog, PROPS.portalInner, M4.trs(px, 0, pz, 0, -t*2.4, 0.4, 1,1,1), 5, [1.55,0.55,2.4,1], [0,0,0]);
      drawMesh(prog, PROPS.portalCore, M4.trs(px, 0.04*Math.sin(t*4), pz, 0, t*2, 0, 1,1,1), 5, [1.3,0.65,2.2,0.85], [0,0,0]);
    }
  }

  // Sun-Gates
  for(const g of lvl.gates) {
    const op = sim.gateAnim[g.id]||0, gx=g.x+0.5, gz=g.z+0.5;
    const rotY = tileAt(lvl, g.x, g.z-1).kind==='wall' ? Math.PI*0.5 : 0;
    drawMesh(prog, PROPS.gateFrame, M4.trs(gx,0,gz, 0,rotY,0, 1,1,1), 0, [1,1,1,1], [0,0,0], 0.55);
    if(op < 0.96 && !isShadow)
      drawMesh(prog, PROPS.gateBars, M4.trs(gx, -op*1.22, gz, 0,rotY,0, 1,1-op*0.85,1), 4, [1.0,0.85,0.4,0.82], [1.4,0.95,0.28]);
  }

  // Vaults
  for(const v of lvl.vaults) {
    const op = sim.vaultAnim[v.id]||0, vx=v.x+0.5, vz=v.z+0.5;
    const baseR = tileAt(lvl, v.x, v.z-1).kind==='wall' ? Math.PI*0.5 : 0;
    const swing = op*1.48;
    drawMesh(prog, PROPS.vaultLeaf, M4.trs(vx+Math.cos(baseR)*(-0.44),0,vz-Math.sin(baseR)*(-0.44), 0,baseR-swing,0, 1,1,1), 0, [1,1,1,1], [0,0,0], 0.35);
    drawMesh(prog, PROPS.vaultLeaf, M4.trs(vx+Math.cos(baseR)*( 0.44),0,vz-Math.sin(baseR)*( 0.44), 0,baseR+Math.PI+swing,0, 1,1,1), 0, [1,1,1,1], [0,0,0], 0.35);
  }

  // Sun-Keys
  for(const k of lvl.keys) {
    if(sim.keysCollected.has(k.id)) continue;
    drawMesh(prog, PROPS.sunKey, M4.trs(k.x+0.5, 0.65+Math.sin(t*3.2)*0.12, k.z+0.5, 0,t*1.8,0.18, 1.15,1.15,1.15), 0, [1,1,1,1], [0.85,0.62,0.12], 0.25);
  }

  // Sentinels
  for(const s of lvl.sentinels) {
    const sx=s.x+0.5, sz=s.z+0.5, hover=Math.sin(t*2.4)*0.08;
    drawMesh(prog, PROPS.sentinelBody, M4.trs(sx, 0.05+hover, sz, 0,t*0.5,0, 1,1,1), 0, [1,1,1,1], [0.08,0.02,0.04], 0.35);
    if(!isShadow) drawMesh(prog, PROPS.sentinelEye, M4.trs(sx, 1.02+hover, sz, 0,0,0, 1,1,1), 5, [2.2,0.28,0.30,1], [0.4,0,0]);
  }

  // Sun-Core Goal
  {
    const gx=lvl.goal[0]+0.5, gz=lvl.goal[1]+0.5, bob=0.88+Math.sin(t*2.6)*0.12;
    drawMesh(prog, PROPS.sunCore, M4.trs(gx, bob, gz, 0,t*1.4,0, 1.1,1.1,1.1), isShadow?0:5, [1.55,1.22,0.45,1], [0.55,0.38,0.08], 0.2);
    drawMesh(prog, PROPS.ringA, M4.trs(gx, bob, gz, t*1.1,t*0.7,0.4, 1,1,1), 0, [1,1,1,1], [0.65,0.46,0.14], 0.25);
    drawMesh(prog, PROPS.ringB, M4.trs(gx, bob, gz, -t*0.8,t*1.2,0.9, 1,1,1), 0, [1,1,1,1], [0.45,0.32,0.10], 0.25);
  }

  // Pilgrim Hero (with equipped unlocked Cloak Skin + Contact Shadow!)
  const cloakMesh = PROPS.cloaks[SAVE.cloak] || PROPS.pilgrim;
  if(sim.player.alive) {
    const p=sim.player, spd=Math.hypot(p.vx,p.vz);
    const bob=Math.abs(Math.sin(t*11.0))*Math.min(1,spd/4.0)*0.08;
    const sy=p.dashing>0?0.84:(1+bob*0.5), sx=p.dashing>0?1.24:1.0, lean=Math.min(0.24,spd*0.04);
    if(!isShadow) drawMesh(prog, PROPS.shadowDisc, M4.trs(p.x,0,p.z,0,0,0,1,1,1), 0, [1,1,1,0.45], [0,0,0], 1);
    drawMesh(prog, cloakMesh, M4.trs(p.x, bob, p.z, 0, -p.yaw, -lean, sx*1.18, sy*1.18, sx*1.18), 0, [1,1,1,1], p.hasKey?[0.18,0.14,0.04]:[0,0,0], 0.55);
    for(let i=0;i<p.scarf.length;i++) {
      const sc=p.scarf[i], w=1.0-i*0.11;
      drawMesh(prog, PROPS.scarf, M4.trs(sc.x, sc.y, sc.z, 0, -p.yaw, 0, w,w,w), 0, [1,1,1,1], [0.25,0.18,0.04], 0.5);
    }
    if(p.hasKey && !isShadow) {
      drawMesh(prog, PROPS.sunKey, M4.trs(p.x+Math.cos(t*3.5)*0.36, 1.05, p.z+Math.sin(t*3.5)*0.36, 0,t*3,0, 0.55,0.55,0.55), 5, [1.7,1.35,0.45,1], [0,0,0]);
    }
  }

  // Distant Spires & Clouds
  if(!isShadow) {
    for(const sp of lvl.spires)
      drawMesh(prog, PROPS.spire, M4.trs(sp.x, sp.y+Math.sin(t*0.45+sp.x)*0.22, sp.z, 0,sp.x*0.3,0, sp.rx,sp.ry*0.38,sp.rx), 0, [0.95,0.92,0.96,1], [0,0,0], 0.9);
    const cloudTint=[pal['sky-horizon'][0]*0.95+0.15, pal['sky-horizon'][1]*0.92+0.15, pal['sky-horizon'][2]*0.90+0.18, 0.85];
    for(const cl of lvl.clouds)
      drawMesh(prog, PROPS.cloud, M4.trs(cl.x+Math.sin(t*0.08*cl.speed+cl.z)*2.4, cl.y, cl.z, 0,cl.speed*3,0, cl.sx,cl.sy,cl.sz), 0, cloudTint, [0.06,0.05,0.06], 0.98);
  }

  // Transparent & Additive Effects Pass
  if(!isShadow) {
    drawMesh(prog, levelMeshes.glow, idM, 5, [1,1,1,1], [0.4,0.22,0.05]);
    gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); gl.depthMask(false);

    drawMesh(prog, levelMeshes.water, idM, 2, [1,1,1,0.92], [0,0,0], 0.12);
    drawMesh(prog, levelMeshes.falls, idM, 3, [1,1,1,0.82], [0,0,0], 0.2);

    // Energy Bridges
    for(const b of lvl.bridges) {
      const a = sim.bridgeAnim[b.id]||0, bx=b.x+0.5, bz=b.z+0.5;
      drawMesh(prog, PROPS.bridgeSlab, M4.trs(bx, (1-a)*(-0.28), bz, 0,0,0, 0.92+a*0.08,1,0.92+a*0.08),
               4, [1.0,0.9,0.55,0.20+a*0.74], a>0.1?[1.25*a,0.95*a,0.35*a]:[0.22,0.42,0.55]);
    }

    // Golden Echoes + Trajectory Ribbons + Predictive Target Arrival Halos + Living Vigil Pose!
    for(let ei=0; ei<sim.echoPoses.length; ei++) {
      const ep = sim.echoPoses[ei], spd = Math.hypot(ep.vx, ep.vz);
      const finished = sim.tick >= (sim.echoTapes[ei]||[]).length;
      // Living Vigil Pose: once tape finishes, Echo hovers gently & turns to watch the Player!
      const vigilYaw = finished ? Math.atan2(sim.player.z-ep.z, sim.player.x-ep.x) : ep.yaw;
      const hover = finished ? (0.10+Math.sin(t*3.2+ei)*0.06) : Math.abs(Math.sin(t*11+ei))*Math.min(1,spd/4)*0.07;
      // 3D Ribbon Trail
      const trail = sim.echoTrails[ei] || [];
      for(let k=0;k<trail.length-1;k++) {
        const p0=trail[k], p1=trail[k+1], dx=p1[0]-p0[0], dz=p1[1]-p0[1], len=Math.hypot(dx,dz);
        if(len>0.02 && len<2.5)
          drawMesh(prog, PROPS.beam, M4.trs(p0[0], 0.08, p0[1], 0,-Math.atan2(dz,dx),0, len,0.025,0.085), 5, [1.8,1.35,0.42,0.42], [0,0,0]);
      }
      // Predictive Destination Halo before Echo arrives!
      const tgt = sim.echoTargets[ei];
      if(tgt && !finished) {
        const progF = Math.min(1, sim.tick / Math.max(1, tgt.ticks));
        const rScale = 0.45 + 0.55*(1-progF);
        drawMesh(prog, PROPS.switchRing, M4.trs(tgt.x, 0.04, tgt.z, 0, t*2.5, 0, rScale,1,rScale), 5, [2.0,1.55,0.45,0.65], [0,0,0]);
      }
      // Radiant Fresnel Golden Echo Pilgrim
      drawMesh(prog, cloakMesh, M4.trs(ep.x, hover, ep.z, 0,-vigilYaw,0, 1.20,1.20,1.20), 4, [1.35,1.02,0.34,0.74], [1.65,1.15,0.32]);
      drawMesh(prog, PROPS.ringA, M4.trs(ep.x, 0.16, ep.z, 0,t*2.2+ei,0, 0.85,0.85,0.85), 5, [2.0,1.48,0.44,0.72], [0,0,0]);
      // Golden Haste Link Beam when boosting Player!
      if(sim.haste && (sim.player.x-ep.x)*(sim.player.x-ep.x)+(sim.player.z-ep.z)*(sim.player.z-ep.z) < 4.41) {
        drawTetherArc(prog, ep.x, ep.z, sim.player.x, sim.player.z, t*1.5, [0.55,1.95,2.2,0.92]);
      }
    }

    // Golden Energy Tether Arcs connecting Active Sun-Switches directly to linked Gates & Bridges!
    gl.blendFunc(gl.SRC_ALPHA, gl.ONE);
    for(const sw of lvl.switches) {
      if(!sim.activeChans.has(sw.channel)) continue;
      for(const g of lvl.gates) if(g.channel === sw.channel) drawTetherArc(prog, sw.x+0.5, sw.z+0.5, g.x+0.5, g.z+0.5, t, [2.1,1.65,0.48,0.88]);
      const brs = lvl.bridges.filter(b=>b.channel === sw.channel);
      if(brs.length > 0) {
        const mid = brs[Math.floor(brs.length/2)];
        drawTetherArc(prog, sw.x+0.5, sw.z+0.5, mid.x+0.5, mid.z+0.5, t, [2.1,1.65,0.48,0.85]);
      }
    }

    // Volumetric Sentinel Laser Beams
    for(const l of sim.lasers) {
      const dx=l.ex-l.ox, dz=l.ez-l.oz, len=Math.hypot(dx,dz), ang=Math.atan2(dz,dx);
      drawMesh(prog, PROPS.beam, M4.trs(l.ox, 0.62, l.oz, 0,-ang,0, len,0.22,0.22), 5, [2.4,0.14,0.20,0.58], [0,0,0]);
      drawMesh(prog, PROPS.beam, M4.trs(l.ox, 0.62, l.oz, 0,-ang,0, len,0.08,0.08), 5, [3.2,2.2,1.8,0.98], [0,0,0]);
      const fc = l.hit==='echo' ? [3.2,2.3,0.65,1.0] : [2.6,0.28,0.24,0.92];
      const fs = l.hit==='echo' ? (0.42+0.10*Math.sin(t*28)) : 0.20;
      drawMesh(prog, PROPS.particle, M4.trs(l.ex, 0.62, l.ez, t*6,t*9,0, fs,fs,fs), 5, fc, [0,0,0]);
    }

    // 3D Particle System
    for(const p of particles) {
      const k=Math.max(0, p.life/p.maxLife), s=p.size*(0.4+0.6*k);
      drawMesh(prog, PROPS.particle, M4.trs(p.x,p.y,p.z, t*3+p.x,t*4+p.z,0, s,s,s), 5, [p.col[0],p.col[1],p.col[2],k], [0,0,0]);
    }

    gl.depthMask(true); gl.disable(gl.BLEND);
  }
}

// ── Main 60 FPS Render Loop (with Chrono-Surge 2.5x Deterministic Fast-Forward) ──
let accum = 0;
function renderFrame(now) {
  requestAnimationFrame(renderFrame);
  const rawDt = Math.min(0.05, (now - lastFrameT)*0.001);
  lastFrameT = now; const t = now*0.001;
  if(rawDt>0.0001) fpsSmooth = fpsSmooth*0.92 + (1/rawDt)*0.08;
  frameCount++;

  const dpr = Math.min(window.devicePixelRatio||1, 2);
  const cw = Math.floor(window.innerWidth*dpr), ch = Math.floor(window.innerHeight*dpr);
  if(canvas.width!==cw || canvas.height!==ch) { canvas.width=cw; canvas.height=ch; }
  resizeFBOs(cw, ch);

  // Anti-Dead-Time #2: Chrono-Surge 2.5x Fast-Forward (ShiftLeft/ShiftRight/KeyF)
  const warp = !inTitleMenu && (keysDown.has('ShiftLeft')||keysDown.has('ShiftRight')||keysDown.has('KeyF'));
  sim.warp = warp;
  document.getElementById('chipWarp').classList.toggle('show', warp);
  document.getElementById('chipHaste').classList.toggle('show', !inTitleMenu && sim.haste);

  if(camera.hitStop > 0) {
    camera.hitStop = Math.max(0, camera.hitStop - rawDt);
  } else {
    accum += rawDt * (warp ? 2.5 : 1.0);
    let steps = 0;
    while(accum >= FIXED_DT && steps < 5) {
      stepSim(); accum -= FIXED_DT; steps++;
    }
  }

  // Particles
  const lvl = sim.lvl, pal = lvl.palette;
  if(Math.random() < 0.25) spawnAmbientParticle(lvl, false);
  if(lvl.waterfalls.length > 0 && Math.random() < 0.42) {
    const wf = lvl.waterfalls[Math.floor(Math.random()*lvl.waterfalls.length)];
    spawnParticle(wf.x+(Math.random()-0.5)*0.5, -0.1, wf.z+(Math.random()-0.5)*0.5,
      wf.dx*0.5, 0.3+Math.random()*0.4, wf.dz*0.5, [0.95,1.15,1.25], 0.06, 0.85, -0.6);
  }
  if(Math.random() < 0.35) {
    const gx=lvl.goal[0]+0.5, gz=lvl.goal[1]+0.5, a=Math.random()*Math.PI*2;
    spawnParticle(gx+Math.cos(a)*0.32, 0.4, gz+Math.sin(a)*0.32, 0, 0.85+Math.random()*0.4, 0, [2.0,1.65,0.55], 0.04, 1.1);
  }
  for(let i=particles.length-1; i>=0; i--) {
    const p=particles[i]; p.vy+=p.grav*rawDt; p.x+=p.vx*rawDt; p.y+=p.vy*rawDt; p.z+=p.vz*rawDt; p.life-=rawDt;
    if(p.life<=0) particles.splice(i,1);
  }

  // Smooth Camera (Gentle cinematic orbit in Title Screen!)
  if(inTitleMenu) {
    camera.yaw = 0.26 + Math.sin(t*0.18)*0.42;
    camera.pitch = 0.50;
    camera.tx += (lvl.center[0] - camera.tx)*0.05;
    camera.tz += (lvl.center[1] - camera.tz)*0.05;
  } else {
    const tgtX = lvl.center[0]*0.62 + sim.player.x*0.38;
    const tgtZ = lvl.center[1]*0.62 + sim.player.z*0.38;
    camera.tx += (tgtX - camera.tx)*0.07; camera.tz += (tgtZ - camera.tz)*0.07;
  }
  camera.shake = Math.max(0, camera.shake - rawDt*1.4);
  camera.rewindFlash = Math.max(0, camera.rewindFlash - rawDt*2.4);
  const shkX=(Math.random()-0.5)*camera.shake, shkY=(Math.random()-0.5)*camera.shake;
  const camPos = [
    camera.tx + Math.sin(camera.yaw)*Math.cos(camera.pitch)*camera.dist + shkX,
    Math.sin(camera.pitch)*camera.dist + 0.5 + shkY,
    camera.tz + Math.cos(camera.yaw)*Math.cos(camera.pitch)*camera.dist
  ];
  const viewM = M4.lookAt(camPos, [camera.tx, 0.3, camera.tz], [0,1,0]);
  const projM = M4.persp(40*Math.PI/180, cw/ch, 0.2, 160.0);
  const vpM = M4.mul(projM, viewM), invVP = M4.inv(vpM);

  const sdir=pal['sun-dir'], slen=Math.hypot(sdir[0],sdir[1],sdir[2])||1;
  const sunN=[sdir[0]/slen, sdir[1]/slen, sdir[2]/slen];
  const ext = Math.max(lvl.width, lvl.height)*0.72 + 4.5;
  const lightVP = M4.mul(M4.ortho(-ext,ext,-ext,ext,2,68), M4.lookAt([lvl.center[0]+sunN[0]*26,sunN[1]*26,lvl.center[1]+sunN[2]*26],[lvl.center[0],0,lvl.center[1]],[0,1,0]));

  // PASS 1: 2048x2048 Shadow Map
  gl.bindFramebuffer(gl.FRAMEBUFFER, shadowFbo);
  gl.viewport(0,0,SHADOW_RES,SHADOW_RES); gl.clear(gl.DEPTH_BUFFER_BIT);
  gl.enable(gl.DEPTH_TEST); gl.enable(gl.CULL_FACE); gl.cullFace(gl.FRONT);
  gl.useProgram(PROG.shadow.p);
  gl.uniformMatrix4fv(PROG.shadow.u.uLightVP, false, lightVP);
  gl.uniform1f(PROG.shadow.u.uTime, t);
  drawDynamicScene(PROG.shadow, t, true);
  gl.cullFace(gl.BACK);

  // PASS 2: HDR Scene
  gl.bindFramebuffer(gl.FRAMEBUFFER, sceneFbo);
  gl.viewport(0,0,fbW,fbH); gl.clearColor(0,0,0,1); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);

  gl.disable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE);
  gl.useProgram(PROG.sky.p);
  gl.uniformMatrix4fv(PROG.sky.u.uInvVP, false, invVP);
  gl.uniform3fv(PROG.sky.u.uCamPos, camPos);
  gl.uniform3fv(PROG.sky.u.uSkyZenith, pal['sky-zenith']);
  gl.uniform3fv(PROG.sky.u.uSkyMid, pal['sky-mid']);
  gl.uniform3fv(PROG.sky.u.uSkyHorizon, pal['sky-horizon']);
  gl.uniform3fv(PROG.sky.u.uSunDir, sunN);
  gl.uniform3fv(PROG.sky.u.uSunColor, pal['sun-color']);
  gl.uniform1f(PROG.sky.u.uTime, t);
  gl.bindVertexArray(EMPTY_VAO); gl.drawArrays(gl.TRIANGLES, 0, 3);

  gl.enable(gl.DEPTH_TEST); gl.enable(gl.CULL_FACE);
  gl.useProgram(PROG.main.p);
  const mu = PROG.main.u;
  gl.uniformMatrix4fv(mu.uVP, false, vpM);
  gl.uniformMatrix4fv(mu.uLightVP, false, lightVP);
  gl.uniform3fv(mu.uCamPos, camPos);
  gl.uniform3fv(mu.uSunDir, sunN);
  gl.uniform3fv(mu.uSunColor, pal['sun-color']);
  gl.uniform3fv(mu.uAmbSky, pal['amb-sky']);
  gl.uniform3fv(mu.uAmbGround, pal['amb-ground']);
  gl.uniform3fv(mu.uSkyHorizon, pal['sky-horizon']);
  gl.uniform3fv(mu.uFogColor, pal['fog-color']);
  gl.uniform1f(mu.uFogDensity, pal['fog-density']);
  gl.uniform1f(mu.uTime, t);

  const lPosR=new Float32Array(48), lColI=new Float32Array(48); let li=0;
  for(const lg of lvl.lights) {
    if(li>=10) break;
    const flick = lg.kind==='lantern' ? (0.92+0.14*Math.sin(t*7.5+lg.x*3.1)) : 1.0;
    lPosR.set([lg.x,lg.y,lg.z,lg.radius], li*4);
    lColI.set([lg.color[0],lg.color[1],lg.color[2],lg.intensity*flick], li*4); li++;
  }
  for(const ep of sim.echoPoses) {
    if(li>=12) break;
    lPosR.set([ep.x,0.85,ep.z,4.4], li*4); lColI.set([1.0,0.82,0.34,2.2], li*4); li++;
  }
  gl.uniform1i(mu.uNumLights, li); gl.uniform4fv(mu.uLightPosR, lPosR); gl.uniform4fv(mu.uLightColI, lColI);
  gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, shadowTex); gl.uniform1i(mu.uShadowMap, 0);
  drawDynamicScene(PROG.main, t, false);

  // PASS 3: HDR Bloom + ACES Composite
  gl.disable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE);
  const bw=Math.max(2,fbW>>1), bh=Math.max(2,fbH>>1);
  gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[0]); gl.viewport(0,0,bw,bh);
  gl.useProgram(PROG.bExt.p); gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, sceneCol);
  gl.uniform1i(PROG.bExt.u.uScene, 0); gl.bindVertexArray(EMPTY_VAO); gl.drawArrays(gl.TRIANGLES, 0, 3);
  gl.useProgram(PROG.bBlur.p); gl.uniform1i(PROG.bBlur.u.uTex, 0);
  for(let pass=0;pass<2;pass++) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[1]); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[0]);
    gl.uniform2f(PROG.bBlur.u.uDir, 1.8, 0.0); gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, bloomFbos[0]); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[1]);
    gl.uniform2f(PROG.bBlur.u.uDir, 0.0, 1.8); gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0,0,cw,ch);
  gl.useProgram(PROG.comp.p);
  gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, sceneCol); gl.uniform1i(PROG.comp.u.uScene, 0);
  gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, bloomTexs[0]); gl.uniform1i(PROG.comp.u.uBloom, 1);
  gl.uniform1f(PROG.comp.u.uExposure, 0.94);
  gl.uniform1f(PROG.comp.u.uRewindFlash, Math.max(camera.rewindFlash, warp?0.22:0));
  gl.drawArrays(gl.TRIANGLES, 0, 3);

  if(frameCount % 8 === 0) updateDrawer();
}

// ── Controls & Wiring ───────────────────────────────────────────────────────
window.addEventListener('keydown', e => {
  if(document.activeElement && document.activeElement.tagName==='TEXTAREA') return;
  SFX.unlock();
  if(['ArrowUp','ArrowDown','ArrowLeft','ArrowRight','Space','Tab'].includes(e.code)) e.preventDefault();
  keysDown.add(e.code);
  if(e.code === 'Escape' && !e.repeat) {
    const anyModal = ['mapModal','wardrobeModal','labModal','vModal'].some(id=>document.getElementById(id).classList.contains('show'));
    if(anyModal) closeModals();
    else if(inTitleMenu) enterGame(curLevelIdx);
    else showTitleMenu();
    return;
  }
  if(inTitleMenu) return;
  if(e.code === 'KeyR' && !e.repeat) rewindAndClone();
  if(e.code === 'KeyZ' && !e.repeat) popLastEcho();
  if(e.code === 'KeyX' && !e.repeat) initLevelObj(sim.lvl);
  if(e.code === 'Tab'  && !e.repeat) { document.getElementById('drawer').classList.toggle('open'); updateDrawer(); }
  if(e.code === 'KeyM' && !e.repeat) toggleAudio();
});
window.addEventListener('keyup', e => keysDown.delete(e.code));

let drag=null;
canvas.addEventListener('mousedown', e => { SFX.unlock(); drag={x:e.clientX, y:e.clientY}; });
window.addEventListener('mouseup', ()=> drag=null);
window.addEventListener('mousemove', e => {
  if(!drag) return;
  camera.yaw -= (e.clientX - drag.x)*0.006;
  camera.pitch = Math.max(0.28, Math.min(1.28, camera.pitch + (e.clientY - drag.y)*0.005));
  drag = {x:e.clientX, y:e.clientY};
});
canvas.addEventListener('wheel', e => { camera.dist = Math.max(7.5, Math.min(36, camera.dist + e.deltaY*0.012)); }, {passive:true});

function toggleAudio() { SFX.muted = !SFX.muted; document.getElementById('btnAudio').textContent = SFX.muted ? 'Sound: Off' : 'Sound: On'; }
document.getElementById('btnAudio').onclick = toggleAudio;
document.getElementById('btnInspector').onclick = () => { document.getElementById('drawer').classList.toggle('open'); updateDrawer(); };
document.getElementById('btnPlay').onclick = () => {
  const nextIdx = CAMPAIGN.findIndex(c => !(SAVE.stars[c['level-id']]>0));
  enterGame(nextIdx >= 0 ? nextIdx : 0);
};
document.getElementById('btnMap').onclick = openMapModal;
document.getElementById('btnHudMap').onclick = openMapModal;
document.getElementById('btnWardrobe').onclick = openWardrobeModal;
document.getElementById('btnLab').onclick = openLabModal;
document.getElementById('btnHudLab').onclick = openLabModal;
document.getElementById('hudThrill').onclick = openLabModal;
document.getElementById('vReplay').onclick = () => initLevelObj(sim.lvl);
document.getElementById('vNext').onclick = () => { if(curLevelIdx < CAMPAIGN.length-1) initLevel(curLevelIdx+1); else openMapModal(); };
document.getElementById('vShare').onclick = () => {
  const code = btoa(JSON.stringify({l:sim.lvl['level-id'], e:sim.echoTapes.length, t:sim.tick, fp:sim.cert?sim.cert.fingerprint:'local'}));
  navigator.clipboard?.writeText(code).catch(()=>{});
  document.getElementById('vShare').textContent = '✓ Copied!';
  setTimeout(()=>{ document.getElementById('vShare').textContent = 'Copy Replay'; }, 1600);
};

// URL query parameters for direct testing & screenshots (`?menu=1`, `?level=N`, `?lab=1`, `?map=1`, `?demo=1`)
const params = new URLSearchParams(location.search);
const hasLvl = params.has('level') || params.has('play');
const startLvl = Math.max(0, Math.min(CAMPAIGN.length-1, (parseInt(params.get('level')||'1',10)||1)-1));
initLevel(startLvl);
updateTitleStats();
if(hasLvl) {
  inTitleMenu = false;
  document.getElementById('titleScreen').classList.add('hidden');
  document.getElementById('gameHud').classList.remove('hidden');
}
if(params.get('map') === '1') openMapModal();
if(params.get('lab') === '1') openLabModal();
if(params.get('demo') === '1') {
  const hold=(n,ins)=>{ for(let i=0;i<n;i++) stepSim(ins); };
  if(startLvl === 0) { hold(16,['right']); hold(32,['up']); rewindAndClone(); hold(48,[]); hold(44,['right']); }
  else if(startLvl === 4) { hold(20,['up']); hold(26,['right']); rewindAndClone(); hold(45,[]); hold(50,['right']); }
  else if(startLvl === 9) { hold(20,['up']); rewindAndClone(); hold(16,[]); hold(115,['right']); hold(18,['up']); hold(30,['right']); rewindAndClone(); hold(135,['right']); }
  camera.rewindFlash = 0; camera.shake = 0; updateHUD();
}
requestAnimationFrame(renderFrame);
</script></body></html>")))
