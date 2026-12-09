;; ecwm/shaders.ec — First-Party Enchant Shader Pipeline & OpenBridge Palettes.
;; Shaders are first-class Enchant data maps with theme-reactive uniforms
;; shared across the Wayland compositor, Noctalia bar, and Control Center.

(ns ecwm.shaders)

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
   :aura-spread 14
   :frozen-fx?  true
   :night-fx?   true
   :warmth-add  0.0
   :grid        0.07})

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

(defn render-backdrop-cached! [state-atom fb w h now-ms t theme-kw cfg]
  (let [st @state-atom
        key [theme-kw (:aurora? cfg) (:grid cfg)]
        stale? (or (not= (:backdrop-key st) key)
                   (> (- now-ms (or (:backdrop-ms st) 0)) 60000))]
    (if (or stale? (not (ec.gfx/restore-backdrop fb)))
      (do
        (render-backdrop! fb w h t theme-kw cfg)
        (ec.gfx/save-backdrop fb)
        (swap! state-atom assoc :backdrop-key key :backdrop-ms now-ms))
      true)))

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

(defn render-frozen-overlay! [fb x y w h t cfg]
  (when (:frozen-fx? cfg)
    (ec.gfx/shader fb :frozen-tint x y w h {:time t})))

(defn render-post-process! [fb w h theme-kw cfg]
  (when (:night-fx? cfg)
    (let [pal (palette theme-kw)
          warmth (+ (:warmth pal) (or (:warmth-add cfg) 0.0))]
      (when (> warmth 0.005)
        (ec.gfx/shader fb :night-light 0 0 w h {:warmth warmth})))))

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
