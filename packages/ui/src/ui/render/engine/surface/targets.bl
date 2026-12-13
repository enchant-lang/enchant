;; Enchant Standard Library — Multi-Target Surface IR Emitters (`ui.render.engine.surface.targets`).
;;
;; Translates pure Surface IR from `ui.render.engine.surface` into four independent targets:
;;   - `:css`   -> Scoped CSS rules (Web / HTML)
;;   - `:typst` -> Typst `#block` / `#stack` / `#grid` / `#text` + `paint-vars-typst`
;;   - `:tui`   -> Structured terminal box/layout descriptor + Unicode preview
;;   - `:qml`   -> Qt Quick `Rectangle` + `RowLayout` / `ColumnLayout` / `GridLayout`
(ns ui.render.engine.surface.targets
  (:require [clojure.string :as str]
            [ui.render.engine.surface :as surface]))

(defn normalize-ir [spec & [opts]]
  (let [ir0 (surface/parse-look spec)
        depth (or (:depth opts) 0)]
    (if (pos? depth)
      (surface/step-down-surface ir0 depth)
      ir0)))

;; ── 1. CSS Target ───────────────────────────────────────────────────────────

(defn emit-css [spec & [opts]]
  (let [ir (normalize-ir spec opts)
        res (surface/compile-tree [:div {:look ir}])]
    {:target :css :ir ir :class (get-in (:tree res) [1 :class]) :css (:css res)}))

;; ── 2. Typst Target (+ Algebraic `:paint` -> Typst Palette) ────────────────

(def ^:private typst-space
  {:none "0pt" :hair "2pt" :tight "5pt" :related "8pt" :group "12pt" :section "18pt"})

(def ^:private typst-radius
  {:none "0pt" :control "5pt" :surface "8pt" :editorial "10pt" :pill "99pt" :round "50%"})

(def ^:private typst-type
  {:display    "size: 20pt, weight: \"bold\""
   :title      "size: 15pt, weight: \"bold\""
   :heading    "size: 11.5pt, weight: \"bold\""
   :body       "size: 10pt"
   :small      "size: 8.5pt"
   :mono       "font: \"JetBrains Mono\", size: 8.5pt"
   :mono-label "font: \"JetBrains Mono\", size: 7.5pt, weight: \"bold\", tracking: 0.05em"})

(defn- typst-space-val [v]
  (cond
    (keyword? v) (get typst-space v "8pt")
    (number? v) (str v "pt")
    (vector? v) (str "(y: " (get typst-space (first v) "6pt")
                     ", x: " (get typst-space (second v) "8pt") ")")
    (string? v) v
    :else "8pt"))

(defn paint-vars-typst
  "Derive a Typst `#let pal = (...)` OKLCH palette directly from a `place.ec` `:paint` map."
  [paint-spec]
  (when-let [{:keys [accent-hue accent-chroma neutral-hue neutral-chroma radius]}
             (surface/resolve-paint paint-spec)]
    (let [soft-c (/ (int (+ 0.5 (* accent-chroma 250.0))) 1000.0)
          ink-c  (/ (int (+ 0.5 (* accent-chroma 920.0))) 1000.0)
          line-c (/ (int (+ 0.5 (* accent-chroma 450.0))) 1000.0)
          nline  (/ (int (+ 0.5 (* neutral-chroma 1300.0))) 1000.0)]
      (str "#let pal = (\n"
           "  accent: oklch(54%, " accent-chroma ", " accent-hue "deg),\n"
           "  accent-bg: oklch(95%, " soft-c ", " accent-hue "deg),\n"
           "  accent-ink: oklch(32%, " ink-c ", " accent-hue "deg),\n"
           "  accent-line: oklch(84%, " line-c ", " accent-hue "deg),\n"
           "  neutral-bg: oklch(97%, " neutral-chroma ", " neutral-hue "deg),\n"
           "  neutral-line: oklch(89%, " nline ", " neutral-hue "deg),\n"
           "  success-bg: oklch(95%, 0.04, 142deg),\n"
           "  success-line: oklch(84%, 0.07, 142deg),\n"
           "  warning-bg: oklch(96%, 0.06, 88deg),\n"
           "  warning-line: oklch(86%, 0.09, 84deg),\n"
           "  danger-bg: oklch(95%, 0.04, 26deg),\n"
           "  danger-line: oklch(84%, 0.08, 26deg),\n"
           "  info-bg: oklch(95%, 0.03, 236deg),\n"
           "  info-line: oklch(84%, 0.06, 236deg),\n"
           "  radius: " (str/replace (str radius) "px" "pt") ",\n"
           ")"))))

(defn emit-typst [spec & [opts]]
  (let [ir (normalize-ir spec opts)
        body (or (:body opts) "...")
        block-args (atom [])
        _ (when-let [p (:pad ir)]
            (swap! block-args conj (str "inset: " (typst-space-val p))))
        _ (when-let [r (:radius ir)]
            (swap! block-args conj (str "radius: " (get typst-radius r "6pt"))))
        _ (if-let [t (:tone ir)]
            (swap! block-args conj (str "fill: pal." (name t) "-bg, stroke: 0.6pt + pal." (name t) "-line"))
            (case (:surface ir)
              :card   (swap! block-args conj "fill: white, stroke: 0.6pt + luma(220)")
              :raised (swap! block-args conj "fill: white, stroke: 0.6pt + luma(210)")
              :subtle (swap! block-args conj "fill: luma(247), stroke: 0.5pt + luma(230)")
              :plain  (swap! block-args conj "fill: none, stroke: none")
              nil))
        inner (if-let [ty (get typst-type (:type ir))]
                (str "#text(" ty ")[" body "]")
                body)
        laid-out (case (:layout ir)
                   :row   (str "#stack(dir: ltr, spacing: " (typst-space-val (or (:gap ir) :related)) ")[" inner "]")
                   :stack (str "#stack(dir: ttb, spacing: " (typst-space-val (or (:gap ir) :related)) ")[" inner "]")
                   :grid  (str "#grid(columns: " (or (:cols ir) 2) ", gutter: " (typst-space-val (or (:gap ir) :group)) ")[" inner "]")
                   inner)
        code (if (seq @block-args)
               (str "#block(" (str/join ", " @block-args) ")[" laid-out "]")
               laid-out)]
    {:target :typst :ir ir :code code}))

;; ── 3. TUI Target ───────────────────────────────────────────────────────────

(def ^:private tui-space-cells
  {:none 0 :hair 0 :tight 1 :related 1 :group 2 :section 3})

(def ^:private tui-tone-palette
  {:neutral {:fg :default :bg :bright-black}
   :accent  {:fg :magenta :bg :black}
   :success {:fg :green   :bg :black}
   :warning {:fg :yellow  :bg :black}
   :danger  {:fg :red     :bg :black}
   :info    {:fg :cyan    :bg :black}})

(defn- tui-pad-cells [p]
  (cond
    (nil? p) [0 0]
    (keyword? p) (let [n (get tui-space-cells p 1)] [n (* 2 n)])
    (vector? p) [(get tui-space-cells (first p) 0)
                 (* 2 (get tui-space-cells (second p) 1))]
    (number? p) [(max 0 (int (/ p 12))) (max 0 (int (/ p 6)))]
    :else [0 1]))

(defn- tui-border-style [ir]
  (cond
    (= :none (:border ir)) :none
    (= :plain (:surface ir)) :none
    (contains? #{:pill :editorial :surface} (:radius ir)) :rounded
    (or (:border ir) (:tone ir) (contains? #{:card :raised :subtle} (:surface ir))) :single
    :else :none))

(defn- render-tui-preview [box label]
  (let [txt (if (:uppercase? box) (str/upper-case label) label)
        px (second (:pad box))
        pad-s (apply str (repeat (max 1 px) " "))
        inner (str pad-s txt pad-s)
        w (count inner)]
    (case (:border box)
      :rounded (str "╭" (apply str (repeat w "─")) "╮\n"
                    "│" inner "│\n"
                    "╰" (apply str (repeat w "─")) "╯")
      :single  (str "┌" (apply str (repeat w "─")) "┐\n"
                    "│" inner "│\n"
                    "└" (apply str (repeat w "─")) "┘")
      inner)))

(defn emit-tui [spec & [opts]]
  (let [ir (normalize-ir spec opts)
        pal (get tui-tone-palette (or (:tone ir) :neutral))
        ty (:type ir)
        box {:axis       (case (:layout ir) :row :horizontal :grid :grid :vertical)
             :gap        (get tui-space-cells (or (:gap ir) :none) 0)
             :pad        (tui-pad-cells (:pad ir))
             :border     (tui-border-style ir)
             :fg         (if (= :muted (:ink ir)) :bright-black (:fg pal))
             :bg         (if (or (:tone ir) (= :subtle (:surface ir))) (:bg pal) :transparent)
             :bold?      (contains? #{:display :title :heading :mono-label} ty)
             :dim?       (= :muted (:ink ir))
             :uppercase? (= :mono-label ty)
             :focusable? (boolean (or (:focus ir) (= :pointer (:cursor ir))))}
        preview (render-tui-preview box (or (:label opts) "Surface"))]
    {:target :tui :ir ir :box box :preview preview}))

;; ── 3b. Loom Hiccup -> Terminal ANSI Renderer (`render-tui`) ────────────────

(def ^:private tui-ansi-fg
  {:default      nil
   :black        "30"
   :red          "31"
   :green        "32"
   :yellow       "33"
   :blue         "34"
   :magenta      "35"
   :cyan         "36"
   :white        "37"
   :bright-black "90"})

;; Perceptually contrast-proved terminal palettes upstreamed from Loom Workstation
;; (workstation, loom, ledger, reactor). Used as 24-bit truecolor ANSI when
;; COLORTERM=truecolor|24bit and `:palette` is selected, falling back to 16-color SGR.
(def tui-palettes
  {:workstation {:accent  [77 208 208]
                 :info    [122 162 247]
                 :success [105 219 156]
                 :warning [235 190 96]
                 :danger  [244 114 114]
                 :muted   [138 148 166]}
   :loom        {:accent  [187 154 247]
                 :info    [125 207 255]
                 :success [158 206 106]
                 :warning [224 175 104]
                 :danger  [247 118 142]
                 :muted   [136 140 160]}
   :ledger      {:accent  [168 85 45]
                 :info    [52 101 164]
                 :success [46 125 50]
                 :warning [154 103 0]
                 :danger  [183 28 28]
                 :muted   [110 106 98]}
   :reactor     {:accent  [80 250 160]
                 :info    [96 220 255]
                 :success [110 245 140]
                 :warning [255 215 95]
                 :danger  [255 105 115]
                 :muted   [120 140 145]}})

(defn tui-truecolor?
  "True when the terminal advertises 24-bit truecolor support via COLORTERM."
  []
  (let [ct (try (ec.sys/env "COLORTERM") (catch e nil))]
    (or (= ct "truecolor") (= ct "24bit"))))

(def ^:private ansi-esc "\u001b")
(def ^:private ansi-reset "\u001b[0m")

(defn strip-ansi
  "Remove ANSI SGR escape sequences from a string."
  [s]
  (let [src (str s)
        n (count src)]
    (loop [i 0
           in-esc? false
           out (transient [])]
      (if (>= i n)
        (apply str (persistent! out))
        (let [ch (subs src i (inc i))]
          (cond
            in-esc?
            (if (= ch "m")
              (recur (inc i) false out)
              (recur (inc i) true out))

            (= ch ansi-esc)
            (recur (inc i) true out)

            :else
            (recur (inc i) false (conj! out ch))))))))

(defn visible-len
  "Character width of a string excluding ANSI escape sequences."
  [s]
  (count (strip-ansi s)))

(defn pad-visible
  "Pad `s` to visible width `w` (default left-aligned; pass `:right` for right-aligned)."
  [s w & [align]]
  (let [src (str s)
        vis (visible-len src)
        diff (- w vis)]
    (if (<= diff 0)
      src
      (let [sp (apply str (repeat diff " "))]
        (if (= align :right)
          (str sp src)
          (str src sp))))))

(defn tui-color?
  "True when ANSI color should be emitted on stdout (honors NO_COLOR, TERM=dumb, and TTY)."
  []
  (let [no-color (try (ec.sys/env "NO_COLOR") (catch e nil))
        term     (try (ec.sys/env "TERM") (catch e nil))
        tty?     (try (ec.tty/stdout-tty?) (catch e false))]
    (and (nil? no-color)
         (not= term "dumb")
         (boolean tty?))))

(defn- tui-rgb-code [pal-key tone dim?]
  (when-let [pal (get tui-palettes pal-key)]
    (when-let [[r g b] (get pal (if dim? :muted tone))]
      (str "38;2;" r ";" g ";" b))))

(defn- tui-sgr [box ir opts]
  (if-not (:color? opts)
    ""
    (let [pal-key (when (:truecolor? opts) (:palette opts))
          fg-code (or (and pal-key (tui-rgb-code pal-key (:tone ir) (:dim? box)))
                      (get tui-ansi-fg (:fg box)))
          codes (cond-> []
                  (:bold? box) (conj "1")
                  (:dim? box)  (conj "2")
                  fg-code      (conj fg-code))]
      (if (seq codes)
        (str ansi-esc "[" (str/join ";" codes) "m")
        ""))))

(defn- tui-wrap-ansi [s box ir opts]
  (let [prefix (tui-sgr box ir opts)]
    (if (or (empty? prefix) (empty? s))
      s
      (str prefix s ansi-reset))))

(defn- tui-box-border [ir]
  (cond
    (= :none (:border ir)) :none
    (= :plain (:surface ir)) :none
    (or (contains? #{:card :raised :subtle} (:surface ir))
        (and (:border ir) (not= :none (:border ir))))
    (if (contains? #{:pill :editorial :surface} (:radius ir)) :rounded :single)
    :else :none))

(defn- render-tui-box-line [edge pad-s ln max-w]
  (str edge pad-s (pad-visible ln max-w) pad-s edge))

(defn- render-tui-boxed [border-style content px color? fg]
  (let [lines (str/split (str content) "\n")
        max-w (reduce max 0 (map visible-len lines))
        pad-s (apply str (repeat (max 1 px) " "))
        inner-w (+ max-w (* 2 (count pad-s)))
        [tl tr bl br h v] (if (= border-style :rounded)
                            ["╭" "╮" "╰" "╯" "─" "│"]
                            ["┌" "┐" "└" "┘" "─" "│"])
        hbar (apply str (repeat inner-w h))
        b-open (if (and color? (get tui-ansi-fg fg))
                 (str ansi-esc "[" (get tui-ansi-fg fg) "m")
                 "")
        b-close (if (empty? b-open) "" ansi-reset)
        edge (str b-open v b-close)
        top (str b-open tl hbar tr b-close)
        bot (str b-open bl hbar br b-close)
        mid (mapv #(render-tui-box-line edge pad-s % max-w) lines)]
    (str/join "\n" (concat [top] mid [bot]))))

(defn- flatten-hiccup-children [children]
  (reduce
    (fn [acc c]
      (cond
        (nil? c) acc
        (and (sequential? c) (not (vector? c)))
        (into acc (flatten-hiccup-children c))
        :else (conj acc c)))
    []
    children))

(defn- tui-row-gap [ir tag]
  (cond
    (:gap ir) (get {:none 0 :hair 1 :tight 1 :related 2 :group 3 :section 4} (:gap ir) 1)
    (= tag :span) 0
    :else 1))

(defn- tui-stack-sep [ir]
  (if (contains? #{:group :section} (:gap ir)) "\n\n" "\n"))

(defn- indent-lines [s n]
  (if (or (<= n 0) (empty? s))
    s
    (let [pad-s (apply str (repeat n " "))]
      (str pad-s (str/replace s "\n" (str "\n" pad-s))))))

(defn- render-tui-node [node opts depth]
  (let [color? (boolean (:color? opts))]
    (cond
      (nil? node) ""
      (string? node) node
      (number? node) (str node)
      (keyword? node) (name node)

      (and (vector? node) (keyword? (first node)))
      (let [tag (first node)
            has-attrs? (map? (second node))
            attrs (if has-attrs? (second node) {})
            raw-children (if has-attrs? (subvec node 2) (subvec node 1))
            children (flatten-hiccup-children raw-children)
            look0 (:look attrs)
            ir0 (if look0 (normalize-ir look0 {:depth depth}) {})
            ir (if-let [dt (:data-tui-tone attrs)]
                 (assoc ir0 :tone dt)
                 ir0)
            box (:box (emit-tui ir))
            border (tui-box-border ir)
            next-depth (if (not= border :none) (inc depth) depth)
            rendered (mapv #(render-tui-node % opts next-depth) children)
            row? (or (= :row (:layout ir)) (= tag :row) (= tag :span))
            joined0 (if row?
                      (let [sep (apply str (repeat (tui-row-gap ir tag) " "))]
                        (str/join sep (filter #(not (empty? %)) rendered)))
                      (str/join (tui-stack-sep ir) rendered))
            joined (if-let [k (:data-tui-key attrs)]
                     (str "[" k "] " joined0)
                     joined0)
            cased (if (:uppercase? box) (str/upper-case joined) joined)
            sized (if-let [w (:width attrs)]
                    (pad-visible cased w (:align attrs))
                    cased)
            styled (if (and (not= border :none) (some? (:tone ir)))
                     sized
                     (tui-wrap-ansi sized box ir opts))
            [py px] (:pad box)
            boxed (if (not= border :none)
                    (render-tui-boxed border styled px color? (:fg box))
                    (let [indented (if (and (not row?) (pos? px))
                                     (indent-lines styled px)
                                     styled)]
                      (if (and (not row?) (pos? py))
                        (let [blank (apply str (repeat py "\n"))]
                          (str blank indented blank))
                        indented)))]
        boxed)

      (sequential? node)
      (str/join "\n" (map #(render-tui-node % opts depth) (flatten-hiccup-children node)))

      :else (str node))))

(defn render-tui
  "Render a Loom Hiccup tree with `:look` specs into ANSI (or plain) terminal text.
   Options: `{:color? bool, :palette :workstation|:loom|:ledger|:reactor, :truecolor? bool}`."
  [tree & [opts]]
  (let [m (if (map? opts) opts {})
        color? (if (contains? m :color?) (:color? m) (tui-color?))
        truecolor? (if (contains? m :truecolor?) (:truecolor? m) (tui-truecolor?))]
    (render-tui-node tree {:color? color?
                           :palette (:palette m)
                           :truecolor? truecolor?} 0)))

;; ── 3c. Zero-Copy Iolist TUI Emitter (`render-tui-iolist` / `print-tui!`) ──
;; Emits a nested iolist (vectors of strings) without intermediate `str/join`
;; allocations on every tree node, flushing in one `ec.sys/write-iolist` call.

(defn- interpose-iolist [sep items]
  (if (empty? items)
    []
    (loop [i 1
           acc (transient [(nth items 0)])]
      (if (>= i (count items))
        (persistent! acc)
        (recur (inc i) (-> acc (conj! sep) (conj! (nth items i))))))))

(defn- render-tui-iolist-node [node opts depth]
  (cond
    (nil? node) []
    (string? node) node
    (number? node) (str node)
    (keyword? node) (name node)

    (and (vector? node) (keyword? (first node)))
    (let [tag (first node)
          has-attrs? (map? (second node))
          attrs (if has-attrs? (second node) {})
          raw-children (if has-attrs? (subvec node 2) (subvec node 1))
          children (flatten-hiccup-children raw-children)
          look0 (:look attrs)
          ir0 (if look0 (normalize-ir look0 {:depth depth}) {})
          ir (if-let [dt (:data-tui-tone attrs)] (assoc ir0 :tone dt) ir0)
          box (:box (emit-tui ir))
          border (tui-box-border ir)
          [py px] (:pad box)]
      ;; Bordered cards, padded blocks, fixed-width cells, or uppercase labels
      ;; delegate to the layout-exact string node; pure containers stay zero-copy iolists!
      (if (or (not= border :none)
              (:width attrs)
              (:uppercase? box)
              (pos? py)
              (pos? px))
        (render-tui-node node opts depth)
        (let [rendered (mapv #(render-tui-iolist-node % opts depth) children)
              row? (or (= :row (:layout ir)) (= tag :row) (= tag :span))
              sep (if row?
                    (apply str (repeat (tui-row-gap ir tag) " "))
                    (tui-stack-sep ir))
              non-empty (if row?
                          (filterv #(not (or (= % "") (= % []))) rendered)
                          rendered)
              body (if (empty? sep)
                     non-empty
                     (interpose-iolist sep non-empty))
              with-key (if-let [k (:data-tui-key attrs)]
                         [(str "[" k "] ") body]
                         body)
              prefix (tui-sgr box ir opts)]
          (if (empty? prefix)
            with-key
            [prefix with-key ansi-reset]))))

    (sequential? node)
    (interpose-iolist "\n" (mapv #(render-tui-iolist-node % opts depth)
                                  (flatten-hiccup-children node)))

    :else (str node)))

(defn render-tui-iolist
  "Render a Loom Hiccup tree into a nested iolist (zero intermediate joins for containers)."
  [tree & [opts]]
  (let [m (if (map? opts) opts {})
        color? (if (contains? m :color?) (:color? m) (tui-color?))
        truecolor? (if (contains? m :truecolor?) (:truecolor? m) (tui-truecolor?))]
    (render-tui-iolist-node tree {:color? color?
                                  :palette (:palette m)
                                  :truecolor? truecolor?} 0)))

(defn print-tui!
  "Render a Loom Hiccup tree and flush directly to stdout in one `ec.sys/write-iolist` call."
  [tree & [opts]]
  (let [io (render-tui-iolist tree opts)]
    (ec.sys/write-iolist [io "\n"])))

;; ── 4. QML Target ───────────────────────────────────────────────────────────

(def ^:private qml-space-px
  {:none 0 :hair 2 :tight 6 :related 10 :group 16 :section 24})

(def ^:private qml-radius-px
  {:none 0 :control 7 :surface 10 :editorial 14 :pill 999 :round 999})

(def ^:private qml-tone-color
  {:neutral {:bg "\"#f5f0e8\"" :border "\"#e4dcd0\"" :fg "\"#1e1b18\""}
   :accent  {:bg "Theme.accentSoft" :border "Theme.accentLine" :fg "Theme.accentInk"}
   :success {:bg "\"#e7f6ec\"" :border "\"#b7e0c5\"" :fg "\"#1d5e35\""}
   :warning {:bg "\"#fdf5df\"" :border "\"#ebd292\"" :fg "\"#6b4b12\""}
   :danger  {:bg "\"#fceae8\"" :border "\"#ebb5af\"" :fg "\"#7a221d\""}
   :info    {:bg "\"#e8f2fc\"" :border "\"#b6d3f0\"" :fg "\"#1d4d7a\""}})

(defn- qml-px [v]
  (cond
    (keyword? v) (get qml-space-px v 10)
    (number? v) v
    (vector? v) (get qml-space-px (first v) 8)
    :else 8))

(defn emit-qml [spec & [opts]]
  (let [ir (normalize-ir spec opts)
        tone-m (when-let [t (:tone ir)] (get qml-tone-color t))
        bg (cond
             tone-m (:bg tone-m)
             (= :card (:surface ir)) "Theme.surface"
             (= :raised (:surface ir)) "Theme.surface"
             (= :subtle (:surface ir)) "Theme.surfaceSubtle"
             :else "\"transparent\"")
        border-c (cond
                   (= :none (:border ir)) nil
                   tone-m (:border tone-m)
                   (= :subtle (:border ir)) "Theme.lineSubtle"
                   (= :default (:border ir)) "Theme.line"
                   (= :ink (:border ir)) "Theme.ink"
                   :else nil)
        rad (get qml-radius-px (or (:radius ir) :none) 0)
        pad-px (qml-px (:pad ir))
        gap-px (qml-px (or (:gap ir) :none))
        layout-el (case (:layout ir) :row "RowLayout" :grid "GridLayout" "ColumnLayout")
        lines (atom ["Rectangle {" (str "  color: " bg) (str "  radius: " rad)])
        _ (when border-c
            (swap! lines conj "  border.width: 1")
            (swap! lines conj (str "  border.color: " border-c)))
        _ (when (:grow ir)
            (swap! lines conj "  Layout.fillWidth: true"))
        _ (swap! lines conj (str "  " layout-el " {"))
        _ (swap! lines conj (str "    anchors.fill: parent; anchors.margins: " pad-px))
        _ (when (pos? gap-px) (swap! lines conj (str "    spacing: " gap-px)))
        _ (when (and (= :grid (:layout ir)) (number? (:cols ir)))
            (swap! lines conj (str "    columns: " (:cols ir))))
        _ (swap! lines conj "  }")
        _ (swap! lines conj "}")]
    {:target :qml :ir ir :code (str/join "\n" @lines)}))

;; ── 5. Unified Multi-Target Dispatch ────────────────────────────────────────

(defn emit-all [spec & [opts]]
  (let [ir (normalize-ir spec opts)]
    {:ir ir :css (emit-css ir opts) :typst (emit-typst ir opts)
     :tui (emit-tui ir opts) :qml (emit-qml ir opts)}))
