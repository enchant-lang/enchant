; ui/design/styles.bl — looks: how a kind of part appears, as data the program reads.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; A part has a KIND (:button, :option, :panel). Kinds form a hierarchy: a
; button is a pressable. A LOOK is written once per kind and says how that
; kind appears, as a map from ASPECT to value:
;
;   (deflook :option "One of many, inside a list."
;     :is :pressable :role "option"
;     {:flow :row :gap 2 :pad [2 3] :radius :control :ink :text-2
;      [:on :cursor]           {:surface :hover}
;      [:on :selected]         {:ink :text}
;      [:on :selected :cursor] {:surface :selected}
;      [:in :toolbar]          {:pad [1 2]}
;      [:at 480]               {:pad [3 4]}})
;
; A key that is a vector is a CONDITION, in the language of the page's truth:
;
;   [:on fact …]     these facts hold on the part        (ui.behavior.state)
;   [:variant :name] the part carries data-variant="name"
;   [:in kind fact…] an ancestor is of this kind (and these facts hold on it)
;   [:at n]          the part's container is at least n px wide
;   [:screen n]      the screen itself is at least n px wide: only for what is
;                    placed against the screen (a sheet fixed to its bottom),
;                    never for what flows in a container
;   [:touch]         the pointer is a finger (coarse), so targets grow
;   [:sub "sel"]     a pseudo-element or a raw sub-selector
;
; An aspect names a ROLE, never a value: `:ink :text-2`, `:surface :hover`,
; `:radius :control`. The design system (ui.style.color) decides what each role
; is, so one look serves every system and both modes.
;
; ── Why it is data ────────────────────────────────────────────────────
;
;   * `deflook` checks it where it is written: an unknown aspect, a fact with
;     no witness or a malformed condition is refused at expansion.
;   * `css` compiles every look to static rules. Each rule is wrapped in
;     :where(), so no rule has specificity: ORDER is the only authority, and
;     order is computed (a kind after its parents, a longer condition after a
;     shorter one, a wider container after a narrower one). No class is hashed
;     during a render, so parts need no per-render sheet.
;   * `explain` answers "which rules apply to this part in this state".
;   * A SKIN is a map of partial looks merged over the registered ones:
;     a brand is a value, checked by the same code.

(ns ui.style
  (:require [ui.behavior.state :as fact]
            [ui.style.color :as paint]
            [ui.style.material :as material]
            [ui.style.protocols :as proto]
            [ui.render.engine.geometry :as geom]))

;; ── the registry: kind → parent, look, how it renders ───────────────

;; {:kinds {kind parent} :looks {kind look} :meta {kind {:doc :tag :role}} :order [kind …]}
;; `defonce`: reloading this namespace must not forget the kinds that other,
;; already-loaded namespaces declared into it.
(defonce registry (atom {:kinds {} :looks {} :meta {} :order []}))
;; READ from a published copy. Reading an atom copies its whole value out of
;; its cell (22 ms for a map of 1500 entries); the registry is written only
;; when a kind is declared and read for every part of every render, so each
;; write publishes it to persistent_term, which a read does not copy.
(def ^:private published :loom.look/registry)
(def ^:private generation :loom.look/generation)

(defn- reg []
  (let [r (persistent_term/get published nil)] (if (nil? r) @registry r)))

(defn- publish! []
  (persistent_term/put published @registry)
  (persistent_term/put generation (inc (persistent_term/get generation 0))))

(defn kinds "kind → the kind it derives from." [] (:kinds (reg)))
(defn looks "kind → its look." [] (:looks (reg)))
(defn kind? [k] (contains? (:kinds (reg)) k))
(defn meta-of "How a kind renders: {:doc :tag :role}." [k] (get (:meta (reg)) k {}))

(defn depth [kinds k] (loop [k k d 0] (let [p (get kinds k)] (if (nil? p) d (recur p (inc d))))))

(defn isa
  "Whether kind `k` is, or derives from, `ancestor`."
  ([k ancestor] (isa (kinds) k ancestor))
  ([kinds k ancestor]
   (loop [k k] (cond (= k ancestor) true (nil? k) false :else (recur (get kinds k))))))

(defn lineage "A kind and its ancestors, root first."
  ([k] (lineage (kinds) k))
  ([kinds k] (loop [k k acc (list)] (if (nil? k) (vec acc) (recur (get kinds k) (cons k acc))))))

(defn family "A kind and every kind that derives from it."
  [kinds k]
  (vec (sort-by name (filter (fn [x] (isa kinds x k)) (keys kinds)))))

;; ── aspects ─────────────────────────────────────────────────────────

;; A length is a number of units, a RELATIONSHIP (:tight :related :group
;; :section — how close two things are in meaning, which the system turns into
;; a distance), or raw CSS text.
(def ^:private safe-area-css
  {:safe-top    "env(safe-area-inset-top)"
   :safe-bottom "env(safe-area-inset-bottom)"
   :safe-left   "env(safe-area-inset-left)"
   :safe-right  "env(safe-area-inset-right)"})

(defn- u [n]
  (cond
    (number? n) (if (zero? n) "0" (str "calc(var(--u)*" n ")"))
    (keyword? n) (or (get safe-area-css n)
                     (str "var(--g-" (name n) ")"))
    (vector? n)
    (let [op (first n)]
      (case op
        :clamp (str "clamp(" (u (nth n 1)) "," (u (nth n 2)) "," (u (nth n 3)) ")")
        :min   (str "min(" (join "," (map u (rest n))) ")")
        :max   (str "max(" (join "," (map u (rest n))) ")")
        :calc  (str "calc(" (join " " (map (fn [x] (if (or (number? x) (keyword? x) (vector? x)) (u x) (str x))) (rest n))) ")")
        (join " " (map u n))))
    :else (str n)))
(defn- us [v]
  (if (and (vector? v) (not (contains? #{:clamp :min :max :calc} (first v))))
    (join " " (map u v))
    (u v)))

(defn- extent [v]
  (cond (= v :fill) "100%"
        (= v :full) "100%"
        (= v :hug) "fit-content"
        (= v :auto) "auto"
        (= v :viewport) "100dvh"
        (= v :screen-w) "100vw"
        :else (u v)))

(def ^:private align-css {:start "flex-start" :center "center" :end "flex-end" :stretch "stretch" :baseline "baseline"})
(def ^:private justify-css {:start "flex-start" :center "center" :end "flex-end" :between "space-between" :around "space-around"})
(def ^:private flow-css
  {:row "display:flex;flex-direction:row" :stack "display:flex;flex-direction:column"
   :wrap "display:flex;flex-direction:row;flex-wrap:wrap" :inline "display:inline-flex;flex-direction:row"
   :grid "display:grid" :block "display:block" :none "display:none"})

(defn- paint-vars [t w]
  (let [p (str "var(--p-" (name t) "-" (name w))]
    (str "--bg:" p "-bg);--fg:" p "-fg);--ln:" p "-ln);--bg-h:" p "-bg-h);--bg-p:" p "-bg-p)")))

(def ^:private own-paint "background:var(--bg);color:var(--fg);border-color:var(--ln)")

(defn- line [side v]
  (let [prop (if (nil? side) "border" (str "border-" side))]
    (cond
      (= v :none) (str prop ":0")
      (map? v)
      (let [w (if-let [bw (:w v)] (if (number? bw) (str bw "px") (str bw)) "var(--bw)")
            st (name (or (:style v) :solid))
            col (cond
                  (= :paint (:color v)) "var(--ln,transparent)"
                  (= :current (:color v)) "currentColor"
                  (keyword? (:color v)) (str "var(--l-" (name (:color v)) ")")
                  :else (proto/color-expr->css (:color v)))]
        (str prop ":" w " " st " " col))
      (vector? v)
      (str prop ":var(--bw) solid " (proto/color-expr->css v))
      (string? v)
      (str prop ":var(--bw) solid " v)
      :else
      (str prop ":var(--bw) solid " (if (= v :paint) "var(--ln,transparent)" (str "var(--l-" (name v) ")"))))))

(defn- px-or-str [v]
  (cond (number? v) (str v "px") (keyword? v) (u v) :else (str v)))

(defn- border-w-css [v]
  (if (vector? v)
    (str "border-width:" (join " " (map px-or-str v)))
    (str "border-width:" (px-or-str v))))

(defn- ornament-css [o]
  (when (map? o)
    (let [parts (remove nil?
                  [(when (contains? o :text) (str "content:'" (:text o) "'"))
                   (when (and (not (contains? o :text)) (:box o)) "content:''")
                   (when-let [op (:opacity o)] (str "opacity:" op))
                   (when-let [ink (:ink o)]
                     (str "color:" (if (= ink :inherit) "inherit" (proto/color-expr->css ink))))
                   (when-let [surf (:surface o)]
                     (str "background:" (if (= surf :current) "currentColor" (proto/paint-value->css surf))))
                   (when-let [box (:box o)]
                     (str "flex:none;width:" (px-or-str (first box)) ";height:" (px-or-str (second box))))
                   (when-let [w (:w o)] (str "flex:none;width:" (px-or-str w)))
                   (when-let [ml (:margin-l o)] (str "margin-left:" (if (= ml :auto) "auto" (px-or-str ml))))
                   (when-let [mr (:margin-r o)] (str "margin-right:" (px-or-str mr)))
                   (when-let [pl (:pad-l o)] (str "padding-left:" (px-or-str pl)))
                   (when-let [tr (:transform o)] (str "transform:" (geom/css-transform tr)))
                   (when (:blink? o) "animation:loom-blink 1s steps(2,start) infinite")])]
      (join ";" parts))))

(defn- inset-rule-css [r]
  (when (map? r)
    (let [w (or (:w r) 2)
          col (proto/color-expr->css (or (:color r) [:ink :accent]))]
      (case (:side r)
        :bottom (str "box-shadow:inset 0 -" w "px 0 " col)
        :top    (str "box-shadow:inset 0 " w "px 0 " col)
        :left   (str "box-shadow:inset " w "px 0 0 " col)
        :right  (str "box-shadow:inset -" w "px 0 0 " col)
        (str "box-shadow:inset 0 0 0 " w "px " col)))))

(defn- surface-decl [v]
  (cond
    (keyword? v) (str "background:" (paint/surface-css v))
    :else (str "background:" (proto/paint-value->css v))))

(defn- ink-decl [v]
  (if (keyword? v)
    (str "--ink-now:var(--i-" (name v) ");color:var(--i-" (name v) ")")
    (let [c (proto/color-expr->css v)]
      (str "--ink-now:" c ";color:" c))))

(defn- one-of! [k v table]
  (let [css (get table v)]
    (if (nil? css)
      (throw (str "ui.style: " (pr-str k) " cannot be " (pr-str v) " — one of " (pr-str (vec (sort (map name (keys table)))))))
      css)))

(defn- track-css [track]
  (cond
    (and (number? track) (pos? track)) (u track)
    (and (map? track) (number? (:fr track)) (pos? (:fr track))
         (number? (get track :min 0)) (>= (get track :min 0) 0))
    (str "minmax(" (if (pos? (get track :min 0)) (u (:min track)) "0") "," (:fr track) "fr)")
    :else (throw (str "ui.style: invalid grid track " (pr-str track)))))

(defn columns-css
  "Compile a track list, equal column count, fitting columns or a CSS template."
  [cols]
  (cond
    (and (integer? cols) (pos? cols)) (str "repeat(" cols ",minmax(0,1fr))")
    (and (map? cols) (number? (:auto-fit cols)) (pos? (:auto-fit cols)))
    (str "repeat(auto-fit,minmax(min(100%," (u (:auto-fit cols)) "),1fr))")
    (and (vector? cols) (seq cols)) (join " " (map track-css cols))
    (string? cols) cols
    :else (throw (str "ui.style: invalid grid columns " (pr-str cols)))))

(def ^:private overflow-css
  {:hidden "hidden" :auto "auto" :scroll "scroll" :clip "clip" :visible "visible"})
(def ^:private overscroll-css
  {:none "none" :contain "contain" :auto "auto"})
(def ^:private scroll-snap-css
  {:x "x mandatory" :y "y mandatory" :mandatory "both mandatory" :proximity "both proximity" :none "none"})
(def ^:private place-css
  {:center "center" :stretch "stretch" :start "start" :end "end"})
(def ^:private animate-css
  {:rise    "loom-rise var(--m-fast) var(--m-ease)"
   :pop     "loom-pop var(--m-fast) var(--m-ease)"
   :pulse   "loom-pulse 1.4s ease-in-out infinite"
   :spin    "loom-spin 0.9s linear infinite"
   :blink   "loom-blink 1s steps(2,start) infinite"
   :shimmer "loom-shimmer 1.6s linear infinite"
   :none    "none"})

(defn- safe-pad-css [m]
  (let [side (fn [k prop env-k]
               (when (contains? m k)
                 (let [v (get m k)]
                   (str prop ":calc(" (u v) " + " (get safe-area-css env-k) ")"))))]
    (join ";" (remove nil? [(side :top "padding-top" :safe-top)
                            (side :right "padding-right" :safe-right)
                            (side :bottom "padding-bottom" :safe-bottom)
                            (side :left "padding-left" :safe-left)]))))

(defn- motion-css [v]
  (if (map? v)
    (let [props (or (:props v) ["all"])
          spd (if (= (:speed v) :slow) "var(--m-slow)" "var(--m-fast)")
          ease (if (= (:ease v) :spring) "cubic-bezier(0.22,1,0.36,1)" "var(--m-ease)")]
      (str "transition:" (join "," (map (fn [p] (str (if (keyword? p) (name p) p) " " spd " " ease)) props))))
    (str "transition:" (join "," (map (fn [p] (str (if (keyword? p) (name p) p) " var(--m-fast) var(--m-ease)")) v)))))

(def aspects
  "aspect → (value → CSS declarations). The closed set a look may use; `:css`
   is the escape hatch and is emitted last, so it wins within its rule."
  {:paint     (fn [v] (if (= v :own) own-paint (str (paint-vars (nth v 0) (nth v 1)) ";" own-paint)))
   :tone      (fn [v] (paint-vars (nth v 0) (nth v 1)))
   :surface   surface-decl
   :ink       ink-decl
   :line      (fn [v] (line nil v))
   :line-b    (fn [v] (line "bottom" v))
   :line-t    (fn [v] (line "top" v))
   :line-l    (fn [v] (line "left" v))
   :line-r    (fn [v] (line "right" v))
   :border-w  border-w-css
   :border-style (fn [v] (str "border-style:" (name v)))
   :opacity   (fn [v] (str "opacity:" v))
   :gradient  (fn [v] (str "background:" (proto/paint-value->css v)))
   :paint-layers (fn [v] (str "background:" (proto/paint-value->css v)))
   :radius    (fn [v] (str "border-radius:" (if (number? v) (str v "px") (str "var(--r-" (name v) ")"))))
   :scrim     (fn [v] (when v "box-shadow:0 0 0 100vmax var(--scrim)"))
   :depth     (fn [v] (if (or (vector? v) (map? v))
                        (str "box-shadow:" (paint/depth->css v))
                        (str "box-shadow:var(--d-" v ")")))
   :inset-rule inset-rule-css
   :glow      (fn [v] (when (map? v)
                        (str "text-shadow:0 0 " (or (:blur v) 18) "px " (proto/color-expr->css (:color v)))))
   :type      (fn [v] (str "font:var(--t-" (name v) ");letter-spacing:var(--tr-" (name v) ");text-transform:var(--tc-" (name v) ")"))
   :font-family (fn [v] (str "font-family:" (if (keyword? v) (str "var(--f-" (name v) ")") v)))
   :font-weight (fn [v] (str "font-weight:" (if (keyword? v) (name v) v)))
   :font-style  (fn [v] (str "font-style:" (name v)))
   :letter-spacing (fn [v] (str "letter-spacing:" (if (number? v) (str v "px") v)))
   :text-transform (fn [v] (str "text-transform:" (name v)))
   :text-decoration (fn [v] (cond
                              (= v :none) "text-decoration:none"
                              (keyword? v) (str "text-decoration:" (name v) ";text-underline-offset:.25em;text-decoration-thickness:1px")
                              (map? v) (str "text-decoration:" (name (or (:line v) :underline))
                                            (when-let [off (:offset v)] (str ";text-underline-offset:" off))
                                            (when-let [th (:thickness v)] (str ";text-decoration-thickness:" th)))
                              :else (str "text-decoration:" v)))
   :text-align (fn [v] (str "text-align:" (name v)))
   :text-wrap  (fn [v] (str "text-wrap:" (name v)))
   :tabular-nums (fn [v] (when v "font-variant-numeric:tabular-nums"))
   :truncate   (fn [v] (when v "overflow:hidden;text-overflow:ellipsis;white-space:nowrap"))
   :line-clamp (fn [v] (str "display:-webkit-box;-webkit-line-clamp:" v ";-webkit-box-orient:vertical;overflow:hidden"))
   :position  (fn [v] (str "position:" (name v)))
   :top       (fn [v] (str "top:" (px-or-str v)))
   :right     (fn [v] (str "right:" (px-or-str v)))
   :bottom    (fn [v] (str "bottom:" (px-or-str v)))
   :left      (fn [v] (str "left:" (px-or-str v)))
   :inset     (fn [v] (str "inset:" (us v)))
   :z         (fn [v] (str "z-index:" v))
   :transform (fn [v] (str "transform:" (geom/css-transform v)))
   :clip-path (fn [v] (str "clip-path:" (proto/shape-value->css-clip v)))
   :before    (fn [_] nil)
   :after     (fn [_] nil)
   :pad       (fn [v] (str "padding:" (us v)))
   :safe-pad  safe-pad-css
   :margin    (fn [v] (str "margin:" (us v)))
   :gap       (fn [v] (str "gap:" (us v)))
   :flow      (fn [v] (one-of! :flow v flow-css))
   :align     (fn [v] (str "align-items:" (one-of! :align v align-css)))
   :justify   (fn [v] (str "justify-content:" (one-of! :justify v justify-css)))
   :align-self (fn [v] (str "align-self:" (one-of! :align-self v align-css)))
   :justify-self (fn [v] (str "justify-self:" (one-of! :justify-self v align-css)))
   :place     (fn [v] (str "place-items:" (one-of! :place v place-css)))
   :cols      (fn [v] (str "grid-template-columns:" (columns-css v)))
   :rows      (fn [v] (str "grid-template-rows:" (columns-css v)))
   :col-span  (fn [v] (str "grid-column:" (if (= v :all) "1 / -1" (str "span " v))))
   :w         (fn [v] (str "width:" (extent v)))
   :h         (fn [v] (str "height:" (extent v)))
   :min-h     (fn [v] (str "min-height:" (extent v)))
   :max-h     (fn [v] (str "max-height:" (extent v)))
   :min-w     (fn [v] (str "min-width:" (extent v)))
   :max-w     (fn [v] (str "max-width:" (extent v)))
   :aspect    (fn [v] (str "aspect-ratio:" (str v)))
   :box-sizing (fn [v] (str "box-sizing:" (name v)))
   :grow      (fn [v] (str "flex:" v " 1 0;min-width:0"))
   :shrink    (fn [v] (str "flex-shrink:" v))
   :flex-none (fn [v] (when v "flex:none"))
   :overflow  (fn [v] (str "overflow:" (one-of! :overflow v overflow-css)))
   :overflow-x (fn [v] (str "overflow-x:" (one-of! :overflow-x v overflow-css)))
   :overflow-y (fn [v] (str "overflow-y:" (one-of! :overflow-y v overflow-css) ";-webkit-overflow-scrolling:touch"))
   :overscroll (fn [v] (str "overscroll-behavior:" (one-of! :overscroll v overscroll-css)))
   :overscroll-y (fn [v] (str "overscroll-behavior-y:" (one-of! :overscroll-y v overscroll-css)))
   :scroll-behavior (fn [v] (str "scroll-behavior:" (name v)))
   :scrollbar (fn [v] (case v
                        :none "scrollbar-width:none"
                        :thin "scrollbar-width:thin"
                        "scrollbar-width:auto"))
   :touch-action (fn [v] (str "touch-action:" (name v)))
   :scroll-snap (fn [v] (str "scroll-snap-type:" (one-of! :scroll-snap v scroll-snap-css)))
   :ring      (fn [v] (if v "--ring-now:var(--ring);outline:var(--ring);outline-offset:var(--ring-off)" "outline:none"))
   :fade      (fn [v] "opacity:.45;pointer-events:none")
   :container (fn [v] "container-type:inline-size")
   :motion    motion-css
   :animate   (fn [v] (str "animation:" (one-of! :animate v animate-css)))
   :material  (fn [v] (let [mat (material/resolve-material v)]
                         (when-not mat (throw (str "Unknown UI material " v)))
                         (str "backdrop-filter:blur(var(--loom-material-blur," (:blur mat) "px));-webkit-backdrop-filter:blur(var(--loom-material-blur," (:blur mat) "px))")))
   :white-space (fn [v] (str "white-space:" (name v)))
   :overflow-wrap (fn [v] (str "overflow-wrap:" (name v)))
   :user-select (fn [v] (str "user-select:" (name v)))
   :pointer-events (fn [v] (str "pointer-events:" (name v)))
   :appearance (fn [v] (str "appearance:" (name v)))
   :resize    (fn [v] (str "resize:" (name v)))
   :caret     (fn [v] (str "caret-color:" (if (keyword? v) (str "var(--i-" (name v) ")") (proto/color-expr->css v))))
   :cursor    (fn [v] (str "cursor:" (name v)))
   :css       (fn [v] v)})

(defn decl "One aspect of a look as CSS declarations."
  [k v]
  (let [f (get aspects k)]
    (when (nil? f)
      (throw (str "ui.style: no aspect " (pr-str k) " — aspects are "
                  (pr-str (vec (sort (map name (keys aspects))))))))
    (f v)))

;; ── conditions ──────────────────────────────────────────────────────

(def ^:private heads #{:on :variant :weight :in :at :screen :sub :touch})

(defn parse
  "A condition key as {:on [fact …] :in [{:kind k :on [fact …]} …] :at px|nil :screen px|nil :sub \"…\"}."
  [k]
  (when-not (and (vector? k) (contains? heads (first k)))
    (throw (str "ui.style: unknown condition " (pr-str k))))
  (loop [ts k i 0 mode nil acc {:on [] :in [] :at nil :screen nil :sub ""}]
    (if (>= i (count ts))
      acc
      (let [t (nth ts i)]
        (cond (= t :variant)
              (let [variant (get ts (inc i))]
                (if (and (or (string? variant) (keyword? variant))
                         (re-matches #"[a-zA-Z0-9_-]+" (name variant)))
                  (recur ts (+ i 2) nil (assoc acc :variant (name variant)))
                  (throw (str "ui.style: invalid variant in " (pr-str k)))))
              (= t :weight)
              (let [w (get ts (inc i))]
                (if (and (or (string? w) (keyword? w))
                         (re-matches #"[a-zA-Z0-9_-]+" (name w)))
                  (recur ts (+ i 2) nil (assoc acc :weight (name w)))
                  (throw (str "ui.style: invalid weight in " (pr-str k)))))
              (contains? heads t) (recur ts (inc i) t (if (= t :touch) (assoc acc :touch true) acc))
              (= mode :on) (recur ts (inc i) mode (assoc acc :on (conj (:on acc) (fact/check! t))))
              ;; after :in, a kind opens an ancestor; a fact holds on the last one
              (= mode :in) (if (and (fact/known? t) (seq (:in acc)))
                             (let [n (dec (count (:in acc))) a (nth (:in acc) n)]
                               (recur ts (inc i) mode
                                      (assoc acc :in (assoc (:in acc) n (assoc a :on (conj (:on a) t))))))
                             (recur ts (inc i) mode (assoc acc :in (conj (:in acc) {:kind t :on []}))))
              (= mode :at) (if (number? t)
                             (recur ts (inc i) mode (assoc acc :at t))
                             (throw (str "ui.style: [:at n] takes a width in px, not " (pr-str t))))
              (= mode :screen) (if (number? t)
                                 (recur ts (inc i) mode (assoc acc :screen t))
                                 (throw (str "ui.style: [:screen n] takes a width in px, not " (pr-str t))))
              :else (recur ts (inc i) mode (assoc acc :sub (str (:sub acc) t))))))))

(defn check-look!
  "Return `look`, or throw naming what is wrong and where: an unknown aspect,
   a fact with no witness, a malformed condition. Called by `deflook` at
   expansion and by `register!` at load."
  [kind look]
  (when-not (map? look) (throw (str "ui.style: the look of " (pr-str kind) " must be a map")))
  (let [check-style (fn [where style]
                      (doseq [kv (seq style)]
                        (when (= :cols (first kv)) (columns-css (second kv)))
                        (when-not (contains? aspects (first kv))
                          (throw (str "ui.style: " (pr-str kind) " " where " names " (pr-str (first kv))
                                      ", which is not an aspect")))))]
    (check-style "" (into {} (filter (fn [kv] (keyword? (first kv))) (seq look))))
    (doseq [kv (seq look)]
      (when (vector? (first kv))
        (try (parse (first kv))
             (catch e (throw (str "ui.style: " (pr-str kind) " " (pr-str (first kv)) " — " (if (string? e) e (pr-str e))))))
        (when-not (map? (second kv))
          (throw (str "ui.style: " (pr-str kind) " " (pr-str (first kv)) " must map to aspects")))
        (check-style (pr-str (first kv)) (second kv))))
    look))

(defn register!
  "Declare kind `k`: its parent, how it renders ({:doc :tag :role}) and its
   look. Redeclaring a kind replaces it and keeps its place in the order."
  [k opts look]
  (check-look! k look)
  (let [parent (get opts :is)
        ]
    (when (and (some? parent) (not (kind? parent)))
      (throw (str "ui.style: " (pr-str k) " derives from " (pr-str parent) ", which is not a declared kind")))
    ;; a kind is redeclared by its own namespace (a reload); another namespace
    ;; taking its name would silently restyle every part of it
    (when (and (kind? k) (some? (:ns (meta-of k))) (some? (:ns opts)) (not (= (:ns (meta-of k)) (:ns opts))))
      (throw (str "ui.style: " (pr-str k) " is already declared by " (:ns (meta-of k))
                  "; " (:ns opts) " must give its kind another name")))
    (swap! registry
           (fn [r]
             (assoc r
                    :kinds (assoc (:kinds r) k parent)
                    :looks (assoc (:looks r) k look)
                    :meta (assoc (:meta r) k (dissoc opts :is))
                    :order (if (contains? (:kinds r) k) (:order r) (conj (:order r) k)))))
    ;; every value remembered so far was of the kinds before this one
    (publish!)
    k))

(defmacro deflook
  "(deflook :kind \"doc\"? :is parent? :tag t? :role r? {look}). Declares a
   kind and its look. A literal look is checked while this form expands."
  [kind & more]
  (let [doc (if (string? (first more)) (first more) nil)
        more (if (nil? doc) more (rest more))
        look (last more)
        kvs (butlast more)
        opts (if (nil? doc) (apply hash-map kvs) (assoc (apply hash-map kvs) :doc doc))]
    (when (map? look) (check-look! kind look))
    `(register! ~kind ~(assoc opts :ns (str (BeamLisp.Env/current_ns))) ~look)))

;; ── from looks to rules ─────────────────────────────────────────────

(defn- sel-of [kinds k]
  (let [ks (family kinds k)]
    (if (= 1 (count ks))
      (str "[data-part=" (name (nth ks 0)) "]")
      (str ":is(" (join "," (map (fn [x] (str "[data-part=" (name x) "]")) ks)) ")"))))

(defn- weight [c]
  (+ (count (:on c)) (count (:in c)) (if (:variant c) 1 0) (if (:weight c) 1 0)
     (if (nil? (:at c)) 0 1) (if (nil? (:screen c)) 0 1) (if (:touch c) 1 0)))

(defn- rank
  "Aspects are emitted in a fixed order, so a rule never depends on map order:
   tone, then lines, then paint, then the rest, and raw CSS last (it wins)."
  [k]
  (cond (= k :tone) 0
        (contains? #{:line :line-b :line-t :line-l :line-r :border-w :border-style} k) 1
        (= k :paint) 2
        (= k :css) 9
        :else 5))

(defn- body [style]
  (join ";" (remove #(or (nil? %) (= "" %))
                    (map (fn [kv] (decl (first kv) (second kv)))
                         (sort-by (fn [kv] (str (rank (first kv)) (name (first kv)))) (seq style))))))

(defn- rule-selector [kinds kind c]
  (let [base (str ":where(" (sel-of kinds kind)
                  (when-let [variant (:variant c)] (str "[data-variant=\"" variant "\"]"))
                  (when-let [w (:weight c)] (str "[data-paint$=\"" w "\"]"))
                  (apply str (map fact/selector (:on c))) ")" (:sub c))]
    (if (empty? (:in c))
      base
      (str ":where("
           (join " " (map (fn [a] (str (sel-of kinds (:kind a)) (apply str (map fact/selector (:on a)))))
                          (:in c)))
           ") " base))))

(defn- wrap-media [c text]
  (let [text (if (nil? (:at c)) text (str "@container (min-width:" (:at c) "px){" text "}"))
        text (if (nil? (:screen c)) text (str "@media (min-width:" (:screen c) "px){" text "}"))]
    (if (:touch c) (str "@media (pointer:coarse){" text "}") text)))

(defn- rule [kinds kind c style]
  (wrap-media c (str (rule-selector kinds kind c) "{" (body style) "}")))

(defn- pad [n width]
  (let [s (str n)] (str (apply str (repeat (max 0 (- width (count s))) "0")) s)))

(defn- order-key
  "The place of a rule in the sheet, as text that sorts. Most significant
   first: how many conditions it has (so a state always outranks a rest look,
   even a deeper kind's: a child's resting ground can never erase its parent's
   hover), then how deep its kind is, then part before sub-selector, then the
   precedence of its facts (ui.behavior.state/precedence), then container width."
  [d c]
  (str (pad (weight c) 2) (pad d 3) (if (= "" (:sub c)) 0 1)
       (pad (fact/rank (concat (:on c) (apply concat (map :on (:in c))))) 2)
       (pad (if (nil? (:at c)) 0 (:at c)) 5)
       (pad (if (nil? (:screen c)) 0 (:screen c)) 5)))

(defn- ornament-rules [d kinds kind c style]
  (let [emit-one (fn [k pseudo]
                   (when-let [o (get style k)]
                     (let [decl-s (ornament-css o)]
                       (when (and decl-s (not= "" decl-s))
                         (let [c2 (assoc c :sub (str (:sub c) pseudo))]
                           [(order-key d c2) (wrap-media c2 (str (rule-selector kinds kind c2) "{" decl-s "}"))])))))]
    (remove nil? [(emit-one :before "::before") (emit-one :after "::after")])))

(def ^:private none {:on [] :in [] :at nil :screen nil :sub ""})

(defn rules
  "A kind's look as [order-key css] pairs (see `order-key`)."
  [kinds kind look]
  (let [d (depth kinds kind)
        base (into {} (filter (fn [kv] (keyword? (first kv))) (seq look)))
        conds (sort-by (fn [kv] (pr-str (first kv))) (filter (fn [kv] (vector? (first kv))) (seq look)))
        emit-style (fn [c style]
                     (let [main-s (dissoc style :before :after)
                           main-r (when (seq main-s) [[(order-key d c) (rule kinds kind c main-s)]])]
                       (concat main-r (ornament-rules d kinds kind c style))))]
    (concat
      (when (seq base) (emit-style none base))
      (mapcat (fn [kv] (emit-style (parse (first kv)) (second kv))) conds))))

(defn merge-looks
  "A skin over looks: per kind, per condition, the skin's aspects win."
  [base skin]
  (reduce (fn [acc kv]
            (let [kind (first kv) over (second kv) cur (get acc kind {})]
              (assoc acc kind
                     (reduce (fn [l ckv]
                               (let [k (first ckv) v (second ckv)]
                                 (if (vector? k) (assoc l k (merge (get l k {}) v)) (assoc l k v))))
                             cur (seq over)))))
          base (seq skin)))

(defn skin
  "Check a skin against the declared kinds and return it. A skin is a map of
   kind → partial look; it may name only kinds that exist."
  [m]
  (doseq [kv (seq m)]
    (when-not (kind? (first kv))
      (throw (str "ui.style: a skin names " (pr-str (first kv)) ", which is not a declared kind")))
    (check-look! (first kv) (second kv)))
  m)

(defmacro defskin
  "(defskin name {kind partial-look …}). A brand as a value: merged over the
   declared looks by `css`, and checked like them."
  [name m]
  `(def ~name (skin ~m)))

(defn css
  "Every declared look (under `skin`, if given) as one stylesheet, in order."
  ([] (css {}))
  ([skin]
   (let [r (reg)
         kinds (:kinds r)
         looks (merge-looks (:looks r) skin)
         index (reduce (fn [m k] (assoc m k (count m))) {} (:order r))
         all (apply concat
               (map (fn [k]
                      (map (fn [oc] [(str (nth oc 0) (pad (get index k 0) 4)) (nth oc 1)])
                           (rules kinds k (get looks k {}))))
                    (:order r)))]
     (join "\n" (map second (sort-by first all))))))

(def reset
  "The floor under every look. In a layer, so it loses to any look however
   little specificity that look has."
  (str "@layer loom-reset{*,*::before,*::after{box-sizing:border-box;margin:0}"
       "html{-webkit-text-size-adjust:100%}body{-webkit-font-smoothing:antialiased}"
       "button,input,select,textarea{font:inherit;color:inherit;background:none;border:0;padding:0}"
       "@media (prefers-reduced-motion:reduce){*,*::before,*::after{animation:none!important;transition:none!important}}}\n"
       ;; A page may also carry a stylesheet that styles ELEMENTS: ui.style.tokens's
       ;; base gives every link the accent colour and every focused element an
       ;; outline. A look has no specificity, so those would win. These few
       ;; rules, the only ones here with any, hand both decisions back to the
       ;; look: a part is ringed or coloured only as its look says (--ring-now,
       ;; --ink-now), never by a rule that does not know what the part is.
       "@property --ring-now{syntax:\"*\";inherits:false}"
       "@property --ink-now{syntax:\"*\";inherits:false}"
       "[data-part]:focus-visible{outline:var(--ring-now,none);outline-offset:var(--ring-off,0)}"
       "a[data-part],a[data-part]:hover{color:var(--ink-now,inherit);text-decoration:none}"
       ;; What the page host hides stays hidden whatever a look's display says;
       ;; a closed dialog likewise.
       "[hidden],dialog:not([open]){display:none!important}"
       ;; Motion a few looks share, and the letters a filter matched.
       "@keyframes loom-rise{from{opacity:0;transform:translateY(6px)}}"
       "@keyframes loom-pop{from{opacity:0;transform:scale(.9)}}"
       "@keyframes loom-ttl{from{transform:scaleX(1)}to{transform:scaleX(0)}}"
       "@keyframes loom-blink{50%{opacity:0}}"
       "@keyframes loom-pulse{0%,100%{opacity:1}50%{opacity:.45}}"
       "@keyframes loom-spin{to{transform:rotate(360deg)}}"
       "@keyframes loom-shimmer{from{background-position:100% 0}to{background-position:0 0}}"
       "::highlight(loom-match){color:var(--i-accent);text-decoration:underline;text-decoration-thickness:2px;text-underline-offset:3px}"
       ;; What is being carried, under a pointer.
       "[data-ghost]{box-shadow:0 18px 44px rgb(0 0 0 / .38);cursor:grabbing;opacity:.97}"))

(defn sheet
  "The whole stylesheet of a system: reset, roles, paints, looks."
  ([sys] (sheet sys {}))
  ([sys skin] (sheet sys skin :system))
  ([sys skin preference] (str reset "\n" (paint/css sys preference) "\n" (css skin))))

(defn system-css
  "One system's whole sheet, scoped to the subtree that names it with
   data-theme: its roles in either mode, its paints, every declared look under
   its :skin, and its :extra CSS. The scope ends where another system begins,
   so systems nest and sit side by side, and inside one scope the looks keep
   their order (a state still outranks a rest look). Skin entries for kinds
   not declared on this page are left out."
  [sys]
  (let [id (name (get sys :id :loom))]
    (str "@scope ([data-theme=" id "]) to ([data-theme]){\n"
         (paint/mode-css sys ":scope" :system)
         ":where(:scope,[data-mode]){background:var(--s-base);color:var(--i-text);font:var(--t-body)}\n"
         paint/paint-rules "\n"
         ;; a skin may style kinds this page never declared (ui.internal.projection's, on a
         ;; page without shapes); those are left out, the rest checked
         (css (skin (into {} (filter (fn [kv] (kind? (first kv))) (seq (get sys :skin {})))))) "\n"
         (get sys :extra "") "\n}")))

(defn scoped-sheet
  "Several systems on one page: the reset, the first system's roles on :root,
   then each system inside its own scope. A subtree says which it is drawn by
   with data-theme=ID (and data-mode)."
  [systems]
  (let [d (first systems)]
    (str reset "\n"
         (paint/mode-css d ":root" :system)
         (join "\n" (map system-css systems)))))

(defn- ancestors-match? [kinds required ancestors]
  ;; Descendant selectors match in order, and can skip intermediate parts.
  (loop [rs required as ancestors]
    (cond (empty? rs) true
          (empty? as) false
          :else (let [[k facts] (first as) r (first rs)]
                  (recur (if (and (isa kinds k (:kind r)) (every? #(contains? facts %) (:on r)))
                           (rest rs) rs)
                         (rest as))))))

(defn- rule-steps [kinds looks kind facts viewport-width {:keys [container-width ancestors variant weight]}]
  (let [steps (apply concat
               (map (fn [k]
                      (let [look (get looks k {})
                            d (depth kinds k)
                            base (vec (sort-by name (filter keyword? (keys look))))
                            held (filter (fn [kv]
                                           (and (vector? (first kv))
                                                (let [c (parse (first kv))]
                                                  (and (ancestors-match? kinds (:in c) ancestors)
                                                       (or (nil? (:variant c)) (= (:variant c) variant))
                                                       (or (nil? (:weight c)) (= (:weight c) (when weight (name weight))))
                                                       (or (nil? (:at c)) (and container-width (>= container-width (:at c))))
                                                       (or (nil? (:screen c)) (and viewport-width (>= viewport-width (:screen c)))) (= "" (:sub c))
                                                       (not (:touch c))
                                                       (every? (fn [s] (contains? facts s)) (:on c))))))
                                         (seq look))]
                        (concat
                          (if (empty? base) [] [[(order-key d none) {:kind k :when [] :sets base}]])
                          (map (fn [kv] [(order-key d (parse (first kv)))
                                         {:kind k :when (first kv) :sets (vec (sort-by name (keys (second kv))))}])
                               held))))
                    (lineage kinds kind)))]
    ;; The stylesheet and the inspector sort by the same precedence key.
    (vec (map second (sort-by first steps)))))

(defn explain
  "Which rules hold for these facts, in stylesheet cascade order."
  ([kind facts] (explain kind facts {}))
  ([kind facts skin]
   (let [r (reg)]
     (rule-steps (:kinds r) (merge-looks (:looks r) skin) kind facts nil nil))))

(defn revision "Changes when a kind is declared or redefined." []
  (persistent_term/get generation 0))

(defn inspect
  "The ordered rules and resulting aspects from one snapshot of the registry.
   Context can supply :container-width, :variant and :ancestors (outermost
   first, as [kind facts] pairs)."
  ([kind facts skin] (inspect kind facts skin nil))
  ([kind facts skin viewport-width] (inspect kind facts skin viewport-width nil))
  ([kind facts skin viewport-width context]
   (let [r (reg)
         looks (merge-looks (:looks r) skin)
         rules (rule-steps (:kinds r) looks kind facts viewport-width context)]
     {:rules rules
      :aspects (reduce (fn [style step]
                         (let [decl (get looks (:kind step))
                               rule (if (empty? (:when step)) decl (get decl (:when step)))]
                           (merge style (select-keys rule (:sets step)))))
                       {} rules)})))

(defn resolved [kind facts skin]
  (:aspects (inspect kind facts skin)))

(declare value)

(defn gap-of
  "The gap a kind puts between its children at rest (a number of units, a
   relationship keyword, or nil): what ui.layout.space reads to check proximity."
  [kind]
  (value kind #{} :gap))

(defn value
  "The value an aspect ends with for a kind in a state: the last rule that
   sets it wins, exactly as in the page. nil when nothing sets it.

   Remembered in the asking process's dictionary until a kind is declared
   (the entry records the registry's generation): the layout check asks it
   several times for every node of every render, and a viewer's renders all
   happen in its own process."
  ([kind facts aspect] (value kind facts aspect {}))
  ([kind facts aspect skin]
   (let [k [::resolved kind facts skin]
         rev (revision)
         hit (ec.system.process/pdict-get k)]
     (if (and (vector? hit) (= rev (first hit)))
       (get (second hit) aspect)
       (let [style (resolved kind facts skin)]
         (ec.system.process/pdict-put k [rev style])
         (get style aspect))))))

(defn look
  "Validate a local/anonymous look map against `aspects` and compile its base
   declarations to a deterministic CSS declaration string (for inline or scoped
   composition without colliding in the global `deflook` registry)."
  [style-map]
  (check-look! :local style-map)
  (body (into {} (filter (fn [kv] (keyword? (first kv))) (seq style-map)))))

(defn css-for
  "Compile a map of `{selector-or-kind look-map ...}` into a standalone `:where()`
   CSS block using the checked `ui.style/aspects` algebra — zero global kind
   registration and zero raw CSS strings required."
  [rules-map]
  (join "\n"
        (mapcat
          (fn [[sel lmap]]
            (let [k (if (keyword? sel) sel :local)
                  _ (check-look! k lmap)
                  base (into {} (filter (fn [kv] (keyword? (first kv))) (seq lmap)))
                  conds (sort-by (fn [kv] (pr-str (first kv)))
                                 (filter (fn [kv] (vector? (first kv))) (seq lmap)))
                  sel-s (if (keyword? sel) (str "[data-part=" (name sel) "]") (str sel))]
              (concat
                (when (seq base)
                  [(str ":where(" sel-s "){" (body (dissoc base :before :after)) "}")])
                (map (fn [[ck cv]]
                       (let [c (parse ck)
                             s (str ":where(" sel-s
                                    (when-let [v (:variant c)] (str "[data-variant=\"" v "\"]"))
                                    (apply str (map fact/selector (:on c)))
                                    ")" (:sub c) "{" (body (dissoc cv :before :after)) "}")]
                         (wrap-media c s)))
                     conds))))
          (seq rules-map))))

(defn visual-css-escape-hatches
  "Audit a system's `:skin` map and return any Web-only `:css` or `[:sub ...]`
   entries so built-in themes can enforce 100% Web/Native structured parity."
  [skin]
  (vec
    (mapcat
      (fn [[kind look]]
        (concat
          (when (contains? look :css) [{:kind kind :where :base :escape :css :value (:css look)}])
          (mapcat (fn [[k v]]
                    (when (vector? k)
                      (concat
                        (when (some #(= % :sub) k) [{:kind kind :where k :escape :sub}])
                        (when (and (map? v) (contains? v :css)) [{:kind kind :where k :escape :css :value (:css v)}]))))
                  (seq look))))
      (seq skin))))
