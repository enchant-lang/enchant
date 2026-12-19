(ns remarkable.eink
  "Xochitl-Grade E-Ink Surface, APCA-Checked Palettes, Book Typography &
   Hybrid Per-Rect Waveform Scheduler (`remarkable.eink`).

   Architecture:
     - Delegates rect algebra, damage coalescing, and scene diffing to `ui.render.delta`.
     - Computes per-region hardware waveform hints:
         * Live stylus ink   -> `:du`   (1-bit fast ~12-15ms, additive, never burns ghosting budget)
         * Pen-up settle     -> `:gl16` (16-level anti-aliased grayscale, ZERO black flash!)
         * UI / BuJo toggle  -> `:gl16` (tight-bbox 16-level grayscale, ZERO black flash!)
         * Page/View switch  -> `:gl16` (flashless crisp transition; `:gc16` only on explicit Clean
                                         or after ghosting threshold — NEVER double-flashes!)
     - Supports both native Rust TTF (`ttf_font.rs`) and live-switchable pure-Enchant
       analytical rasterizer (`remarkable.raster`)."
  (:require [clojure.string :as str]
            [remarkable.raster :as raster]
            [ui.render.delta :as delta]))

(defonce *raster-mode* (atom :rust))
(defonce *outline-xform* (atom nil))
(defonce *enchant-fonts* (atom {}))
(defonce *font-paths* (atom {}))

;; ── APCA-Checked Archival & Mono E-Ink Palettes ──────────────────────────
;; Contrast pairs tuned for >= 75 Lc on warm archival paper (Paper Pro / Mirror)
;; and >= 90 Lc on monochrome 16-level e-ink (reMarkable 1 & 2).

(def color-palette
  {:paper       0xFFFAF8F4
   :surface     0xFFF2EEE6
   :surface-alt 0xFFEAE4D9
   :ink         0xFF171615
   :ink-soft    0xFF34322E
   :muted       0xFF635F58
   :rule        0xFFD6D0C4
   :rule-soft   0xFFE6E1D7
   :accent      0xFF223462
   :accent-soft 0xFFE6ECF6
   :todo        0xFF9C4B18
   :todo-soft   0xFFF7ECE3
   :done        0xFF2F5B3F
   :done-soft   0xFFE5EFE8
   :highlight   0x48E8C252
   :dot         0xFFC6C0B4
   :line        0xFFE4DFD5
   :rail        0xFFF4F1EA
   :color?      true})

(def mono-palette
  {:paper       0xFFFFFFFF
   :surface     0xFFF3F3F3
   :surface-alt 0xFFE6E6E6
   :ink         0xFF000000
   :ink-soft    0xFF1F1F1F
   :muted       0xFF555555
   :rule        0xFFCCCCCC
   :rule-soft   0xFFE4E4E4
   :accent      0xFF111111
   :accent-soft 0xFFEBEBEB
   :todo        0xFF141414
   :todo-soft   0xFFEAEAEA
   :done        0xFF4A4A4A
   :done-soft   0xFFF0F0F0
   :highlight   0x40989898
   :dot         0xFFBBBBBB
   :line        0xFFDDDDDD
   :rail        0xFFF8F8F8
   :color?      false})

(defn palette [color?]
  (if color? color-palette mono-palette))

;; ── Waveform Scheduler (Closest Possible Experience to Xochitl) ──────────

(defn schedule-waveform
  "Choose the optimal EPD waveform and dithering mode for a presentation event.
   Returns `{:waveform :du|:a2|:gl16|:gc16 :full? bool :dither :none|:bayer}`:
     - `:live-ink`      -> `:du` (12ms, partial, no dither — razor-sharp instant ink)
     - `:ink-settle`    -> `:gl16` (16-level flashless anti-aliasing pass after pen lift)
     - `:ui-delta`      -> `:gl16` (flashless 16-level partial update for BuJo/rail taps)
     - `:page-turn`     -> `:gl16` (flashless full page update — zero double-flash!)
     - `:clean-refresh` -> `:gc16` (single crisp anti-ghosting hardware flash)"
  [kind per-rect-waveforms?]
  (case kind
    :live-ink      {:waveform :du   :full? false :dither :none}
    :ink-settle    {:waveform :gl16 :full? false :dither (if per-rect-waveforms? :none :bayer)}
    :ui-delta      {:waveform :gl16 :full? false :dither (if per-rect-waveforms? :none :bayer)}
    :page-turn     {:waveform :gl16 :full? false :dither (if per-rect-waveforms? :none :bayer)}
    :clean-refresh {:waveform :gc16 :full? true  :dither :none}
    {:waveform :gl16 :full? false :dither :none}))

;; ── Font Discovery & Book Typography ─────────────────────────────────────

(defn- find-first-file [paths]
  (first (filter #(and % (ec.io.files/file? %)) paths)))

(defn- nix-liberation-dir []
  (when (ec.io.files/dir? "/nix/store")
    (when-let [ent (first (filter (fn [n]
                                    (let [s (str n)]
                                      (and (str/includes? s "-liberation-fonts-")
                                           (not (str/ends-with? s ".drv")))))
                                  (ec.io.files/ls "/nix/store")))]
      (let [d (str "/nix/store/" ent "/share/fonts/truetype")]
        (when (ec.io.files/dir? d) d)))))

(defn init-fonts!
  "Discover and load TrueType book fonts into Enchant's pure-Rust `ttf_font.rs`
   engine and record paths for lazy pure-Enchant `remarkable.raster` parsing."
  [root]
  (let [local (str root "/fonts")
        local-app (str root "/app/fonts")
        nix-dir (nix-liberation-dir)
        dirs (vec (remove nil? [local local-app
                                "/usr/share/fonts/ttf/ebgaramond"
                                "/usr/share/fonts/ttf/noto"
                                "/usr/share/fonts/ttf"
                                "/usr/share/fonts/truetype"
                                "/usr/share/fonts/truetype/liberation"
                                "/usr/share/fonts/liberation"
                                "/usr/share/fonts/TTF"
                                nix-dir]))
        pick (fn [names] (find-first-file (for [d dirs n names] (str d "/" n))))
        specs [[:serif        ["LiberationSerif-Regular.ttf" "EBGaramond-Regular.ttf" "NotoSerif-Regular.ttf" "DejaVuSerif.ttf"]]
               [:serif-bold   ["LiberationSerif-Bold.ttf" "EBGaramond-Bold.ttf" "NotoSerif-Bold.ttf" "DejaVuSerif-Bold.ttf"]]
               [:serif-italic ["LiberationSerif-Italic.ttf" "EBGaramond-Italic.ttf" "NotoSerif-Italic.ttf" "DejaVuSerif-Italic.ttf"]]
               [:sans         ["LiberationSans-Regular.ttf" "NotoSans-Regular.ttf" "DejaVuSans.ttf"]]
               [:sans-bold    ["LiberationSans-Bold.ttf" "NotoSans-Bold.ttf" "DejaVuSans-Bold.ttf"]]
               [:mono         ["LiberationMono-Regular.ttf" "NotoMono-Regular.ttf" "DejaVuSansMono.ttf"]]
               [:mono-bold    ["LiberationMono-Bold.ttf" "DejaVuSansMono-Bold.ttf"]]]]
    (let [loaded (reduce (fn [acc [kind names]]
                           (if-let [p (pick names)]
                             (try
                               (ec.gfx/load-font! (name kind) p)
                               (assoc acc kind p)
                               (catch _ acc))
                             acc))
                         {}
                         specs)]
      (reset! *font-paths* loaded)
      loaded)))

(defn enchant-font [kind]
  (if-let [f (get @*enchant-fonts* kind)]
    f
    (when-let [p (or (get @*font-paths* kind) (get @*font-paths* :serif) (first (vals @*font-paths*)))]
      (let [f (raster/parse-ttf p)]
        (swap! *enchant-fonts* assoc kind f)
        f))))

(defn measure-text [s font px]
  (if (= @*raster-mode* :enchant)
    (if-let [ef (enchant-font font)]
      (raster/measure-text ef (str s) px)
      (ec.gfx/measure-text (str s) (name font) px))
    (ec.gfx/measure-text (str s) (name font) px)))

(defn text-width [s font px]
  (:w (measure-text s font px)))

(defn line-height [font px]
  (:h (measure-text "Ag" font px)))

(defn wrap-words [text font px max-w]
  (let [s (str (or text ""))]
    (if (str/blank? s)
      [""]
      (if (<= (text-width s font px) max-w)
        [s]
        (let [words (str/split (str/trim s) #"\s+")]
          (loop [ws words cur "" out []]
            (if (empty? ws)
              (if (empty? cur) out (conj out cur))
              (let [w (first ws)
                    cand (if (empty? cur) w (str cur " " w))]
                (if (or (empty? cur) (<= (text-width cand font px) max-w))
                  (recur (rest ws) cand out)
                  (recur (rest ws) w (conj out cur)))))))))))

;; ── Scene Painting (CPU Framebuffer via `ec.gfx/*`) ──────────────────────

(defn- frame! [fb x y w h t color]
  (ec.gfx/fill-rect fb x y w t color)
  (ec.gfx/fill-rect fb x (- (+ y h) t) w t color)
  (ec.gfx/fill-rect fb x y t h color)
  (ec.gfx/fill-rect fb (- (+ x w) t) y t h color))

(defn paint-stroke-points!
  "Render a stroke map `{:points [[x y p] ...] :width f :color argb}` onto `fb`."
  [fb {:keys [points width color]}]
  (let [n (count points)]
    (cond
      (zero? n) nil
      (= n 1)
      (let [[x y p] (first points)
            r (max 0.8 (* (or width 2.2) (or p 0.75)))]
        (ec.gfx/draw-circle fb x y r color))
      :else
      (loop [i 1 bb nil]
        (if (>= i n)
          bb
          (let [[x0 y0 p0] (nth points (dec i))
                [x1 y1 p1] (nth points i)
                p (* 0.5 (+ (or p0 0.75) (or p1 0.75)))
                r (max 0.8 (* (or width 2.2) p))
                seg-bb (ec.gfx/draw-stroke fb x0 y0 x1 y1 r color)]
            (recur (inc i)
                   (cond
                     (nil? seg-bb) bb
                     (nil? bb) seg-bb
                     :else (delta/union-rect bb seg-bb)))))))))

(defn paint-region! [fb bg region]
  (let [{:keys [x y w h ops]} region]
    (ec.gfx/fill-rect fb x y w h (or (:bg region) bg))
    (doseq [op ops]
      (let [kind (first op)]
        (cond
          (= kind :fill)
          (let [[_ rx ry rw rh col] op]
            (ec.gfx/fill-rect fb rx ry rw rh col))

          (= kind :frame)
          (let [[_ rx ry rw rh t col] op]
            (frame! fb rx ry rw rh t col))

          (= kind :round-rect)
          (let [[_ rx ry rw rh rad fill border bw] op]
            (ec.gfx/rounded-rect fb rx ry rw rh rad fill border bw x y w h))

          (= kind :text)
          (let [[_ tx ty s col font px] op]
            (if (= @*raster-mode* :enchant)
              (if-let [ef (enchant-font font)]
                (raster/draw-text! fb ef tx ty (str s) col px x y w h @*outline-xform*)
                (ec.gfx/draw-text-aa fb tx ty (str s) col (name font) px x y w h))
              (ec.gfx/draw-text-aa fb tx ty (str s) col (name font) px x y w h)))

          (= kind :circle)
          (let [[_ cx cy r col] op]
            (ec.gfx/draw-circle fb cx cy r col))

          (= kind :stroke)
          (let [[_ x0 y0 x1 y1 r col] op]
            (ec.gfx/draw-stroke fb x0 y0 x1 y1 r col))

          (= kind :dot-grid)
          (let [[_ gx gy gw gh step r col] op]
            (loop [py (+ gy step)]
              (when (< py (+ gy gh))
                (loop [px (+ gx step)]
                  (when (< px (+ gx gw))
                    (ec.gfx/draw-circle fb px py r col)
                    (recur (+ px step))))
                (recur (+ py step)))))

          (= kind :lined-paper)
          (let [[_ lx ly lw lh step col] op]
            (loop [py (+ ly step)]
              (when (< py (+ ly lh))
                (ec.gfx/fill-rect fb lx py lw 1 col)
                (recur (+ py step)))))

          (= kind :strokes)
          (doseq [st (second op)]
            (paint-stroke-points! fb st)))))))

(defn render!
  "Diff two pure-data scenes via `ui.render.delta/diff-scene`, paint only
   changed regions into `fb`, and return coalesced damage rectangles."
  [fb w h bg before after]
  (let [{:keys [full? changed damage]} (delta/diff-scene before after w h)]
    (when full?
      (ec.gfx/fill-rect fb 0 0 w h bg))
    (doseq [r changed]
      (paint-region! fb bg r))
    damage))
