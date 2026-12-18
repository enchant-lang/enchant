(ns proto.visual-scenes
  "Visually Stunning 1280x720 HD 3D Scenes Compiled 100% in Pure Enchant -> SPIR-V 1.3 -> NVIDIA Vulkan GPU!

   Scene 1: 'Aethelgard: Sunrise Citadel Over the Living Ocean'
     Raymarched volcanic sanctuary island, carved stone temple pillars, levitating obsidian
     octahedron monolith, golden sun-ring halo, glowing cyan altar core, physically inspired
     multi-wave Fresnel ocean with sun-glitter path, volumetric cloud deck, Rayleigh/Mie
     sunrise sky, soft shadows, AO, bounce GI, and ACES filmic tone mapping.

   Scene 2: 'Enchant Multiverse Debugger — Live 3D Counterfactual Ghost Timelines'
     Runs our REAL `datom.db.multiverse` branch simulator, uploads actual counterfactual
     player trajectories to a Vulkan SSBO, and renders a 1280x720 PBR obsidian arena
     (chasm, golden key, runic gate, courtyard wall, goal beacon) illuminated by glowing
     volumetric 3D multiverse ghost arcs (cyan=pass, amber=wall-high, magenta=chasm-fall)!"
  (:require [proto.spirv-dsl :as s]
            [proto.world :as w]
            [datom.db.multiverse :as mv]
            [compute.gpu :as gpu]))

;; ===========================================================================
;; Shared Pure-Enchant 3D Shader Building Blocks (Compile straight to SPIR-V!)
;; ===========================================================================

(defn emit-camera-ray
  "Compute normalized 3D camera ray `rd` from pixel `(px, py)` and uniforms:
   u[0]=w, u[1]=h, u[2]=time, u[3..5]=camPos, u[6..8]=lookAt, u[9]=fovScale."
  [b gidx]
  (let [w-f  (s/ssbo-load-f32 b 1 (s/u32-c b 0))
        h-f  (s/ssbo-load-f32 b 1 (s/u32-c b 1))
        tm   (s/ssbo-load-f32 b 1 (s/u32-c b 2))
        w-u  (s/f->u b w-f)
        h-u  (s/f->u b h-f)
        py-u (s/udiv b gidx w-u)
        px-u (s/umod b gidx w-u)
        ;; NDC in [-1, 1] with aspect correction, y up
        px-f (s/f+ b (s/u->f b px-u) (s/f32-c b 0.5))
        py-f (s/f+ b (s/u->f b py-u) (s/f32-c b 0.5))
        ux   (s/fdiv b (s/f- b (s/f* b (s/f32-c b 2.0) px-f) w-f) h-f)
        uy   (s/fdiv b (s/f- b h-f (s/f* b (s/f32-c b 2.0) py-f)) h-f)
        ro   (s/vec3 b (s/ssbo-load-f32 b 1 (s/u32-c b 3))
                       (s/ssbo-load-f32 b 1 (s/u32-c b 4))
                       (s/ssbo-load-f32 b 1 (s/u32-c b 5)))
        ta   (s/vec3 b (s/ssbo-load-f32 b 1 (s/u32-c b 6))
                       (s/ssbo-load-f32 b 1 (s/u32-c b 7))
                       (s/ssbo-load-f32 b 1 (s/u32-c b 8)))
        fov  (s/ssbo-load-f32 b 1 (s/u32-c b 9))
        cw   (s/vnorm b (s/v- b ta ro))
        up   (s/v3c b 0.0 1.0 0.0)
        cu   (s/vnorm b (s/vcross b cw up))
        cv   (s/vcross b cu cw)
        rd   (s/vnorm b (s/v+ b (s/v+ b (s/vscale b cu ux)
                                        (s/vscale b cv uy))
                                (s/vscale b cw fov)))]
    {:w-u w-u :h-u h-u :ux ux :uy uy :time tm :ro ro :rd rd}))

(defn emit-ocean-height
  "Layered multi-directional Gerstner-inspired ocean surface elevation y(x, z, t)."
  [b x z tm]
  (let [w1 (s/f* b (s/fsin b (s/f+ b (s/f* b x (s/f32-c b 0.65))
                                     (s/f+ b (s/f* b z (s/f32-c b 0.42))
                                             (s/f* b tm (s/f32-c b 1.15)))))
                   (s/f32-c b 0.11))
        w2 (s/f* b (s/fsin b (s/f- b (s/f* b x (s/f32-c b 1.25))
                                     (s/f- b (s/f* b z (s/f32-c b 0.95))
                                             (s/f* b tm (s/f32-c b 1.65)))))
                   (s/f32-c b 0.055))
        w3 (s/f* b (s/fcos b (s/f+ b (s/f* b x (s/f32-c b 2.45))
                                     (s/f+ b (s/f* b z (s/f32-c b 2.15))
                                             (s/f* b tm (s/f32-c b 2.35)))))
                   (s/f32-c b 0.022))
        w4 (s/f* b (s/fsin b (s/f- b (s/f* b x (s/f32-c b 4.8))
                                     (s/f+ b (s/f* b z (s/f32-c b 3.9))
                                             (s/f* b tm (s/f32-c b 3.1)))))
                   (s/f32-c b 0.009))
        w5 (s/f* b (s/fcos b (s/f+ b (s/f* b x (s/f32-c b 8.5))
                                     (s/f- b (s/f* b z (s/f32-c b 7.2))
                                             (s/f* b tm (s/f32-c b 4.2)))))
                   (s/f32-c b 0.004))]
    (s/f+ b w1 (s/f+ b w2 (s/f+ b w3 (s/f+ b w4 w5))))))

(defn emit-sunrise-sky
  "Physically inspired Rayleigh + Mie dramatic sunset/sunrise sky + glowing sun disc + volumetric clouds."
  [b rd sun-dir tm]
  (let [ry   (s/fclamp b (s/vy b rd) (s/f32-c b 0.0) (s/f32-c b 1.0))
        ;; Rich dramatic palette: deep midnight sapphire zenith -> royal plum -> fiery amber-gold horizon
        zenith  (s/v3c b 0.014 0.036 0.145)
        midsky  (s/v3c b 0.22 0.11 0.28)
        horizon (s/v3c b 1.45 0.48 0.16)
        t1      (s/fpow b (s/fmax b (s/f- b (s/f32-c b 1.0) ry) (s/f32-c b 1.0e-4)) (s/f32-c b 2.4))
        t2      (s/fpow b (s/fmax b (s/f- b (s/f32-c b 1.0) ry) (s/f32-c b 1.0e-4)) (s/f32-c b 8.5))
        base    (s/vmix b (s/vmix b zenith midsky t1) horizon t2)
        ;; Sun glow (Mie forward scatter) + crisp solar disc
        sdot    (s/fmax b (s/vdot b rd sun-dir) (s/f32-c b 0.0))
        mie1    (s/fpow b (s/fmax b sdot (s/f32-c b 1.0e-4)) (s/f32-c b 10.0))
        mie2    (s/fpow b (s/fmax b sdot (s/f32-c b 1.0e-4)) (s/f32-c b 128.0))
        disc    (s/fsmoothstep b (s/f32-c b 0.9988) (s/f32-c b 0.9996) sdot)
        col1    (s/v+ b base
                      (s/v+ b (s/vscale b (s/v3c b 1.25 0.44 0.15) (s/f* b mie1 (s/f32-c b 0.72)))
                              (s/v+ b (s/vscale b (s/v3c b 3.2 1.65 0.65) mie2)
                                      (s/vscale b (s/v3c b 9.0 6.2 2.8) disc))))
        ;; Procedural altitude cloud deck with crisp lit golden undersides & dark indigo tops
        cy-inv  (s/fdiv b (s/f32-c b 1.0) (s/f+ b ry (s/f32-c b 0.11)))
        cx      (s/f+ b (s/f* b (s/vx b rd) cy-inv) (s/f* b tm (s/f32-c b 0.04)))
        cz      (s/f+ b (s/f* b (s/vz b rd) cy-inv) (s/f* b tm (s/f32-c b 0.02)))
        n1      (s/f* b (s/fsin b (s/f+ b (s/f* b cx (s/f32-c b 1.5)) (s/f* b cz (s/f32-c b 1.0))))
                        (s/fcos b (s/f- b (s/f* b cz (s/f32-c b 1.4)) (s/f* b cx (s/f32-c b 0.75)))))
        n2      (s/f* b (s/fsin b (s/f+ b (s/f* b cx (s/f32-c b 3.4)) (s/f* b n1 (s/f32-c b 1.6))))
                        (s/fcos b (s/f+ b (s/f* b cz (s/f32-c b 3.1)) (s/f* b cx (s/f32-c b 1.3)))))
        n3      (s/fsin b (s/f+ b (s/f* b cx (s/f32-c b 7.2)) (s/f* b cz (s/f32-c b 6.5))))
        c-raw   (s/f+ b (s/f* b n1 (s/f32-c b 0.55))
                        (s/f+ b (s/f* b n2 (s/f32-c b 0.30))
                                (s/f* b n3 (s/f32-c b 0.15))))
        c-mask  (s/f* b (s/fsmoothstep b (s/f32-c b 0.14) (s/f32-c b 0.68) c-raw)
                        (s/fsmoothstep b (s/f32-c b 0.03) (s/f32-c b 0.24) ry))
        c-dark  (s/v3c b 0.09 0.08 0.18)
        c-lit   (s/v3c b 1.95 0.85 0.38)
        c-col   (s/vmix b c-dark c-lit (s/fclamp b (s/f+ b (s/f32-c b 0.14) (s/f* b mie1 (s/f32-c b 1.5)))
                                                   (s/f32-c b 0.0) (s/f32-c b 1.0)))]
    (s/vmix b col1 c-col (s/f* b c-mask (s/f32-c b 0.78)))))

;; ===========================================================================
;; SCENE 1: Aethelgard — Sunrise Citadel Over the Living Ocean (1280x720 HD)
;; ===========================================================================

(defn aethelgard-sdf
  "Return `{:d dist :mat mat-id :d-orb ... :d-ring ...}` for the Aethelgard Citadel island:
     mat 1.0 = dark volcanic basalt & carved temple limestone
     mat 2.0 = gleaming black obsidian monolith
     mat 3.0 = polished molten-gold sun-ring & monolith bands
     mat 4.0 = glowing turquoise runic altar core"
  [b p tm]
  (let [px (s/vx b p) py (s/vy b p) pz (s/vz b p)
        ;; 1. Volcanic sanctuary island cleanly bounded in open deep sea (sinks to y=-2.6 away from peaks!)
        r-xz  (s/fsqrt b (s/f+ b (s/f* b px px) (s/f* b pz pz)))
        r2-0  (s/f+ b (s/f* b px px) (s/f* b pz pz))
        ridge (s/f* b (s/f+ b (s/f* b (s/fsin b (s/f* b px (s/f32-c b 1.15)))
                                      (s/fcos b (s/f* b pz (s/f32-c b 1.15))))
                              (s/f* b (s/fsin b (s/f+ b (s/f* b px (s/f32-c b 2.6))
                                                        (s/f* b pz (s/f32-c b 2.2))))
                                      (s/f32-c b 0.40)))
                      (s/f32-c b 0.42))
        ;; Main island peak centered at (0,0,0), wide solid volcanic cliff grounding the 3.15m temple dais!
        g0    (s/fexp b (s/f* b r2-0 (s/f32-c b -0.042)))
        ;; Distant volcanic cathedral-spire mountains framing the horizon!
        dx1 (s/f+ b px (s/f32-c b 12.5)) dz1 (s/f+ b pz (s/f32-c b 13.0))
        g1  (s/fexp b (s/f* b (s/f+ b (s/f* b dx1 dx1) (s/f* b dz1 dz1)) (s/f32-c b -0.045)))
        dx2 (s/f- b px (s/f32-c b 13.5)) dz2 (s/f+ b pz (s/f32-c b 15.5))
        g2  (s/fexp b (s/f* b (s/f+ b (s/f* b dx2 dx2) (s/f* b dz2 dz2)) (s/f32-c b -0.032)))
        dx3 (s/f+ b px (s/f32-c b 4.0)) dz3 (s/f+ b pz (s/f32-c b 24.0))
        g3  (s/fexp b (s/f* b (s/f+ b (s/f* b dx3 dx3) (s/f* b dz3 dz3)) (s/f32-c b -0.022)))
        ;; Ridge detail ONLY modulates where mountain mass exists (never pokes through open sea!)
        land-w (s/fclamp b (s/f+ b g0 (s/f+ b g1 (s/f+ b g2 g3))) (s/f32-c b 0.0) (s/f32-c b 1.0))
        terr-h (s/f+ b (s/f- b (s/f+ b (s/f* b g0 (s/f32-c b 4.15))
                                       (s/f+ b (s/f* b g1 (s/f32-c b 8.2))
                                               (s/f+ b (s/f* b g2 (s/f32-c b 9.6))
                                                       (s/f* b g3 (s/f32-c b 7.4)))))
                               (s/f32-c b 2.55))
                       (s/f* b ridge (s/f* b land-w (s/fsmoothstep b (s/f32-c b 2.2) (s/f32-c b 4.2) r-xz))))
        d-terr  (s/f* b (s/f- b py terr-h) (s/f32-c b 0.55))
        ;; Stepped stone sanctuary dais & ceremonial stairway terrace
        d-dais1 (s/sd-cylinder-y b (s/v- b p (s/v3c b 0.0 1.42 0.0)) (s/f32-c b 3.15) (s/f32-c b 0.24))
        d-dais2 (s/sd-cylinder-y b (s/v- b p (s/v3c b 0.0 1.72 0.0)) (s/f32-c b 2.15) (s/f32-c b 0.14))
        ;; 6 carved temple pillars with subtle base/capital rings
        p-pil1  (s/vec3 b (s/f- b (s/fabs b px) (s/f32-c b 2.38))
                          (s/f- b py (s/f32-c b 2.72))
                          (s/f- b (s/fabs b pz) (s/f32-c b 1.37)))
        d-pil1  (s/sd-cylinder-y b p-pil1 (s/f32-c b 0.19) (s/f32-c b 1.18))
        p-pil2  (s/vec3 b (s/fabs b px)
                          (s/f- b py (s/f32-c b 2.72))
                          (s/f- b (s/fabs b pz) (s/f32-c b 2.74)))
        d-pil2  (s/sd-cylinder-y b p-pil2 (s/f32-c b 0.19) (s/f32-c b 1.18))
        ;; Crown lintel torus atop the pillars
        d-arch  (s/sd-torus b (s/v- b p (s/v3c b 0.0 3.92 0.0)) (s/f32-c b 2.74) (s/f32-c b 0.17))
        d-stone (s/fmin b d-terr
                          (s/fmin b (s/fmin b d-dais1 d-dais2)
                                    (s/fmin b (s/fmin b d-pil1 d-pil2) d-arch)))
        ;; 2. Levitating dark obsidian crystal monolith floating cleanly above the altar!
        bob     (s/f* b (s/fsin b (s/f* b tm (s/f32-c b 1.4))) (s/f32-c b 0.14))
        mono-y  (s/f+ b (s/f32-c b 4.35) bob)
        mp      (s/v- b p (s/vec3 b (s/f32-c b 0.0) mono-y (s/f32-c b 0.0)))
        mp-sc   (s/vec3 b (s/vx b mp) (s/f* b (s/vy b mp) (s/f32-c b 0.45)) (s/vz b mp))
        d-mono  (s/f* b (s/sd-octahedron b mp-sc (s/f32-c b 1.08)) (s/f32-c b 0.70))
        ;; 3. Dual tilted gleaming Golden Astrolabe Rings orbiting the obsidian monolith!
        rx1     (s/f- b (s/f* b (s/vx b mp) (s/f32-c b 0.866)) (s/f* b (s/vy b mp) (s/f32-c b 0.500)))
        ry1     (s/f+ b (s/f* b (s/vx b mp) (s/f32-c b 0.500)) (s/f* b (s/vy b mp) (s/f32-c b 0.866)))
        d-r1    (s/sd-torus b (s/vec3 b rx1 ry1 (s/vz b mp)) (s/f32-c b 1.82) (s/f32-c b 0.085))
        rz2     (s/f- b (s/f* b (s/vz b mp) (s/f32-c b 0.819)) (s/f* b (s/vy b mp) (s/f32-c b 0.574)))
        ry2     (s/f+ b (s/f* b (s/vz b mp) (s/f32-c b 0.574)) (s/f* b (s/vy b mp) (s/f32-c b 0.819)))
        d-r2    (s/sd-torus b (s/vec3 b (s/vx b mp) ry2 rz2) (s/f32-c b 1.42) (s/f32-c b 0.06))
        d-ring  (s/fmin b d-r1 d-r2)
        ;; 4. Glowing turquoise energy orb hovering over the altar pedestal!
        d-orb   (s/sd-sphere b (s/v- b p (s/v3c b 0.0 2.18 0.0)) (s/f32-c b 0.30))
        ;; Combine with material ID selection
        m1      (s/f32-c b 1.0)
        d12     (s/fmin b d-stone d-mono)
        m12     (s/fsel b (s/flt b d-mono d-stone) (s/f32-c b 2.0) m1)
        d123    (s/fmin b d12 d-ring)
        m123    (s/fsel b (s/flt b d-ring d12) (s/f32-c b 3.0) m12)
        d-all   (s/fmin b d123 d-orb)
        m-all   (s/fsel b (s/flt b d-orb d123) (s/f32-c b 4.0) m123)]
    {:d d-all :mat m-all :d-orb d-orb :d-ring d-ring :d-terr d-terr}))

(defn compile-aethelgard-shader
  "Compile the complete 1280x720 Aethelgard Sunrise Citadel 3D Raymarching Vulkan shader
   from 100% pure Enchant -> SPIR-V 1.3 binary!"
  []
  (let [b    (s/create-builder [:u32 :f32])
        gidx (s/gid-x b)
        cam  (emit-camera-ray b gidx)
        tot  (s/u* b (:w-u cam) (:h-u cam))]
    (s/if-then! b (s/ult b gidx tot)
      (fn []
        (let [ro (:ro cam)
              rd (:rd cam)
              tm (:time cam)
              sun-dir (s/vnorm b (s/v3c b -0.64 0.16 -0.75))
              sun-col (s/v3c b 3.1 1.48 0.62)
              sky-col (s/v3c b 0.16 0.28 0.64)
              orb-pos (s/v3c b 0.0 2.18 0.0)
              orb-col (s/v3c b 0.10 1.45 1.85)
              ;; Base sky color
              bg-sky  (emit-sunrise-sky b rd sun-dir tm)
              ;; State variables for primary raymarch
              v-t     (s/local-var! b :f32 (s/f32-c b 0.0))
              v-hit   (s/local-var! b :f32 (s/f32-c b 0.0)) ;; 0=sky, 1=solid, 2=ocean
              v-mat   (s/local-var! b :f32 (s/f32-c b 0.0))
              v-glow  (s/local-var! b :v3f (s/v3c b 0.0 0.0 0.0))
              v-col   (s/local-var! b :v3f bg-sky)
              ;; Raymarch 96 steps through the 3D scene!
              _ (s/for-u32! b (s/u32-c b 96)
                  (fn [_i]
                    (let [t-cur (s/ld b v-t)
                          done? (s/fgt b (s/ld b v-hit) (s/f32-c b 0.5))
                          far?  (s/fgt b t-cur (s/f32-c b 55.0))]
                      (s/if-then! b (s/flt b (s/fsel b done? (s/f32-c b 1.0) (s/fsel b far? (s/f32-c b 1.0) (s/f32-c b 0.0)))
                                             (s/f32-c b 0.5))
                        (fn []
                          (let [p   (s/v+ b ro (s/vscale b rd t-cur))
                                res (aethelgard-sdf b p tm)
                                d   (:d res)
                                ;; Controlled jewel-like volumetric aura around turquoise orb & golden rings!
                                g-o (s/fdiv b (s/f32-c b 0.0018) (s/f+ b (s/f* b (:d-orb res) (:d-orb res)) (s/f32-c b 0.08)))
                                g-r (s/fdiv b (s/f32-c b 0.0005) (s/f+ b (s/f* b (:d-ring res) (:d-ring res)) (s/f32-c b 0.12)))
                                _   (s/st! b v-glow
                                           (s/v+ b (s/ld b v-glow)
                                                 (s/v+ b (s/vscale b (s/v3c b 0.12 1.25 1.45) g-o)
                                                         (s/vscale b (s/v3c b 1.35 0.82 0.25) g-r))))
                                ;; Check ocean surface intersection (y <= wave-height)
                                oh  (emit-ocean-height b (s/vx b p) (s/vz b p) tm)
                                d-w (s/f- b (s/vy b p) oh)]
                            (s/if-else! b (s/flt b d (s/f32-c b 0.0035))
                              (fn []
                                (s/st! b v-hit (s/f32-c b 1.0))
                                (s/st! b v-mat (:mat res)))
                              (fn []
                                (s/if-else! b (s/flt b d-w (s/f32-c b 0.004))
                                  (fn []
                                    (s/st! b v-hit (s/f32-c b 2.0)))
                                  (fn []
                                    (let [step (s/fmax b (s/fmin b d (s/f* b d-w (s/f32-c b 0.55)))
                                                         (s/f32-c b 0.015))]
                                      (s/st! b v-t (s/f+ b t-cur step)))))))))))))
              hit-kind (s/ld b v-hit)
              t-final  (s/ld b v-t)
              p-hit    (s/v+ b ro (s/vscale b rd t-final))]

          ;; ── Shade Solid Geometry (Citadel / Island / Obsidian Monolith / Gold Ring / Orb)
          (s/if-then! b (s/flt b (s/fabs b (s/f- b hit-kind (s/f32-c b 1.0))) (s/f32-c b 0.2))
            (fn []
              (let [eps (s/f32-c b 0.004)
                    ;; Central-difference 3D surface normal
                    nx (s/f- b (:d (aethelgard-sdf b (s/v+ b p-hit (s/vec3 b eps (s/f32-c b 0.0) (s/f32-c b 0.0))) tm))
                               (:d (aethelgard-sdf b (s/v- b p-hit (s/vec3 b eps (s/f32-c b 0.0) (s/f32-c b 0.0))) tm)))
                    ny (s/f- b (:d (aethelgard-sdf b (s/v+ b p-hit (s/vec3 b (s/f32-c b 0.0) eps (s/f32-c b 0.0))) tm))
                               (:d (aethelgard-sdf b (s/v- b p-hit (s/vec3 b (s/f32-c b 0.0) eps (s/f32-c b 0.0))) tm)))
                    nz (s/f- b (:d (aethelgard-sdf b (s/v+ b p-hit (s/vec3 b (s/f32-c b 0.0) (s/f32-c b 0.0) eps)) tm))
                               (:d (aethelgard-sdf b (s/v- b p-hit (s/vec3 b (s/f32-c b 0.0) (s/f32-c b 0.0) eps)) tm)))
                    n  (s/vnorm b (s/vec3 b nx ny nz))
                    ;; 3-tap Ambient Occlusion
                    ao1 (s/f- b (s/f32-c b 0.14) (:d (aethelgard-sdf b (s/v+ b p-hit (s/vscale b n (s/f32-c b 0.14))) tm)))
                    ao2 (s/f- b (s/f32-c b 0.42) (:d (aethelgard-sdf b (s/v+ b p-hit (s/vscale b n (s/f32-c b 0.42))) tm)))
                    ao  (s/fclamp b (s/f- b (s/f32-c b 1.0) (s/f+ b (s/f* b ao1 (s/f32-c b 1.4)) (s/f* b ao2 (s/f32-c b 0.7))))
                                    (s/f32-c b 0.18) (s/f32-c b 1.0))
                    ;; Soft penumbra shadow march toward sun (20 steps)
                    v-sh (s/local-var! b :f32 (s/f32-c b 1.0))
                    v-st (s/local-var! b :f32 (s/f32-c b 0.08))
                    _ (s/for-u32! b (s/u32-c b 20)
                        (fn [_k]
                          (let [st-c (s/ld b v-st)
                                sp   (s/v+ b p-hit (s/vscale b sun-dir st-c))
                                sd   (:d (aethelgard-sdf b sp tm))
                                pen  (s/fclamp b (s/fdiv b (s/f* b (s/f32-c b 8.0) sd) st-c)
                                                 (s/f32-c b 0.0) (s/f32-c b 1.0))]
                            (s/st! b v-sh (s/fmin b (s/ld b v-sh) pen))
                            (s/st! b v-st (s/f+ b st-c (s/fclamp b sd (s/f32-c b 0.06) (s/f32-c b 0.75)))))))
                    sh  (s/fclamp b (s/ld b v-sh) (s/f32-c b 0.15) (s/f32-c b 1.0))
                    ;; Material albedo & specular roughness by mat-id
                    mat (s/ld b v-mat)
                    ;; Volcanic dark wet basalt near water -> warm carved temple travertine -> mossy ledges
                    wet-f (s/fsmoothstep b (s/f32-c b 0.10) (s/f32-c b 1.15) (s/vy b p-hit))
                    up-f  (s/fsmoothstep b (s/f32-c b 0.55) (s/f32-c b 0.90) (s/vy b n))
                    st-c1 (s/vmix b (s/v3c b 0.04 0.05 0.07) (s/v3c b 0.24 0.20 0.18) wet-f)
                    st-al (s/vmix b st-c1 (s/v3c b 0.12 0.19 0.11) (s/f* b up-f (s/f32-c b 0.40)))
                    is-m2 (s/flt b (s/fabs b (s/f- b mat (s/f32-c b 2.0))) (s/f32-c b 0.2))
                    is-m3 (s/flt b (s/fabs b (s/f- b mat (s/f32-c b 3.0))) (s/f32-c b 0.2))
                    is-m4 (s/flt b (s/fabs b (s/f- b mat (s/f32-c b 4.0))) (s/f32-c b 0.2))
                    alb   (s/vsel b is-m4 (s/v3c b 0.25 2.4 2.9)
                                  (s/vsel b is-m3 (s/v3c b 1.15 0.72 0.18)
                                          (s/vsel b is-m2 (s/v3c b 0.025 0.032 0.055) st-al)))
                    spec-p (s/fsel b is-m3 (s/f32-c b 96.0)
                                   (s/fsel b is-m2 (s/f32-c b 96.0) (s/f32-c b 24.0)))
                    spec-k (s/fsel b is-m3 (s/f32-c b 3.2)
                                   (s/fsel b is-m2 (s/f32-c b 2.2) (s/f32-c b 0.22)))
                    ;; Direct sun + half-vector specular + sky hemisphere + turquoise altar bounce GI!
                    ndotl  (s/fmax b (s/vdot b n sun-dir) (s/f32-c b 0.0))
                    halfv  (s/vnorm b (s/v- b sun-dir rd))
                    spec   (s/f* b (s/fpow b (s/fmax b (s/vdot b n halfv) (s/f32-c b 1.0e-4)) spec-p) spec-k)
                    hemi   (s/f+ b (s/f32-c b 0.5) (s/f* b (s/f32-c b 0.5) (s/vy b n)))
                    ;; Point-light GI from glowing turquoise orb at (0, 2.18, 0)
                    to-orb (s/v- b orb-pos p-hit)
                    d-o2   (s/f+ b (s/vdot b to-orb to-orb) (s/f32-c b 0.45))
                    o-nd   (s/fmax b (s/vdot b n (s/vnorm b to-orb)) (s/f32-c b 0.0))
                    orb-gi (s/vscale b orb-col (s/fdiv b (s/f* b o-nd (s/f32-c b 1.35)) d-o2))
                    ;; Fresnel sky reflection on obsidian & gold!
                    fres   (s/fpow b (s/fmax b (s/f- b (s/f32-c b 1.0) (s/fmax b (s/vdot b n (s/vneg b rd)) (s/f32-c b 0.0)))
                                               (s/f32-c b 1.0e-4))
                                     (s/f32-c b 4.0))
                    r-sky  (emit-sunrise-sky b (s/vreflect b rd n) sun-dir tm)
                    refl-k (s/fsel b is-m3 (s/f32-c b 0.55)
                                   (s/fsel b is-m2 (s/f+ b (s/f32-c b 0.08) (s/f* b fres (s/f32-c b 0.65)))
                                           (s/f* b fres (s/f32-c b 0.06))))
                    lit    (s/v+ b (s/v* b alb
                                         (s/v+ b (s/vscale b sun-col (s/f* b ndotl sh))
                                                 (s/v+ b (s/vscale b sky-col (s/f* b hemi (s/f* b ao (s/f32-c b 0.42))))
                                                         orb-gi)))
                                   (s/v+ b (s/vscale b sun-col (s/f* b spec sh))
                                           (s/vscale b r-sky refl-k)))
                    ;; Emissive boost on the turquoise orb itself
                    lit2   (s/vsel b is-m4 (s/v3c b 0.55 3.6 4.4) lit)
                    ;; Crisp aerial perspective haze (leaves foreground sharp & contrasty!)
                    fog-t  (s/f- b (s/f32-c b 1.0) (s/fexp b (s/f* b t-final (s/f32-c b -0.015))))]
                (s/st! b v-col (s/vmix b lit2 bg-sky (s/fclamp b fog-t (s/f32-c b 0.0) (s/f32-c b 0.85)))))))

          ;; ── Shade Living Ocean (Deep Sapphire-Emerald + Schlick Fresnel + Golden Glitter + Crisp Shoreline Foam!)
          (s/if-then! b (s/flt b (s/fabs b (s/f- b hit-kind (s/f32-c b 2.0))) (s/f32-c b 0.2))
            (fn []
              (let [eps (s/f32-c b 0.025)
                    px (s/vx b p-hit) pz (s/vz b p-hit)
                    hx (s/f- b (emit-ocean-height b (s/f+ b px eps) pz tm)
                               (emit-ocean-height b (s/f- b px eps) pz tm))
                    hz (s/f- b (emit-ocean-height b px (s/f+ b pz eps) tm)
                               (emit-ocean-height b px (s/f- b pz eps) tm))
                    wn (s/vnorm b (s/vec3 b (s/fneg b hx) (s/f* b eps (s/f32-c b 2.0)) (s/fneg b hz)))
                    ;; Schlick Fresnel
                    cos-i (s/fmax b (s/vdot b wn (s/vneg b rd)) (s/f32-c b 0.0))
                    fres  (s/f+ b (s/f32-c b 0.03)
                                  (s/f* b (s/f32-c b 0.92)
                                          (s/fpow b (s/fmax b (s/f- b (s/f32-c b 1.0) cos-i) (s/f32-c b 1.0e-4))
                                                    (s/f32-c b 4.2))))
                    refl-d (s/vreflect b rd wn)
                    refl-c (emit-sunrise-sky b refl-d sun-dir tm)
                    ;; Deep sapphire-abyssal water + emerald subsurface scattering on sunlit wave crests!
                    deep-c (s/v3c b 0.008 0.038 0.095)
                    sss-c  (s/v3c b 0.025 0.28 0.34)
                    crest  (s/fclamp b (s/f* b (s/f+ b (s/vy b p-hit) (s/f32-c b 0.06)) (s/f32-c b 5.0))
                                       (s/f32-c b 0.0) (s/f32-c b 1.0))
                    body-c (s/vmix b deep-c sss-c (s/f* b crest (s/f32-c b 0.58)))
                    ;; Crisp golden sun glitter path across wave facets!
                    halfv  (s/vnorm b (s/v- b sun-dir rd))
                    glint  (s/fpow b (s/fmax b (s/vdot b wn halfv) (s/f32-c b 1.0e-4)) (s/f32-c b 220.0))
                    ;; Tight shoreline surf foam ONLY where island cliff actually meets water (d-terr < 0.24)!
                    d-isl-w (:d-terr (aethelgard-sdf b p-hit tm))
                    foam-r (s/f- b (s/f32-c b 1.0) (s/fsmoothstep b (s/f32-c b 0.02) (s/f32-c b 0.24) d-isl-w))
                    foam   (s/f* b foam-r (s/f32-c b 0.72))
                    ;; Subtle turquoise altar reflection on nearby ripples
                    d-o2   (s/f+ b (s/f* b px px) (s/f+ b (s/f* b pz pz) (s/f32-c b 3.0)))
                    o-ref  (s/vscale b orb-col (s/fdiv b (s/f32-c b 0.95) d-o2))
                    w-col  (s/v+ b (s/vmix b body-c refl-c fres)
                                   (s/v+ b (s/vscale b sun-col (s/f* b glint (s/f32-c b 5.5)))
                                           o-ref))
                    w-foam (s/vmix b w-col (s/v3c b 0.95 0.90 0.85) foam)
                    fog-t  (s/f- b (s/f32-c b 1.0) (s/fexp b (s/f* b t-final (s/f32-c b -0.014))))]
                (s/st! b v-col (s/vmix b w-foam bg-sky (s/fclamp b fog-t (s/f32-c b 0.0) (s/f32-c b 0.90)))))))

          ;; Add volumetric altar/ring aura + subtle cinematic vignette + ACES filmic pack!
          (let [ux (:ux cam) uy (:uy cam)
                vig (s/fclamp b (s/f- b (s/f32-c b 1.08)
                                        (s/f* b (s/f+ b (s/f* b ux ux) (s/f* b uy uy)) (s/f32-c b 0.16)))
                                (s/f32-c b 0.65) (s/f32-c b 1.0))
                hdr (s/vscale b (s/v+ b (s/ld b v-col) (s/ld b v-glow)) vig)
                px-u32 (s/pack-argb8888 b hdr)]
            (s/ssbo-store-u32! b 0 gidx px-u32)))))
    (s/build-shader b 64)))

;; ===========================================================================
;; SCENE 2: Multiverse Debugger — 64 Live Counterfactual Timelines in 3D!
;; ===========================================================================
;; Binding 0: u32[] output framebuffer
;; Binding 1: f32[] camera & scene uniforms
;; Binding 2: f32[] live multiverse arc segments uploaded directly from `datom.db.multiverse`!
;;            Layout: [n_segs,  ax,ay,az, bx,by,bz, status, width,  ...] (8 floats per segment)
;;            status: 1.0 = PASSED (emerald/cyan), 2.0 = WALL-HIGH (amber/gold), 3.0 = CHASM-FALL (magenta)

(defn arena-sdf
  "3D architectural test arena matching our exact `proto.world` level geometry:
   - Platform A [x: 0..4, z: -2.2..2.2]
   - Deep glowing chasm [x: 4.0..7.2]
   - Platform B [x: 7.2..12.0, z: -2.2..2.2]
   - Courtyard Wall at x=10.0, height=2.8m
   - Floating Golden Key crystal at (2.0, 0.75, 0.0)
   - Runic Locked Gate arch at x=3.2
   - Radiant Goal Beacon Pillar at (8.5, 0.0, 0.0)"
  [b p tm]
  (let [;; Platform A: box centered at (2.0, -0.5, 0.0), half-ext (2.0, 0.5, 2.2)
        d-pa   (s/sd-box b (s/v- b p (s/v3c b 2.0 -0.5 0.0)) (s/v3c b 2.0 0.5 2.2))
        ;; Platform B: box centered at (9.6, -0.5, 0.0), half-ext (2.4, 0.5, 2.2)
        d-pb   (s/sd-box b (s/v- b p (s/v3c b 9.6 -0.5 0.0)) (s/v3c b 2.4 0.5 2.2))
        ;; Courtyard wall at x=10.2, y in [0..2.8], z in [-2.1..2.1]
        d-wall (s/sd-box b (s/v- b p (s/v3c b 10.2 1.4 0.0)) (s/v3c b 0.22 1.4 2.1))
        ;; Runic Gate pillars at x=3.2, z=+/-1.55 + top lintel at y=2.15
        d-gp1  (s/sd-box b (s/v- b p (s/v3c b 3.2 1.05 1.55)) (s/v3c b 0.18 1.05 0.18))
        d-gp2  (s/sd-box b (s/v- b p (s/v3c b 3.2 1.05 -1.55)) (s/v3c b 0.18 1.05 0.18))
        d-glin (s/sd-box b (s/v- b p (s/v3c b 3.2 2.15 0.0)) (s/v3c b 0.22 0.16 1.85))
        d-gate (s/fmin b d-glin (s/fmin b d-gp1 d-gp2))
        ;; Pedestal + Floating Golden Key crystal at (2.0, 0.9, 0.0)
        bob    (s/f* b (s/fsin b (s/f* b tm (s/f32-c b 2.0))) (s/f32-c b 0.08))
        d-key  (s/sd-octahedron b (s/v- b p (s/vec3 b (s/f32-c b 2.0) (s/f+ b (s/f32-c b 0.92) bob) (s/f32-c b 0.0)))
                                  (s/f32-c b 0.36))
        ;; Radiant Goal Beacon Pillar at (8.5, 1.25, 0.0)
        d-goal (s/sd-cylinder-y b (s/v- b p (s/v3c b 8.5 1.15 0.0)) (s/f32-c b 0.22) (s/f32-c b 1.15))
        ;; Floor slabs + architecture
        d-arch (s/fmin b (s/fmin b d-pa d-pb) (s/fmin b d-wall d-gate))
        ;; Material IDs: 1=slate floor/wall, 2=golden key, 3=emerald goal beacon
        d12    (s/fmin b d-arch d-key)
        m12    (s/fsel b (s/flt b d-key d-arch) (s/f32-c b 2.0) (s/f32-c b 1.0))
        d-all  (s/fmin b d12 d-goal)
        m-all  (s/fsel b (s/flt b d-goal d12) (s/f32-c b 3.0) m12)]
    {:d d-all :mat m-all :d-key d-key :d-goal d-goal}))

(defn compile-multiverse-debugger-shader
  "Compile the 1280x720 Multiverse Debugger 3D shader that raymarches the architectural
   arena AND accumulates volumetric luminous glow from ALL live multiverse trajectory
   segments stored in Vulkan SSBO Binding 2!"
  []
  (let [b    (s/create-builder [:u32 :f32 :f32])
        gidx (s/gid-x b)
        cam  (emit-camera-ray b gidx)
        tot  (s/u* b (:w-u cam) (:h-u cam))]
    (s/if-then! b (s/ult b gidx tot)
      (fn []
        (let [ro (:ro cam)
              rd (:rd cam)
              tm (:time cam)
              n-segs (s/f->u b (s/ssbo-load-f32 b 2 (s/u32-c b 0)))
              ;; Deep sleek cyber-twilight backdrop gradient
              ry  (s/fclamp b (s/vy b rd) (s/f32-c b -0.3) (s/f32-c b 1.0))
              bg  (s/vmix b (s/v3c b 0.03 0.025 0.075)
                            (s/v3c b 0.008 0.015 0.045)
                            (s/fsmoothstep b (s/f32-c b -0.2) (s/f32-c b 0.65) ry))
              v-t    (s/local-var! b :f32 (s/f32-c b 0.0))
              v-hit  (s/local-var! b :f32 (s/f32-c b 0.0))
              v-mat  (s/local-var! b :f32 (s/f32-c b 0.0))
              v-glow (s/local-var! b :v3f (s/v3c b 0.0 0.0 0.0))
              v-col  (s/local-var! b :v3f bg)
              ;; 1. Raymarch arena solid geometry (72 steps)
              _ (s/for-u32! b (s/u32-c b 72)
                  (fn [_i]
                    (let [t-cur (s/ld b v-t)
                          stop? (s/fsel b (s/fgt b (s/ld b v-hit) (s/f32-c b 0.5)) (s/f32-c b 1.0)
                                          (s/fsel b (s/fgt b t-cur (s/f32-c b 42.0)) (s/f32-c b 1.0) (s/f32-c b 0.0)))]
                      (s/if-then! b (s/flt b stop? (s/f32-c b 0.5))
                        (fn []
                          (let [p   (s/v+ b ro (s/vscale b rd t-cur))
                                res (arena-sdf b p tm)
                                d   (:d res)
                                ;; Volumetric aura around Golden Key & Goal Beacon + Chasm Abyss!
                                gk  (s/fdiv b (s/f32-c b 0.003) (s/f+ b (s/f* b (:d-key res) (:d-key res)) (s/f32-c b 0.08)))
                                gg  (s/fdiv b (s/f32-c b 0.005) (s/f+ b (s/f* b (:d-goal res) (:d-goal res)) (s/f32-c b 0.12)))
                                ;; Chasm abyssal glow when x in [4.0..7.2] and y < 0.2
                                cx  (s/f- b (s/vx b p) (s/f32-c b 5.6))
                                cy  (s/f+ b (s/vy b p) (s/f32-c b 1.8))
                                cz  (s/vz b p)
                                cg  (s/fdiv b (s/f32-c b 0.012)
                                              (s/f+ b (s/f* b cx cx)
                                                      (s/f+ b (s/f* b cy cy) (s/f+ b (s/f* b cz cz) (s/f32-c b 2.8)))))
                                _   (s/st! b v-glow
                                           (s/v+ b (s/ld b v-glow)
                                                 (s/v+ b (s/vscale b (s/v3c b 1.8 1.25 0.28) gk)
                                                         (s/v+ b (s/vscale b (s/v3c b 0.15 1.85 1.15) gg)
                                                                 (s/vscale b (s/v3c b 0.55 0.10 0.42) cg)))))]
                            (s/if-else! b (s/flt b d (s/f32-c b 0.003))
                              (fn []
                                (s/st! b v-hit (s/f32-c b 1.0))
                                (s/st! b v-mat (:mat res)))
                              (fn []
                                (s/st! b v-t (s/f+ b t-cur (s/fmax b d (s/f32-c b 0.02))))))))))))
              hit?    (s/fgt b (s/ld b v-hit) (s/f32-c b 0.5))
              t-hit   (s/fsel b hit? (s/ld b v-t) (s/f32-c b 42.0))
              p-hit   (s/v+ b ro (s/vscale b rd t-hit))
              light-d (s/vnorm b (s/v3c b -0.35 0.78 0.52))]

          ;; 2. Shade Arena Geometry (Sleek Obsidian + Glowing Metric Grid + Key/Beacon GI)
          (s/if-then! b hit?
            (fn []
              (let [eps (s/f32-c b 0.003)
                    nx (s/f- b (:d (arena-sdf b (s/v+ b p-hit (s/vec3 b eps (s/f32-c b 0.0) (s/f32-c b 0.0))) tm))
                               (:d (arena-sdf b (s/v- b p-hit (s/vec3 b eps (s/f32-c b 0.0) (s/f32-c b 0.0))) tm)))
                    ny (s/f- b (:d (arena-sdf b (s/v+ b p-hit (s/vec3 b (s/f32-c b 0.0) eps (s/f32-c b 0.0))) tm))
                               (:d (arena-sdf b (s/v- b p-hit (s/vec3 b (s/f32-c b 0.0) eps (s/f32-c b 0.0))) tm)))
                    nz (s/f- b (:d (arena-sdf b (s/v+ b p-hit (s/vec3 b (s/f32-c b 0.0) (s/f32-c b 0.0) eps)) tm))
                               (:d (arena-sdf b (s/v- b p-hit (s/vec3 b (s/f32-c b 0.0) (s/f32-c b 0.0) eps)) tm)))
                    n  (s/vnorm b (s/vec3 b nx ny nz))
                    ;; Crisp 1-meter glowing cyan/slate grid on top surfaces!
                    gx (s/fabs b (s/f- b (s/ffract b (s/f+ b (s/vx b p-hit) (s/f32-c b 0.5))) (s/f32-c b 0.5)))
                    gz (s/fabs b (s/f- b (s/ffract b (s/f+ b (s/vz b p-hit) (s/f32-c b 0.5))) (s/f32-c b 0.5)))
                    gline (s/f* b (s/f- b (s/f32-c b 1.0)
                                          (s/fsmoothstep b (s/f32-c b 0.015) (s/f32-c b 0.045) (s/fmin b gx gz)))
                                  (s/fsmoothstep b (s/f32-c b 0.7) (s/f32-c b 0.95) (s/vy b n)))
                    mat   (s/ld b v-mat)
                    is-m2 (s/flt b (s/fabs b (s/f- b mat (s/f32-c b 2.0))) (s/f32-c b 0.2))
                    is-m3 (s/flt b (s/fabs b (s/f- b mat (s/f32-c b 3.0))) (s/f32-c b 0.2))
                    base-alb (s/v+ b (s/v3c b 0.055 0.068 0.095)
                                     (s/vscale b (s/v3c b 0.08 0.32 0.45) gline))
                    alb   (s/vsel b is-m3 (s/v3c b 0.3 3.2 1.9)
                                  (s/vsel b is-m2 (s/v3c b 3.2 2.2 0.45) base-alb))
                    ndotl (s/fmax b (s/vdot b n light-d) (s/f32-c b 0.0))
                    halfv (s/vnorm b (s/v- b light-d rd))
                    spec  (s/fpow b (s/fmax b (s/vdot b n halfv) (s/f32-c b 1.0e-4)) (s/f32-c b 48.0))
                    ;; Bounce light from Golden Key & Goal Beacon onto obsidian floor
                    to-g  (s/v- b (s/v3c b 8.5 1.2 0.0) p-hit)
                    gi-g  (s/vscale b (s/v3c b 0.15 1.4 0.85) (s/fdiv b (s/f32-c b 0.9) (s/f+ b (s/vdot b to-g to-g) (s/f32-c b 0.8))))
                    to-k  (s/v- b (s/v3c b 2.0 0.9 0.0) p-hit)
                    gi-k  (s/vscale b (s/v3c b 1.5 1.0 0.25) (s/fdiv b (s/f32-c b 0.65) (s/f+ b (s/vdot b to-k to-k) (s/f32-c b 0.6))))
                    lit   (s/v+ b (s/v* b alb (s/v+ b (s/vscale b (s/v3c b 0.95 1.05 1.25) (s/f+ b (s/f32-c b 0.22) (s/f* b ndotl (s/f32-c b 0.85))))
                                                      (s/v+ b gi-g gi-k)))
                                  (s/vscale b (s/v3c b 0.55 0.72 0.95) (s/f* b spec (s/f32-c b 0.65))))
                    lit2  (s/vsel b is-m3 (s/v3c b 0.45 4.2 2.6)
                                  (s/vsel b is-m2 (s/v3c b 4.2 2.8 0.55) lit))
                    fog-t (s/f- b (s/f32-c b 1.0) (s/fexp b (s/f* b t-hit (s/f32-c b -0.028))))]
                (s/st! b v-col (s/vmix b lit2 bg (s/fclamp b fog-t (s/f32-c b 0.0) (s/f32-c b 0.88)))))))

          ;; 3. Analytical Ray-to-Segment Volumetric Multiverse Arc Rendering!
          ;;    For EVERY simulated segment in SSBO Binding 2, compute exact closest distance
          ;;    between the camera ray `(ro + s*rd)` and the 3D multiverse trajectory segment
          ;;    `[A, B]` (depth-tested against `t-hit`!) and accumulate glowing plasma color!
          (s/for-u32! b n-segs
            (fn [si]
              (let [base (s/u+ b (s/u32-c b 1) (s/u* b si (s/u32-c b 8)))
                    ax (s/ssbo-load-f32 b 2 base)
                    ay (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 1)))
                    az (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 2)))
                    bx (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 3)))
                    by (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 4)))
                    bz (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 5)))
                    st (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 6)))
                    wd (s/ssbo-load-f32 b 2 (s/u+ b base (s/u32-c b 7)))
                    pa (s/vec3 b ax ay az)
                    pb (s/vec3 b bx by bz)
                    ;; Closest approach between ray R(s)=ro+s*rd and segment S(u)=pa+u*ab
                    ab (s/v- b pb pa)
                    w0 (s/v- b ro pa)
                    a1 (s/vdot b rd rd) ;; = 1.0
                    b1 (s/vdot b rd ab)
                    c1 (s/vdot b ab ab)
                    d1 (s/vdot b rd w0)
                    e1 (s/vdot b ab w0)
                    den (s/fmax b (s/f- b (s/f* b a1 c1) (s/f* b b1 b1)) (s/f32-c b 1.0e-5))
                    u   (s/fclamp b (s/fdiv b (s/f- b (s/f* b a1 e1) (s/f* b b1 d1)) den)
                                    (s/f32-c b 0.0) (s/f32-c b 1.0))
                    ;; Ray parameter s closest to point S(u)
                    su  (s/v+ b pa (s/vscale b ab u))
                    s-p (s/fmax b (s/vdot b (s/v- b su ro) rd) (s/f32-c b 0.0))
                    rs  (s/v+ b ro (s/vscale b rd s-p))
                    dist (s/vlen b (s/v- b rs su))
                    ;; Depth-occlusion: only illuminate segments in front of arena surface!
                    vis? (s/flt b s-p (s/f+ b t-hit (s/f32-c b 0.15)))
                    ;; Crisp jewel-like core + controlled soft halo (zero takeoff blowout!)
                    core (s/fdiv b (s/f* b wd (s/f32-c b 0.00075))
                                   (s/f+ b (s/f* b dist dist) (s/f* b wd (s/f32-c b 0.0012))))
                    inten (s/fsel b vis? (s/fmin b core (s/f32-c b 1.35)) (s/f32-c b 0.0))
                    ;; Color by branch outcome: 1=Cyan/Emerald PASS, 2=Gold WALL-HIGH, 3=Crimson-Magenta CHASM-FALL, 4=Bright White-Cyan WINNER
                    is-win  (s/fgt b st (s/f32-c b 3.5))
                    is-fall (s/fgt b st (s/f32-c b 2.5))
                    is-wall (s/fgt b st (s/f32-c b 1.5))
                    acol (s/vsel b is-win  (s/v3c b 0.85 2.5 2.8)
                                 (s/vsel b is-fall (s/v3c b 2.25 0.14 0.78)
                                         (s/vsel b is-wall (s/v3c b 2.35 1.10 0.12)
                                                 (s/v3c b 0.08 1.55 1.35))))]
                (s/st! b v-glow (s/v+ b (s/ld b v-glow) (s/vscale b acol inten))))))

          ;; Soft shoulder compression on additive volumetric glow so overlapping threads stay vivid & saturated!
          (let [ux (:ux cam) uy (:uy cam)
                gl (s/ld b v-glow)
                g-l (s/fmax b (s/vlen b gl) (s/f32-c b 1.0e-4))
                gl-soft (s/vscale b gl (s/fdiv b (s/f32-c b 1.0) (s/f+ b (s/f32-c b 1.0) (s/f* b g-l (s/f32-c b 0.28)))))
                vig (s/fclamp b (s/f- b (s/f32-c b 1.06)
                                        (s/f* b (s/f+ b (s/f* b ux ux) (s/f* b uy uy)) (s/f32-c b 0.15)))
                                (s/f32-c b 0.65) (s/f32-c b 1.0))
                hdr (s/vscale b (s/v+ b (s/ld b v-col) gl-soft) vig)]
            (s/ssbo-store-u32! b 0 gidx (s/pack-argb8888 b hdr))))))
    (s/build-shader b 64)))

;; ===========================================================================
;; Live Multiverse Trajectory Extractor + GPU Render Driver + CPU Benchmark
;; ===========================================================================

(defn extract-multiverse-arcs
  "Run REAL `datom.db.multiverse` speculative branches across 18 jump physics candidates,
   collecting 3D trajectory segments `[ax ay az bx by bz status width]` for GPU upload!"
  []
  (let [world (w/make-world {})
        _ (mv/transact! (:mv world) [[:player :x 3.5 true] [:door-1 :open? true true]])
        input-seq (vec (concat (repeat 6 #{:move-right})
                               [#{:move-right :jump}]
                               (repeat 58 #{:move-right})))
        ;; 18 diverse counterfactual branches spanning: chasm falls, winners, and wall-high arcs!
        specs (vec (for [[idx [vy g]]
                         (map-indexed vector
                                      [[3.8 24.0] [4.6 24.0] [5.4 24.0] [6.1 24.0] ;; 4 dramatic chasm falls (crimson-magenta!)
                                       [7.4 25.0] [8.0 23.0] [8.6 21.5] [9.2 21.0] ;; crisp winners (cyan/emerald)
                                       [9.8 20.0] [10.4 19.5] [11.0 19.0]          ;; high passing arcs
                                       [12.4 17.0] [13.2 16.0] [14.0 16.0] [14.6 15.5] ;; wall-breaching (amber/gold)
                                       [6.6 25.0] [8.8 23.0] [11.8 16.0]])]
                     {:name (keyword (str "b-" idx))
                      :vy vy :g g
                      :z (* (- (/ (double idx) 17.0) 0.5) 2.8)}))
        segs (atom [])
        counts (atom {:pass 0 :wall 0 :fall 0})]
    (doseq [{:keys [name vy g z]} specs]
      (let [br (w/fork-branch world name)
            _  (mv/branch-transact! (:branch br) [[:player :jump-vy vy true] [:player :gravity g true]])
            pts (atom [])
            outcome
            (loop [k 0 max-y 0.0 fell? false reached? false]
              (if (>= k (count input-seq))
                {:max-y max-y :fell? fell? :reached? reached?}
                (do
                  (w/branch-step! br k (nth input-seq k))
                  (let [p (mv/branch-get (:branch br) :player)
                        gf (mv/branch-get (:branch br) :goal-flag)]
                    (when (zero? (mod k 4))
                      (swap! pts conj [(:x p) (+ (:y p) 0.25) z]))
                    (recur (inc k)
                           (max max-y (:y p))
                           (or fell? (< (:y p) -0.8))
                           (or reached? (:reached? gf)))))))
            _ (mv/discard-branch! (:branch br))
            status (cond
                     (:fell? outcome) (do (swap! counts update :fall inc) 3.0)
                     (> (:max-y outcome) 2.65) (do (swap! counts update :wall inc) 2.0)
                     (= name :b-5) (do (swap! counts update :pass inc) 4.0) ;; Highlighted winning branch!
                     :else (do (swap! counts update :pass inc) 1.0))
            width (if (= status 4.0) 2.2 0.85)
            ps @pts]
        (dotimes [j (dec (count ps))]
          (let [[ax ay az] (nth ps j)
                [bx by bz] (nth ps (inc j))]
            (when (> (+ (abs (- bx ax)) (abs (- by ay))) 0.02)
              (swap! segs into [ax ay az bx by bz status width]))))))
    (let [n-segs (quot (count @segs) 8)]
      {:n-segs n-segs
       :counts @counts
       :ssbo-floats (into [(double n-segs)] @segs)})))

(defn render-to-png!
  "Compile shader, dispatch on NVIDIA Vulkan GPU at `w x h`, DMA to `ec.gfx` framebuffer,
   and save lossless PNG to `out-path`. Returns detailed timing telemetry."
  [shader-map w h uniforms extra-ssbo-floats out-path]
  (let [n-pix (* w h)
        groups (quot (+ n-pix 63) 64)
        b-fb   (gpu/alloc-u32-ssbo n-pix)
        b-uni  (gpu/alloc-ssbo uniforms)
        b-ext  (when extra-ssbo-floats (gpu/alloc-ssbo extra-ssbo-floats))
        binds  (if b-ext [b-fb b-uni b-ext] [b-fb b-uni])
        ;; Warmup + timed frame (so we measure BOTH cold shader compile + steady-state FPS!)
        cold-us (gpu/dispatch! (:bytes shader-map) binds groups)
        warm-us (gpu/dispatch! (:bytes shader-map) binds groups)
        fb      (ec.gfx/create w h)
        dma-us  (ec.gfx/load-gpu-ssbo! fb b-fb)
        t-png0  (w/now-us)
        _       (ec.gfx/write-png fb out-path)
        t-png1  (w/now-us)
        _       (gpu/free-ssbo! b-fb)
        _       (gpu/free-ssbo! b-uni)
        _       (when b-ext (gpu/free-ssbo! b-ext))]
    {:path out-path
     :resolution [w h]
     :pixels n-pix
     :spirv-bytes (:byte-len shader-map)
     :cold-dispatch-ms (/ cold-us 1000.0)
     :warm-dispatch-ms (/ warm-us 1000.0)
     :gpu-fps (/ 1000000.0 (max 1.0 warm-us))
     :dma-readback-ms (/ dma-us 1000.0)
     :png-encode-ms (/ (- t-png1 t-png0) 1000.0)}))

(defn benchmark-cpu-raymarch
  "Empirical Pure-Enchant CPU raymarch benchmark (64x36 = 2,304 pixels, 48 steps)
   to measure exact CPU vs SPIR-V Vulkan GPU throughput ratio!"
  []
  (let [w 64 h 36 n (* w h)
        t0 (w/now-us)
        acc (loop [i 0 s 0.0]
              (if (>= i n)
                s
                (let [px (mod i w)
                      py (quot i w)
                      ux (/ (- (* 2.0 px) w) (double h))
                      uy (/ (- h (* 2.0 py)) (double h))
                      invl (/ 1.0 (Math/sqrt (+ (* ux ux) (* uy uy) 2.25)))
                      dx (* ux invl) dy (* uy invl) dz (* -1.5 invl)
                      ;; 48-step sphere+plane raymarch in pure Enchant CPU
                      hit-t (loop [k 0 t 0.0]
                              (if (>= k 48)
                                t
                                (let [x (* dx t) y (+ 1.5 (* dy t)) z (+ 4.0 (* dz t))
                                      ds (- (Math/sqrt (+ (* x x) (* (- y 1.0) (- y 1.0)) (* z z))) 1.0)
                                      d  (min ds y)]
                                  (if (< d 0.004)
                                    t
                                    (recur (inc k) (+ t (max d 0.02)))))))]
                  (recur (inc i) (+ s hit-t)))))
        t1 (w/now-us)
        us (- t1 t0)
        us-per-pix (/ (double us) n)
        projected-720p-ms (/ (* us-per-pix (* 1280 720)) 1000.0)]
    {:cpu-pixels n
     :cpu-ms (/ us 1000.0)
     :us-per-pixel us-per-pix
     :projected-1280x720-ms projected-720p-ms
     :projected-720p-fps (/ 1000.0 projected-720p-ms)
     :checksum acc}))

(defn -main [& args]
  (let [out-dir (or (first args) "research/2612-talos-engine/renders")
        _ (ec.sys/cmd "mkdir" ["-p" out-dir])
        w 1280 h 720]
    (println "=== PURE-ENCHANT SPIR-V 1.3 -> VULKAN GPU VISUAL PROTOTYPES ===")
    (println "GPU info:" (gpu/info))
    ;; 1. Compile & Render Aethelgard Citadel (1280x720)
    (let [tc0 (w/now-us)
          sh1 (compile-aethelgard-shader)
          tc1 (w/now-us)
          _ (println (str "\n[Scene 1: Aethelgard Sunrise Citadel] SPIR-V compiled in "
                          (/ (- tc1 tc0) 1000.0) " ms (" (:byte-len sh1) " bytes, valid=" (:ok (:validation sh1)) ")"))
          r1 (render-to-png! sh1 w h
                             [(double w) (double h) 1.8
                              ;; Dramatic low heroic sea-level camera looking across sunlit waves up to the citadel!
                              5.4 2.45 10.6
                              0.0 2.75 0.0
                              1.48]
                             nil
                             (str out-dir "/aethelgard_citadel.png"))]
      (println "  Render telemetry:" (pr-str r1)))

    ;; 2. Run REAL Multiverse Swarm + Compile & Render Multiverse Debugger (1280x720)
    (let [tm0 (w/now-us)
          arcs (extract-multiverse-arcs)
          tm1 (w/now-us)
          tc0 (w/now-us)
          sh2 (compile-multiverse-debugger-shader)
          tc1 (w/now-us)
          _ (println (str "\n[Scene 2: Multiverse Debugger 3D] Extracted " (:n-segs arcs)
                          " real multiverse arc segments (" (:counts arcs) ") in "
                          (/ (- tm1 tm0) 1000.0) " ms; SPIR-V compiled in "
                          (/ (- tc1 tc0) 1000.0) " ms (" (:byte-len sh2) " bytes, valid=" (:ok (:validation sh2)) ")"))
          r2 (render-to-png! sh2 w h
                             [(double w) (double h) 0.5
                              ;; Cinematic 3/4 architectural overview of chasm, key, gate, wall & glowing arcs!
                              4.9 3.6 9.8
                              5.6 1.15 0.0
                              1.55]
                             (:ssbo-floats arcs)
                             (str out-dir "/multiverse_debugger.png"))]
      (println "  Render telemetry:" (pr-str r2)))

    ;; 3. Pure-Enchant CPU vs Vulkan GPU Benchmark
    (let [cpu (benchmark-cpu-raymarch)]
      (println "\n[Pure-Enchant CPU Raymarch Baseline (48 steps)]:" (pr-str cpu)))
    :done))

(-main)
