;; Target encodings of the roles published by Loom.
(ns ^:native ui.style.theme
  (:require [clojure.string :as str]
            [ui.style :as look]
            [ui.style.color :as paint]
            [ui.components :as parts]
            [ui.style.systems :as systems]))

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

(defn- bold-weight? [weight]
  (>= (if (number? weight) weight (or (last (numbers (str weight))) 400)) 600))

(defn font-specs [id]
  (let [sys (systems/by-id id)
        roles (into {} (for [[role [weight size line-height _ _ face]] (:type sys)]
                         (let [bold? (bold-weight? weight)
                               family (if (= face :data) "mono" "sans")]
                           [role [(str family (when bold? "-bold")) (int (+ 0.5 size))
                                  (int (+ 0.5 (* size line-height)))]])))]
    (assoc roles :mono (:data roles) :mono-label (:data roles))))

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
                         [k (parse-long (str/replace px "px" ""))]))]
    {:id (:id sys) :system sys :mode mode :name (:name sys)
     :surfaces (merge {:card (:surface surfaces) :subtle (:inset surfaces)} surfaces)
     :inks (merge {:muted (:text-3 inks)}
                  (into {} (map (fn [t] [t (get-in paints [t :plain :fg])])) paint/tones) inks)
     :lines (merge {:focus (:accent lines)} lines)
     :radius (assoc radii :editorial (:surface radii) :round (:pill radii))
     :paints paints
     :bold-types (set (for [[role [weight]] (:type sys) :when (bold-weight? weight)] role))
     :scrim (color-token (get vars "--scrim") vars)
     :ring {:dashed? (str/includes? (str (:ring sys)) "dashed") :width (first (numbers (str (:ring sys)))) :offset (or (first (numbers (str (:ring-off sys)))) 0)
            :color (color-token (str (:ring sys)) vars)}
     :shadows (mapv #(shadow-layers % vars) (get-in sys [:depth mode]))}))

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
   ;; gutter marks: a line changed since the save, added, or holding an error
   :changed [:inks :warning] :added [:inks :success]
   ;; Org documents (dev.source.org)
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

(defn resolve-node-colors
  "Compute `{:bg rgb :fg rgb :border rgb :border-w n :radius n :bold? bool :dim? bool}`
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
             role (get-in theme [:surfaces role])
             :else (:bg p))
        ink (:ink ir)
        fg (or (if (vector? ink) (:fg (resolve-paint theme (first ink) (second ink)))
                 (get-in theme [:inks ink]))
               (:fg p) (get-in theme [:inks tone])
               (get-in theme [:inks :text]))
        line (or (:border ir) (:line ir))
        border (cond
                 (and legacy? focused?) (get-in theme [:lines :focus])
                 (= line :none) nil
                 (= line :paint) (:border p)
                 line (get-in theme [:lines line])
                 (and legacy? (contains? #{:card :raised :subtle :field :surface :selected} surface))
                 (get-in theme [:lines :subtle]))
        radius (or (:radius ir) (when legacy? (get {:card :surface :field :control} surface)))
        ty (or (:type ir) :body)]
    {:bg bg :fg fg :border border :border-w (if border 1 0)
     :radius (if (number? radius) radius (get-in theme [:radius radius] 0))
     :bold? (contains? (:bold-types theme) ty) :dim? (boolean (:fade ir)) :type ty}))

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
