(ns gaming.leyforge.factory-meshes-js
  "Procedural 3D Cel-Shaded Fantasy Factory Machine Meshes & WebAudio Synth for LEYFORGE.")

(def factory-meshes-js
  "
function buildFactoryMeshes(gl) {
  const M = {};
  const stone=[0.84,0.80,0.72], darkSt=[0.46,0.44,0.46], brass=[0.94,0.72,0.26], copper=[0.86,0.44,0.24];
  const wood=[0.54,0.34,0.20], teal=[0.18,0.88,0.82], violet=[0.74,0.32,0.98], ivory=[0.96,0.94,0.88];

  // 1. Belt-Rune (carved stone channel + directional rune arrow facing +X!)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0, 0.0, 0, 0.94, 0.14, 0.82, 0.03, [0.58,0.60,0.64], darkSt);
    mb.addBox(0, 0.14,  0.37, 0.94, 0.07, 0.08, stone);
    mb.addBox(0, 0.14, -0.37, 0.94, 0.07, 0.08, stone);
    M.belt = mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addBox( 0.12, 0.16, 0.0, 0.18, 0.03, 0.12, teal);
    mb.addBox(-0.08, 0.16, 0.14, 0.22, 0.03, 0.08, teal);
    mb.addBox(-0.08, 0.16,-0.14, 0.22, 0.03, 0.08, teal);
    M.beltChevron = mb.upload(gl);
  }
  // 2. Ley-Extractor (octagonal brass frame + crystal drill!)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 0.90,0.24,0.90, 0.04, stone, darkSt);
    mb.addBox(-0.34,0.52,-0.34, 0.14,0.68,0.14, brass);
    mb.addBox( 0.34,0.52,-0.34, 0.14,0.68,0.14, brass);
    mb.addBox(-0.34,0.52, 0.34, 0.14,0.68,0.14, brass);
    mb.addBox( 0.34,0.52, 0.34, 0.14,0.68,0.14, brass);
    mb.addBevelSlab(0,0.82,0, 0.86,0.18,0.86, 0.04, copper, brass);
    // Output chute facing +X
    mb.addBox(0.42,0.26,0, 0.22,0.22,0.34, brass);
    M.extractor = mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0.12,0, 0.02,0.22,0.66, 6, [1.2,0.95,0.42], brass);
    M.drill = mb.upload(gl);
  }
  // 3. Alchemical Crucible (fantasy copper cauldron + gilded rim + glowing brew!)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 0.90,0.18,0.90, 0.04, stone, darkSt);
    mb.addFrustum(0,0.18,0, 0.34,0.42,0.36, 10, copper, copper);
    mb.addFrustum(0,0.54,0, 0.42,0.32,0.22, 10, copper, [0.72,0.32,0.18]);
    mb.addTorus(0,0.75,0, 0.33,0.055, 16,6, brass);
    mb.addBox(0.42,0.28,0, 0.22,0.20,0.30, brass);
    M.crucible = mb.upload(gl);
  }
  { const mb=new MeshBuilder(); mb.addFrustum(0,0.70,0, 0.28,0.28,0.06, 10, [1.5,1.15,0.45],[1.5,1.15,0.45]); M.brew=mb.upload(gl); }
  // 4. Runic Splitter (gilded triple-way arch)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 0.92,0.20,0.92, 0.04, stone, darkSt);
    mb.addBox(0,0.48,0, 0.42,0.46,0.42, brass);
    mb.addFrustum(0,0.72,0, 0.28,0.02,0.34, 4, teal, teal);
    M.splitter = mb.upload(gl);
  }
  // 5. Harmonic Tuning Fork Pylon (NOVEL MECHANIC #1!)
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.38,0.30,0.26, 8, stone, darkSt);
    mb.addFrustum(0,0.26,0, 0.10,0.10,0.42, 8, brass, brass);
    mb.addBox(0,0.68,0, 0.14,0.10,0.54, brass);
    mb.addBox(0,1.08, 0.22, 0.11,0.78,0.11, [1.05,0.88,0.38]);
    mb.addBox(0,1.08,-0.22, 0.11,0.78,0.11, [1.05,0.88,0.38]);
    M.pylon = mb.upload(gl);
  }
  { const mb=new MeshBuilder(); mb.addTorus(0,0.18,0, 1.42,0.032, 32,6, [0.35,1.8,1.65]); M.chordRing=mb.upload(gl); }
  // 6. Dissonance Condenser (NOVEL MECHANIC #1b — levitating violet prism!)
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.42,0.34,0.24, 6, [0.24,0.18,0.32], [0.18,0.14,0.24]);
    mb.addFrustum(0,0.24,0, 0.12,0.04,0.55, 4, violet, [0.42,0.18,0.64]);
    mb.addBox(0.42,0.24,0, 0.20,0.20,0.28, violet);
    M.condenser = mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0.0,0, 0.24,0.01,0.32, 4, [1.4,0.5,2.2], violet);
    mb.addFrustum(0,-0.32,0, 0.01,0.24,0.32, 4, [1.4,0.5,2.2], violet);
    M.voidPrism = mb.upload(gl);
  }
  // 7. Sky-Catapult (NOVEL MECHANIC #3 — wooden & brass fantasy launcher!)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 0.90,0.18,0.90, 0.04, wood, [0.38,0.22,0.12]);
    mb.addBox(0,0.38, 0.30, 0.64,0.36,0.12, wood);
    mb.addBox(0,0.38,-0.30, 0.64,0.36,0.12, wood);
    mb.addBox(0.24,0.56,0, 0.12,0.12,0.72, brass);
    M.catapultBase = mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addBox(-0.24,0.08,0, 0.72,0.09,0.12, brass);
    mb.addFrustum(-0.54,0.06,0, 0.18,0.24,0.16, 8, copper, brass);
    M.catapultArm = mb.upload(gl);
  }
  // 8. Catcher Bowl (wide gilded lotus chalice)
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.38,0.26,0.24, 8, stone, darkSt);
    mb.addFrustum(0,0.24,0, 0.24,0.46,0.34, 10, brass, copper);
    mb.addTorus(0,0.58,0, 0.45,0.05, 18,6, [1.0,0.88,0.42]);
    M.catcher = mb.upload(gl);
  }
  // 9. Flux Reservoir Silo (NOVEL MECHANIC #2 — crystal storage tower!)
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.44,0.42,0.26, 8, stone, darkSt);
    mb.addFrustum(0,0.26,0, 0.36,0.36,1.10, 8, [0.42,0.78,0.96], [0.30,0.62,0.84]);
    mb.addTorus(0,0.52,0, 0.38,0.045, 16,6, brass);
    mb.addTorus(0,0.98,0, 0.38,0.045, 16,6, brass);
    mb.addFrustum(0,1.36,0, 0.42,0.04,0.34, 8, copper, brass);
    M.silo = mb.upload(gl);
  }
  // 10. Chrono-Loom (NOVEL MECHANIC #4 — spinning golden hourglass!)
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 0.92,0.20,0.92, 0.04, ivory, stone);
    mb.addFrustum(0,0.20,0, 0.28,0.04,0.38, 8, brass, brass);
    mb.addFrustum(0,0.58,0, 0.04,0.28,0.38, 8, brass, brass);
    mb.addBox(0,0.98,0, 0.62,0.10,0.62, [1.0,0.86,0.38]);
    M.chronoLoom = mb.upload(gl);
  }
  // 11. Central Ley-Spire Monument!
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,0,0, 1.32,0.28,1.32, 0.06, ivory, stone);
    mb.addFrustum(0,0.28,0, 0.54,0.38,1.15, 8, stone, [0.70,0.66,0.64]);
    mb.addTorus(0,1.42,0, 0.44,0.07, 18,6, brass);
    mb.addFrustum(0,1.45,0, 0.34,0.12,0.95, 6, ivory, stone);
    M.spire = mb.upload(gl);
  }
  // 12. Resource Crystal Vein Cluster & Glowing Item Gem
  {
    const mb=new MeshBuilder();
    mb.addFrustum( 0.00,0.0, 0.00, 0.22,0.02,0.72, 5, [1,1,1],[0.86,0.86,0.90], 0.2);
    mb.addFrustum( 0.22,0.0, 0.14, 0.15,0.02,0.48, 5, [1,1,1],[0.82,0.82,0.88], 1.1);
    mb.addFrustum(-0.20,0.0,-0.12, 0.16,0.02,0.54, 5, [1,1,1],[0.84,0.84,0.90], 2.3);
    M.vein = mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.16,0.01,0.18, 6, [1,1,1],[0.9,0.9,0.95]);
    mb.addFrustum(0,-0.18,0, 0.01,0.16,0.18, 6, [1,1,1],[0.82,0.82,0.9]);
    M.itemGem = mb.upload(gl);
  }
  // 13. Selection Cursor / Blueprint Ghost Frame & Bottleneck Beacon
  { const mb=new MeshBuilder(); mb.addTorus(0,0.08,0, 0.48,0.045, 4,6, [1,1,1]); M.cursor=mb.upload(gl); }
  { const mb=new MeshBuilder(); mb.addFrustum(0,0,0, 0.01,0.22,0.52, 4, [1,1,1],[1,1,1]); M.beacon=mb.upload(gl); }
  { const mb=new MeshBuilder(); mb.addTorus(0,0,0, 0.58,0.036, 24,6, [1.2,0.95,0.38]); M.haloRing=mb.upload(gl); }
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.5,0.01,0.5, 4, [1,1,1],[1,1,1]);
    mb.addFrustum(0,-0.5,0, 0.01,0.5,0.5, 4, [1,1,1],[1,1,1]);
    M.particle = mb.upload(gl);
  }
  return M;
}

class FactoryAudio {
  constructor() { this.ctx=null; this.muted=false; }
  unlock() {
    if(this.muted) return;
    if(!this.ctx) { const AC=window.AudioContext||window.webkitAudioContext; if(AC) this.ctx=new AC(); }
    if(this.ctx && this.ctx.state==='suspended') this.ctx.resume().catch(()=>{});
  }
  tone(f, dur, type='triangle', vol=0.07, delay=0, slide=null) {
    if(this.muted || !this.ctx) return;
    const t=this.ctx.currentTime+delay, o=this.ctx.createOscillator(), g=this.ctx.createGain();
    o.type=type; o.frequency.setValueAtTime(f,t);
    if(slide) o.frequency.exponentialRampToValueAtTime(slide,t+dur);
    g.gain.setValueAtTime(0.0001,t); g.gain.exponentialRampToValueAtTime(vol,t+0.012);
    g.gain.exponentialRampToValueAtTime(0.0001,t+dur);
    o.connect(g); g.connect(this.ctx.destination); o.start(t); o.stop(t+dur+0.02);
  }
  place()    { this.tone(440, 0.11, 'triangle', 0.08, 0, 660); }
  remove()   { this.tone(330, 0.12, 'sine', 0.06, 0, 190); }
  catapult() { this.tone(240, 0.18, 'sine', 0.05, 0, 620); }
  deliver()  { this.tone(880, 0.16, 'sine', 0.04, 0); }
  forecast() { [523.25, 659.25, 783.99, 1046.5].forEach((f,i)=>this.tone(f,0.28,'triangle',0.06,i*0.04)); }
  milestone(){ [523.25, 659.25, 783.99, 1046.5, 1318.5].forEach((f,i)=>this.tone(f,0.65,'triangle',0.09,i*0.06)); }
}
")
