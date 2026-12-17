;; Shared projection from Loom controls into browser markup and event attributes.
(ns ^:native ui.render.web (:require [ui.render.engine.surface :as surface]
                                  [ui.render.engine.layout :as layout]
                                  [ui.render.engine.geometry :as geom]
                                  [ui.render.input :as km]
                                  [ui.style :as look]
                                  [ui.style.protocols :as proto]
                                  [ui.style.theme :as theme]
                                  [clojure.string :as str]))

;; Default for callers of the single-argument compiler. Sessions pass their
;; own palette so simultaneous page renders never change each other's colors.
(defonce theme-id (atom :loom))

(defn- palette [id] [(theme/get-theme id :light) (theme/get-theme id :dark)])

(defn- color [[light dark] resolve]
  (let [a (resolve light) b (resolve dark)]
    (when (or a b)
      (if (= a b) (theme/rgb->hex a)
        (str "light-dark(" (theme/rgb->hex a) "," (theme/rgb->hex b) ")")))))

(declare normalize-web-node)

(defn- popover->html
  "A card floating by cell (row, col) of a code surface: below the cell, or
   above it in the lower half. It never takes the mouse."
  [{:keys [row col body rows interactive?]} gutter colors]
  ;; the code is set at 14px/1.45 with 0.6em-wide cells (see the <pre> below)
  (let [lh 20.3 cw 8.4
        above? (and rows (> row (- rows 14)))
        left (int (* cw (+ gutter (max 0 (- col 2)))))]
    [:div {:class (if interactive? "ec-pop ec-menu" "ec-pop") :data-pop "1"
           :style (str "position:absolute;left:min(" left "px, calc(100% - 48ch));"
                       (if above?
                         (str "bottom:calc(100% - " (int (- (* lh row) 4)) "px);")
                         (str "top:" (int (+ (* lh (inc row)) 4)) "px;")))}
     (normalize-web-node body colors)]))

(defn- code-surface->html
  "A `:code-surface` as a <pre>: one div per row, one span per run, colored
   from the theme's code roles. It owns the keyboard when it has `:on-key`;
   `:on-hover-cell`, `:on-scroll` and `:on-paste` report the mouse, the wheel
   and the clipboard; `:popover` floats a card by a cell."
  [attrs colors]
  (let [ink-css (fn [role] (color colors #(theme/code-ink % role)))
        fill-css (fn [role] (when role (color colors #(theme/code-fill % role))))
        g (or (:gutter attrs) 0)]
    (into (into [:pre (cond-> {:class "ec-code" :tabindex "0" :data-gutter (str g)
                         :data-code-key (let [k (:key attrs)] (if (keyword? k) (name k) (str (or k "code"))))
                         :style (str "margin:0;flex:1;min-width:0;overflow:hidden;white-space:pre;position:relative;"
                                     "font:14px/1.45 ui-monospace,'JetBrains Mono','DejaVu Sans Mono',monospace;"
                                     "background:" (if (= :sunken (:surface attrs)) (fill-css :past) "var(--s-base)")
                                     ";outline:none")}
                  (:on-key attrs) (assoc :data-ev-key (pr-str (:on-key attrs)))
                  (:on-click-cell attrs) (assoc :data-ev-cell (pr-str (:on-click-cell attrs)))
                  (:on-hover-cell attrs) (assoc :data-ev-hover (pr-str (:on-hover-cell attrs)))
                  (:on-scroll attrs) (assoc :data-ev-scroll (pr-str (:on-scroll attrs)))
                  (:on-paste attrs) (assoc :data-ev-paste (pr-str (:on-paste attrs)))
                  (:on-menu-cell attrs) (assoc :data-ev-menu (pr-str (:on-menu-cell attrs)))
                  (:on-double-cell attrs) (assoc :data-ev-dbl (pr-str (:on-double-cell attrs))))]
          (map-indexed
            (fn [i r]
              (into [:div (cond-> {:data-row (str i)}
                            (:fill r) (assoc :style (str "background:" (fill-css (:fill r)))))
                     [:span {:style (str "color:" (ink-css (if (:cur? r) :gutter-cur :gutter))
                                        (when-let [m (:mark r)] (str ";box-shadow:inset 3px 0 0 " (ink-css m))))
                            :data-gutter-row "1"}
                      (let [n (str (or (:n r) ""))] (str (apply str (repeat (max 0 (- g 1 (count n))) " ")) n " "))]]
                    (map (fn [[txt ink fill bold?]]
                           [:span {:style (str "color:" (ink-css ink)
                                               (when-let [f (fill-css fill)] (str ";background:" f))
                                               (when bold? ";font-weight:700"))}
                            (str txt)])
                         (:runs r))))
            (:rows attrs)))
          (when-let [pop (:popover attrs)] [(popover->html (update pop :rows (fn [n] (or n (count (:rows attrs))))) g colors)]))))

(defn- norm-web-tag [tag]
  (case tag
    :row    :div
    :stack  :div
    :box    :div
    :scroll :div
    :text   :span
    :badge  :span
    tag))

(defn- plain-style
  "Inline CSS for a plain portable element (no `:look`, no Loom part): the
   same attributes the terminal and GPU layouts read — flow, gap, padding,
   width, grow, surface, ink, paint — so a tree looks alike on every target."
  [tag attrs colors]
  (let [ir (layout/resolve-ir tag attrs 0)
        c (mapv #(theme/resolve-node-colors % ir false false) colors)
        px (fn [v] (cond (number? v) (str v "px") (= v :tight) "4px" (= v :related) "8px" (= v :group) "12px" :else "0"))
        pad (:pad attrs)
        pads (cond (vector? pad) (str/join " " (map px (let [[t r b l] pad] [t (or r t) (or b t) (or l r t)])))
                   pad (px pad) :else nil)]
    (str/join ";"
      (remove nil?
        [(case (:layout ir)
           :none "display:none"
           :grid (str "display:grid;" (when-let [cols (:cols ir)] ((:cols look/aspects) cols)))
           :row (str "display:flex;flex-direction:row;align-items:" (if (= :stretch (:align attrs)) "stretch" "baseline"))
           :stack "display:flex;flex-direction:column" nil)
         (when (:wrap ir) "flex-wrap:wrap")
         (when-let [v (:gap attrs)] (str "gap:" (if (vector? v) (str/join " " (map px v)) (px v))))
         (when pads (str "padding:" pads))
         (when (number? (:width attrs)) (str "width:" (:width attrs) "px;flex:none;box-sizing:border-box"))
         (when-let [g (:grow attrs)] (when (or (= g true) (and (number? g) (pos? g))) "flex-grow:1;min-width:0;min-height:0"))
         (when (or (:surface attrs) (:paint attrs)) (when-let [bg (color c :bg)] (str "background:" bg)))
         (when-let [pl (or (:paint-layers attrs) (:gradient attrs))]
           (str "background:" (proto/paint-value->css pl)))
         (when (or (:ink attrs) (:paint attrs)) (str "color:" (color c :fg)))
         (when (number? (:opacity attrs)) (str "opacity:" (:opacity attrs)))
         (when-let [bw (:border-w attrs)] ((:border-w look/aspects) bw))
         (when-let [bs (:border-style attrs)] ((:border-style look/aspects) bs))
         (when-let [pos (:position attrs)] ((:position look/aspects) pos))
         (when (some? (:top attrs)) ((:top look/aspects) (:top attrs)))
         (when (some? (:right attrs)) ((:right look/aspects) (:right attrs)))
         (when (some? (:bottom attrs)) ((:bottom look/aspects) (:bottom attrs)))
         (when (some? (:left attrs)) ((:left look/aspects) (:left attrs)))
         (when (some? (:z attrs)) ((:z look/aspects) (:z attrs)))
         (when-let [tr (:transform attrs)] ((:transform look/aspects) tr))
         (when-let [cp (:clip-path attrs)] ((:clip-path look/aspects) cp))
         (when-let [ls (:letter-spacing attrs)] ((:letter-spacing look/aspects) ls))
         (when-let [tt (:text-transform attrs)] ((:text-transform look/aspects) tt))
         (when-let [td (:text-decoration attrs)] ((:text-decoration look/aspects) td))
         (when-let [r (:radius attrs)] ((:radius look/aspects) r))
         (when (:bold? (first c)) "font-weight:600")
         (when (:fade attrs) "opacity:.75")
         (case (:type attrs)
           :mono "font-family:ui-monospace,'JetBrains Mono','DejaVu Sans Mono',monospace;font-size:.93em"
           :caption "font-size:11.5px;letter-spacing:.06em;font-weight:600"
           :title "font-size:17px;font-weight:700;letter-spacing:-.01em"
           :small "font-size:12.5px"
           nil)
         (when (:chip attrs)
           (str "display:inline-block;min-width:1.7em;box-sizing:border-box;text-align:center;padding:0 6px;"
                "border-radius:5px;font:600 12px/1.7 ui-monospace,'JetBrains Mono',monospace;"
                "box-shadow:inset 0 -1px 0 rgba(0,0,0,.28);white-space:pre"))
         (when (:pill attrs) "display:inline-block;padding:0 8px;border-radius:999px;font-size:11px;font-weight:650;letter-spacing:.05em;line-height:1.7")
         (when (:rounded attrs) "border-radius:7px")
         (when (= :auto (:overflow attrs)) "overflow-y:auto;min-height:0;scrollbar-width:thin")
         (when (:inline-code attrs) "padding:0 4px;border-radius:4px;background:rgba(127,127,127,.16)")
         (when-let [v (:align attrs)] ((:align look/aspects) v))
         (when-let [v (:justify attrs)] ((:justify look/aspects) v))
         (when (= :full (:height attrs)) "height:100vh;box-sizing:border-box")
         (when (number? (:max-height attrs)) (str "max-height:" (:max-height attrs) "vh;flex-shrink:0;box-sizing:border-box"))
         (when (= tag :span) (if (:nowrap attrs) "white-space:pre" "white-space:pre-wrap"))]))))

(defn- normalize-web-node [node colors]
  (cond
    (nil? node) nil
    (= node false) nil
    (or (string? node) (number? node)) (str node)
    (and (layout/element? node) (= :code-surface (first node)))
    (code-surface->html (layout/attrs-of node) colors)

    (and (layout/element? node) (= :image (first node)))
    (let [attrs (layout/attrs-of node)
          fit (name (or (:fit attrs) :cover))
          rad (:radius attrs)
          src (or (proto/image-source->web (:src attrs)) "")
          alt (or (:alt attrs) (proto/image-source->alt (:src attrs)))
          st (str/join ";"
               (remove nil?
                 [(str "object-fit:" fit)
                  (when (number? (:w attrs)) (str "width:" (:w attrs) "px"))
                  (when (number? (:h attrs)) (str "height:" (:h attrs) "px"))
                  (when rad ((:radius look/aspects) rad))
                  (when (number? (:opacity attrs)) (str "opacity:" (:opacity attrs)))
                  (when-let [tr (:transform attrs)] ((:transform look/aspects) tr))
                  (:style attrs)]))]
      [:img (cond-> {:src src :alt alt :style st}
              (:key attrs) (assoc :data-key (name (:key attrs))))])

    (and (layout/element? node) (= :path (first node)))
    (let [attrs (layout/attrs-of node)
          w (or (:w attrs) 32)
          h (or (:h attrs) 32)
          [vx vy vw vh] (or (:viewbox attrs) [0 0 w h])
          d-str (let [d (:d attrs)] (if (string? d) d (geom/path-data (or d []))))
          fill (if (:fill attrs) (proto/color-expr->css (:fill attrs)) "none")
          stroke (if (:stroke attrs) (proto/color-expr->css (:stroke attrs)) "none")]
      [:svg (cond-> {:viewBox (str vx " " vy " " vw " " vh) :width (str w) :height (str h)
                     :style (str/join ";" (remove nil? [(when (number? (:opacity attrs)) (str "opacity:" (:opacity attrs)))
                                                        (when-let [tr (:transform attrs)] ((:transform look/aspects) tr))]))}
              (:key attrs) (assoc :data-key (name (:key attrs))))
       [:path (cond-> {:d d-str :fill fill :stroke stroke}
                (:stroke-w attrs) (assoc :stroke-width (str (:stroke-w attrs))))]])

    (and (layout/element? node) (= :canvas (first node)))
    (let [attrs (layout/attrs-of node)
          w (or (:w attrs) 320)
          h (or (:h attrs) 200)]
      [:canvas (cond-> {:width (str w) :height (str h)
                        :data-ec-canvas "1"
                        :style (str "width:" w "px;height:" h "px;display:block")}
                 (:key attrs) (assoc :data-key (name (:key attrs))))])

    (layout/element? node)
    (let [node (layout/portable-node node)
          raw-tag (first node)
          attrs   (layout/attrs-of node)
          cols    (when (and (:data-part attrs) (not (contains? #{:input :textarea} raw-tag))) (:cols attrs))
          kids    (layout/children-of node)
          tag     (norm-web-tag raw-tag)
          k-str     (when-let [k (or (:key attrs) (:id attrs))]
                      (if (keyword? k) (name k) (str k)))
          base-look (let [l (:look attrs)
                          ir (when l (surface/parse-look l))]
                      (cond
                        (or (vector? (:cols ir)) (map? (:cols ir))) (update ir :cols look/columns-css)
                        (and (= raw-tag :row) (nil? l)) [:row]
                        (and (= raw-tag :stack) (nil? l)) [:stack]
                        (and (= raw-tag :scroll) (nil? l)) [:stack {:grow true}]
                        :else l))
          a1        (-> (dissoc attrs :key :paint :flow :dir :surface :tone :ink :line :border :chip :pill :rounded :nowrap :fade :inline-code :overflow
                                :gap :pad :grow :align :justify :width :w :height :h
                                :max-w :scroll :on-click :on-input :on-keydown.enter :value)
                        (cond->
                          base-look (assoc :look base-look)
                          (or cols (= :grid (:flow attrs))) (dissoc :cols)
                          cols (assoc :style (str (when-let [s (:style attrs)] (str s ";")) ((:cols look/aspects) cols)))
                          (:live/region attrs) (dissoc :live/region)
                          (:live/region attrs) (assoc :data-live-region (ec.data.json/encode (:live/region attrs)))
                          k-str (assoc :data-key k-str :id (or (:id attrs) (str "ec-" k-str)))
                          (and (nil? (:look attrs)) (nil? (:data-part attrs))
                               (or (:flow attrs) (contains? #{:row :stack :span} raw-tag)))
                          (assoc :style (plain-style raw-tag attrs colors) :look nil)
                          (= raw-tag :scroll) (assoc :data-ec-scroll "1")
                          (:on-click attrs) (assoc :data-ev-click (pr-str (:on-click attrs)))
                          (:on-input attrs) (assoc :data-ev-input (pr-str (:on-input attrs)))
                          (:on-keydown.enter attrs) (assoc :data-ev-enter (pr-str (:on-keydown.enter attrs)))
                          (and (= tag :input) (contains? attrs :value)) (assoc :value (str (:value attrs)))))
          kids'     (if (and (= tag :textarea) (contains? attrs :value))
                      [(str (:value attrs))]
                      (mapv #(normalize-web-node % colors) kids))]
      (into [tag a1] kids'))
    :else (str node)))

(defn compile-tree
  ([tree] (compile-tree tree @theme-id))
  ([tree id] (surface/compile-tree (normalize-web-node tree (palette id)))))

(defn shortcuts
  "Keyboard actions the browser sends to the shared application reducer.
   The browser owns field editing, focus traversal and window lifetime."
  []
  (into {} (for [ctx [:global :palette]]
             [ctx (into {} (for [[chord action] (get (km/list-bindings) ctx)
                                 :when (not (contains? #{:app/quit :focus/next :focus/prev} action))]
                             [chord (pr-str (if (vector? action) action [action]))]))])))

(defn base-css
  "What every page drawn from plain portable elements shares: a pressable
   element shows it can be pressed, and a code popover reads as a card."
  [theme-id]
  (let [colors (palette theme-id)
        hover (color colors #(theme/mix (get-in % [:surfaces :base]) (get-in % [:inks :accent]) 0.16))
        raised (fn [th] (or (get-in th [:surfaces :raised]) (get-in th [:surfaces :surface]) (get-in th [:surfaces :inset])))]
    (str ":root,[data-mode]{--ink:var(--i-text);--muted:var(--i-text-3);--surface:var(--s-surface);"
         "--surface-subtle:var(--s-inset);--line:var(--l-normal);--line-subtle:var(--l-subtle)}"
         "[data-ev-click]{cursor:pointer}"
         "[data-ev-click]:not([data-part]){border-radius:7px;transition:background-color 90ms ease}"
         "[data-ev-click]:not([data-part]):hover{background:" hover "!important}"
         "[data-ev-click]:not([data-part]):active{transform:translateY(1px)}"
         "pre.ec-code{cursor:default}"
         ".ec-pop{z-index:20;width:max-content;max-width:46ch;white-space:normal;pointer-events:none;"
         "background:" (color colors raised) ";color:var(--i-text);"
         "border:1px solid " (color colors #(theme/mix (raised %) (get-in % [:inks :text]) 0.16)) ";border-radius:10px;"
         "box-shadow:0 12px 32px rgba(0,0,0,.38),0 2px 6px rgba(0,0,0,.25);padding:10px 12px;"
         "font:13px/1.5 system-ui,-apple-system,'Segoe UI',sans-serif;animation:ec-pop-in 110ms ease-out}"
         ".ec-menu{pointer-events:auto;padding:6px;min-width:30ch}"
         "pre.ec-code [data-gutter-row]{user-select:none}"
         "@keyframes ec-pop-in{from{opacity:0;transform:translateY(-3px)}to{opacity:1;transform:none}}")))
