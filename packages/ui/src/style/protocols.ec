(ns ui.style.protocols
  "Extensible Enchant protocols for target-agnostic visual primitives:
   - `Paint`       : solid roles, OKLCH mixes, linear/radial gradients, stripes, grids, shaders
   - `Shape`       : radii, chamfers, polygons, structured vector paths
   - `ImageSource` : paths, raw RGBA bytes, `ec.gfx` framebuffers, Vulkan SSBOs, FBO render targets,
                     and multi-texture HD-2D sprite maps (`:albedo` + `:normal` + `:emissive`)."
  (:require [clojure.string :as str]
            [ui.render.engine.geometry :as geom]
            [ui.style.color.tone :as tone]))

(defprotocol Paint
  "A fillable surface paint compiling across Web CSS, Native GPU, and TUI."
  (paint->css [this resolve-color] "Compile paint into a CSS color or background value.")
  (paint->gpu [this resolve-rgba] "Compile paint into a normalized GPU paint descriptor.")
  (paint->tui [this resolve-rgb] "Degrade paint into a representative `[r g b]` cell color or nil."))

(defprotocol Shape
  "A clipping or vector geometry shape compiling across Web CSS and Native GPU."
  (shape->css-clip [this] "Compile shape into a CSS `clip-path` declaration value, or nil.")
  (shape->mesh [this w h] "Compile shape in `[w h]` bounds into `{:vertices [...] :indices [...]}` or nil."))

(defprotocol ImageSource
  "A visual texture/image source shared across UI images, icons, FBOs, and HD-2D sprites."
  (image->web-src [this] "Return an `<img src>` URL / data-URI string, or nil.")
  (image->gpu-spec [this] "Return a normalized GPU texture descriptor map (`:kind`, `:path`/`:rgba`/`:fb`/`:render-target`, `:textures`).")
  (image->alt [this] "Return a concise TUI / accessibility fallback label."))

;; ── Color Expression Helpers ────────────────────────────────────────────────

(defn color-expr->css
  "Lower a symbolic color value (role keyword, `[:paint t w :bg]`, `[:mix a b t]`,
   `[:alpha c a]`, `[:shift c {:l ...}]`, `[:oklch l c h a]`, `[:rgba r g b a]`, or `#hex`)
   to CSS."
  ([c] (color-expr->css c nil))
  ([c resolve-role]
   (cond
     (nil? c) "transparent"
     (string? c) c
     (keyword? c)
     (if (= c :transparent)
       "transparent"
       (if (= c :current)
         "currentColor"
         (if resolve-role
           (resolve-role c)
           (str "var(--i-" (name c) ")"))))
     (vector? c)
     (case (first c)
       :surface (if (= :none (second c)) "transparent" (str "var(--s-" (name (second c)) ")"))
       :ink (str "var(--i-" (name (second c)) ")")
       :line (str "var(--l-" (name (second c)) ")")
       :paint (let [[_ t w slot] c]
                (str "var(--p-" (name t) "-" (name w) "-" (name (or slot :bg)) ")"))
       :mix (let [[_ a b frac] c
                  pct (int (+ 0.5 (* 100.0 (double (or frac 0.5)))))]
              (str "color-mix(in oklch," (color-expr->css a resolve-role) " " pct "%,"
                   (color-expr->css b resolve-role) ")"))
       :alpha (let [[_ base a] c
                    pct (int (+ 0.5 (* 100.0 (double (or a 1.0)))))]
                (str "color-mix(in oklch," (color-expr->css base resolve-role) " " pct "%,transparent)"))
       :oklch (let [[_ l ch h a] c]
                (if (some? a)
                  (str "oklch(" l " " ch " " h " / " a ")")
                  (str "oklch(" l " " ch " " h ")")))
       :rgba (let [[_ r g b a] c]
               (str "rgba(" r "," g "," b "," (or a 1) ")"))
       :rgb (let [[_ r g b] c]
              (str "rgb(" r "," g "," b ")"))
       :shift (let [[_ base delta] c]
                ;; Shift resolves cleanly on both targets; on CSS use relative color syntax
                (str "oklch(from " (color-expr->css base resolve-role)
                     " calc(l + " (or (:l delta) 0) ") calc(c + " (or (:c delta) 0) ") calc(h + " (or (:h delta) 0) "))"))
       (str c))
     :else (str c))))

(defn- rgb255->rgba-f [[r g b] a]
  [(/ (double r) 255.0) (/ (double g) 255.0) (/ (double b) 255.0) (double (or a 1.0))])

(defn- parse-hex-rgba [s]
  (let [raw (if (str/starts-with? s "#") (subs s 1) s)
        n (count raw)
        h2 (fn [i] (ec.data.codec/parse-integer (subs raw i (+ i 2)) 16))]
    (cond
      (= n 6) (rgb255->rgba-f [(h2 0) (h2 2) (h2 4)] 1.0)
      (= n 8) (rgb255->rgba-f [(h2 0) (h2 2) (h2 4)] (/ (double (h2 6)) 255.0))
      :else [0.0 0.0 0.0 0.0])))

(defn- format-hex2 [n]
  (let [digits "0123456789abcdef"
        v (max 0 (min 255 (int n)))]
    (str (subs digits (quot v 16) (inc (quot v 16)))
         (subs digits (rem v 16) (inc (rem v 16))))))

(defn color-expr->rgba
  "Resolve any symbolic color expression into `[r g b a]` floats in `0.0..1.0`
   using `resolve-role` (a fn taking a role keyword or `[:surface/:ink/:line/:paint ...]`
   and returning `[r g b]` in 0..255 or `[r g b a]` floats)."
  [c resolve-role]
  (let [to-f (fn [v]
               (cond
                 (nil? v) nil
                 (and (vector? v) (= 4 (count v))) (mapv double v)
                 (and (vector? v) (= 3 (count v))) (rgb255->rgba-f v 1.0)
                 (string? v) (parse-hex-rgba v)
                 :else nil))]
    (cond
      (nil? c) [0.0 0.0 0.0 0.0]
      (= c :transparent) [0.0 0.0 0.0 0.0]
      (= c :none) [0.0 0.0 0.0 0.0]
      (string? c) (parse-hex-rgba c)
      (keyword? c) (or (to-f (when resolve-role (resolve-role c))) [0.0 0.0 0.0 0.0])
      (vector? c)
      (case (first c)
        (:surface :ink :line :paint) (or (to-f (when resolve-role (resolve-role c))) [0.0 0.0 0.0 0.0])
        :oklch (let [[_ l ch h a] c]
                 (rgb255->rgba-f (tone/oklch->rgb (double l) (double ch) (double h)) (or a 1.0)))
        :rgba (let [[_ r g b a] c]
                (if (and (<= r 1.0) (<= g 1.0) (<= b 1.0) (or (float? r) (float? g) (float? b)))
                  [(double r) (double g) (double b) (double (or a 1.0))]
                  [(/ (double r) 255.0) (/ (double g) 255.0) (/ (double b) 255.0) (double (or a 1.0))]))
        :rgb (let [[_ r g b] c]
               [(/ (double r) 255.0) (/ (double g) 255.0) (/ (double b) 255.0) 1.0])
        :alpha (let [[_ base a] c
                     [r g b ba] (color-expr->rgba base resolve-role)]
                 [r g b (* ba (double (or a 1.0)))])
        :mix (let [[_ a b frac] c
                   t (max 0.0 (min 1.0 (double (or frac 0.5))))
                   [ar ag ab aa] (color-expr->rgba a resolve-role)
                   [br bg bb ba] (color-expr->rgba b resolve-role)]
               [(+ (* t ar) (* (- 1.0 t) br))
                (+ (* t ag) (* (- 1.0 t) bg))
                (+ (* t ab) (* (- 1.0 t) bb))
                (+ (* t aa) (* (- 1.0 t) ba))])
        :shift (let [[_ base delta] c
                     [r g b a] (color-expr->rgba base resolve-role)
                     lch (tone/oklch (str "#"
                                          (format-hex2 (int (+ 0.5 (* 255.0 r))))
                                          (format-hex2 (int (+ 0.5 (* 255.0 g))))
                                          (format-hex2 (int (+ 0.5 (* 255.0 b))))))
                     nl (max 0.0 (min 1.0 (+ (:l lch) (double (or (:l delta) 0.0)))))
                     nc (max 0.0 (+ (:c lch) (double (or (:c delta) 0.0))))
                     nh (mod (+ (:h lch) (double (or (:h delta) 0.0)) 360.0) 360.0)]
                 (rgb255->rgba-f (tone/oklch->rgb nl nc nh) a))
        (if (and (>= (count c) 3) (every? number? c))
          (if (= 4 (count c)) (mapv double c) (rgb255->rgba-f c 1.0))
          [0.0 0.0 0.0 0.0]))
      :else [0.0 0.0 0.0 0.0])))

;; ── Paint Compilation Helpers (Vector / Map / Keyword / String) ─────────────

(defn- stops->css [stops resolve-color]
  (str/join ","
    (map (fn [[pos col]]
           (str (color-expr->css col resolve-color) " " (int (+ 0.5 (* 100.0 (double pos)))) "%"))
         stops)))

(defn paint-value->css
  "Compile any Paint value (solid, linear/radial gradient, stripe, grid, or `:stack`) to CSS."
  ([p] (paint-value->css p nil))
  ([p resolve-color]
   (cond
     (satisfies? Paint p) (paint->css p resolve-color)
     (or (keyword? p) (string? p)) (color-expr->css p resolve-color)
     (vector? p)
     (case (first p)
       :solid (color-expr->css (second p) resolve-color)
       :linear (let [deg (nth p 1 180)
                     stops (nth p 2 [])]
                 (str "linear-gradient(" deg "deg," (stops->css stops resolve-color) ")"))
       :radial (let [opts (if (map? (nth p 1 nil)) (nth p 1) {})
                     stops (if (map? (nth p 1 nil)) (nth p 2 []) (nth p 1 []))
                     rx (int (+ 0.5 (* 100.0 (double (or (:rx opts) 0.5)))))
                     ry (int (+ 0.5 (* 100.0 (double (or (:ry opts) 0.5)))))
                     cx (int (+ 0.5 (* 100.0 (double (or (:cx opts) 0.5)))))
                     cy (int (+ 0.5 (* 100.0 (double (or (:cy opts) 0.5)))))]
                 (str "radial-gradient(" rx "% " ry "% at " cx "% " cy "%," (stops->css stops resolve-color) ")"))
       :stripe (let [[_ deg band period col] p]
                 (str "repeating-linear-gradient(" deg "deg,"
                      (color-expr->css col resolve-color) " 0 " band "px,"
                      "transparent " band "px " period "px)"))
       :grid (let [[_ step line-w col] p
                   c (color-expr->css col resolve-color)]
               (str "linear-gradient(" c " " line-w "px,transparent " line-w "px) 0 0/100% " step "px,"
                    "linear-gradient(90deg," c " " line-w "px,transparent " line-w "px) 0 0/" step "px 100%"))
       :stack (str/join "," (map #(paint-value->css % resolve-color) (subvec p 1)))
       (color-expr->css p resolve-color))
     (map? p) (or (:css p) (paint-value->css (:fallback p) resolve-color))
     :else (str p))))

(defn paint-value->gpu
  "Resolve any Paint value into a normalized GPU paint AST with concrete `[r g b a]` floats."
  [p resolve-role]
  (cond
    (satisfies? Paint p) (paint->gpu p resolve-role)
    (or (keyword? p) (string? p)) [:solid (color-expr->rgba p resolve-role)]
    (vector? p)
    (case (first p)
      :solid [:solid (color-expr->rgba (second p) resolve-role)]
      :linear [:linear (double (nth p 1 180.0))
               (mapv (fn [[pos col]] [(double pos) (color-expr->rgba col resolve-role)]) (nth p 2 []))]
      :radial (let [has-opts? (map? (nth p 1 nil))
                    opts (if has-opts? (nth p 1) {})
                    stops (if has-opts? (nth p 2 []) (nth p 1 []))]
                [:radial opts
                 (mapv (fn [[pos col]] [(double pos) (color-expr->rgba col resolve-role)]) stops)])
      :stripe [:stripe (double (nth p 1 0.0)) (double (nth p 2 2.0)) (double (nth p 3 4.0))
               (color-expr->rgba (nth p 4 [0 0 0 0.14]) resolve-role)]
      :grid [:grid (double (nth p 1 28.0)) (double (nth p 2 1.0))
             (color-expr->rgba (nth p 3 [1 1 1 0.08]) resolve-role)]
      :stack (into [:stack] (map #(paint-value->gpu % resolve-role) (subvec p 1)))
      [:solid (color-expr->rgba p resolve-role)])
    (map? p) p
    :else [:solid [0.0 0.0 0.0 0.0]]))

(defn paint-value->tui
  "Degrade any Paint value into a representative `[r g b]` 0..255 vector for TUI."
  [p resolve-role]
  (let [gpu (paint-value->gpu p resolve-role)
        rgba (cond
               (and (vector? gpu) (= :solid (first gpu))) (second gpu)
               (and (vector? gpu) (= :linear (first gpu))) (second (first (nth gpu 2 [])))
               (and (vector? gpu) (= :radial (first gpu))) (second (first (nth gpu 2 [])))
               (and (vector? gpu) (= :stack (first gpu)))
               (let [last-layer (peek gpu)]
                 (when (and (vector? last-layer) (= :solid (first last-layer))) (second last-layer)))
               :else nil)]
    (when (and rgba (> (nth rgba 3 0.0) 0.05))
      [(int (+ 0.5 (* 255.0 (nth rgba 0))))
       (int (+ 0.5 (* 255.0 (nth rgba 1))))
       (int (+ 0.5 (* 255.0 (nth rgba 2))))])))

;; ── Shape Helpers ───────────────────────────────────────────────────────────

(defn shape-value->css-clip
  "Compile a Shape spec (`[:chamfer 7]`, `[:polygon pts]`, `[:path cmds]`) into CSS `clip-path`."
  [s]
  (cond
    (nil? s) nil
    (satisfies? Shape s) (shape->css-clip s)
    (string? s) s
    (vector? s)
    (case (first s)
      :chamfer (geom/chamfer-css-clip (second s))
      :polygon (geom/polygon-css-clip (second s))
      :path (str "path('" (geom/path-data (second s)) "')")
      nil)
    :else nil))

(defn shape-value->mesh
  "Compile a Shape spec in `[w h]` bounds into `{:vertices [...] :indices [...]}`."
  [s w h]
  (cond
    (nil? s) nil
    (satisfies? Shape s) (shape->mesh s w h)
    (vector? s)
    (case (first s)
      :chamfer (geom/triangulate (geom/chamfer-polygon w h (second s)))
      :polygon (geom/triangulate (second s))
      :path (let [contours (geom/flatten-path (second s))]
              (when-let [c (first contours)]
                (geom/triangulate (:points c))))
      nil)
    :else nil))

;; ── ImageSource Helpers ─────────────────────────────────────────────────────

(defn image-source->web
  "Extract a Web `<img src>` string from any ImageSource."
  [src]
  (cond
    (nil? src) nil
    (satisfies? ImageSource src) (image->web-src src)
    (string? src) src
    (map? src) (or (:web-src src) (:url src) (:src src) (:path src)
                   (when (string? (:albedo src)) (:albedo src)))
    :else nil))

(defn image-source->gpu
  "Normalize any ImageSource (path, RGBA map, FBO render-target, `ec.gfx` fb,
   Vulkan SSBO, or multi-texture `{:albedo ... :normal ... :emissive ...}`) into a GPU spec."
  [src]
  (cond
    (nil? src) nil
    (satisfies? ImageSource src) (image->gpu-spec src)
    (string? src) {:kind :path :path src}
    (map? src)
    (cond
      (:render-target src) (assoc src :kind :render-target)
      (:fb src) (assoc src :kind :fb)
      (:ssbo src) (assoc src :kind :ssbo)
      (:rgba src) (assoc src :kind :rgba)
      (:albedo src) (assoc src :kind :multi-texture
                           :textures (select-keys src [:albedo :normal :emissive :roughness]))
      (:path src) (assoc src :kind :path)
      :else src)
    :else nil))

(defn image-source->alt
  "Extract an accessible / TUI fallback label for an ImageSource."
  [src]
  (cond
    (nil? src) "[image]"
    (satisfies? ImageSource src) (image->alt src)
    (string? src) (let [parts (str/split src "/")] (str "[" (last parts) "]"))
    (map? src) (or (:alt src) (when (:render-target src) (str "[render:" (name (:render-target src)) "]")) "[image]")
    :else "[image]"))
