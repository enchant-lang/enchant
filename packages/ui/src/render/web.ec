;; Shared projection from Loom controls into browser markup and event attributes.
(ns ^:native ui.render.web (:require [ui.render.engine.surface :as surface] [ui.render.engine.layout :as layout] [ui.render.input :as km]
                                  [ui.style.theme :as theme] [clojure.string :as str]))

;; The theme a page is being compiled for (code surfaces color their runs).
(defonce theme-id (atom :loom))

(declare normalize-web-node)

(defn- popover->html
  "A card floating by cell (row, col) of a code surface: below the cell, or
   above it in the lower half. It never takes the mouse."
  [{:keys [row col body rows interactive?]} gutter]
  ;; the code is set at 14px/1.45 with 0.6em-wide cells (see the <pre> below)
  (let [lh 20.3 cw 8.4
        above? (and rows (> row (- rows 14)))
        left (int (* cw (+ gutter (max 0 (- col 2)))))]
    [:div {:class (if interactive? "ec-pop ec-menu" "ec-pop") :data-pop "1"
           :style (str "position:absolute;left:min(" left "px, calc(100% - 48ch));"
                       (if above?
                         (str "bottom:calc(100% - " (int (- (* lh row) 4)) "px);")
                         (str "top:" (int (+ (* lh (inc row)) 4)) "px;")))}
     (normalize-web-node body)]))

(defn- code-surface->html
  "A `:code-surface` as a <pre>: one div per row, one span per run, colored
   from the theme's code roles. It owns the keyboard when it has `:on-key`;
   `:on-hover-cell`, `:on-scroll` and `:on-paste` report the mouse, the wheel
   and the clipboard; `:popover` floats a card by a cell."
  [attrs]
  (let [th (theme/get-theme @theme-id)
        hex (fn [rgb] (theme/rgb->hex rgb))
        g (or (:gutter attrs) 0)]
    (into (into [:pre (cond-> {:class "ec-code" :tabindex "0" :data-gutter (str g)
                         :data-code-key (let [k (:key attrs)] (if (keyword? k) (name k) (str (or k "code"))))
                         :style (str "margin:0;flex:1;min-width:0;overflow:hidden;white-space:pre;position:relative;"
                                     "font:14px/1.45 ui-monospace,'JetBrains Mono','DejaVu Sans Mono',monospace;"
                                     "background:" (hex (if (= :sunken (:surface attrs)) (theme/code-fill th :past) (get-in th [:surfaces :base])))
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
                            (theme/code-fill th (:fill r)) (assoc :style (str "background:" (hex (theme/code-fill th (:fill r))))))
                     [:span {:style (str "color:" (hex (theme/code-ink th (if (:cur? r) :gutter-cur :gutter)))
                                        (when-let [m (:mark r)] (str ";box-shadow:inset 3px 0 0 " (hex (theme/code-ink th m)))))
                            :data-gutter-row "1"}
                      (let [n (str (or (:n r) ""))] (str (apply str (repeat (max 0 (- g 1 (count n))) " ")) n " "))]]
                    (map (fn [[txt ink fill bold?]]
                           [:span {:style (str "color:" (hex (theme/code-ink th ink))
                                               (when-let [f (theme/code-fill th fill)] (str ";background:" (hex f)))
                                               (when bold? ";font-weight:700"))}
                            (str txt)])
                         (:runs r))))
            (:rows attrs)))
          (when-let [pop (:popover attrs)] [(popover->html (update pop :rows (fn [n] (or n (count (:rows attrs))))) g)]))))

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
  [tag attrs]
  (let [th (theme/get-theme @theme-id)
        ir (layout/resolve-ir tag attrs 0)
        c (theme/resolve-node-colors th ir false false)
        px (fn [v] (cond (number? v) (str v "px") (= v :tight) "4px" (= v :related) "8px" (= v :group) "12px" :else "0"))
        pad (:pad attrs)
        pads (cond (vector? pad) (str/join " " (map px (let [[t r b l] pad] [t (or r t) (or b t) (or l r t)])))
                   pad (px pad) :else nil)]
    (str/join ";"
      (remove nil?
        [(case tag
           :row (str "display:flex;flex-direction:row;align-items:" (if (= :stretch (:align attrs)) "stretch" "baseline"))
           :stack "display:flex;flex-direction:column" nil)
         (when (and (:gap attrs) (contains? #{:row :stack} tag)) (str "gap:" (px (:gap attrs))))
         (when pads (str "padding:" pads))
         (when (number? (:width attrs)) (str "width:" (:width attrs) "px;flex:none;box-sizing:border-box"))
         (when-let [g (:grow attrs)] (when (or (= g true) (and (number? g) (pos? g))) "flex-grow:1;min-width:0;min-height:0"))
         (when (or (:surface attrs) (:paint attrs)) (when-let [bg (:bg c)] (str "background:" (theme/rgb->hex bg))))
         (when (or (:ink attrs) (:paint attrs)) (str "color:" (theme/rgb->hex (:fg c))))
         (when (:bold? c) "font-weight:600")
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
         (when (= :center (:align attrs)) "align-items:center")
         (when (= :full (:height attrs)) "height:100vh;box-sizing:border-box")
         (when (number? (:max-height attrs)) (str "max-height:" (:max-height attrs) "vh;flex-shrink:0;box-sizing:border-box"))
         (when (= tag :span) (if (:nowrap attrs) "white-space:pre" "white-space:pre-wrap"))]))))

(defn- normalize-web-node [node]
  (cond
    (nil? node) nil
    (= node false) nil
    (or (string? node) (number? node)) (str node)
    (and (layout/element? node) (= :code-surface (first node)))
    (code-surface->html (layout/attrs-of node))

    (layout/element? node)
    (let [node (layout/portable-node node)
          raw-tag (first node)
          attrs   (layout/attrs-of node)
          kids    (layout/children-of node)
          tag     (norm-web-tag raw-tag)
          k-str     (when-let [k (or (:key attrs) (:id attrs))]
                      (if (keyword? k) (name k) (str k)))
          base-look (let [l (:look attrs)]
                      (cond
                        (and (= raw-tag :row) (nil? l)) [:row]
                        (and (= raw-tag :stack) (nil? l)) [:stack]
                        (and (= raw-tag :scroll) (nil? l)) [:stack {:grow true}]
                        :else l))
          a1        (-> (dissoc attrs :key :paint :flow :dir :surface :tone :ink :line :border :chip :pill :rounded :nowrap :fade :inline-code :overflow
                                :gap :pad :grow :align :justify :width :w :height :h
                                :max-w :scroll :on-click :on-input :on-keydown.enter :value)
                        (cond->
                          base-look (assoc :look base-look)
                          (:live/region attrs) (dissoc :live/region)
                          (:live/region attrs) (assoc :data-live-region (ec.data.json/encode (:live/region attrs)))
                          k-str (assoc :data-key k-str :id (or (:id attrs) (str "ec-" k-str)))
                          (and (nil? (:look attrs)) (nil? (:data-part attrs)) (contains? #{:row :stack :span} raw-tag))
                          (assoc :style (plain-style raw-tag attrs) :look nil)
                          (= raw-tag :scroll) (assoc :data-ec-scroll "1")
                          (:on-click attrs) (assoc :data-ev-click (pr-str (:on-click attrs)))
                          (:on-input attrs) (assoc :data-ev-input (pr-str (:on-input attrs)))
                          (:on-keydown.enter attrs) (assoc :data-ev-enter (pr-str (:on-keydown.enter attrs)))
                          (and (= tag :input) (contains? attrs :value)) (assoc :value (str (:value attrs)))))
          kids'     (if (and (= tag :textarea) (contains? attrs :value))
                      [(str (:value attrs))]
                      (vec (keep normalize-web-node kids)))]
      (into [tag a1] kids'))
    :else (str node)))

(defn compile-tree [tree]
  (surface/compile-tree (normalize-web-node tree)))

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
  (let [th (theme/get-theme theme-id)
        hex (fn [rgb] (theme/rgb->hex rgb))
        base (get-in th [:surfaces :base])
        hover (theme/mix base (get-in th [:inks :accent]) 0.16)
        raised (or (get-in th [:surfaces :raised]) (get-in th [:surfaces :surface]) (get-in th [:surfaces :inset]))]
    (str "[data-ev-click]{cursor:pointer;border-radius:7px;transition:background-color 90ms ease}"
         "[data-ev-click]:hover{background:" (hex hover) "!important}"
         "[data-ev-click]:active{transform:translateY(1px)}"
         "pre.ec-code{cursor:default}"
         ".ec-pop{z-index:20;width:max-content;max-width:46ch;white-space:normal;pointer-events:none;"
         "background:" (hex raised) ";color:" (hex (get-in th [:inks :text])) ";"
         "border:1px solid " (hex (theme/mix raised (get-in th [:inks :text]) 0.16)) ";border-radius:10px;"
         "box-shadow:0 12px 32px rgba(0,0,0,.38),0 2px 6px rgba(0,0,0,.25);padding:10px 12px;"
         "font:13px/1.5 system-ui,-apple-system,'Segoe UI',sans-serif;animation:ec-pop-in 110ms ease-out}"
         ".ec-menu{pointer-events:auto;padding:6px;min-width:30ch}"
         "pre.ec-code [data-gutter-row]{user-select:none}"
         "@keyframes ec-pop-in{from{opacity:0;transform:translateY(-3px)}to{opacity:1;transform:none}}")))
