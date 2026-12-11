;; Target encodings of the roles published by Loom.
(ns ^:native ec.ui.theme
  (:require [clojure.string :as str]
            [loom.look :as look]
            [loom.paint :as paint]
            [loom.parts :as parts]
            [loom.systems :as systems]))

(defn- rgb [hex]
  (when (and (string? hex) (str/starts-with? hex "#"))
    (mapv (fn [channel] (int (+ 0.5 (* channel 255))))
          (take 3 (paint/hex->rgba-f32 hex)))))

(defn scale-px [v sc]
  (if (zero? v) 0 (* (if (neg? v) -1 1) (max 1 (int (+ 0.5 (* (abs v) sc)))))))

(defn- numbers [s]
  (mapv ec.str/parse-float (re-seq #"-?[0-9]*[.]?[0-9]+" s)))

(defn- color-token [css vars]
  (if-let [[_ var-name] (re-find #"var[(]([^)]*)[)]" css)]
    [(rgb (get vars var-name))
     (if-let [[_ pct] (re-find #"([0-9.]+)%" css)] (/ (ec.str/parse-float pct) 100) 1)]
    (when-let [[_ space args] (re-find #"(rgb|oklch)[(]([^)]*)[)]" css)]
      (let [[a b c opacity] (numbers args)]
        [(if (= space "rgb") [a b c] (rgb (paint/hex [a b c]))) (or opacity 1)]))))

(defn- shadow-layers [css vars]
  (vec (keep (fn [layer]
               (when-let [[_ lengths color] (re-find #"^(.+?) +((?:rgb|oklch|var)[(].*)" (str/trim (str/replace layer "inset" "")))]
                 (let [[x y blur spread] (numbers lengths)]
                   {:x x :y y :blur (or blur 0) :spread (or spread 0) :color (color-token color vars)
                    :inset? (str/includes? layer "inset")})))
             (str/split css ","))))

(defn font-specs [id]
  (let [sys (systems/by-id id)
        roles (into {} (for [[role [weight size line-height _ _ face]] (:type sys)]
                         (let [bold? (and (number? weight) (>= weight 600))
                               family (if (= face :data) "mono" "sans")]
                           [role [(str family (when bold? "-bold")) (int (+ 0.5 size))
                                  (int (+ 0.5 (* size line-height)))]])))]
    (assoc roles :mono (:data roles) :mono-label (:data roles))))

(defn- native-theme [sys]
  (let [mode (:mode sys)
        vars (into {} (paint/vars sys mode))
        color (fn [prefix k] (rgb (get vars (str prefix (name k)))))
        roles (fn [prefix ks] (into {} (map (fn [k] [k (color prefix k)]) ks)))
        surfaces (roles "--s-" (keys (:surfaces (paint/ground sys mode))))
        inks (roles "--i-" [:text :text-2 :text-3 :accent])
        lines (roles "--l-" [:subtle :normal :strong :accent])
        paints (into {} (for [t paint/tones]
                          [t (into {} (for [w paint/weights]
                                        (let [k (str "--p-" (name t) "-" (name w) "-")]
                                          [w {:fg (color k :fg) :bg (color k :bg) :border (color k :ln)
                                              :hover (color k :bg-h)}])))]))
        radii (into {} (for [[k px] (:radius sys)]
                         [k (parse-long (str/replace px "px" ""))]))]
    {:id (:id sys) :mode mode :name (:name sys)
     :surfaces (assoc surfaces :card (:surface surfaces) :subtle (:inset surfaces))
     :inks (merge inks {:muted (:text-3 inks)}
                  (into {} (for [t paint/tones] [t (get-in paints [t :plain :fg])])))
     :lines (assoc lines :focus (:accent lines))
     :radius (assoc radii :editorial (:surface radii) :round (:pill radii))
     :paints paints
     :scrim (color-token (get vars "--scrim") vars)
     :ring {:dashed? (str/includes? (str (:ring sys)) "dashed") :width (first (numbers (str (:ring sys)))) :offset (or (first (numbers (str (:ring-off sys)))) 0)
            :color (color-token (str (:ring sys)) vars)}
     :shadows (mapv #(shadow-layers % vars) (get-in sys [:depth mode]))}))

;; A palette is independent of a frame. Reloading this namespace clears it.
(def palettes (atom {}))
(defn get-theme [id]
  (let [sys (systems/by-id id) k [sys parts/editor-roles]]
    (or (get @palettes k)
        (let [base (native-theme sys)
              editor (into {} (for [[mark path] parts/editor-roles] [mark (get-in base path)]))
              theme (assoc base :editor editor)]
          (swap! palettes assoc k theme) theme))))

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

(defn resolve-node-colors
  "Compute `{:bg rgb :fg rgb :border rgb :border-w n :radius n :bold? bool :dim? bool}`
   from Surface IR + optional Loom `:paint`/`:data-paint` + interactive flags."
  [theme ir focused? hovered?]
  (let [surf    (:surface ir)
        paint   (:paint ir)
        tone    (:tone ir)
        weight  (or (:weight ir) (if (and tone (or (:pill ir) (= (:radius ir) :pill))) :soft nil))
        p-spec  (cond
                  (vector? paint) (resolve-paint theme (first paint) (second paint))
                  (and tone (or weight (= surf :card) (= surf :subtle) (= (:radius ir) :pill)))
                  (resolve-paint theme tone (or weight :soft))
                  :else nil)
        base-bg (cond
                  (and p-spec (:bg p-spec)) (:bg p-spec)
                  surf (get-in theme [:surfaces surf])
                  :else nil)
        bg      (cond
                  ;; Only clickable controls (buttons, tabs, checkboxes, etc.) change bg on hover;
                  ;; text fields (`:surface :field`) & static panels keep a steady background!
                  (and hovered?
                       (:clickable? ir)
                       (not= surf :field))
                  (or (get-in theme [:surfaces (:hover-surface ir)]) (:hover p-spec) (get-in theme [:surfaces :hover] base-bg))
                  :else base-bg)
        ink-k   (:ink ir)
        fg      (cond
                  (and hovered? (nil? base-bg) (= (second (or paint [])) :plain))
                  (get-in theme [:inks :text])
                  (and p-spec (:fg p-spec)) (:fg p-spec)
                  ink-k (or (get-in theme [:inks ink-k]) (get-in theme [:inks :text]))
                  tone  (or (get-in theme [:inks tone]) (get-in theme [:inks :text]))
                  :else (get-in theme [:inks :text]))
        line-k  (or (:border ir) (:line ir))
        border  (cond
                  focused? (get-in theme [:lines :focus])
                  (= line-k :none) nil
                  (and p-spec (:border p-spec)) (:border p-spec)
                  line-k (or (get-in theme [:lines line-k]) (get-in theme [:lines :subtle]))
                  (contains? #{:card :raised :subtle :field :surface :selected} surf)
                  (get-in theme [:lines :subtle])
                  :else nil)
        border-w (cond
                   focused? 1
                   border 1
                   :else 0)
        rad-k   (:radius ir)
        radius  (cond
                  (number? rad-k) rad-k
                  (keyword? rad-k) (get-in theme [:radius rad-k] 0)
                  (= surf :card) (get-in theme [:radius :surface] 8)
                  (= surf :field) (get-in theme [:radius :control] 6)
                  :else 0)
        ty      (:type ir)
        bold?   (boolean (contains? #{:display :title :heading :mono-label :label} ty))
        dim?    (boolean (contains? #{:muted :text-3 :text-2} ink-k))]
    {:bg bg :fg fg :border border :border-w border-w
     :radius radius :bold? bold? :dim? dim? :type (or ty :body)}))

(def sheet-cache (atom nil))
(defn theme->web-css [theme-id]
  (let [sys (systems/by-id theme-id)
        key [sys (look/revision)]
        cached @sheet-cache]
    (if (= key (:key cached)) (:css cached)
      (let [css (look/sheet sys (:skin sys))]
        (reset! sheet-cache {:key key :css css})
        css))))
