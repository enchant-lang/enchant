;; ecwm/shaders.ec — First-Party Enchant Shader Pipeline & OpenBridge Palettes.
;; Shaders are first-class Enchant data maps with theme-reactive uniforms
;; shared across the Wayland compositor, Noctalia bar, and Control Center.

(ns ecwm.render.shaders)

(def themes
  {:night {:name       "NIGHT"
           :aurora-c0  0xff070c16
           :aurora-c1  0xff14284b
           :aurora-c2  0xff2c1a4d
           :glass-bg   0xcc0d1524
           :glass-rim  0x667aa2f7
           :glass-hi   0x28ffffff
           :pill-act   0xee243b66
           :accent     0xff38bdf8
           :accent2    0xffc084fc
           :ok         0xff34d399
           :warn       0xfffbbf24
           :danger     0xfff87171
           :fg         0xffe2e8f0
           :muted      0xff94a3b8
           :aura       0x8838bdf8
           :border     0xff60a5fa
           :warmth     0.0}
   :dusk  {:name       "DUSK"
           :aurora-c0  0xff14111f
           :aurora-c1  0xff2b2244
           :aurora-c2  0xff4a2538
           :glass-bg   0xcc1b1629
           :glass-rim  0x66f59e0b
           :glass-hi   0x28fffbeb
           :pill-act   0xee3f2c52
           :accent     0xfff59e0b
           :accent2    0xfff472b6
           :ok         0xff34d399
           :warn       0xfffbbf24
           :danger     0xfff87171
           :fg         0xfff8fafc
           :muted      0xffcbd5e1
           :aura       0x88f59e0b
           :border     0xfffbbf24
           :warmth     0.18}
   :day   {:name       "DAY"
           :aurora-c0  0xffdbeafe
           :aurora-c1  0xffbfdbfe
           :aurora-c2  0xffe9d5ff
           :glass-bg   0xd8f8fafc
           :glass-rim  0x883b82f6
           :glass-hi   0x55ffffff
           :pill-act   0xee2563eb
           :accent     0xff2563eb
           :accent2    0xff7c3aed
           :ok         0xff059669
           :warn       0xffd97706
           :danger     0xffdc2626
           :fg         0xff0f172a
           :muted      0xff475569
           :aura       0x772563eb
           :border     0xff2563eb
           :warmth     0.0}})

(def default-shader-cfg
  {:aurora?     true
   :glass?      true
   :blur        9
   :focus-aura? true
   :aura-spread 22
   :frozen-fx?  true
   :crt?        true
   :night-fx?   false
   :warmth-add  0.14
   :grid        0.22})

(defn palette [theme-kw]
  (or (get themes theme-kw) (:night themes)))

(defn render-backdrop! [fb w h t theme-kw cfg]
  (let [pal (palette theme-kw)]
    (if (:aurora? cfg)
      (ec.gfx/shader fb :aurora-mesh 0 0 w h
        {:time t
         :c0   (:aurora-c0 pal)
         :c1   (:aurora-c1 pal)
         :c2   (:aurora-c2 pal)
         :grid (:grid cfg)})
      (ec.gfx/fill-rect fb 0 0 w h (:aurora-c0 pal)))))

(defn render-backdrop-cached!
  "The backdrop from cache, re-rendered when stale. `chrome` is [key draw!]
   for glass that only ever covers the backdrop (the sidebar's): it is baked
   into the cache instead of blurred again every frame."
  ([state-atom fb w h now-ms t theme-kw cfg]
   (render-backdrop-cached! state-atom fb w h now-ms t theme-kw cfg nil))
  ([state-atom fb w h now-ms t theme-kw cfg chrome]
   (let [st @state-atom
         key [theme-kw (:aurora? cfg) (:grid cfg) (first chrome)]
         stale? (or (not= (:backdrop-key st) key)
                    (> (- now-ms (or (:backdrop-ms st) 0)) 60000))]
     (if (or stale? (not (ec.gfx/restore-backdrop fb)))
       (do
         (render-backdrop! fb w h t theme-kw cfg)
         (when chrome ((second chrome) fb))
         (ec.gfx/save-backdrop fb)
         (swap! state-atom assoc :backdrop-key key :backdrop-ms now-ms))
       true))))

(defn render-glass-pill! [fb x y w h radius theme-kw cfg active?]
  (let [pal (palette theme-kw)
        blur (if (:glass? cfg) (:blur cfg) 0)]
    (ec.gfx/shader fb :frosted-glass x y w h
      {:blur      blur
       :radius    radius
       :bg        (if active? (:pill-act pal) (:glass-bg pal))
       :border    (if active? (:accent pal) (:glass-rim pal))
       :highlight (:glass-hi pal)})))

(defn render-focus-aura! [fb x y w h theme-kw cfg]
  (when (:focus-aura? cfg)
    (let [pal (palette theme-kw)]
      (ec.gfx/shader fb :focus-aura x y w h
        {:spread (:aura-spread cfg)
         :radius 10
         :color  (:aura pal)
         :border (:border pal)}))))

;; The Night Warmth toggle adds amber over any theme; dusk is always warm.
(defn render-frozen-overlay! [fb x y w h t cfg]
  (when (:frozen-fx? cfg)
    (ec.gfx/shader fb :frozen-tint x y w h {:time t :glow 0xff38bdf8})))

(defn warmth [theme-kw cfg]
  (+ (:warmth (palette theme-kw)) (if (:night-fx? cfg) (or (:warmth-add cfg) 0.14) 0.0)))

(defn render-post-process! [fb w h theme-kw cfg]
  (let [wm (warmth theme-kw cfg)]
    (when (> wm 0.005)
      (ec.gfx/shader fb :night-light 0 0 w h {:warmth wm})))
  (when (:crt? cfg)
    (ec.gfx/shader fb :crt 0 0 w h {:scan 0.13 :vignette 0.42})))

;; ── Demo controls: glass islands, glowing pixel text, rounded pills ────────

(defn with-alpha [argb a]
  (bit-or (bit-shift-left (bit-and a 0xff) 24) (bit-and argb 0xffffff)))

(defn glow-pill!
  "Rounded rect: :fill, :border, :glow (outer, :spread px), :highlight, :radius."
  [fb x y w h u]
  (ec.gfx/shader fb :glow-pill x y w h u))

(defn glow-text!
  "Pixel-font text with a soft halo in `glow` (the demo's text-shadow)."
  [fb x y s color glow]
  (when (and glow (pos? (bit-and (bit-shift-right glow 24) 0xff)))
    (ec.gfx/draw-text fb (dec x) y s glow 1)
    (ec.gfx/draw-text fb (inc x) y s glow 1)
    (ec.gfx/draw-text fb x (dec y) s glow 1)
    (ec.gfx/draw-text fb x (inc y) s glow 1))
  (ec.gfx/draw-text fb x y s color 1))

(defn text-w [s] (* 8 (count (str s))))

(defn island!
  "A floating glass island: drop shadow, accent halo, frosted body, rim.
   `rim` overrides the theme accent (the REPL is magenta)."
  ([fb x y w h theme-kw cfg] (island! fb x y w h theme-kw cfg nil))
  ([fb x y w h theme-kw cfg rim]
   (let [pal (palette theme-kw)
         acc (or rim (:border pal))
         day? (= theme-kw :day)]
     (glow-pill! fb x (+ y 6) w h {:radius 12 :fill 0 :border 0 :glow (if day? 0x30000000 0x8c000000) :spread 18})
     (glow-pill! fb x y w h {:radius 12 :fill 0 :border 0 :glow (with-alpha acc 0x30) :spread 12})
     (ec.gfx/shader fb :frosted-glass x y w h
       {:blur      (if (:glass? cfg) (:blur cfg) 0)
        :radius    12
        :bg        (if (:glass? cfg) (:glass-bg pal) (bit-or 0xf5000000 (bit-and (:glass-bg pal) 0xffffff)))
        :border    (with-alpha acc 0x8c)
        :highlight (:glass-hi pal)}))))

(defn pill-style
  "Fill, rim, glow and text colours for a pill of `kind` (:plain :act :mag
   :danger :ok), lit when `lit?` (selected or hovered)."
  [pal kind lit?]
  (let [acc (:accent pal) mag (:accent2 pal) bad (:danger pal)]
    (condp = kind
      :mag    {:fill (with-alpha mag (if lit? 0x52 0x2e)) :border (with-alpha mag (if lit? 0xcc 0x73))
               :glow (when lit? (with-alpha mag 0x66)) :text (if lit? 0xfff3e8ff 0xffd8b4fe)}
      :danger {:fill (with-alpha bad (if lit? 0x57 0x29)) :border (with-alpha bad (if lit? 0xff 0x59))
               :glow (when lit? (with-alpha bad 0x55)) :text 0xfffca5a5}
      :ok     {:fill (with-alpha (:ok pal) (if lit? 0x44 0x22)) :border (with-alpha (:ok pal) (if lit? 0xcc 0x55))
               :glow (when lit? (with-alpha (:ok pal) 0x50)) :text (:ok pal)}
      (if lit?
        {:fill (:pill-act pal) :border acc :glow (with-alpha acc 0x52) :text acc}
        {:fill 0x0dffffff :border 0x17ffffff :glow nil :text (:muted pal)}))))

(defn pill!
  "A demo pill at (x, y), `h` tall; returns its width. `w` nil sizes it to
   the label. Lit when `active?` or `hover?`."
  [fb x y w h label kind active? hover? pal]
  (let [w (or w (+ 18 (text-w label)))
        lit? (or active? hover?)
        st (pill-style pal kind lit?)]
    (glow-pill! fb x y w h (cond-> {:radius 6 :fill (:fill st) :border (:border st)}
                             (:glow st) (assoc :glow (:glow st) :spread 12)))
    (glow-text! fb (+ x (quot (- w (text-w label)) 2)) (+ y (quot (- h 8) 2)) label (:text st)
                (when lit? (with-alpha (:text st) 0x40)))
    w))

(defn render-prism-cursor! [fb px py trail ripples now-ms theme-kw hover?]
  (let [pal (palette theme-kw)
        acc (if hover? (:accent2 pal) (:accent pal))
        core (if (= theme-kw :day) 0xff0f172a 0xff09101d)]
    ;; 1. Fading velocity comet trail
    (let [n (count trail)]
      (dotimes [i n]
        (let [pt (nth trail i)
              age (- now-ms (:ms pt))]
          (when (< age 160)
            (let [frac (* (/ (inc i) (max 1.0 (* n 1.0))) (- 1.0 (/ age 160.0)))]
              (ec.gfx/shader fb :prism-cursor (:x pt) (:y pt) 1 1
                {:accent acc :trail_r (+ 1.5 (* frac 3.2)) :alpha (* frac 0.55)}))))))
    ;; 2. Expanding SDF click shockwave ripples
    (doseq [rp ripples]
      (let [t (/ (- now-ms (:ms rp)) 240.0)]
        (when (and (>= t 0.0) (<= t 1.0))
          (ec.gfx/shader fb :prism-cursor (:x rp) (:y rp) 1 1
            {:accent (:accent2 pal) :ripple t}))))
    ;; 3. Anti-aliased Enchanted Prism Pointer
    (ec.gfx/shader fb :prism-cursor px py 1 1
      {:accent acc :core core :hover (if hover? 1.0 0.0)})))
