;; Resolve Loom declarations and CLI surface looks to measured boxes.
;; The terminal measures in cells and the framebuffer in physical pixels.
(ns ec.ui.layout
  (:require [clojure.string :as str]
            [ec.surface :as surface]
            [loom.look :as look]
            [loom.fact :as fact]
            [ec.ui.theme :as theme]
            [loom.parts :as parts]
            [loom.motif :as motif]
            [loom.systems :as systems]))

;; ── Default Target Metrics ──────────────────────────────────────────────────

(def tui-metrics
  {:unit :cell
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

(defn- scale-px [v sc]
  (if (zero? v) 0 (max 1 (int (+ 0.5 (* (double v) sc))))))

(defn- scale-map [m sc]
  (reduce (fn [acc [k v]] (assoc acc k (scale-px v sc))) {} (vec m)))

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
                           (assoc acc k [fk (scale-px px sc) (scale-px lh sc)]))
                         {}
                         (vec fmap)))]
        (cond-> (assoc metrics
                       :scale sc
                       :char-w (scale-px (:char-w metrics) sc)
                       :line-h (scale-px (:line-h metrics) sc)
                       :space (scale-map (:space metrics) sc)
                       :pad   (scale-map (:pad metrics) sc)
                       :border-size (scale-px (:border-size metrics) sc))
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

(defn- tag-defaults [tag]
  (case tag
    :row        {:layout :row}
    :stack      {:layout :stack}
    :div        {:layout :stack}
    :box        {:layout :stack}
    :section    {:layout :stack}
    :main       {:layout :stack}
    :header     {:layout :row :align :center}
    :footer     {:layout :row :align :center}
    :scroll     {:layout :stack :scroll? true}
    :dialog     {:layout :stack :floating? true :surface :overlay :border :normal
                 :radius :editorial :pad :group :gap :related}
    :h1         {:type :display :inline false}
    :h2         {:type :title :inline false}
    :h3         {:type :heading :inline false}
    :p          {:type :body :inline false}
    :pre        {:type :mono :surface :sunken :pad :related :radius :control :border :subtle}
    :code       {:type :mono :surface :inset :pad [:hair :tight] :radius :control :inline true}
    :button     {:layout :row :align :center :surface :surface :border :subtle
                 :pad [:hair :related] :radius :control :inline true :clickable? true}
    :badge      {:layout :row :align :center :radius :pill :pad [:hair :tight] :inline true}
    :input      {:surface :field :border :normal :pad [:tight :related] :radius :control :type :mono}
    :textarea   {:surface :field :border :subtle :pad :related :radius :control :type :mono :scroll? true :grow true}
    :hr         {:hr? true :border :subtle}
    :span       {:inline true}
    :text       {:inline true}
    :ul         {:layout :stack :gap :tight}
    :li         {:layout :row :gap :tight}
    {}))

(defn- loom-ir [attrs metrics]
  (when-let [id (:data-part attrs)]
    (let [kind (keyword id)
          sys (systems/by-id (:theme metrics))
          unit (:unit sys)
          length (fn [v] (if (number? v) (* unit v) v))
          extent (fn [v cells] (if (= :cell (:unit metrics)) (max 1 (int (/ (length v) cells))) (length v)))
          facts (set (for [[k v] (fact/read attrs) :when (= v true)] k))
          cache (:part-looks metrics)
          resolve (fn [held]
                    (let [k [kind held]]
                      (or (get @cache k)
                          (let [v (look/resolved kind held (:skin sys))] (swap! cache assoc k v) v))))
          style (resolve facts)
          hover (when (= :pointer (:cursor style)) (resolve (conj facts :hover)))
          focus (when (or hover (= (:surface style) :field)) (resolve (conj facts :focus)))
          flow (:flow style)
          pad (:pad style)]
      (cond-> (select-keys style [:align :justify :grow :ink :radius :surface :depth :cursor :type])
        focus (assoc :focus-ring? (:ring focus))
        (:surface hover) (assoc :hover-surface (:surface hover))
        (vector? (:paint style)) (assoc :paint (:paint style))
        flow (assoc :layout (if (contains? #{:inline :row :wrap} flow) :row :stack))
        (= flow :inline) (assoc :inline true)
        (= flow :wrap) (assoc :wrap true)
        (= (:cursor style) :pointer) (assoc :clickable? true)
        (:line style) (assoc :border (:line style))
        (:gap style) (assoc :gap (length (:gap style)))
        pad (assoc :pad (if (vector? pad) (mapv length pad) (length pad)))
        (= (:type style) :data) (assoc :type :mono)
        (vector? (:tone style)) (assoc :paint (:tone style))
        (number? (:w style)) (assoc :width (extent (:w style) 8))
        (number? (:h style)) (assoc :height (extent (:h style) 16))
        (number? (:min-w style)) (assoc :min-width (extent (:min-w style) 8))
        (number? (:max-w style)) (assoc :max-w (extent (:max-w style) 8))))))

(defn resolve-ir
  "Normalize Hiccup node attrs (both `ec.surface` `:look` and Loom `:paint`/`:flow`/`:surface`)
   into a canonical IR map with nesting-depth `step-down-surface`."
  ([tag attrs surf-depth]
   (resolve-ir tag attrs surf-depth {:part-looks (atom {})}))
  ([tag attrs surf-depth metrics]
   (let [defaults (tag-defaults tag)
         base (if (:data-part attrs)
                (select-keys defaults [:layout :floating? :scroll? :inline :hr? :clickable?])
                defaults)
         look-ir (surface/parse-look (:look attrs))
         overrides (cond-> {}
                   (:flow attrs)       (assoc :layout (if (= (:flow attrs) :wrap) :row (:flow attrs)))
                   (:dir attrs)        (assoc :layout (if (= (:dir attrs) :row) :row :stack))
                   (:paint attrs)      (assoc :paint (:paint attrs))
                   (:data-paint attrs) (assoc :paint (parse-data-paint (:data-paint attrs)))
                   (:surface attrs)    (assoc :surface (:surface attrs))
                   (:tone attrs)       (assoc :tone (:tone attrs))
                   (:ink attrs)        (assoc :ink (:ink attrs))
                   (:line attrs)       (assoc :border (:line attrs))
                   (:border attrs)     (assoc :border (:border attrs))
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
         stepped (if (and (contains? #{:card :raised :subtle} (:surface merged))
                          (not (contains? #{:button :input :textarea :pre :code :badge :dialog} tag)))
                   (surface/step-down-surface merged surf-depth)
                   merged)]
     stepped)))

;; ── Spacing, Padding, Font Resolution & Proportional Text Measurement ───────

(defn resolve-gap [metrics v]
  (cond
    (nil? v) 0
    (number? v) (if (= (:unit metrics) :cell) (max 0 (int (quot (+ v 4) 8))) (int v))
    (keyword? v) (get-in metrics [:space v] 0)
    :else 0))

(defn resolve-pad-1 [metrics v]
  (cond
    (nil? v) 0
    (number? v) (if (= (:unit metrics) :cell) (max 0 (int (quot (+ v 4) 8))) (int v))
    (keyword? v) (get-in metrics [:pad v] 0)
    :else 0))

(defn resolve-pad
  "Returns `[top right bottom left]`."
  [metrics v]
  (cond
    (nil? v) [0 0 0 0]
    (vector? v)
    (case (count v)
      1 (let [a (resolve-pad-1 metrics (nth v 0))] [a a a a])
      2 (let [y (resolve-pad-1 metrics (nth v 0))
              x (resolve-pad-1 metrics (nth v 1))] [y x y x])
      4 [(resolve-pad-1 metrics (nth v 0))
         (resolve-pad-1 metrics (nth v 1))
         (resolve-pad-1 metrics (nth v 2))
         (resolve-pad-1 metrics (nth v 3))]
      [0 0 0 0])
    :else
    (let [a (resolve-pad-1 metrics v)] [a a a a])))

(defn font-spec-for
  "Return `[font-kind px line-h]` for `ir` under `metrics`."
  [metrics ir]
  (let [ty (or (:type ir) :body)]
    (or (get-in metrics [:font-spec ty])
        ["sans" 14 21])))

(defn text-scale [metrics ir]
  (get-in metrics [:type-scale (or (:type ir) :body)] 1))

(defn char-width [metrics ir]
  (if (:proportional? metrics)
    (let [[fk px _] (font-spec-for metrics ir)
          m (try (ec.gfx/measure-text "M" fk px) (catch _ {:w 8}))]
      (max 5 (or (:w m) 8)))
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
        (let [[fk px _] (font-spec-for metrics ir)]
          (try (:w (ec.gfx/measure-text src fk px))
               (catch _ (* (count src) (char-width metrics ir)))))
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
      (let [words (str/split src " ")
            n     (count words)]
        (loop [i 0 cur "" out []]
          (if (>= i n)
            (if (empty? cur) (if (empty? out) [""] out) (conj out cur))
            (let [w    (nth words i)
                  cand (if (empty? cur) w (str cur " " w))]
              (if (or (empty? cur) (<= (measure-str-w cand metrics ir) max-w))
                (recur (inc i) cand out)
                (recur (inc i) w (conj out cur))))))))))

(defn split-lines
  "Split `text` on `\"\\n\"`, preserving EVERY empty line including trailing newlines
   (unlike `clojure.string/split` which strips trailing empty strings)."
  [text]
  (let [s (str (or text ""))
        n (count s)]
    (loop [start 0 out []]
      (let [idx (str/index-of s "\n" start)]
        (if (nil? idx)
          (conj out (subs s start n))
          (recur (inc idx) (conj out (subs s start idx))))))))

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
        node))
    node))

(defn- norm-node [node metrics path surf-depth]
  (cond
    (or (string? node) (number? node))
    (let [s  (str node)
          ir {:inline true}
          lh (line-height metrics ir)]
      {:kind :text :path path :tag :text :attrs {} :ir ir
       :text s :children [] :pad [0 0 0 0] :bw 0 :gap 0
       :pref-w (measure-str-w s metrics ir) :pref-h lh :grow 0})

    (element? node)
    (let [node     (portable-node node)
          attrs    (attrs-of node)
          tag      (case (:data-part attrs) "divider" :hr "scroll-pane" :scroll (first node))
          ir       (resolve-ir tag attrs surf-depth metrics)
          next-d   (if (contains? #{:card :raised :subtle :surface} (:surface ir))
                     (inc surf-depth)
                     surf-depth)
          raw-kids (children-of node)
          bw       (if (has-border? tag ir metrics) (:border-size metrics) 0)
          pad      (if (and (= (:unit metrics) :cell)
                            (contains? #{:button :badge} tag))
                     [0 1 0 1]
                     (resolve-pad metrics (:pad ir)))
          [pt pr pb pl] pad
          gap      (resolve-gap metrics (:gap ir))
          grow-v   (let [g (:grow ir)]
                     (cond (number? g) g (= g true) 1 :else 0))
          cw       (char-width metrics ir)
          lh       (line-height metrics ir)
          is-ta?   (= tag :textarea)
          is-inp?  (= tag :input)
          is-hr?   (or (= tag :hr) (:hr? ir))
          text-only? (and (not is-ta?) (not is-inp?) (not is-hr?)
                          (or (empty? raw-kids) (all-text-children? raw-kids)))]
      (cond
        is-hr?
        (let [sc (double (or (:scale metrics) 1.0))]
          {:kind :hr :path path :key (:key attrs) :tag tag :attrs attrs :ir ir
           :pad [0 0 0 0] :bw 0 :gap 0 :children [] :pref-w 0
           :pref-h (if (= (:unit metrics) :cell) 1 (scale-px 2 sc)) :grow 0})

        is-ta?
        (let [val-s (str (or (:value attrs) (collect-inline-text raw-kids) ""))
              rows  (max 3 (or (:rows attrs) 8))]
          {:kind :textarea :path path :key (or (:key attrs) (:id attrs) path)
           :tag tag :attrs attrs :ir ir :value val-s
           :pad pad :bw bw :gap 0 :children []
           :pref-w (+ pl pr (* 2 bw) (* 24 cw))
           :pref-h (+ pt pb (* 2 bw) (* rows lh))
           :grow (if (pos? grow-v) grow-v 1)})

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
        (let [txt    (collect-inline-text raw-kids)
              lines  (split-lines txt)
              max-w  (reduce (fn [m l] (max m (measure-str-w l metrics ir))) 0 lines)
              n-ln   (max 1 (count lines))
              exp-w  (:width ir)
              exp-h  (:height ir)
              sc     (double (or (:scale metrics) 1.0))
              px?    (not= (:unit metrics) :cell)
              pw     (cond (number? exp-w) (if px? (scale-px exp-w sc) (int exp-w))
                           :else (+ pl pr (* 2 bw) max-w))
              ph     (cond (number? exp-h) (if px? (scale-px exp-h sc) (int exp-h))
                           :else (+ pt pb (* 2 bw) (* n-ln lh)))]
          {:kind :leaf :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir :text txt
           :pad pad :bw bw :gap 0 :children []
           :pref-w (max pw (scale-px (or (:min-width ir) 0) sc)) :pref-h ph :grow grow-v})

        :else
        (let [kids (loop [i 0 acc []]
                     (if (>= i (count raw-kids))
                       acc
                       (recur (inc i)
                              (conj acc (norm-node (nth raw-kids i) metrics (conj path i) next-d)))))
              ;; Floating overlays (e.g. :dialog) do not contribute to parent flow size
              flow-kids (vec (remove (fn [k] (:floating? (:ir k))) kids))
              dir  (or (:layout ir) :stack)
              n-k  (count flow-kids)
              gaps (if (> n-k 1) (* gap (dec n-k)) 0)
              inner-w (if (= dir :row)
                        (+ gaps (reduce (fn [s k] (+ s (:pref-w k))) 0 flow-kids))
                        (reduce (fn [m k] (max m (:pref-w k))) 0 flow-kids))
              inner-h (if (= dir :row)
                        (reduce (fn [m k] (max m (:pref-h k))) 0 flow-kids)
                        (+ gaps (reduce (fn [s k] (+ s (:pref-h k))) 0 flow-kids)))
              exp-w (:width ir)
              exp-h (:height ir)
              sc    (double (or (:scale metrics) 1.0))
              px?   (not= (:unit metrics) :cell)
              pw    (if (number? exp-w) (if px? (scale-px exp-w sc) (int exp-w)) (+ pl pr (* 2 bw) inner-w))
              ph    (if (number? exp-h) (if px? (scale-px exp-h sc) (int exp-h)) (+ pt pb (* 2 bw) inner-h))]
          {:kind :container :path path :key (or (:key attrs) (:id attrs))
           :tag tag :attrs attrs :ir ir :dir dir
           :pad pad :bw bw :gap gap :children kids
           :pref-w (max pw (scale-px (or (:min-width ir) 0) sc)) :pref-h ph :grow grow-v})))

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

(defn- wrap-row [node width]
  (if (and (= :row (:dir node)) (:wrap (:ir node)))
    (let [[_ right _ left] (:pad node)
          room (max 1 (- width left right (* 2 (:bw node))))
          gap (:gap node)
          lines (loop [kids (:children node) line [] used 0 lines []]
                  (if (empty? kids)
                    (conj lines line)
                    (let [child (first kids)
                          needed (+ (:pref-w child) (if (empty? line) 0 gap))]
                      (if (and (seq line) (> (+ used needed) room))
                        (recur kids [] 0 (conj lines line))
                        (recur (rest kids) (conj line child) (+ used needed) lines)))))]
      (if (= 1 (count lines)) node
        (assoc node :dir :stack :children
               (mapv (fn [children]
                       (assoc node :ir (dissoc (:ir node) :wrap) :key nil :tag :row :attrs {}
                              :children children :grow 0 :bw 0 :pad [0 0 0 0]))
                     lines))))
    node))

(defn- measure-wrapped-h
  "Given an allocated width `alloc-w`, recompute height for wrapped text containers."
  [node alloc-w metrics]
  (let [node (wrap-row node alloc-w)
        kind (:kind node)
        [pt pr pb pl] (:pad node)
        bw (:bw node)
        inner-w (max 1 (- alloc-w pl pr (* 2 bw)))]
    (cond
      (number? (:height (:ir node))) (:pref-h node)
      (or (= kind :text) (= kind :leaf))
      (let [ir (:ir node)
            lh (line-height metrics ir)
            lines (if (= (:tag node) :button)
                    [(:text node)]
                    (wrap-text (:text node) inner-w metrics ir))]
        (+ pt pb (* 2 bw) (* (max 1 (count lines)) lh)))

      (= kind :container)
      (let [kids (vec (remove (fn [k] (:floating? (:ir k))) (:children node)))
            n-k  (count kids)
            gap  (:gap node)]
        (if (= (:dir node) :row)
          (let [total-gaps (if (> n-k 1) (* gap (dec n-k)) 0)
                tot-grow   (reduce (fn [s k] (+ s (:grow k))) 0 kids)
                fixed-w    (reduce (fn [s k] (+ s (if (pos? (:grow k)) 0 (:pref-w k)))) 0 kids)
                avail-grow (max 0 (- inner-w total-gaps fixed-w))
                max-h      (reduce (fn [mh k]
                                     (let [kw (if (pos? (:grow k))
                                                (max 1 (quot (* avail-grow (:grow k)) (max 1 tot-grow)))
                                                (max 1 (min inner-w (:pref-w k))))]
                                       (max mh (measure-wrapped-h k kw metrics))))
                                   0
                                   kids)]
            (+ pt pb (* 2 bw) max-h))
          (let [gaps (if (> n-k 1) (* gap (dec n-k)) 0)
                hsum (reduce (fn [acc k]
                               (+ acc (if (pos? (:grow k))
                                        (:pref-h k)
                                        (measure-wrapped-h k inner-w metrics))))
                             0
                             kids)]
            (+ pt pb (* 2 bw) gaps hsum))))

      :else (:pref-h node))))

(defn- arrange-node!
  [node x y w h clip metrics scroll-map root-rect out-atom]
  (let [node (wrap-row node w)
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
        inner-clip (if (or (:scroll? ir) (= kind :textarea) (= kind :input))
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
                  (wrap-text (:text node) (max cw iw) metrics ir))
                (= kind :textarea)
                (split-lines (:value node))
                :else nil)
        entry {:kind kind
               :path (:path node)
               :key  (:key node)
               :tag  tag
               :attrs attrs
               :ir   ir
               :rect [x y w h]
               :inner [ix iy iw ih]
               :clip my-clip
               :inner-clip inner-clip
               :bw bw
               :text (:text node)
               :value (:value node)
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
    (swap! out-atom conj entry)
    (when (= kind :container)
      (let [all-kids  (:children node)
            kids      (vec (remove (fn [k] (:floating? (:ir k))) all-kids))
            floats    (vec (filter (fn [k] (:floating? (:ir k))) all-kids))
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
                                       (max 0 (quot (* avail-grow (:grow k)) (max 1 tot-grow)))
                                       (min iw (:pref-w k))))
                                   kids)
                  used-w     (+ total-gaps (reduce + 0 widths))
                  extra-w    (max 0 (- iw used-w))
                  start-x    (case justify
                               :center (+ ix (quot extra-w 2))
                               :end    (+ ix extra-w)
                               ix)
                  step-extra (if (and (= justify :between) (> n-k 1) (zero? tot-grow))
                               (quot extra-w (dec n-k))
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
                                       (measure-wrapped-h k (max 1 iw) metrics)))
                                   kids)
                  fixed-sum  (reduce + 0 fixed-hs)
                  avail-grow (max 0 (- ih total-gaps fixed-sum))
                  heights    (mapv (fn [i]
                                     (let [k (nth kids i)]
                                       (if (pos? (:grow k))
                                         (max 1 (quot (* avail-grow (:grow k)) (max 1 tot-grow)))
                                         (nth fixed-hs i))))
                                   (range n-k))
                  scroll-px  (if (= (:unit metrics) :cell) scroll-y (* scroll-y lh))]
              (loop [i 0 cy (- iy scroll-px)]
                (when (< i n-k)
                  (let [k  (nth kids i)
                        kh (nth heights i)
                        kw (cond
                             (number? (:data-width-percent (:attrs k)))
                             (quot (* iw (max 0 (min 100 (:data-width-percent (:attrs k))))) 100)
                             (and (:inline (:ir k)) (not (pos? (:grow k)))) (min iw (:pref-w k))
                             :else iw)
                        kx (case align
                             :center (+ ix (quot (max 0 (- iw kw)) 2))
                             :end    (+ ix (max 0 (- iw kw)))
                             ix)]
                    (arrange-node! k kx cy kw kh inner-clip metrics scroll-map root-rect out-atom)
                    (recur (inc i) (+ cy kh gap))))))))
        ;; ── Floating Overlays (e.g. centered :dialog modal!) ──────────────
        (let [[rx ry rw rh] root-rect
              sc (double (or (:scale metrics) 1.0))]
          (doseq [fl floats]
            (let [raw-mw (or (:max-w (:ir fl)) (if (= (:unit metrics) :cell) 68 560))
                  eff-mw (if (= (:unit metrics) :cell) raw-mw (scale-px raw-mw sc))
                  margin (if (= (:unit metrics) :cell) 4 (scale-px 64 sc))
                  mw     (min (max 24 (- rw margin)) eff-mw)
                  mh     (min (max 10 (- rh margin))
                              (measure-wrapped-h fl mw metrics))
                  fx     (+ rx (quot (max 0 (- rw mw)) 2))
                  fy     (+ ry (quot (max 0 (- rh mh)) 4))]
              (arrange-node! fl fx fy mw mh root-rect metrics scroll-map root-rect out-atom))))))))

(defn- with-loom-looks [metrics]
  (assoc metrics :part-looks (atom {})))

(defn layout-popover
  "Place a content-sized tree at a pointer, flipping at the viewport edges."
  [tree [x y] vw vh metrics]
  (let [metrics (with-loom-looks metrics)
        node (norm-node tree metrics [] 0)
        w (min vw (:pref-w node))
        h (min vh (measure-wrapped-h node w metrics))
        anchor (fn [at size limit] (max 0 (min (- limit size) (if (> (+ at size) limit) (- at size) at))))
        viewport [0 0 vw vh]
        out (atom [])]
    (arrange-node! node (anchor x w vw) (anchor y h vh) w h viewport metrics {} viewport out)
    @out))

(defn layout-tree
  "Lay out a Hiccup tree into a flat pre-order vector of positioned render nodes."
  ([hiccup vw vh metrics] (layout-tree hiccup vw vh metrics {}))
  ([hiccup vw vh metrics scroll-map]
   (let [metrics (with-loom-looks metrics)
         norm (norm-node hiccup metrics [] 0)
         out  (atom [])
         rr   [0 0 vw vh]]
     (arrange-node! norm 0 0 vw vh rr metrics (or scroll-map {}) rr out)
     @out)))

;; ── Hit-Testing & Focus Traversal ───────────────────────────────────────────

(defn point-in-rect? [px py [rx ry rw rh]]
  (and (>= px rx) (< px (+ rx rw))
       (>= py ry) (< py (+ ry rh))))

(defn hit-test
  "Return the topmost interactive laid-out node under `(px, py)` (respecting clips)."
  [nodes px py]
  (loop [i (dec (count nodes))]
    (if (< i 0)
      nil
      (let [nd (nth nodes i)]
        (if (and (:interactive? nd)
                 (point-in-rect? px py (:rect nd))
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

(defn clamp-cursor [text pos]
  (max 0 (min (count (str (or text ""))) (int (or pos 0)))))

(defn cursor->line-col
  "Convert linear char offset `pos` in `text` to `{:line L :col C}`."
  [text pos]
  (let [s   (str (or text ""))
        p   (clamp-cursor s pos)
        pre (subs s 0 p)
        lns (split-lines pre)]
    {:line (max 0 (dec (count lns)))
     :col  (if (empty? lns) 0 (count (last lns)))}))

(defn line-col->cursor
  "Convert `{:line L :col C}` back to linear char offset in `text`."
  [text line col]
  (let [s   (str (or text ""))
        lns (split-lines s)
        n   (count lns)
        l   (max 0 (min (dec n) (int line)))]
    (loop [i 0 off 0]
      (if (= i l)
        (+ off (max 0 (min (count (nth lns l)) (int col))))
        (recur (inc i) (+ off (count (nth lns i)) 1))))))

(defn edit-text
  "Apply a portable key event to `{:text s :cursor pos}`.
   Returns `{:text s' :cursor pos' :changed? bool}`."
  [text cursor ev multiline?]
  (let [s   (str (or text ""))
        n   (count s)
        pos (clamp-cursor s cursor)
        k   (:key ev)
        ch  (:ch ev)
        ctl (:ctrl? ev)]
    (cond
      (and (= k :char) (string? ch) (not ctl))
      {:text (str (subs s 0 pos) ch (subs s pos n))
       :cursor (+ pos (count ch))
       :changed? true}

      (and (= k :enter) multiline?)
      {:text (str (subs s 0 pos) "\n" (subs s pos n))
       :cursor (+ pos 1)
       :changed? true}

      (= k :tab)
      (if multiline?
        {:text (str (subs s 0 pos) "  " (subs s pos n))
         :cursor (+ pos 2)
         :changed? true}
        {:text s :cursor pos :changed? false})

      (= k :backspace)
      (if (pos? pos)
        {:text (str (subs s 0 (dec pos)) (subs s pos n))
         :cursor (dec pos)
         :changed? true}
        {:text s :cursor 0 :changed? false})

      (= k :delete)
      (if (< pos n)
        {:text (str (subs s 0 pos) (subs s (inc pos) n))
         :cursor pos
         :changed? true}
        {:text s :cursor pos :changed? false})

      (= k :left)
      {:text s :cursor (max 0 (dec pos)) :changed? false}

      (= k :right)
      {:text s :cursor (min n (inc pos)) :changed? false}

      (and (= k :up) multiline?)
      (let [{:keys [line col]} (cursor->line-col s pos)]
        {:text s :cursor (line-col->cursor s (max 0 (dec line)) col) :changed? false})

      (and (= k :down) multiline?)
      (let [{:keys [line col]} (cursor->line-col s pos)]
        {:text s :cursor (line-col->cursor s (inc line) col) :changed? false})

      (or (= k :home) (and ctl (= ch "a")))
      (let [{:keys [line]} (cursor->line-col s pos)]
        {:text s :cursor (line-col->cursor s line 0) :changed? false})

      (or (= k :end) (and ctl (= ch "e")))
      (let [{:keys [line]} (cursor->line-col s pos)
            lns (split-lines s)
            ln  (if (< line (count lns)) (nth lns line) "")]
        {:text s :cursor (line-col->cursor s line (count ln)) :changed? false})

      :else
      {:text s :cursor pos :changed? false})))
