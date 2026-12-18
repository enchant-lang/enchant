; ui/design/color.bl — a design system as a value; its colours derived and proved.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; ui.style.color.tone turns a few perceptual numbers into ROLES: a surface ladder, ink
; tiers, lines. This namespace finishes the job for everything that is filled
; or tinted. A PAINT is a tone on a weight:
;
;   tone    :neutral :accent :danger :success :warning :info
;   weight  :solid (filled)  :soft (tinted)  :plain (text on the page)
;
; and `paint` returns its ground, its ink, its line and its hover and pressed
; grounds. No paint is picked. Each is derived from the system's numbers and
; then MOVED, a hundredth of lightness at a time, until its text reads at
; 4.5:1 in rest, hover and pressed — and it reports how far it moved. So
; "does every button pass contrast in every state" is a value (`proofs`), and
; tests/bl/ui/paint_test.bl asserts it.
;
; Derived, but overridable: a system may pin a paint under :paints. A pinned
; paint is not moved; it is measured like every other, so a pin that fails is
; a failing row in `proofs`, never a silent exception.
;
; A SYSTEM is the whole design language as one map: neutral hue and tint, a
; page lightness per mode, a hue and chroma per tone, how a ground answers a
; pointer, a unit, radii, faces, a type scale, motion. `vars` flattens it to
; custom properties; `css` scopes them by mode; `token-theme` projects it onto
; ui.style.tokens's colour names, so sx-based components follow the same system.
;
; BEAM-side: colour maths goes through ui.style.color.tone (float maths on :math).

(ns ui.style.color
  "Perceptual color system, tone/weight paint roles, palettes, and CSS shadow formatting."
  (:require [ui.style.color.tone :as tone]
            [ui.style.protocols :as proto]))

(def tones [:neutral :accent :danger :success :warning :info])

(def gap-order
  "Distance as a relationship, nearest first. Parts of one thing sit :tight;
   siblings in a group are :related; groups stand a :group apart; sections a
   :section. A system gives each a size in units (:gaps), so density is the
   system's to decide and closeness is the view's to state."
  [:tight :related :group :section])
(def weights [:solid :soft :plain])

;; ── grounds: the ladder, the inks and the lines of a mode ───────────

(defn ground
  "The roles of a mode as OKLCH lightness. Dark is ui.style.color.tone's ladder and ink
   (plus the system's :lift); light is derived from the page lightness `b`."
  [sys mode]
  (let [b (get-in sys [:modes mode :base])]
    (if (= mode :dark)
      (let [lift (- b (:base tone/ladder))
            up (fn [m] (reduce (fn [acc kv] (assoc acc (first kv) (+ lift (second kv)))) {} (seq m)))]
        {:surfaces (up tone/ladder)
         :inks {:text (:text tone/ink) :text-2 (:text-2 tone/ink) :text-3 (:text-3 tone/ink)}
         :lines {:subtle (+ lift (:line-subtle tone/ink)) :normal (+ lift (:line tone/ink)) :strong (:line-strong tone/ink)}
         :solid-l (:solid-l tone/accent-defaults) :soft-l (+ lift (:soft-l tone/accent-defaults))
         :text-l (:text-l tone/accent-defaults) :line-l 0.48})
      {:surfaces {:frame (- b 0.024) :base b :sunken (- b 0.034) :inset (- b 0.018)
                  :surface (min 1.0 (+ b 0.014)) :raised (min 1.0 (+ b 0.02)) :overlay 1.0
                  :field (min 1.0 (+ b 0.012)) :hover (- b 0.05) :selected (- b 0.085)}
       :inks {:text 0.2 :text-2 0.36 :text-3 0.5}
       :lines {:subtle (- b 0.07) :normal (- b 0.16) :strong 0.32}
       :solid-l 0.55 :soft-l (- b 0.055) :text-l 0.44 :line-l 0.74})))

(defn- neutral
  "A neutral at lightness `l`: the system's hue, a little of its tint."
  [sys l]
  [l (get-in sys [:neutral :chroma]) (get-in sys [:neutral :hue])])

(defn hex "An [l c h] colour as #rrggbb, chroma reduced into gamut."
  [lch] (tone/oklch->hex (nth lch 0) (nth lch 1) (nth lch 2)))

(defn- lch-lum [lch] (tone/oklch-luminance (nth lch 0) (nth lch 1) (nth lch 2)))

(defn- contrast [a b] (tone/contrast-lum (lch-lum a) (lch-lum b)))

;; ── APCA perceptual contrast (SAPC / WCAG 3 draft) ──────────────────

(defn- apca-soft-clamp [y]
  (let [yf (* 1.0 y)]
    (if (< yf 0.022)
      (+ yf (math/pow (- 0.022 yf) 1.414))
      yf)))

(defn apca-lc-lum
  "Signed APCA perceptual lightness contrast `Lc` in [-108, +106] from WCAG
   relative luminances `y-txt` (text) and `y-bg` (background). Positive = dark
   text on light background; negative = light text on dark background."
  [y-txt y-bg]
  (let [yt (apca-soft-clamp y-txt)
        yb (apca-soft-clamp y-bg)
        delta (- yb yt)]
    (if (< (abs delta) 0.0005)
      0.0
      (let [raw (if (> yb yt)
                  (* (- (math/pow yb 0.56) (math/pow yt 0.57)) 1.14)
                  (* (- (math/pow yb 0.65) (math/pow yt 0.62)) 1.14))]
        (cond
          (< (abs raw) 0.1) 0.0
          (> raw 0.0) (* (- raw 0.027) 100.0)
          :else (* (+ raw 0.027) 100.0))))))

(defn apca-lc
  "Signed APCA perceptual contrast `Lc` between OKLCH `fg-lch` and `bg-lch`."
  [fg-lch bg-lch]
  (apca-lc-lum (lch-lum fg-lch) (lch-lum bg-lch)))

(defn apca-passes?
  "True when `|Lc|` meets APCA perceptual floor (`:body` 60, `:large` 45, `:ui` 30)."
  ([fg-lch bg-lch] (apca-passes? fg-lch bg-lch :body))
  ([fg-lch bg-lch role]
   (let [floor-lc (case role :body 60.0 :large 45.0 :ui 30.0 60.0)]
     (>= (abs (apca-lc fg-lch bg-lch)) floor-lc))))

;; ── states: how a ground answers a pointer ──────────────────────────

(defn- apply-rule
  "A state's rule applied to a ground. `ink-l` is the lightness of what is drawn on it."
  [sys bg ink-l rule]
  (let [op (nth rule 0) x (nth rule 1) l (nth bg 0)]
    (cond (= op :toward-ink) [(if (> ink-l l) (+ l (* x (:step sys))) (- l (* x (:step sys)))) (nth bg 1) (nth bg 2)]
          (= op :lightness)  [(+ l x) (nth bg 1) (nth bg 2)]
          (= op :chroma)     [l (* x (nth bg 1)) (nth bg 2)]
          :else bg)))

(defn- states [sys bg fg]
  {:rest bg
   :hover (apply-rule sys bg (nth fg 0) (get-in sys [:state :hover]))
   :pressed (apply-rule sys bg (nth fg 0) (get-in sys [:state :pressed]))})

(defn- worst [fg sts]
  (let [lfg (lch-lum fg)]
    (min (tone/contrast-lum lfg (lch-lum (:rest sts)))
         (min (tone/contrast-lum lfg (lch-lum (:hover sts)))
              (tone/contrast-lum lfg (lch-lum (:pressed sts)))))))

(def floor "The contrast every paint holds in every state." 4.5)

(defn- settle
  "Move `which` (:bg or :fg) away from the other, a hundredth at a time, until
   the worst state reads at the floor. Returns the pair and how far it moved.
   `which` nil measures without moving (a pinned paint)."
  [sys bg fg which]
  (loop [bg bg fg fg moved 0]
    (let [sts (states sys bg fg) w (worst fg sts)]
      (if (or (nil? which) (>= w floor) (>= moved 45))
        {:bg bg :fg fg :states sts :ratio w :moved moved}
        (let [away (if (> (nth fg 0) (nth bg 0)) 0.01 -0.01)]
          (if (= which :bg)
            (recur [(max 0.0 (min 1.0 (- (nth bg 0) away))) (nth bg 1) (nth bg 2)] fg (inc moved))
            (recur bg [(max 0.0 (min 1.0 (+ (nth fg 0) away))) (nth fg 1) (nth fg 2)] (inc moved))))))))

(defn- derived-g [sys g tn weight]
  (let [base (neutral sys (:base (:surfaces g)))
        strong (neutral sys (:text (:inks g)))
        hover-surface (neutral sys (:hover (:surfaces g)))
        normal-line (neutral sys (:normal (:lines g)))]
    (if (= tn :neutral)
      (cond
        (= weight :solid) (assoc (settle sys strong base :bg) :ln strong :flat false)
        (= weight :soft)  (assoc (settle sys hover-surface strong :fg) :ln normal-line :flat false)
        :else             (assoc (settle sys base strong :fg) :ln normal-line :flat true))
      (let [hc (get (:tones sys) tn) h (:hue hc) c (:chroma hc)
            line [(:line-l g) (* 0.6 c) h]
            text [(:text-l g) (* 0.9 c) h]
            soft [(:soft-l g) (* 0.3 c) h]]
        (cond
          (= weight :solid)
          (let [bg [(:solid-l g) c h]
                dark [0.17 (get-in sys [:neutral :chroma]) (get-in sys [:neutral :hue])]
                light [0.99 0.003 (get-in sys [:neutral :hue])]
                lbg (lch-lum bg)
                fg (if (> (tone/contrast-lum (lch-lum dark) lbg)
                          (tone/contrast-lum (lch-lum light) lbg))
                     dark light)
                r (settle sys bg fg :bg)]
            (assoc r :ln (:bg r) :flat false))
          (= weight :soft) (assoc (settle sys soft text :fg) :ln line :flat false)
          :else (let [r (settle sys soft text :fg)
                      on-base (settle sys base (:fg r) :fg)]
                  {:bg base :fg (:fg on-base)
                   :states {:rest base :hover (:rest (:states r)) :pressed (:hover (:states r))}
                   :ratio (min (:ratio on-base) (contrast (:fg on-base) (:hover (:states r))))
                   :moved (+ (:moved r) (:moved on-base)) :ln line :flat true}))))))

(defn- paint-with-ground [sys mode g tn weight]
  (let [pins (:paints sys)
        pin (or (get-in pins [mode [tn weight]]) (get pins [tn weight]))]
    (if (nil? pin)
      (assoc (derived-g sys g tn weight) :pinned false)
      (let [d (derived-g sys g tn weight)
            r (settle sys (or (:bg pin) (:bg d)) (or (:fg pin) (:fg d)) nil)]
        (assoc r :ln (or (:ln pin) (:ln d)) :flat (:flat d) :pinned true)))))

(defn paint
  "One paint of a system in a mode: {:bg :fg :ln :states {:rest :hover :pressed}
   :ratio :moved :flat :pinned}, colours as [l c h]. A paint pinned in the
   system's :paints ({[tone weight] {:bg lch :fg lch}}, per mode under
   {:dark … :light …} or for both) is measured, not moved."
  [sys mode tn weight]
  (paint-with-ground sys mode (ground sys mode) tn weight))

(defn- round2 [x] (/ (ec.core.numbers/round (* 100 x)) 100.0))

(def paint-slots
  "Precomputed 18-slot [tone weight] matrix settled in a single transducer pass."
  (reduce (fn [acc t]
            (reduce (fn [a w] (conj a [t w])) acc weights))
          []
          tones))

(defn proofs
  "Every paint of a system in a mode with its worst contrast, how far it was
   moved, and whether it holds the floor."
  [sys mode]
  (let [g (ground sys mode)]
    (mapv (fn [tw]
            (let [t (nth tw 0) w (nth tw 1) p (paint-with-ground sys mode g t w)]
              {:tone t :weight w :mode mode :ratio (round2 (:ratio p)) :moved (:moved p)
               :pinned (:pinned p) :ok (>= (:ratio p) floor)
               :bg (hex (:rest (:states p))) :fg (hex (:fg p))}))
          paint-slots)))

(defn failures
  "The paints of a system, in both modes, that do not hold the floor."
  [sys]
  (into [] (filter (fn [p] (not (:ok p)))) (concat (proofs sys :dark) (proofs sys :light))))

;; ── roles as custom properties ──────────────────────────────────────

(defn- paint-vars [sys mode]
  (let [g (ground sys mode)]
    (reduce (fn [acc tw]
              (let [t (nth tw 0) w (nth tw 1) p (paint-with-ground sys mode g t w)
                    k (str "--p-" (name t) "-" (name w))]
                (-> acc
                    (conj [(str k "-bg") (if (:flat p) "transparent" (hex (:rest (:states p))))])
                    (conj [(str k "-fg") (hex (:fg p))])
                    (conj [(str k "-ln") (hex (:ln p))])
                    (conj [(str k "-bg-h") (hex (:hover (:states p)))])
                    (conj [(str k "-bg-p") (hex (:pressed (:states p)))]))))
            []
            paint-slots)))

(defn- type-vars [sys]
  (reduce (fn [acc kv]
            (let [k (name (first kv)) v (second kv)]
              (-> acc
                  (conj [(str "--t-" k) (str (nth v 0) " " (nth v 1) "px/" (nth v 2) " var(--f-" (name (nth v 5)) ")")])
                  (conj [(str "--tr-" k) (nth v 3)])
                  (conj [(str "--tc-" k) (nth v 4)]))))
          []
          (seq (:type sys))))

(defn- role-colors
  "Allow a system to name additional colors or replace derived roles in a
   mode. Both native and web consume the same resolved sRGB values."
  [sys mode ground group]
  (let [base (into {} (map (fn [[k l]] [k (hex (neutral sys l))])) (get ground group))
        overrides (get-in sys [:modes mode group])]
    (reduce (fn [m [k v]]
              (assoc m k
                (cond (and (vector? v) (= 3 (count v)) (every? number? v)) (hex v)
                      (and (string? v) (re-matches #"#[0-9a-fA-F]{6}" v)) v
                      :else (throw (str "Expected an OKLCH triple or #rrggbb for " group " " k)))))
            base (seq overrides))))

(defn shadow-layer->css
  "Compile a structured shadow layer map `{:x :y :blur :spread :color :inset?}` to CSS."
  [layer]
  (if (string? layer)
    layer
    (let [x (or (:x layer) 0)
          y (or (:y layer) 0)
          blur (or (:blur layer) 0)
          spread (:spread layer)
          col (proto/color-expr->css (:color layer))
          inset (when (:inset? layer) " inset")]
      (str x "px " y "px " blur "px"
           (when (some? spread) (str " " spread "px"))
           " " col inset))))

(defn depth->css
  "Compile a structured depth entry (nil, empty vec, vector of layer maps, or legacy string) to CSS."
  [d]
  (cond
    (or (nil? d) (= d :none)) "none"
    (string? d) d
    (vector? d) (if (empty? d) "none" (join "," (map shadow-layer->css d)))
    (map? d) (shadow-layer->css d)
    :else "none"))

(defn ring->css
  "Compile a structured focus ring `{:width :style :color}` (or legacy string) to CSS."
  [r]
  (cond
    (string? r) r
    (map? r) (str (or (:width r) 2) "px " (name (or (:style r) :solid)) " " (proto/color-expr->css (:color r)))
    :else "2px solid var(--i-accent)"))

(defn ring-off->css
  "Compile a structured ring offset (number px or string) to CSS."
  [off]
  (cond
    (number? off) (str off "px")
    (string? off) off
    :else "2px"))

(defn audit-color-pair
  "Measure WCAG contrast ratio for any resolved `[r g b]` or `[r g b a]` foreground/background pair."
  [fg bg]
  (let [to-rgb (fn [c]
                 (cond
                   (string? c) (tone/rgb c)
                   (and (vector? c) (= 4 (count c)))
                   [(int (+ 0.5 (* 255.0 (nth c 0))))
                    (int (+ 0.5 (* 255.0 (nth c 1))))
                    (int (+ 0.5 (* 255.0 (nth c 2))))]
                   (and (vector? c) (= 3 (count c))) c
                   :else [0 0 0]))
        ratio (tone/contrast-lum (tone/rgb-luminance (to-rgb fg))
                                 (tone/rgb-luminance (to-rgb bg)))]
    {:ratio (round2 ratio) :ok (>= ratio floor)}))

(defn vars
  "Every role of a system in a mode, as [custom-property value] pairs."
  [sys mode]
  (let [g (ground sys mode)
        accent (paint sys mode :accent :plain)
        depth (get (:depth sys) mode)
        raw (fn [prefix m] (map (fn [kv] [(str prefix (name (first kv))) (second kv)])
                                (sort-by (fn [kv] (name (first kv))) (seq m))))]
    (vec (concat
           [["color-scheme" (name mode)]
            ["--u" (str (:unit sys) "px")] ["--bw" (if (number? (:line sys)) (str (:line sys) "px") (:line sys))]
            ["--ring" (ring->css (:ring sys))] ["--ring-off" (ring-off->css (or (:ring-off sys) (when (map? (:ring sys)) (:offset (:ring sys)))))]
            ["--m-fast" (get-in sys [:motion :fast])] ["--m-slow" (get-in sys [:motion :slow])]
            ["--m-ease" (get-in sys [:motion :ease])]
            ["--scrim" (if (= mode :light) "rgb(40 44 60 / .32)" "rgb(0 0 0 / .6)")]
            ["--i-accent" (hex (:fg accent))] ["--l-accent" (hex (:ln accent))]]
           (raw "--s-" (role-colors sys mode g :surfaces))
           (raw "--i-" (role-colors sys mode g :inks))
           (raw "--l-" (role-colors sys mode g :lines))
           (map (fn [k] [(str "--g-" (name k)) (str "calc(var(--u)*" (get (:gaps sys) k) ")")]) gap-order)
           (raw "--r-" (:radius sys))
           (raw "--f-" (:faces sys))
           (map (fn [i] [(str "--d-" i) (depth->css (nth depth i))]) (range (count depth)))
           (type-vars sys)
           (paint-vars sys mode)))))

(defn- block [pairs] (join ";" (map (fn [p] (str (nth p 0) ":" (nth p 1))) pairs)))

(def state-surfaces
  "A control can use its own paint for a state, with a system surface when it has no paint."
  {:paint-hover   {:state :hover   :variable "--bg-h" :fallback :hover}
   :paint-pressed {:state :pressed :variable "--bg-p" :fallback :selected}})

(defn surface-css [role]
  (if-let [{:keys [variable fallback]} (get state-surfaces role)]
    (str "var(" variable ",var(--s-" (name fallback) "))")
    (if (= role :none) "transparent" (str "var(--s-" (name role) ")"))))

(def paint-rules
  "A part that says data-paint=TONE-WEIGHT takes that paint as its own."
  (join "\n"
    (mapv (fn [tw]
            (let [t (nth tw 0) w (nth tw 1) k (str "var(--p-" (name t) "-" (name w))]
              (str ":where([data-paint=" (name t) "-" (name w) "]){--bg:" k "-bg);--fg:" k "-fg);--ln:" k
                   "-ln);--bg-h:" k "-bg-h);--bg-p:" k "-bg-p)}")))
          paint-slots)))

(defn mode-css
  "Resolve system mode in the viewer's browser. Explicit subtree modes follow
   the media rule so their colors and the browser's own controls stay in sync."
  [sys root preference]
  (let [light (block (vars sys :light))
        dark (block (vars sys :dark))
        scoped (fn [mode] (let [sel (str "[data-mode=" mode "]")]
                            (if (= root ":scope") (str ":scope" sel "," sel) sel)))]
    (str root "{" (if (= preference :dark) dark light) "}\n"
         (when-not (contains? #{:dark :light} preference)
           (str "@media (prefers-color-scheme:dark){" root "{" dark "}}\n"))
         (scoped "dark") "{" dark "}\n"
         (scoped "light") "{" light "}\n")))

(defn css
  "Page roles, paint and ground for a system, following the viewer by default."
  ([sys] (css sys :system))
  ([sys preference]
   (str (mode-css sys ":root" preference)
        ":where(body,[data-mode]){background:var(--s-base);color:var(--i-text);font:var(--t-body)}\n"
        paint-rules)))

;; ── the same system, as ui.style.tokens's colour names ───────────────────

(defn compile-mode
  "Single-pass transducer compilation of a system in a mode: settles all 18
   paints ONCE and simultaneously emits custom properties (`:vars`), compact
   CSS declaration block (`:css-block`), WCAG proofs (`:proofs`), Loom color
   tokens (`:tokens`), and proof summary (`:summary`)."
  [sys mode]
  (let [g      (ground sys mode)
        depth  (get (:depth sys) mode)
        surf-h (role-colors sys mode g :surfaces)
        ink-h  (role-colors sys mode g :inks)
        line-h (role-colors sys mode g :lines)
        step-fn (fn
                  ([acc] acc)
                  ([acc [t w p]]
                   (let [k      (str "--p-" (name t) "-" (name w))
                         rest-h (hex (:rest (:states p)))
                         fg-h   (hex (:fg p))
                         ln-h   (hex (:ln p))
                         hov-h  (hex (:hover (:states p)))
                         prs-h  (hex (:pressed (:states p)))
                         ok?    (>= (:ratio p) floor)
                         moved  (:moved p)
                         pf     {:tone t :weight w :mode mode :ratio (round2 (:ratio p))
                                 :moved moved :pinned (:pinned p) :ok ok? :bg rest-h :fg fg-h}]
                     {:paints       (assoc (:paints acc) [t w] {:rest rest-h :fg fg-h :ln ln-h})
                      :proofs       (conj (:proofs acc) pf)
                      :paint-vars   (-> (:paint-vars acc)
                                        (conj [(str k "-bg") (if (:flat p) "transparent" rest-h)])
                                        (conj [(str k "-fg") fg-h])
                                        (conj [(str k "-ln") ln-h])
                                        (conj [(str k "-bg-h") hov-h])
                                        (conj [(str k "-bg-p") prs-h]))
                      :min-contrast (min (:min-contrast acc) (:ratio p))
                      :all-ok?      (and (:all-ok? acc) ok?)
                      :settled-cnt  (+ (:settled-cnt acc) (if (> moved 0) 1 0))})))
        settled (transduce
                  (map (fn [tw]
                         (let [t (nth tw 0) w (nth tw 1)]
                           [t w (paint-with-ground sys mode g t w)])))
                  step-fn
                  {:paints {} :proofs [] :paint-vars [] :min-contrast 99.0 :all-ok? true :settled-cnt 0}
                  paint-slots)
        pm      (:paints settled)
        acc-p   (get pm [:accent :plain])
        acc-s   (get pm [:accent :solid])
        named-h (fn [prefix m]
                  (into []
                        (map (fn [kv] [(str prefix (name (first kv))) (second kv)]))
                        (sort-by (fn [kv] (name (first kv))) (seq m))))
        raw-m   (fn [prefix m]
                  (into []
                        (map (fn [kv] [(str prefix (name (first kv))) (second kv)]))
                        (sort-by (fn [kv] (name (first kv))) (seq m))))
        all-vars
        (-> [["color-scheme" (name mode)]
             ["--u" (str (:unit sys) "px")] ["--bw" (if (number? (:line sys)) (str (:line sys) "px") (:line sys))]
             ["--ring" (ring->css (:ring sys))] ["--ring-off" (ring-off->css (or (:ring-off sys) (when (map? (:ring sys)) (:offset (:ring sys)))))]
             ["--m-fast" (get-in sys [:motion :fast])] ["--m-slow" (get-in sys [:motion :slow])]
             ["--m-ease" (get-in sys [:motion :ease])]
             ["--scrim" (if (= mode :light) "rgb(40 44 60 / .32)" "rgb(0 0 0 / .6)")]
             ["--i-accent" (:fg acc-p)] ["--l-accent" (:ln acc-p)]]
            (into (named-h "--s-" surf-h))
            (into (named-h "--i-" ink-h))
            (into (named-h "--l-" line-h))
            (into (map (fn [k] [(str "--g-" (name k)) (str "calc(var(--u)*" (get (:gaps sys) k) ")")])) gap-order)
            (into (raw-m "--r-" (:radius sys)))
            (into (raw-m "--f-" (:faces sys)))
            (into (map (fn [i] [(str "--d-" i) (depth->css (nth depth i))])) (range (count depth)))
            (into (type-vars sys))
            (into (:paint-vars settled)))
        tokens
        {:bg        (:base surf-h)
         :surface   (:surface surf-h)
         :surface-2 (:raised surf-h)
         :surface-3 (:overlay surf-h)
         :border    (:normal line-h)
         :border-2  (:strong line-h)
         :text      (:text ink-h)
         :muted     (:text-2 ink-h)
         :faint     (:text-3 ink-h)
         :accent    (:rest acc-s)
         :accent-fg (:fg acc-s)
         :accent-2  (:fg (get pm [:info :plain]))
         :danger    (:fg (get pm [:danger :plain]))
         :warning   (:fg (get pm [:warning :plain]))
         :success   (:fg (get pm [:success :plain]))}]
    {:vars      all-vars
     :css-block (block all-vars)
     :proofs    (:proofs settled)
     :tokens    tokens
     :summary   {:paints-total  (count (:proofs settled))
                 :all-ok?       (:all-ok? settled)
                 :min-contrast  (round2 (:min-contrast settled))
                 :text-contrast (round2 (tone/contrast (:text tokens) (:bg tokens)))
                 :settled-cnt   (:settled-cnt settled)}}))

(defn token-theme
  "A ui.style.tokens theme (`t/install-theme!`) regenerated from a system's roles,
   so sx-based components sit on the same grounds and the same proved accent."
  [sys mode]
  {:color (:tokens (compile-mode sys mode))})

;; ── UI's own system ───────────────────────────────────────────────

(def sans "system-ui,-apple-system,'Segoe UI',Roboto,sans-serif")
(def mono "ui-monospace,'SF Mono','JetBrains Mono',Menlo,Consolas,monospace")

(def loom
  "UI's default design system. Dark first, on ui.style.color.tone's ladder; light is
   the same numbers on a pale page."
  {:id :loom :mode :dark
   :neutral {:hue 255 :chroma 0.012}
   :modes {:dark {:base 0.205} :light {:base 0.975}}
   :tones {:accent {:hue 262 :chroma 0.17} :danger {:hue 25 :chroma 0.18} :success {:hue 150 :chroma 0.15}
           :warning {:hue 78 :chroma 0.14} :info {:hue 232 :chroma 0.12}}
   :step 0.04 :state {:hover [:toward-ink 1] :pressed [:toward-ink 2]}
   :unit 4 :line "1px"
   :gaps {:tight 1.5 :related 3 :group 6 :section 11}
   :radius {:control "8px" :surface "14px" :pill "9999px" :none "0px"}
   :depth {:dark [[]
                  [{:x 0 :y 1 :blur 0 :color [:rgba 255 255 255 0.05] :inset? true}
                   {:x 0 :y 1 :blur 2 :color [:rgba 0 0 0 0.45]}]
                  [{:x 0 :y 1 :blur 0 :color [:rgba 255 255 255 0.07] :inset? true}
                   {:x 0 :y 10 :blur 28 :spread -6 :color [:rgba 0 0 0 0.6]}]
                  [{:x 0 :y 1 :blur 0 :color [:rgba 255 255 255 0.08] :inset? true}
                   {:x 0 :y 24 :blur 60 :spread -12 :color [:rgba 0 0 0 0.72]}]]
           :light [[]
                   [{:x 0 :y 1 :blur 2 :color [:rgba 20 24 40 0.08]}]
                   [{:x 0 :y 8 :blur 24 :spread -8 :color [:rgba 20 24 40 0.16]}
                    {:x 0 :y 2 :blur 6 :color [:rgba 20 24 40 0.06]}]
                   [{:x 0 :y 24 :blur 64 :spread -16 :color [:rgba 20 24 40 0.24]}
                    {:x 0 :y 4 :blur 14 :color [:rgba 20 24 40 0.08]}]]}
   :faces {:ui sans :data mono}
   ;; role → [weight size-px line-height tracking transform face]
   :type {:display [700 34 1.15 "-0.02em" "none" :ui]
          :title   [650 22 1.25 "-0.012em" "none" :ui]
          :heading [600 17 1.35 "0" "none" :ui]
          :body    [400 15 1.5 "0" "none" :ui]
          :label   [600 13 1.3 "0" "none" :ui]
          :small   [400 13 1.45 "0" "none" :ui]
          :data    [400 13 1.5 "0" "none" :data]}
   :motion {:fast "120ms" :slow "240ms" :ease "cubic-bezier(.2,.8,.2,1)"}
   :ring {:width 2 :style :solid :color [:ink :accent] :offset 2} :ring-off "2px"})

;; ── Mobile & GPU Shader projection (ec-phone / ecwm / MobGpuView) ───

(defn- paint-hex-nibble [c]
  (let [i (index-of "0123456789abcdef" (lower-case c))]
    (if (nil? i) 0 i)))

(defn hex->rgba-f32
  "Convert \"#RRGGBB\" or \"#AARRGGBB\" to `[r g b a]` floats in 0.0..1.0
   for std140 GPU shader uniform blocks (`MobGpuView` / `ecwm`)."
  [s]
  (let [h (if (starts-with? (str s) "#") (subs (str s) 1) (str s))
        b (fn [i] (/ (+ (* 16 (paint-hex-nibble (subs h i (+ i 1))))
                        (paint-hex-nibble (subs h (+ i 1) (+ i 2))))
                     255.0))]
    (cond
      (= 6 (count h)) [(b 0) (b 2) (b 4) 1.0]
      (= 8 (count h)) [(b 2) (b 4) (b 6) (b 0)]
      :else [0.05 0.07 0.12 1.0])))

(def mobile-palettes
  "Curated high-craft mobile palettes (Luminous Tactile Modernism: CARI.institute
   Frutiger Aero, Braun Industrial, Neo-Tokyo Editorial, Wabi-Sabi Paper)."
  {:night {:id        :night
           :name      "Night"
           :label     "Obsidian Aurora"
           :mode      :dark
           :bg        "#040711"
           :surface   "#73101829"
           :surface-2 "#A6162238"
           :sheet     "#DE060B17"
           :pill      "#8C111C30"
           :badge     "#2638BDF8"
           :border    "#24FFFFFF"
           :border-hi "#587DD3FC"
           :ink       "#F8FAFC"
           :ink-2     "#B6C4D8"
           :ink-3     "#6D7F99"
           :accent    "#38BDF8"
           :accent-2  "#A78BFA"
           :ok        "#34D399"
           :warn      "#FBBF24"
           :danger    "#FB7185"
           :aurora-0  "#040711"
           :aurora-1  "#0E244D"
           :aurora-2  "#2B1554"
           :warmth    0.05
           :grain     0.024}
   :aero  {:id        :aero
           :name      "Aero"
           :label     "Frutiger Glass"
           :mode      :dark
           :bg        "#030E17"
           :surface   "#73092334"
           :surface-2 "#A60E3249"
           :sheet     "#DC041320"
           :pill      "#8C0B2B40"
           :badge     "#2922D3EE"
           :border    "#2AFFFFFF"
           :border-hi "#6622D3EE"
           :ink       "#F0FDFA"
           :ink-2     "#B5E2F2"
           :ink-3     "#6CA8BF"
           :accent    "#22D3EE"
           :accent-2  "#34D399"
           :ok        "#34D399"
           :warn      "#FDE047"
           :danger    "#FB7185"
           :aurora-0  "#030E17"
           :aurora-1  "#083652"
           :aurora-2  "#0D5966"
           :warmth    0.58
           :grain     0.022}
   :dusk  {:id        :dusk
           :name      "Dusk"
           :label     "Ember Horizon"
           :mode      :dark
           :bg        "#0C0712"
           :surface   "#731F1429"
           :surface-2 "#A62D1C3B"
           :sheet     "#DE0F0918"
           :pill      "#8C261833"
           :badge     "#29F59E0B"
           :border    "#24FFFFFF"
           :border-hi "#66FBBF24"
           :ink       "#FCF8F3"
           :ink-2     "#DECFC0"
           :ink-3     "#9A8577"
           :accent    "#F59E0B"
           :accent-2  "#F472B6"
           :ok        "#34D399"
           :warn      "#FBBF24"
           :danger    "#FB7185"
           :aurora-0  "#0C0712"
           :aurora-1  "#331638"
           :aurora-2  "#54211E"
           :warmth    0.32
           :grain     0.026}
   :mist  {:id        :mist
           :name      "Mist"
           :label     "Zenith Paper"
           :mode      :light
           :bg        "#F5F0E8"
           :surface   "#C4FFFDF9"
           :surface-2 "#E6FBF8F2"
           :sheet     "#E8F6F1E9"
           :pill      "#D6FFFFFF"
           :badge     "#1F2563EB"
           :border    "#1C1A2438"
           :border-hi "#552563EB"
           :ink       "#11151E"
           :ink-2     "#4A5568"
           :ink-3     "#7B8596"
           :accent    "#2563EB"
           :accent-2  "#7C3AED"
           :ok        "#059669"
           :warn      "#D97706"
           :danger    "#DC2626"
           :aurora-0  "#F5F0E8"
           :aurora-1  "#D8E5F8"
           :aurora-2  "#EAE0F6"
           :warmth    0.15
           :grain     0.018}})

(defn mobile-palette
  "Resolve a mobile palette by keyword (:night, :dusk, :mist)."
  [id]
  (get mobile-palettes (or id :night) (:night mobile-palettes)))

(defn shader-uniforms
  "Pack a mobile palette into std140 float4 uniform rows for `MobGpuView`
   (`layout(std140) uniform Uniforms { vec4 c0; vec4 c1; vec4 c2; vec4 accent; vec4 params; };`)."
  ([pal] (shader-uniforms pal 0.0))
  ([pal energy]
   [(hex->rgba-f32 (:aurora-0 pal))
    (hex->rgba-f32 (:aurora-1 pal))
    (hex->rgba-f32 (:aurora-2 pal))
    (hex->rgba-f32 (:accent pal))
    [(double (or (:warmth pal) 0.1))
     (double (or (:grain pal) 0.03))
     (double (or energy 0.0))
     (if (= (:mode pal) :light) 1.0 0.0)]]))
