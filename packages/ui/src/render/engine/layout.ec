;; Resolve Loom declarations and CLI surface looks to measured boxes.
;; The terminal measures in cells and the framebuffer in physical pixels.
(ns ^:native ui.render.engine.layout
  (:require [clojure.string :as str]
            [ui.render.engine.surface :as surface]
            [ui.render.engine.geometry :as geom]
            [ui.input.text :as editor]
            [ui.style :as look]
            [ui.style.font :as font]
            [ui.style.protocols :as proto]
            [ui.behavior.state :as fact]
            [ui.style.theme :as theme]
            [ui.components :as parts]
            [ui.patterns :as motif]
            [ui.style.systems :as systems]))

;; ── Code surfaces ───────────────────────────────────────────────────────────
;;
;; A `[:code-surface {:rows [...] :gutter n}]` part draws text a program has
;; already styled: each row is {:n "12" :cur? bool :runs [[text ink fill bold?] …]}
;; where ink and fill are role keywords (see `ui.style.theme/code-ink`). Layout
;; records the rows and columns each surface really got, so the program can
;; window its text to what fits.

(defonce code-viewports (atom {}))

;; ── Default Target Metrics ──────────────────────────────────────────────────

(def tui-metrics
  {:unit :cell
   :cell-px [8 16]
   :style :tui
   :proportional? false
   :char-w 1
   :line-h 1
   :space {:none 0 :hair 0 :tight 1 :related 1 :group 1 :section 2}
   :pad   {:none 0 :hair 0 :tight 0 :related 1 :group 1 :section 1}
   :type-scale {:display 1 :title 1 :heading 1 :body 1 :small 1 :mono 1 :mono-label 1}
   :border-size 1})

(def gui-retro-metrics
  {:unit :px
   :style :retro
   :proportional? false
   :char-w 8
   :line-h 18
   :space {:none 0 :hair 2 :tight 5 :related 8 :group 12 :section 18}
   :pad   {:none 0 :hair 3 :tight 5 :related 8 :group 12 :section 16}
   :type-scale {:display 2 :title 2 :heading 1 :body 1 :small 1 :mono 1 :mono-label 1}
   :border-size 1})

(def gui-modern-metrics
  {:unit :px
   :style :modern
   :proportional? true
   :char-w 8
   :line-h 21
   :space {:none 0 :hair 3 :tight 6 :related 10 :group 14 :section 22}
   :pad   {:none 0 :hair 4 :tight 7 :related 11 :group 15 :section 20}
   :font-spec (theme/font-specs :loom)
   :type-scale {:display 2 :title 2 :heading 1 :body 1 :small 1 :mono 1 :mono-label 1}
   :border-size 1})

(def gui-metrics gui-modern-metrics)

(defn- scale-map [m sc]
  (reduce (fn [acc [k v]] (assoc acc k (theme/scale-px v sc))) {} (vec m)))

(defn scale-metrics
  "Scale a pixel `metrics` map cleanly by HiDPI factor `scale` (e.g. 1.0, 1.5, 2.0)
   so FreeType fonts, padding, gaps, borders, and icons render at native physical DPI."
  [metrics scale]
  (let [sc (max 1.0 (double (or scale 1.0)))
        d  (- sc 1.0)]
    (if (or (= (:unit metrics) :cell) (and (>= d -0.01) (<= d 0.01)))
      (assoc metrics :scale 1.0)
      (let [fs (when-let [fmap (:font-spec metrics)]
                 (reduce (fn [acc [k [fk px lh]]]
                           (assoc acc k [fk (theme/scale-px px sc) (theme/scale-px lh sc)]))
                         {}
                         (vec fmap)))]
        (cond-> (assoc metrics
                       :scale sc
                       :char-w (theme/scale-px (:char-w metrics) sc)
                       :line-h (theme/scale-px (:line-h metrics) sc)
                       :space (scale-map (:space metrics) sc)
                       :pad   (scale-map (:pad metrics) sc)
                       :border-size (theme/scale-px (:border-size metrics) sc))
          fs (assoc :font-spec fs))))))

(defn gui-metrics-for
  ([style-kw] (gui-metrics-for style-kw 1.0))
  ([style-kw scale] (gui-metrics-for style-kw scale :loom))
  ([style-kw scale theme-id]
   (scale-metrics (assoc (if (= style-kw :retro) gui-retro-metrics
                          (assoc gui-modern-metrics :font-spec (theme/font-specs theme-id)))
                         :theme theme-id) scale)))

;; ── Hiccup + Loom IR Normalization ──────────────────────────────────────────

(defn element? [n]
  (and (vector? n) (> (count n) 0) (keyword? (first n))))

(defn- has-attrs? [n]
  (and (> (count n) 1) (map? (nth n 1))))

(defn attrs-of [n]
  (if (has-attrs? n) (nth n 1) {}))

(defn splice-children [cs]
  (reduce (fn [acc c]
            (cond
              (nil? c) acc
              (= c false) acc
              (and (vector? c) (not (element? c)))
              (into acc (splice-children c))
              (list? c)
              (into acc (splice-children (vec c)))
              :else (conj acc c)))
          []
          cs))

(defn children-of [n]
  (let [start (if (has-attrs? n) 2 1)]
    (if (>= start (count n))
      []
      (splice-children (subvec n start)))))

(defn- parse-data-paint [s]
  (when (string? s)
    (let [parts (str/split s "-")]
      (when (= (count parts) 2)
        [(keyword (nth parts 0)) (keyword (nth parts 1))]))))

(defn- intrinsic-layout [tag]
  (case tag
    :dialog {:layout :stack :floating? true}
    :scroll {:layout :stack :scroll? true}
    :textarea {:scroll? true}
    :pre {:type :mono}
    :code {:type :mono :inline true}
    :button {:layout :row :inline true :clickable? true}
    :hr {:hr? true}
    (cond
      (contains? #{:row :header :footer :li} tag) {:layout :row}
      (contains? #{:stack :div :box :section :main :ul} tag) {:layout :stack}
      (contains? #{:span :text :badge} tag) {:inline true}
      :else {})))

(defn- logical-width [metrics w]
  (let [scale (or (:scale metrics) 1)]
    (cond (= :cell (:unit metrics)) (* w (first (:cell-px metrics [8 16])))
          (zero? scale) w
          :else (/ w scale))))

(defn part-facts
  ([attrs] (part-facts attrs nil nil))
  ([attrs key ui]
   (cond-> (set (for [[k v] (fact/read attrs) :when (= v true)] k))
     (and (some? key) (= key (:focus ui))) (conj :focus)
     (and (some? key) (= key (:hover ui))) (conj :hover))))

(defn- loom-ir [attrs metrics]
  (when-let [id (:data-part attrs)]
    (let [kind (keyword id)
          sys (or (:system metrics) (systems/by-id (:theme metrics)))
          unit (:unit sys)
          length (fn [v] (let [n (get (:gaps sys) v v)] (if (number? n) (* unit n) v)))
          extent (fn [v cells] (if (= :cell (:unit metrics)) (max 1 (int (/ (length v) cells))) (length v)))
          key (or (:key attrs) (:id attrs) (:node-path metrics))
          facts (part-facts attrs key (:interaction metrics))
          cache (:part-looks metrics)
          paint-pair (or (when (vector? (:paint attrs)) (:paint attrs))
                         (parse-data-paint (:data-paint attrs)))
          context {:container-width (or (:container-width metrics)
                                        (when-let [w (:offered-width metrics)] (logical-width metrics w)))
                   :variant (:data-variant attrs)
                   :weight (when paint-pair (second paint-pair))
                   :ancestors (:ancestors metrics)}
          lookup [kind facts context]
          inspection (or (get @cache lookup)
                         (let [match (assoc (look/inspect kind facts (:skin sys) (:viewport-width metrics) context)
                                            :part kind :facts facts :theme (:id sys))]
                           (swap! cache assoc lookup match)
                           match))
          style (:aspects inspection)
          flow (:flow style)
          pad (:pad style)]
      (cond-> (assoc (select-keys style [:cols :container :material :scrim :align :justify :grow :ink :radius :surface :depth :cursor :type :fade :white-space :overflow-wrap
                                          :line-t :line-r :line-b :line-l :border-w :border-style :opacity
                                          :gradient :paint-layers :position :top :right :bottom :left :z
                                          :transform :clip-path :before :after :font-family :font-weight :font-style
                                          :letter-spacing :text-transform :text-decoration :inset-rule :glow :motion])
                     :loom inspection :focus-ring? (boolean (:ring style)))
        (vector? (:paint style)) (assoc :paint (:paint style))
        flow (assoc :layout (cond (= flow :grid) :grid
                                   (contains? #{:inline :row :wrap} flow) :row
                                   :else :stack))
        flow (assoc :inline (= flow :inline))
        (= :fill (:w style)) (assoc :inline false)
        (= flow :wrap) (assoc :wrap true)
        (= flow :none) (assoc :hidden? true)
        (= (:cursor style) :pointer) (assoc :clickable? true)
        (:line style) (assoc :border (:line style))
        (:gap style) (assoc :gap (if (vector? (:gap style)) (mapv length (:gap style)) (length (:gap style))))
        pad (assoc :pad (if (vector? pad) (mapv length pad) (length pad)))
        (= (:type style) :data) (assoc :type :mono)
        (vector? (:tone style)) (assoc :paint (:tone style))
        (number? (:w style)) (assoc :width (extent (:w style) 8))
        (number? (:h style)) (assoc :height (extent (:h style) 16))
        (number? (:min-h style)) (assoc :min-height (extent (:min-h style) 16))
        (number? (:min-w style)) (assoc :min-width (extent (:min-w style) 8))
        (number? (:max-w style)) (assoc :max-w (extent (:max-w style) 8))))))

(defn resolve-ir
  "Normalize Hiccup node attrs (both `ui.render.engine.surface` `:look` and Loom `:paint`/`:flow`/`:surface`)
   into a canonical IR map with nesting-depth `step-down-surface`."
  ([tag attrs surf-depth]
   (resolve-ir tag attrs surf-depth {:field-layouts (atom {}) :part-looks (atom {})}))
  ([tag attrs surf-depth metrics]
   (let [base (intrinsic-layout tag)
         look-ir (surface/parse-look (:look attrs))
         overrides (cond-> {}
                   (:flow attrs)       (assoc :layout (if (= (:flow attrs) :wrap) :row (:flow attrs)))
                   (= :none (:flow attrs)) (assoc :hidden? true)
                   (= :wrap (:flow attrs)) (assoc :wrap true)
                   (:cols attrs)       (assoc :cols (:cols attrs))
                   (:dir attrs)        (assoc :layout (if (= (:dir attrs) :row) :row :stack))
                   (:paint attrs)      (assoc :paint (:paint attrs))
                   (:data-paint attrs) (assoc :paint (parse-data-paint (:data-paint attrs)))
                   (:surface attrs)    (assoc :surface (:surface attrs))
                   (:tone attrs)       (assoc :tone (:tone attrs))
                   (:ink attrs)        (assoc :ink (:ink attrs))
                   (:line attrs)       (assoc :border (:line attrs))
                   (:border attrs)     (assoc :border (:border attrs))
                   (:border-w attrs)   (assoc :border-w (:border-w attrs))
                   (:border-style attrs) (assoc :border-style (:border-style attrs))
                   (:opacity attrs)    (assoc :opacity (:opacity attrs))
                   (:gradient attrs)   (assoc :gradient (:gradient attrs))
                   (:paint-layers attrs) (assoc :paint-layers (:paint-layers attrs))
                   (:position attrs)   (assoc :position (:position attrs))
                   (:top attrs)        (assoc :top (:top attrs))
                   (:right attrs)      (assoc :right (:right attrs))
                   (:bottom attrs)     (assoc :bottom (:bottom attrs))
                   (:left attrs)       (assoc :left (:left attrs))
                   (:z attrs)          (assoc :z (:z attrs))
                   (:transform attrs)  (assoc :transform (:transform attrs))
                   (:clip-path attrs)  (assoc :clip-path (:clip-path attrs))
                   (:radius attrs)     (assoc :radius (:radius attrs))
                   (:material attrs)   (assoc :material (:material attrs))
                   (:motion attrs)     (assoc :motion (:motion attrs))
                   (:before attrs)     (assoc :before (:before attrs))
                   (:after attrs)      (assoc :after (:after attrs))
                   (:font-family attrs) (assoc :font-family (:font-family attrs))
                   (:font-weight attrs) (assoc :font-weight (:font-weight attrs))
                   (:font-style attrs) (assoc :font-style (:font-style attrs))
                   (:letter-spacing attrs) (assoc :letter-spacing (:letter-spacing attrs))
                   (:text-transform attrs) (assoc :text-transform (:text-transform attrs))
                   (:text-decoration attrs) (assoc :text-decoration (:text-decoration attrs))
                   (:gap attrs)        (assoc :gap (:gap attrs))
                   (:pad attrs)        (assoc :pad (:pad attrs))
                   (:grow attrs)       (assoc :grow (:grow attrs))
                   (:align attrs)      (assoc :align (:align attrs))
                   (:justify attrs)    (assoc :justify (:justify attrs))
                   (:width attrs)      (assoc :width (:width attrs))
                   (:w attrs)          (assoc :width (:w attrs))
                   (:height attrs)     (assoc :height (:height attrs))
                   (:h attrs)          (assoc :height (:h attrs))
                   (:max-w attrs)      (assoc :max-w (:max-w attrs))
                   (:scroll attrs)     (assoc :scroll? true))
         merged  (merge base (loom-ir attrs metrics) look-ir overrides)
         stepped (if (and (nil? (:loom merged)) (contains? #{:card :raised :subtle} (:surface merged))
                          (not (contains? #{:button :input :textarea :pre :code :badge :dialog} tag)))
                   (surface/step-down-surface merged surf-depth)
                   merged)]
     stepped)))

;; ── Spacing, Padding, Font Resolution & Proportional Text Measurement ───────

(defn- spacing [metrics role v axis]
  (cond
    (keyword? v) (get-in metrics [role v] 0)
    (not (number? v)) 0
    (= :cell (:unit metrics))
    (let [pitch (max 0 (get (:cell-px metrics [8 16]) axis 0))]
      (if (not= pitch 0) (max 0 (int (+ (if (= role :space) 0.5 0) (/ v pitch)))) 0))
    :else (theme/scale-px v (or (:scale metrics) 1))))

(defn resolve-gap
  ([metrics v] (resolve-gap metrics v :row))
  ([metrics v flow]
   (let [row? (= flow :row)
         size (if (vector? v) (if row? (last v) (first v)) v)]
     (spacing metrics :space size (if row? 0 1)))))

(defn resolve-pad-1 [metrics v] (spacing metrics :pad v 0))

(defn resolve-pad
  "Project CSS padding in top, right, bottom, left order to pixels or cells."
  [metrics v]
  (let [[t r b l] (if (vector? v)
                     (let [[t r b l] v] [t (or r t) (or b t) (or l r t)])
                     [v v v v])]
    [(spacing metrics :pad t 1) (spacing metrics :pad r 0)
     (spacing metrics :pad b 1) (spacing metrics :pad l 0)]))

(defn font-spec-for
  "Return `[font-kind px line-h]` for `ir` under `metrics`."
  [metrics ir]
  (let [ty (or (:type ir) :body)]
    (or (get-in metrics [:font-spec ty])
        ["sans" 14 21])))

(defn text-scale [metrics ir]
  (get-in metrics [:type-scale (or (:type ir) :body)] 1))

(defn- glyph-width [s metrics ir]
  (let [[font size _] (font-spec-for metrics ir)]
    (if-let [measure (:measure-text metrics)]
      (int (+ 0.999 (measure s size)))
      (:w (ec.gfx/measure-text s font size)))))

(defn char-width [metrics ir]
  (if (:proportional? metrics)
    (max 5 (try (glyph-width "M" metrics ir) (catch _ 8)))
    (* (:char-w metrics) (text-scale metrics ir))))

(defn line-height [metrics ir]
  (cond
    (= (:unit metrics) :cell) 1
    (:proportional? metrics)  (nth (font-spec-for metrics ir) 2)
    :else
    (let [sc (text-scale metrics ir)]
      (if (> sc 1) (+ (* 8 sc) 8) (:line-h metrics)))))

(defn measure-str-w
  "Exact width of string `s` in `metrics` units (proportional FreeType in `:modern`)."
  [s metrics ir]
  (let [src (str (or s ""))]
    (if (empty? src)
      0
      (if (:proportional? metrics)
        (try (glyph-width src metrics ir) (catch _ (* (count src) (char-width metrics ir))))
        (* (count src) (char-width metrics ir))))))

(defn wrap-line
  "Word-wrap a single line `s` to fit within `max-chars` characters."
  [s max-chars]
  (let [src (str (or s ""))
        cap (max 1 (int max-chars))
        n   (count src)]
    (if (<= n cap)
      [src]
      (loop [pos 0 out []]
        (if (>= pos n)
          (if (empty? out) [""] out)
          (let [rem-n (- n pos)]
            (if (<= rem-n cap)
              (conj out (subs src pos n))
              (let [slice (subs src pos (+ pos cap))
                    sp-idx (loop [k (dec (count slice))]
                             (cond
                               (<= k 0) -1
                               (= (subs slice k (inc k)) " ") k
                               :else (recur (dec k))))]
                (if (> sp-idx (quot cap 3))
                  (recur (+ pos sp-idx 1) (conj out (subs src pos (+ pos sp-idx))))
                  (recur (+ pos cap) (conj out slice)))))))))))

(defn wrap-line-px
  "Word-wrap a single line `s` to fit within `max-w` pixels using proportional FreeType widths."
  [s max-w metrics ir]
  (let [src (str (or s ""))]
    (if (or (empty? src) (<= (measure-str-w src metrics ir) max-w))
      [src]
      (let [[font px lh] (font-spec-for metrics ir)
            doc (editor/build-doc-layout src {:text-w (max 1 max-w)
                                              :text-style {:font font :px px :lh lh}
                                              :measure-text (:measure-text metrics)})]
        (mapv :text (:vrows doc))))))

(defn split-lines [text] (editor/split-lines text))

(defn wrap-text
  "Split text on newlines and word-wrap each line to `max-w` (chars or px)."
  ([text max-chars]
   (let [raw-lines (split-lines text)]
     (reduce (fn [acc ln] (into acc (wrap-line ln max-chars))) [] raw-lines)))
  ([text max-w metrics ir]
   (if (:proportional? metrics)
     (let [raw-lines (split-lines text)]
       (reduce (fn [acc ln] (into acc (wrap-line-px ln max-w metrics ir))) [] raw-lines))
     (let [cw (max 1 (char-width metrics ir))]
       (wrap-text text (max 1 (quot (max cw max-w) cw)))))))

(defn- has-border? [tag ir metrics]
  (let [b (:border ir)
        s (:surface ir)
        p (:paint ir)
        plain-paint? (and (vector? p) (= (second p) :plain))]
    (cond
      (= b :none) false
      (= s :plain) false
      plain-paint? false
      (:loom ir) (and (some? b) (or (not= :cell (:unit metrics)) (not (:inline ir))))
      (= (:unit metrics) :cell)
      (contains? #{:section :textarea :pre :dialog} tag)
      ;; In modern (shadcn) style, keep plain buttons & inactive segments borderless;
      ;; draw clean 1px hairlines on panels, cards, inputs, dialogs, and soft/bordered controls.
      (= (:style metrics) :modern)
      (or (some? b)
               (contains? #{:card :raised :subtle :field :surface :overlay} s)
               (contains? #{:input :textarea :pre :dialog} tag))
      :else
      (or (some? b)
               (contains? #{:card :raised :subtle :field :surface :overlay} s)
               (contains? #{:button :input :textarea :pre :dialog} tag)))))

(defn- collect-inline-text [children]
  (apply str (map (fn [c] (if (or (string? c) (number? c)) (str c) "")) children)))

(defn- all-text-children? [children]
  (and (> (count children) 0)
       (reduce (fn [ok c] (and ok (not (element? c)))) true children)))

;; ── Pass 1: Tree Normalization + Intrinsic Measurement ──────────────────────

(defn portable-node
  "Read the original portable control tags as Loom parts at either target entry point."
  [node]
  (if (element? node)
    (let [opts (attrs-of node)]
      (case (first node)
        :progress (parts/meter opts)
        :checkbox (parts/check opts)
        :disclosure (parts/fold-toggle opts)
        :icon (motif/icon opts)
        (if-let [kind (and (nil? (:data-part opts)) (get parts/element-kinds (first node)))]
          (into [(first node) (assoc opts :data-part (name kind))] (children-of node))
          node)))
    node))

(declare norm-node)

(defn- norm-kids [kids metrics path depth]
  ;; Preserve source indices and split out overlays / absolute children before measurement.
  (loop [i 0 flow [] floats [] absolutes []]
    (if (>= i (count kids)) [flow floats absolutes]
      (let [child (norm-node (nth kids i) metrics (conj path i) depth)
            ir (:ir child)]
        (cond
          (:hidden? ir) (recur (inc i) flow floats absolutes)
          (:floating? ir) (recur (inc i) flow (conj floats child) absolutes)
          (= :absolute (:position ir)) (recur (inc i) flow floats (conj absolutes child))
          :else (recur (inc i) (conj flow child) floats absolutes))))))

(defn- box-padding [metrics ir bw]
  (let [pad (resolve-pad metrics (:pad ir))]
    (if (or (pos? bw) (not (or (:line-t ir) (:line-r ir) (:line-b ir) (:line-l ir)))) pad
      (mapv (fn [n side]
              (if (and (get ir side) (not= :none (get ir side))) (+ n (:border-size metrics)) n))
            pad [:line-t :line-r :line-b :line-l]))))

(defn- width-limit [metrics ir room]
  (if (number? (:max-w ir)) (min room (theme/scale-px (:max-w ir) (or (:scale metrics) 1))) room))

(defn- norm-node [node metrics path surf-depth]
  (cond
    (or (string? node) (number? node))
    (let [s  (str node)
          ir (assoc (:text-style metrics {}) :inline true)
          lh (line-height metrics ir)]
      {:kind :text :path path :tag :text :attrs {} :ir ir
       :text s :children [] :pad [0 0 0 0] :bw 0 :gap 0
       :pref-w (measure-str-w s metrics ir) :pref-h lh :grow 0})

    (element? node)
    (let [node     (portable-node node)
          attrs    (attrs-of node)
          tag      (case (:data-part attrs) "divider" :hr "scroll-pane" :scroll (first node))
          own      (resolve-ir tag attrs surf-depth (assoc metrics :node-path path))
          inherited (:text-style metrics {})
          ir       (merge (if (:paint own) (dissoc inherited :ink) inherited) own)
          next-d   (if (contains? #{:card :raised :subtle :surface} (:surface ir))
                     (inc surf-depth)
                     surf-depth)
          raw-kids (children-of node)
          bw       (if (has-border? tag ir metrics) (:border-size metrics) 0)
          pad      (box-padding metrics ir bw)
          [pt pr pb pl] pad
          gap      (resolve-gap metrics (:gap ir) (:layout ir))
          grow-v   (let [g (:grow ir)]
                     (cond (number? g) g (= g true) 1 :else 0))
          cw       (char-width metrics ir)
          lh       (line-height metrics ir)
          is-code? (= tag :code-surface)
          is-image? (or (= tag :image) (= tag :img))
          is-path?  (= tag :path)
          is-canvas? (= tag :canvas)
          is-ta?   (or (= tag :textarea) (and (:region-mode attrs) (= :pre-wrap (:white-space ir))))
          is-inp?  (= tag :input)
          is-hr?   (or (= tag :hr) (:hr? ir))
          text-only? (and (not is-ta?) (not is-inp?) (not is-hr?) (not is-image?) (not is-path?) (not is-canvas?)
                          (or (empty? raw-kids) (all-text-children? raw-kids)))]
      (cond
        is-image?
        (let [sc (double (or (:scale metrics) 1.0))
              px? (not= (:unit metrics) :cell)
              [cx-p cy-p] (:cell-px metrics [8 16])
              exp-w (or (:width ir) (:w attrs) 96)
              exp-h (or (:height ir) (:h attrs) 96)
              pw (if px? (theme/scale-px exp-w sc) (max 4 (quot (int exp-w) (max 1 cx-p))))
              ph (if px? (theme/scale-px exp-h sc) (max 2 (quot (int exp-h) (max 1 cy-p))))]
          {:kind :image :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir
           :src (:src attrs) :fit (or (:fit attrs) :cover)
           :alt (or (:alt attrs) (proto/image-source->alt (:src attrs)))
           :pad pad :bw bw :gap 0 :children []
           :pref-w pw :pref-h ph :grow grow-v})

        is-path?
        (let [sc (double (or (:scale metrics) 1.0))
              px? (not= (:unit metrics) :cell)
              [cx-p cy-p] (:cell-px metrics [8 16])
              exp-w (or (:width ir) (:w attrs) 32)
              exp-h (or (:height ir) (:h attrs) 32)
              pw (if px? (theme/scale-px exp-w sc) (max 2 (quot (int exp-w) (max 1 cx-p))))
              ph (if px? (theme/scale-px exp-h sc) (max 1 (quot (int exp-h) (max 1 cy-p))))]
          {:kind :path :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir
           :d (or (:d attrs) (:commands attrs) [])
           :fill (:fill attrs) :stroke (:stroke attrs) :stroke-w (:stroke-w attrs)
           :viewbox (:viewbox attrs)
           :pad pad :bw bw :gap 0 :children []
           :pref-w pw :pref-h ph :grow grow-v})

        is-canvas?
        (let [sc (double (or (:scale metrics) 1.0))
              px? (not= (:unit metrics) :cell)
              [cx-p cy-p] (:cell-px metrics [8 16])
              exp-w (or (:width ir) (:w attrs) 320)
              exp-h (or (:height ir) (:h attrs) 200)
              pw (if px? (theme/scale-px exp-w sc) (max 12 (quot (int exp-w) (max 1 cx-p))))
              ph (if px? (theme/scale-px exp-h sc) (max 3 (quot (int exp-h) (max 1 cy-p))))]
          {:kind :canvas :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir
           :ops (:ops attrs) :shader (:shader attrs) :uniforms (:uniforms attrs)
           :textures (:textures attrs) :render-target (:render-target attrs)
           :camera (:camera attrs)
           :pad pad :bw bw :gap 0 :children []
           :pref-w pw :pref-h ph :grow grow-v})

        is-code?
        (let [rows (or (:rows attrs) [])]
          {:kind :code :path path :key (or (:key attrs) (:id attrs) path)
           :tag tag :attrs attrs :ir ir :rows rows :gutter (or (:gutter attrs) 0)
           :pad pad :bw bw :gap 0 :children []
           :pref-w (+ pl pr (* 2 bw) (* (+ (or (:gutter attrs) 0) 40) cw))
           :pref-h (+ pt pb (* 2 bw) (* (max 1 (count rows)) lh))
           :grow (if (pos? grow-v) grow-v 1)})

        is-hr?
        (let [sc (double (or (:scale metrics) 1.0))]
          {:kind :hr :path path :key (:key attrs) :tag tag :attrs attrs :ir ir
           :pad [0 0 0 0] :bw 0 :gap 0 :children [] :pref-w 0
           :pref-h (if (= (:unit metrics) :cell) 1 (theme/scale-px 2 sc)) :grow 0})

        is-ta?
        (let [val-s (str (or (:value attrs) (collect-inline-text raw-kids) ""))
              rows  (max (if (:region-mode attrs) 1 3) (or (:rows attrs) 8))]
          {:kind :textarea :path path :key (or (:key attrs) (:id attrs) path)
           :tag tag :attrs attrs :ir ir :value val-s
           :pad pad :bw bw :gap 0 :children []
           :pref-w (+ pl pr (* 2 bw) (* 24 cw))
           :pref-h (+ pt pb (* 2 bw) (* rows lh))
           :grow (if (:region-mode attrs) 0 (if (pos? grow-v) grow-v 1))})

        is-inp?
        (let [val-s (str (or (:value attrs) ""))
              ph    (str (or (:placeholder attrs) ""))
              shown (if (empty? val-s) ph val-s)
              cols  (max 10 (or (:cols attrs) (max 14 (+ (count shown) 2))))]
          {:kind :input :path path :key (or (:key attrs) (:id attrs) path)
           :tag tag :attrs attrs :ir ir :value val-s :placeholder ph
           :pad pad :bw bw :gap 0 :children []
           :pref-w (+ pl pr (* 2 bw) (* cols cw))
           :pref-h (+ pt pb (* 2 bw) lh)
           :grow grow-v})

        text-only?
        (let [raw-txt (collect-inline-text raw-kids)
              pre    (when-let [b (:before ir)] (when (string? (:text b)) (:text b)))
              post   (when-let [a (:after ir)] (when (string? (:text a)) (:text a)))
              tc     (or (:text-transform ir)
                         (:transform (theme/type-meta (:system metrics) (:type ir))))
              txt    (font/transform-text (str (or pre "") raw-txt (or post "")) tc)
              lines  (split-lines txt)
              max-w  (reduce (fn [m l] (max m (measure-str-w l metrics ir))) 0 lines)
              n-ln   (max 1 (count lines))
              exp-w  (:width ir)
              exp-h  (:height ir)
              sc     (double (or (:scale metrics) 1.0))
              px?    (not= (:unit metrics) :cell)
              pw     (cond (number? exp-w) (if px? (theme/scale-px exp-w sc) (int exp-w))
                           :else (+ pl pr (* 2 bw) max-w))
              ph     (cond (number? exp-h) (if px? (theme/scale-px exp-h sc) (int exp-h))
                           :else (+ pt pb (* 2 bw) (* n-ln lh)))]
          {:kind :leaf :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir :text txt
           :pad pad :bw bw :gap 0 :children []
           :pref-w (max pw (theme/scale-px (or (:min-width ir) 0) sc)) :pref-h ph :grow grow-v})

        :else
        (let [text-style (cond-> (select-keys ir [:type :ink :fade])
                           (and (:paint ir) (nil? (:ink ir))) (assoc :ink (:paint ir)))
              ;; Most stacks fill the offered width. Resolve their queries on
              ;; the first pass, then reflow only if allocation differed.
              offer (width-limit metrics ir (:offered-width metrics))
              content (max 0 (- (if (number? (:width ir))
                                   (theme/scale-px (:width ir) (or (:scale metrics) 1)) offer)
                                pl pr (* 2 bw)))
              query (when (:container ir) (logical-width metrics content))
              child-metrics (cond-> (assoc metrics :text-style text-style :offered-width content)
                              query (assoc :container-width query)
                              (:loom ir) (update :ancestors (fnil conj []) [(get-in ir [:loom :part]) (get-in ir [:loom :facts])]))
              [kids floats absolutes] (norm-kids raw-kids child-metrics path next-d)
              dir  (or (:layout ir) :stack)
              n-k  (count kids)
              gaps (if (> n-k 1) (* gap (dec n-k)) 0)
              inner-w (if (= dir :row)
                        (+ gaps (reduce (fn [s k] (+ s (:pref-w k))) 0 kids))
                        (reduce (fn [m k] (max m (:pref-w k))) 0 kids))
              inner-h (if (= dir :row)
                        (reduce (fn [m k] (max m (:pref-h k))) 0 kids)
                        (+ gaps (reduce (fn [s k] (+ s (:pref-h k))) 0 kids)))
              exp-w (:width ir)
              exp-h (:height ir)
              sc    (double (or (:scale metrics) 1.0))
              px?   (not= (:unit metrics) :cell)
              pw    (if (number? exp-w) (if px? (theme/scale-px exp-w sc) (int exp-w)) (+ pl pr (* 2 bw) inner-w))
              ph    (if (number? exp-h) (if px? (theme/scale-px exp-h sc) (int exp-h)) (+ pt pb (* 2 bw) inner-h))]
          (cond-> {:kind :container :path path :key (or (:key attrs) (:id attrs))
                   :tag tag :attrs attrs :ir ir :dir dir
                   :pad pad :bw bw :gap gap :children kids :floats floats :absolutes absolutes
                   :pref-w (max pw (theme/scale-px (or (:min-width ir) 0) sc)) :pref-h ph :grow grow-v}
            ;; Resolve descendants once their nearest query container has an
            ;; allocated content width. Share this result across both passes.
            (:container ir)
            (assoc :children-at
                   (memoize (fn [width]
                              (if (= width query) [kids floats absolutes]
                                (norm-kids raw-kids (assoc child-metrics :container-width width) path next-d)))))))))

    :else
    {:kind :text :path path :tag :text :attrs {} :ir {} :text "" :children []
     :pad [0 0 0 0] :bw 0 :gap 0 :pref-w 0 :pref-h 0 :grow 0}))

;; ── Pass 2: Rect Arrangement & Clip Propagation ─────────────────────────────

(defn intersect-rect [[ax ay aw ah] [bx by bw bh]]
  (let [x0 (max ax bx)
        y0 (max ay by)
        x1 (min (+ ax aw) (+ bx bw))
        y1 (min (+ ay ah) (+ by bh))]
    [x0 y0 (max 0 (- x1 x0)) (max 0 (- y1 y0))]))

(defn- share [space weight total]
  (if (not= total 0) (quot (* space weight) total) 0))

(defn- grid-track [metrics index track]
  (let [fixed? (number? track)
        logical (* (:unit (:system metrics)) (if fixed? track (get track :min 0)))
        pitch (first (:cell-px metrics [8 16]))
        minimum (if (= :cell (:unit metrics))
                  (if (pos? pitch) (int (ec.math/ceil (/ logical pitch))) 0)
                  (theme/scale-px logical (or (:scale metrics) 1)))]
    {:index index :minimum (max 1 minimum) :fr (if fixed? 0 (:fr track))}))

;; Reserve tracks whose minimum exceeds their proportional share first.
;; Recompute against the remaining width so rounding never loses the last cell.
(defn- track-widths [room tracks]
  (loop [left room open tracks out (vec (repeat (count tracks) 0))]
    (if (empty? open) out
      (let [total (reduce (fn [sum t] (+ sum (:fr t))) 0 open)
            portion (fn [t] (if (zero? total) 0 (int (/ (* left (:fr t)) total))))
            t (or (some #(when (> (:minimum %) (portion %)) %) open) (first open))
            w (max (:minimum t) (portion t))]
        (recur (- left w) (remove #(= (:index t) (:index %)) open)
               (assoc out (:index t) w))))))

(defn- grid-widths [cols room gap child-count metrics]
  (cond
    (vector? cols)
    (let [n (count cols)
          available (- room (* gap (dec n)))
          tracks (mapv #(grid-track metrics % (nth cols %)) (range n))]
      (when (and (pos? n) (>= available (reduce (fn [sum t] (+ sum (:minimum t))) 0 tracks)))
        (track-widths available tracks)))

    :else
    (let [n (cond
              (integer? cols) cols
              (and (map? cols) (number? (:auto-fit cols)))
              (let [minimum (:minimum (grid-track metrics 0 (:auto-fit cols)))]
                (min child-count (max 1 (share (+ room gap) 1 (+ minimum gap)))))
              :else 0)
          available (- room (* gap (dec n)))]
      (when (<= 1 n available)
        ;; Split on cumulative boundaries so every last pixel is accounted for.
        (mapv #(- (share available (inc %) n) (share available % n)) (range n))))))

(defn- grid-rows [node width metrics]
  (if (not= :grid (:dir node)) node
    (let [ir (:ir node)
          [_ right _ left] (:pad node)
          room (- width left right (* 2 (:bw node)))
          dx (resolve-gap metrics (:gap ir) :row)
          kids (:children node)
          widths (grid-widths (:cols ir) room dx (count kids) metrics)]
      (if-not (seq widths) node
        (let [row (fn [children]
                    {:kind :container :layout-only? true :tag :row :attrs {} :dir :row
                     :ir {:align (or (:align ir) :stretch)}
                     :pad [0 0 0 0] :bw 0 :gap dx :grow 0
                     :children (mapv (fn [k w] (assoc k :pref-w w :grow 0)) children widths)})
              rows (into [] (comp (partition-all (count widths)) (map row)) kids)]
          (assoc node :dir :stack :children rows))))))

(defn- wrap-row [node width metrics]
  (if (and (= :row (:dir node)) (:wrap (:ir node)))
    (let [[_ right _ left] (:pad node)
          room (max 1 (- width left right (* 2 (:bw node))))
          gap (:gap node)
          lines (loop [kids (:children node) line [] used 0 lines []]
                  (if (empty? kids)
                    (conj lines line)
                    (let [child (first kids)
                          basis (if (pos? (:grow child))
                                  (theme/scale-px (get-in child [:ir :min-width] 0) (or (:scale metrics) 1))
                                  (:pref-w child))
                          needed (+ basis (if (empty? line) 0 gap))]
                      (if (and (seq line) (> (+ used needed) room))
                        (recur kids [] 0 (conj lines line))
                        (recur (rest kids) (conj line child) (+ used needed) lines)))))]
      (if (= 1 (count lines)) node
        (assoc node :dir :stack :gap (resolve-gap metrics (get-in node [:ir :gap]) :stack) :children
               (mapv (fn [children]
                       (assoc (dissoc node :children-at :path :floats) :ir (dissoc (:ir node) :wrap)
                              :layout-only? true :key nil :tag :row :attrs {}
                              :children children :grow 0 :bw 0 :pad [0 0 0 0]))
                     lines))))
    node))

(defn- at-width [node width metrics]
  (let [node (if-let [children-at (:children-at node)]
               (let [[_ right _ left] (:pad node)
                     room (max 0 (- width left right (* 2 (:bw node))))
                     logical (logical-width metrics room)
                     [kids floats absolutes] (children-at logical)]
                 (assoc node :children kids :floats floats :absolutes absolutes))
               node)]
    (wrap-row (grid-rows node width metrics) width metrics)))

(defn field-kind
  "The input contract of a measured field. A single-line value can occupy several visual rows."
  [node]
  (case (:tag node) :input :input :textarea :textarea (:kind node)))

(defn- field-layout [node width metrics]
  (when (and (get-in node [:attrs :region-mode]) (= :pre-wrap (get-in node [:ir :white-space])))
    (let [ir (:ir node) [font px _] (font-spec-for metrics ir)
          cache (:field-layouts metrics) key [(:key node) width]]
      (or (get @cache key)
          (let [flow (editor/build-doc-layout (:value node)
                       {:text-w width :text-style {:font font :px px :lh (line-height metrics ir) :ink (:ink ir)}
                        :measure-text (:measure-text metrics)
                        :cell-width (if (:proportional? metrics) nil (char-width metrics ir))})]
            (swap! cache assoc key flow)
            flow)))))

(defn- stack-width [child room metrics]
  (let [ir (:ir child)
        limit (width-limit metrics ir room)
        percentage (get-in child [:attrs :data-width-percent])]
    (min limit
      (cond
        (number? percentage) (quot (* room (max 0 (min 100 percentage))) 100)
        (and (not (:layout-only? child))
             (or (number? (:width ir)) (and (:inline ir) (not (pos? (:grow child)))))) (:pref-w child)
        :else room))))

(declare measure-wrapped-h)

(defn- content-height
  "Given an allocated width `alloc-w`, recompute height for wrapped text containers."
  [node alloc-w metrics]
  (let [node (at-width node alloc-w metrics)
        kind (:kind node)
        [pt pr pb pl] (:pad node)
        bw (:bw node)
        inner-w (max 1 (- alloc-w pl pr (* 2 bw)))]
    (cond
      (number? (:height (:ir node))) (:pref-h node)
      (get-in node [:attrs :region-mode])
      (+ pt pb (* 2 bw) (or (:total-h (field-layout node inner-w metrics)) (line-height metrics (:ir node))))
      (or (= kind :text) (= kind :leaf))
      (let [ir (:ir node)
            lh (line-height metrics ir)
            lines (if (= (:tag node) :button)
                    [(:text node)]
                    (wrap-text (:text node) inner-w metrics ir))]
        (+ pt pb (* 2 bw) (* (max 1 (count lines)) lh)))

      (= kind :container)
      (let [kids (:children node)
            n-k  (count kids)
            gap  (:gap node)]
        (if (= (:dir node) :row)
          (let [total-gaps (if (> n-k 1) (* gap (dec n-k)) 0)
                tot-grow   (reduce (fn [s k] (+ s (:grow k))) 0 kids)
                fixed-w    (reduce (fn [s k] (+ s (if (pos? (:grow k)) 0 (:pref-w k)))) 0 kids)
                avail-grow (max 0 (- inner-w total-gaps fixed-w))
                max-h      (reduce (fn [mh k]
                                     (let [kw (if (pos? (:grow k))
                                                (max 1 (share avail-grow (:grow k) tot-grow))
                                                (max 1 (min inner-w (:pref-w k))))]
                                       (max mh (measure-wrapped-h k kw metrics))))
                                   0
                                   kids)]
            (+ pt pb (* 2 bw) max-h))
          (let [gaps (if (> n-k 1) (* gap (dec n-k)) 0)
                hsum (reduce (fn [acc k]
                               (+ acc (if (pos? (:grow k))
                                        (:pref-h k)
                                        (measure-wrapped-h k (stack-width k inner-w metrics) metrics))))
                             0
                             kids)]
            (+ pt pb (* 2 bw) gaps hsum))))

      :else (:pref-h node))))

(defn- measure-wrapped-h [node width metrics]
  ;; A container is measured by each ancestor and again during arrangement.
  ;; Cache only within this layout pass. Synthetic rows have no stable path.
  (let [cache (:measured-heights metrics)
        key (when-let [path (:path node)] [path width])]
    (or (when key (get @cache key))
        (let [h (content-height node width metrics)
              result (if-let [minimum (get-in node [:ir :min-height])]
                       (max h (theme/scale-px minimum (or (:scale metrics) 1))) h)]
          (when key (swap! cache assoc key result))
          result))))

(defn side-lines
  "Individual border rectangles and roles/specs for both pixel and cell painters."
  [node size]
  (let [[x y w h] (:rect node) ir (:ir node)]
    (when (or (:line-t ir) (:line-b ir) (:line-l ir) (:line-r ir))
      (keep (fn [[side make-rect]]
              (let [line (get ir side)]
                (when (and line (not= :none line))
                  (let [sw (if (and (map? line) (number? (:w line)))
                             (max 1 (int (* (:w line) size)))
                             size)]
                    [(make-rect sw) line]))))
            [[:line-t (fn [sw] [x y w sw])]
             [:line-b (fn [sw] [x (- (+ y h) sw) w sw])]
             [:line-l (fn [sw] [x y sw h])]
             [:line-r (fn [sw] [(- (+ x w) sw) y sw h])]]))))

(defn- arrange-node!
  [node x y w h clip metrics scroll-map root-rect out-atom]
  (let [node (at-width node w metrics)
        kind  (:kind node)
        tag   (:tag node)
        ir    (:ir node)
        attrs (:attrs node)
        [pt pr pb pl] (:pad node)
        bw    (:bw node)
        ix    (+ x bw pl)
        iy    (+ y bw pt)
        iw    (max 0 (- w pl pr (* 2 bw)))
        ih    (max 0 (- h pt pb (* 2 bw)))
        my-clip (intersect-rect clip [x y w h])
        inner-clip (if (or (:scroll? ir) (= kind :textarea) (= kind :input) (= kind :code))
                     (intersect-rect my-clip [ix iy iw ih])
                     my-clip)
        scroll-y (if (and (:scroll? ir) (:key node))
                   (max 0 (or (get scroll-map (:key node)) 0))
                   0)
        cw    (max 1 (char-width metrics ir))
        lh    (line-height metrics ir)
        lines (cond
                (or (= kind :text) (= kind :leaf))
                (if (= tag :button)
                  [(str (or (:text node) ""))]
                  (wrap-text (:text node) (max 1 iw) metrics ir))
                (= kind :textarea)
                (split-lines (:value node))
                :else nil)
        entry {:kind kind :viewport-width (:viewport-width metrics)
               :path (:path node)
               :key  (:key node)
               :tag  tag
               :attrs attrs
               :ir   ir
               :rect [x y w h]
               :inner [ix iy iw ih]
               :clip my-clip
               :parent-clip clip
               :inner-clip inner-clip
               :bw bw
               :text (:text node)
               :src (:src node)
               :fit (:fit node)
               :alt (:alt node)
               :d (:d node)
               :fill (:fill node)
               :stroke (:stroke node)
               :stroke-w (:stroke-w node)
               :viewbox (:viewbox node)
               :ops (:ops node)
               :shader (:shader node)
               :uniforms (:uniforms node)
               :textures (:textures node)
               :render-target (:render-target node)
               :camera (:camera node)
               :value (:value node)
               :field-layout (field-layout node (max 1 iw) metrics)
               :placeholder (:placeholder node)
               :lines lines
               :char-w cw
               :line-h lh
               :scroll-y scroll-y
               :interactive? (boolean (or (:on-click attrs)
                                          (:on-input attrs)
                                          (= kind :textarea)
                                          (= kind :input)
                                          (= tag :button)))}]
    (when-not (:layout-only? node)
      (swap! out-atom conj (if (= kind :code) (assoc entry :rows (:rows node) :gutter (:gutter node)) entry)))
    (when (and (= kind :code) (:key node))
      (swap! code-viewports assoc (:key node)
             {:rows (max 1 (quot ih (max 1 lh))) :cols (max 1 (- (quot iw (max 1 cw)) (:gutter node)))}))
    (when (= kind :container)
      (let [kids      (:children node)
            floats    (:floats node)
            n-k       (count kids)
            dir       (:dir node)
            gap       (:gap node)
            align     (:align ir)
            justify   (:justify ir)]
        (when (pos? n-k)
          (if (= dir :row)
            ;; ── Horizontal Flex Row ──────────────────────────────────────
            (let [total-gaps (* gap (dec n-k))
                  tot-grow   (reduce (fn [s k] (+ s (:grow k))) 0 kids)
                  fixed-w    (reduce (fn [s k] (+ s (if (pos? (:grow k)) 0 (:pref-w k)))) 0 kids)
                  avail-grow (max 0 (- iw total-gaps fixed-w))
                  widths     (mapv (fn [k]
                                     (if (pos? (:grow k))
                                       (max 0 (share avail-grow (:grow k) tot-grow))
                                       (min iw (:pref-w k))))
                                   kids)
                  used-w     (+ total-gaps (reduce + 0 widths))
                  extra-w    (max 0 (- iw used-w))
                  start-x    (case justify
                               :center (+ ix (quot extra-w 2))
                               :end    (+ ix extra-w)
                               ix)
                  step-extra (if (and (= justify :between) (> n-k 1) (zero? tot-grow))
                               (share extra-w 1 (dec n-k))
                               0)]
              (loop [i 0 cx start-x]
                (when (< i n-k)
                  (let [k   (nth kids i)
                        kw  (nth widths i)
                        kh0 (if (or (pos? (:grow k)) (= (:height (:ir k)) :full) (= align :stretch) (= (:kind k) :textarea) (:scroll? (:ir k)))
                              ih
                              (min ih (measure-wrapped-h k (max 1 kw) metrics)))
                        kh  (if (and (= align nil) (= (:kind k) :container) (pos? (:grow k))) ih kh0)
                        ky  (case align
                              :center (+ iy (quot (max 0 (- ih kh)) 2))
                              :end    (+ iy (max 0 (- ih kh)))
                              iy)]
                    (arrange-node! k cx ky kw kh inner-clip metrics scroll-map root-rect out-atom)
                    (recur (inc i) (+ cx kw gap step-extra))))))

            ;; ── Vertical Flex Stack ──────────────────────────────────────
            (let [total-gaps (* gap (dec n-k))
                  tot-grow   (reduce (fn [s k] (+ s (:grow k))) 0 kids)
                  fixed-hs   (mapv (fn [k]
                                     (if (pos? (:grow k))
                                       0
                                       (measure-wrapped-h k (max 1 (stack-width k iw metrics)) metrics)))
                                   kids)
                  fixed-sum  (reduce + 0 fixed-hs)
                  avail-grow (max 0 (- ih total-gaps fixed-sum))
                  heights    (mapv (fn [i]
                                     (let [k (nth kids i)]
                                       (if (pos? (:grow k))
                                         (max 1 (share avail-grow (:grow k) tot-grow))
                                         (nth fixed-hs i))))
                                   (range n-k))
                  scroll-px  (if (= (:unit metrics) :cell) scroll-y (* scroll-y lh))]
              (loop [i 0 cy (- iy scroll-px)]
                (when (< i n-k)
                  (let [k  (nth kids i)
                        kh (nth heights i)
                        kw (stack-width k iw metrics)
                        kx (case align
                             :center (+ ix (quot (max 0 (- iw kw)) 2))
                             :end    (+ ix (max 0 (- iw kw)))
                             ix)]
                    (arrange-node! k kx cy kw kh inner-clip metrics scroll-map root-rect out-atom)
                    (recur (inc i) (+ cy kh gap))))))))
        ;; ── Positioned Absolute Children (`:position :absolute`) ──────────
        (let [sc (double (or (:scale metrics) 1.0))
              px? (not= (:unit metrics) :cell)
              resolve-off (fn [v dim]
                            (cond
                              (nil? v) nil
                              (number? v) (if px? (theme/scale-px v sc) (int v))
                              (and (string? v) (str/ends-with? v "%"))
                              (int (* dim (/ (ec.str/parse-float (subs v 0 (dec (count v)))) 100.0)))
                              :else nil))]
          (doseq [ab (:absolutes node)]
            (let [air (:ir ab)
                  l-off (resolve-off (:left air) w)
                  r-off (resolve-off (:right air) w)
                  t-off (resolve-off (:top air) h)
                  b-off (resolve-off (:bottom air) h)
                  aw (cond
                       (and l-off r-off (nil? (:width air))) (max 1 (- w l-off r-off))
                       (pos? (:pref-w ab)) (:pref-w ab)
                       :else (max 1 w))
                  ah (cond
                       (and t-off b-off (nil? (:height air))) (max 1 (- h t-off b-off))
                       :else (max 1 (measure-wrapped-h ab aw metrics)))
                  ax (cond
                       (some? l-off) (+ x l-off)
                       (some? r-off) (+ x (- w r-off aw))
                       :else x)
                  ay (cond
                       (some? t-off) (+ y t-off)
                       (some? b-off) (+ y (- h b-off ah))
                       :else y)]
              (arrange-node! ab ax ay aw ah my-clip metrics scroll-map root-rect out-atom))))
        ;; ── Floating Overlays (e.g. centered :dialog modal!) ──────────────
        (let [[rx ry rw rh] root-rect
              sc (double (or (:scale metrics) 1.0))]
          (doseq [fl floats]
            (let [raw-mw (or (:max-w (:ir fl)) (if (= (:unit metrics) :cell) 68 560))
                  eff-mw (if (= (:unit metrics) :cell) raw-mw (theme/scale-px raw-mw sc))
                  margin (if (= (:unit metrics) :cell) 4 (theme/scale-px 64 sc))
                  mw     (min (max 24 (- rw margin)) eff-mw)
                  mh     (min (max 10 (- rh margin))
                              (measure-wrapped-h fl mw metrics))
                  fx     (+ rx (quot (max 0 (- rw mw)) 2))
                  fy     (+ ry (quot (max 0 (- rh mh)) 4))]
              (arrange-node! fl fx fy mw mh root-rect metrics scroll-map root-rect out-atom))))))))

(defn- with-loom-looks [metrics vw]
  (assoc metrics :field-layouts (atom {}) :part-looks (atom {}) :measured-heights (atom {})
         :system (systems/by-id (:theme metrics)) :offered-width vw :viewport-width (logical-width metrics vw)))

(defn layout-popover
  "Place a content-sized tree at a pointer, flipping at the viewport edges."
  [tree [x y] vw vh metrics]
  (let [metrics (with-loom-looks metrics vw)
        node (norm-node tree metrics [] 0)
        w (min vw (:pref-w node))
        h (min vh (measure-wrapped-h node w metrics))
        anchor (fn [at size limit] (max 0 (min (- limit size) (if (> (+ at size) limit) (- at size) at))))
        viewport [0 0 vw vh]
        out (atom [])]
    (when-not (get-in node [:ir :hidden?])
      (arrange-node! node (anchor x w vw) (anchor y h vh) w h viewport metrics {} viewport out))
    @out))

(defn layout-in
  "Lay out a tree inside a rectangle in surface coordinates."
  ([hiccup rect metrics scroll-map] (layout-in hiccup rect metrics scroll-map nil))
  ([hiccup rect metrics scroll-map document-scroll]
   (let [[x y w h] rect metrics (with-loom-looks metrics w)
         norm (norm-node hiccup metrics [] 0) out (atom [])
         natural (when (or (nil? h) (some? document-scroll)) (measure-wrapped-h norm w metrics))
         viewport-h (or h natural)
         height (max viewport-h (or natural 0))
         top (- y (min (- height viewport-h) (max 0 (or document-scroll 0))))
         clip [x y w viewport-h]]
     (when-not (get-in norm [:ir :hidden?])
       (arrange-node! norm x top w height clip metrics (or scroll-map {}) clip out))
     (let [arranged @out]
       (if (some #(number? (:z (:ir %))) arranged)
         (vec (map second (sort-by (fn [[idx nd]] [(or (:z (:ir nd)) 0) idx])
                                   (map-indexed vector arranged))))
         arranged)))))

(defn layout-tree
  ([hiccup vw vh metrics] (layout-tree hiccup vw vh metrics {}))
  ([hiccup vw vh metrics scroll-map]
   (layout-in hiccup [0 0 vw vh] metrics scroll-map)))

;; ── Hit-Testing & Focus Traversal ───────────────────────────────────────────

(defn point-in-rect? [px py [rx ry rw rh]]
  (and (>= px rx) (< px (+ rx rw))
       (>= py ry) (< py (+ ry rh))))

(defn- unmap-point [nd px py]
  (if-let [tr (:transform (:ir nd))]
    (let [[rx ry rw rh] (:rect nd)
          cx (+ rx (* 0.5 rw))
          cy (+ ry (* 0.5 rh))
          m (if (and (vector? tr) (= 6 (count tr)) (every? number? tr)) tr (geom/transform tr))
          inv (geom/invert m)]
      (if inv
        (let [[lx ly] (geom/point inv [(- px cx) (- py cy)])]
          [(+ lx cx) (+ ly cy)])
        [px py]))
    [px py]))

(defn hit-test
  "Return the topmost interactive laid-out node under `(px, py)` (respecting clips, z-order, and 2D transforms)."
  [nodes px py]
  (loop [i (dec (count nodes))]
    (if (< i 0)
      nil
      (let [nd (nth nodes i)
            [ux uy] (unmap-point nd px py)]
        (if (and (:interactive? nd)
                 (point-in-rect? ux uy (:rect nd))
                 (point-in-rect? px py (:clip nd)))
          nd
          (recur (dec i)))))))

(defn hit-scroll
  "Return the topmost scrollable node under `(px, py)`."
  [nodes px py]
  (loop [i (dec (count nodes))]
    (if (< i 0)
      nil
      (let [nd (nth nodes i)]
        (if (and (:scroll? (:ir nd))
                 (:key nd)
                 (point-in-rect? px py (:rect nd))
                 (point-in-rect? px py (:clip nd)))
          nd
          (recur (dec i)))))))

(defn focusable-keys [nodes]
  (vec (keep (fn [nd]
               (when (and (:interactive? nd) (:key nd))
                 (:key nd)))
             nodes)))

(defn next-focus [nodes cur-key delta]
  (let [ks (focusable-keys nodes)
        n  (count ks)]
    (if (zero? n)
      nil
      (let [idx (loop [i 0]
                  (cond
                    (>= i n) -1
                    (= (nth ks i) cur-key) i
                    :else (recur (inc i))))
            nxt (if (< idx 0) 0 (mod (+ idx delta n) n))]
        (nth ks nxt)))))

;; ── Shared Text-Input / Multiline Textarea Cursor & Edit Controller ─────────

(defn clamp-cursor [text pos] (editor/clamp-offset text pos))
(defn cursor->line-col [text pos] (editor/offset->line-col text pos))
(defn line-col->cursor [text line col] (editor/line-col->offset text line col))

(defn edit-text [text cursor ev multiline?] (editor/edit-text text cursor ev multiline?))
