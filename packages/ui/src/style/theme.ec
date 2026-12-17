;; Target encodings of the roles published by Loom.
;; Compiles forward from structured design-system data (zero CSS regex parsing).
(ns ^:native ui.style.theme
  (:require [clojure.string :as str]
            [ui.style :as look]
            [ui.style.color :as paint]
            [ui.style.font :as font]
            [ui.style.protocols :as proto]
            [ui.components :as parts]
            [ui.style.systems :as systems]))

(defn- rgb [hex]
  (when (and (string? hex) (str/starts-with? hex "#"))
    (mapv (fn [channel] (int (+ 0.5 (* channel 255))))
          (take 3 (paint/hex->rgba-f32 hex)))))

(defn scale-px [v sc]
  (if (zero? v) 0 (* (if (neg? v) -1 1) (max 1 (int (+ 0.5 (* (abs v) sc)))))))

(defn- rgba-f->rgb-alpha [[r g b a]]
  [[(int (+ 0.5 (* 255.0 (double r))))
    (int (+ 0.5 (* 255.0 (double g))))
    (int (+ 0.5 (* 255.0 (double b))))]
   (double (or a 1.0))])

(defn resolve-role-color
  "Resolve a Loom role (`:accent`, `[:surface :sunken]`, `[:ink :text]`, `[:line :strong]`,
   `[:paint :accent :soft :bg]`) against a native `theme` map into `[r g b]`."
  [theme ref]
  (cond
    (keyword? ref) (or (get-in theme [:inks ref]) (get-in theme [:surfaces ref]) (get-in theme [:lines ref]))
    (vector? ref)
    (case (first ref)
      :surface (get-in theme [:surfaces (second ref)])
      :ink     (get-in theme [:inks (second ref)])
      :line    (get-in theme [:lines (second ref)])
      :paint   (let [[_ t w slot] ref
                     p (get-in theme [:paints t w])]
                 (case (or slot :bg)
                   :bg (:bg p)
                   :fg (:fg p)
                   :ln (:border p)
                   :bg-h (:hover p)
                   :bg-p (:pressed p)
                   (:bg p)))
      nil)
    :else nil))

(defn resolve-color-rgba
  "Resolve any symbolic color expression (role, `[:mix ...]`, `[:alpha ...]`, `[:oklch ...]`,
   `[:rgba ...]`, or `#hex`) against `theme` into `[r g b a]` floats in `0.0..1.0`."
  [theme expr]
  (proto/color-expr->rgba expr #(resolve-role-color theme %)))

(defn resolve-color-rgb
  "Resolve any symbolic color expression against `theme` into `[r g b]` ints in `0..255` (or nil if transparent)."
  [theme expr]
  (when (and (some? expr) (not= expr :none) (not= expr :transparent))
    (let [[r g b a] (resolve-color-rgba theme expr)]
      (when (> a 0.001)
        [(int (+ 0.5 (* 255.0 r)))
         (int (+ 0.5 (* 255.0 g)))
         (int (+ 0.5 (* 255.0 b)))]))))

(defn- resolve-shadow-layer [theme layer]
  (when (map? layer)
    {:x (double (or (:x layer) 0))
     :y (double (or (:y layer) 0))
     :blur (double (or (:blur layer) 0))
     :spread (double (or (:spread layer) 0))
     :color (rgba-f->rgb-alpha (resolve-color-rgba theme (:color layer)))
     :inset? (boolean (:inset? layer))}))

(defn- resolve-depth [theme entry]
  (cond
    (vector? entry) (vec (keep #(resolve-shadow-layer theme %) entry))
    (map? entry) [(resolve-shadow-layer theme entry)]
    :else []))

(defn- resolve-ring [theme sys]
  (let [r (:ring sys)]
    (if (map? r)
      {:dashed? (= :dashed (:style r))
       :dotted? (= :dotted (:style r))
       :width (double (or (:width r) 2))
       :offset (double (or (:offset r) 2))
       :color (rgba-f->rgb-alpha (resolve-color-rgba theme (:color r)))}
      {:dashed? (str/includes? (str r) "dashed")
       :dotted? (str/includes? (str r) "dotted")
       :width 2.0
       :offset 2.0
       :color [(get-in theme [:inks :accent]) 1.0]})))

(defn font-specs
  "Resolve a design system's type roles into `[face-key size-px line-h-px]` tuples
   using `ui.style.font` (supporting serif/sans/mono/italic/bold + custom faces)."
  [id]
  (let [sys (systems/by-id id)
        faces (:faces sys)
        roles (into {}
                (for [[role [weight size line-height _ _ face-role]] (:type sys)]
                  (let [{:keys [weight italic?]} (font/parse-weight-style weight)
                        stack (get faces face-role (name (or face-role :ui)))
                        resolved (font/resolve-face {:family stack :weight weight :italic? italic?})]
                    [role [(:kind resolved) (int (+ 0.5 size)) (int (+ 0.5 (* size line-height)))]])))]
    (assoc roles :mono (:data roles) :mono-label (:data roles))))

(defn type-meta
  "Return rich typography metadata (`:tracking`, `:transform`, `:weight`, `:italic?`, `:face`)
   for `role` in design system `id`."
  [id role]
  (let [sys (systems/by-id id)
        spec (get-in sys [:type (or role :body)] (get-in sys [:type :body]))]
    (when spec
      (let [[w sz lh tracking tc face-role] spec
            {:keys [weight bold? italic?]} (font/parse-weight-style w)]
        {:weight weight :bold? bold? :italic? italic? :size sz :line-height lh
         :tracking tracking :transform (keyword (or tc "none")) :face face-role}))))

(defn- native-theme [sys]
  (let [mode (:mode sys)
        vars (into {} (paint/vars sys mode))
        color (fn [prefix k] (rgb (get vars (str prefix (name k)))))
        roles (fn [prefix]
                (into {} (keep (fn [[k v]]
                                 (when (str/starts-with? k prefix)
                                   [(keyword (subs k (count prefix))) (rgb v)]))) vars))
        surfaces (roles "--s-")
        inks (roles "--i-")
        lines (roles "--l-")
        paints (into {} (for [t paint/tones]
                          [t (into {} (for [w paint/weights]
                                        (let [k (str "--p-" (name t) "-" (name w) "-")]
                                          [w {:fg (color k :fg) :bg (color k :bg) :border (color k :ln)
                                              :hover (color k :bg-h) :pressed (color k :bg-p)}])))]))
        radii (into {} (for [[k px] (:radius sys)]
                         [k (if (number? px) px (parse-long (str/replace px "px" "")))]))
        base {:id (:id sys) :system sys :mode mode :name (:name sys)
              :surfaces (merge {:card (:surface surfaces) :subtle (:inset surfaces)} surfaces)
              :inks (merge {:muted (:text-3 inks)}
                           (into {} (map (fn [t] [t (get-in paints [t :plain :fg])])) paint/tones) inks)
              :lines (merge {:focus (:accent lines)} lines)
              :radius (assoc radii :editorial (:surface radii) :round (:pill radii))
              :paints paints
              :bold-types (set (for [[role [weight]] (:type sys) :when (:bold? (font/parse-weight-style weight))] role))
              :scrim (if (= mode :light) [[40 44 60] 0.32] [[0 0 0] 0.6])}]
    (assoc base
           :ring (resolve-ring base sys)
           :shadows (mapv #(resolve-depth base %) (get-in sys [:depth mode])))))

;; A palette is independent of a frame. Reloading this namespace clears it.
(def palettes (atom {}))
(defn get-theme
  ([id] (get-theme id nil))
  ([id mode]
   (let [sys (cond-> (systems/by-id id) (contains? #{:dark :light} mode) (assoc :mode mode))
         k [sys parts/editor-roles]]
     (or (get @palettes k)
         (let [base (native-theme sys)
               editor (into {} (map (fn [[mark path]] [mark (get-in base path)])) parts/editor-roles)
               theme (assoc base :editor editor)]
           (swap! palettes assoc k theme) theme)))))

;; ── Code: syntax roles and selection fills, from the Loom tokens ──────────

(defn mix
  "`a` moved toward `b` by `t` (0..1)."
  [a b t]
  (when (and a b)
    (mapv (fn [x y] (int (+ x (* t (- y x))))) a b)))

(def ^:private code-inks
  {:symbol [:inks :text] :plain [:inks :text] :head [:inks :accent] :special [:inks :danger]
   :keyword [:inks :info] :string [:inks :success] :regex [:inks :success] :char [:inks :success]
   :number [:inks :warning] :literal [:inks :warning] :comment [:inks :text-3] :delim [:inks :text-3]
   :prefix [:inks :accent] :error [:inks :danger] :gutter [:inks :text-3] :gutter-cur [:inks :accent]
   :dim [:inks :text-3] :caret [:surfaces :base] :strong [:inks :text]
   :changed [:inks :warning] :added [:inks :success]
   :org-stars [:inks :text-3] :org-h1 [:inks :accent] :org-h2 [:inks :info] :org-h3 [:inks :success]
   :org-h4 [:inks :text] :org-todo [:inks :danger] :org-done [:inks :success] :org-done-title [:inks :text-3]
   :org-priority [:inks :warning] :org-tags [:inks :text-3] :org-meta [:inks :text-3]
   :org-keyword-value [:inks :text-2] :org-property [:inks :info] :org-block [:inks :success]
   :org-table [:inks :info] :org-bullet [:inks :accent] :link [:inks :info] :timestamp [:inks :warning]
   :checkbox [:inks :warning] :code [:inks :success] :bold [:inks :text]})

(defn code-ink
  "The text color for a code role."
  [theme role]
  (if (vector? role) role (get-in theme (get code-inks role [:inks :text]))))

(defn code-fill
  "The background for a code fill role, or nil for none."
  [theme role]
  (let [base (get-in theme [:surfaces :base]) in (fn [k t] (mix base (get-in theme [:inks k]) t))]
    (case role
      nil nil
      :sel (in :accent 0.30)
      :sel-strong (in :accent 0.42)
      :parent (in :accent 0.07)
      :hover (in :accent 0.14)
      :extra (in :info 0.26)
      :flash (in :success 0.24)
      :match (in :warning 0.22)
      :error (in :danger 0.22)
      :caret (get-in theme [:inks :accent])
      :line (get-in theme [:surfaces :inset])
      :past (in :warning 0.08)
      (if (vector? role) role nil))))

(defn rgb->argb
  "Pack `[r g b]` + alpha (0..255) into a 32-bit 0xAARRGGBB integer."
  ([rgb] (rgb->argb rgb 255))
  ([rgb a]
   (if (nil? rgb)
     0
     (let [r (nth rgb 0)
           g (nth rgb 1)
           b (nth rgb 2)]
       (+ (* (int a) 16777216)
          (* (int r) 65536)
          (* (int g) 256)
          (int b))))))

(defn rgba->argb [[rgb opacity]]
  (rgb->argb rgb (int (+ 0.5 (* 255 (or opacity 1))))))

(def ^:private hex-digits "0123456789abcdef")

(defn- byte->hex [n]
  (let [v (max 0 (min 255 (int n)))]
    (str (subs hex-digits (quot v 16) (+ 1 (quot v 16)))
         (subs hex-digits (rem v 16) (+ 1 (rem v 16))))))

(defn rgb->hex [rgb]
  (if (nil? rgb)
    "transparent"
    (str "#" (byte->hex (nth rgb 0)) (byte->hex (nth rgb 1)) (byte->hex (nth rgb 2)))))

(defn rgb->ansi-fg [rgb]
  (if (nil? rgb)
    ""
    (str "38;2;" (nth rgb 0) ";" (nth rgb 1) ";" (nth rgb 2))))

(defn rgb->ansi-bg [rgb]
  (if (nil? rgb)
    ""
    (str "48;2;" (nth rgb 0) ";" (nth rgb 1) ";" (nth rgb 2))))

(defn resolve-paint
  "Resolve `[tone weight]` or `:tone` against `theme` -> `{:bg rgb :fg rgb :border rgb}`."
  [theme tone weight]
  (let [t (or tone :neutral)
        w (if (= weight :outline) :plain (or weight :soft))]
    (or (get-in theme [:paints t w])
        (get-in theme [:paints :neutral :soft]))))

(defn- resolve-line-spec [theme p line legacy? focused?]
  (cond
    (and legacy? focused?) {:color (get-in theme [:lines :focus]) :w 1 :style :solid}
    (= line :none) nil
    (= line :paint) {:color (:border p) :w 1 :style :solid}
    (map? line) {:color (cond
                          (= :paint (:color line)) (:border p)
                          (= :current (:color line)) (:fg p)
                          (keyword? (:color line)) (get-in theme [:lines (:color line)])
                          :else (resolve-color-rgb theme (:color line)))
                 :w (or (:w line) 1)
                 :style (or (:style line) :solid)}
    (or (vector? line) (string? line))
    {:color (resolve-color-rgb theme line) :w 1 :style :solid}
    (keyword? line) {:color (get-in theme [:lines line]) :w 1 :style :solid}
    :else nil))

(defn resolve-node-colors
  "Compute resolved colors, opacity, paint layers, borders, typography, clip, and transforms
   from Surface IR + optional Loom `:paint`/`:data-paint` + interactive flags."
  [theme ir focused? hovered?]
  (let [legacy? (nil? (:loom ir))
        surface (:surface ir)
        tone (:tone ir)
        paint (:paint ir)
        p (cond
            (vector? paint) (resolve-paint theme (first paint) (second paint))
            (and legacy? tone (or (:weight ir) (:pill ir) (= :pill (:radius ir))
                                  (contains? #{:card :subtle} surface)))
            (resolve-paint theme tone (:weight ir)))
        role (if (and legacy? hovered? (:clickable? ir) (not= surface :field))
               :paint-hover surface)
        state (get paint/state-surfaces role)
        bg (cond
             state (or (get p (:state state)) (get-in theme [:surfaces (:fallback state)]))
             (= :none role) nil
             (keyword? role) (get-in theme [:surfaces role])
             (some? role) (resolve-color-rgb theme role)
             :else (:bg p))
        ink (:ink ir)
        fg (or (cond
                 (and (vector? ink) (= 2 (count ink)) (keyword? (first ink)) (keyword? (second ink))
                      (not (contains? #{:surface :ink :line :paint :mix :alpha :oklch :rgba :rgb :shift} (first ink))))
                 (:fg (resolve-paint theme (first ink) (second ink)))
                 (keyword? ink) (get-in theme [:inks ink])
                 (some? ink) (resolve-color-rgb theme ink)
                 :else nil)
               (:fg p) (get-in theme [:inks tone])
               (get-in theme [:inks :text]))
        line (or (:border ir) (:line ir))
        b-spec (or (resolve-line-spec theme p line legacy? focused?)
                   (when (and legacy? (contains? #{:card :raised :subtle :field :surface :selected} surface))
                     {:color (get-in theme [:lines :subtle]) :w 1 :style :solid}))
        border (:color b-spec)
        bw-raw (or (:border-w ir) (when b-spec (:w b-spec)) (if border 1 0))
        b-style (or (:border-style ir) (:style b-spec) :solid)
        radius (or (:radius ir) (when legacy? (get {:card :surface :field :control} surface)))
        ty (or (:type ir) :body)
        tmeta (type-meta (:system theme) ty)
        opacity (cond
                  (number? (:opacity ir)) (max 0.0 (min 1.0 (double (:opacity ir))))
                  (:fade ir) 0.45
                  :else 1.0)
        paint-spec (or (:paint-layers ir) (:gradient ir))
        gpu-paint (when paint-spec
                    (proto/paint-value->gpu paint-spec #(resolve-role-color theme %)))
        bold? (or (contains? (:bold-types theme) ty)
                  (and (:font-weight ir) (:bold? (font/parse-weight-style (:font-weight ir)))))]
    {:bg bg :fg fg :border border :border-w bw-raw :border-style b-style
     :opacity opacity
     :paint-layers gpu-paint
     :clip-path (:clip-path ir)
     :transform (:transform ir)
     :radius (if (number? radius) radius (get-in theme [:radius radius] 0))
     :bold? (boolean bold?)
     :italic? (or (= :italic (:font-style ir)) (boolean (:italic? tmeta)))
     :dim? (or (boolean (:fade ir)) (< opacity 0.6))
     :type ty
     :letter-spacing (or (:letter-spacing ir) (:tracking tmeta))
     :text-transform (or (:text-transform ir) (:transform tmeta) :none)
     :text-decoration (:text-decoration ir)
     :before (:before ir)
     :after (:after ir)
     :inset-rule (:inset-rule ir)
     :glow (:glow ir)}))

(def sheet-cache (atom nil))
(defn theme->web-css
  ([theme-id] (theme->web-css theme-id :system))
  ([theme-id preference]
   (let [sys (systems/by-id theme-id)
         key [sys preference (look/revision)]
         cached @sheet-cache]
     (if (= key (:key cached)) (:css cached)
       (let [css (look/sheet sys (:skin sys) preference)]
         (reset! sheet-cache {:key key :css css})
         css)))))
