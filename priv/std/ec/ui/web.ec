;; Shared projection from Loom controls into browser markup and event attributes.
(ns ^:native ec.ui.web (:require [ec.surface :as surface] [ec.ui.layout :as layout] [ec.ui.keymap :as km]
                                  [ec.ui.theme :as theme] [clojure.string :as str]))

;; The theme a page is being compiled for (code surfaces color their runs).
(defonce theme-id (atom :loom))

(defn- code-surface->html
  "A `:code-surface` as a <pre>: one div per row, one span per run, colored
   from the theme's code roles. It owns the keyboard when it has `:on-key`."
  [attrs]
  (let [th (theme/get-theme @theme-id)
        hex (fn [rgb] (theme/rgb->hex rgb))
        g (or (:gutter attrs) 0)]
    (into [:pre (cond-> {:class "ec-code" :tabindex "0" :data-gutter (str g)
                         :data-code-key (let [k (:key attrs)] (if (keyword? k) (name k) (str (or k "code"))))
                         :style (str "margin:0;flex:1;min-width:0;overflow:hidden;white-space:pre;"
                                     "font:14px/1.45 ui-monospace,'JetBrains Mono','DejaVu Sans Mono',monospace;"
                                     "background:" (hex (get-in th [:surfaces :base])) ";outline:none")}
                  (:on-key attrs) (assoc :data-ev-key (pr-str (:on-key attrs)))
                  (:on-click-cell attrs) (assoc :data-ev-cell (pr-str (:on-click-cell attrs))))]
          (map-indexed
            (fn [i r]
              (into [:div (cond-> {:data-row (str i)}
                            (theme/code-fill th (:fill r)) (assoc :style (str "background:" (hex (theme/code-fill th (:fill r))))))
                     [:span {:style (str "color:" (hex (theme/code-ink th (if (:cur? r) :gutter-cur :gutter))))}
                      (let [n (str (or (:n r) ""))] (str (apply str (repeat (max 0 (- g 1 (count n))) " ")) n " "))]]
                    (map (fn [[txt ink fill bold?]]
                           [:span {:style (str "color:" (hex (theme/code-ink th ink))
                                               (when-let [f (theme/code-fill th fill)] (str ";background:" (hex f)))
                                               (when bold? ";font-weight:700"))}
                            (str txt)])
                         (:runs r))))
            (:rows attrs)))))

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
         (when (= :full (:height attrs)) "height:100vh;box-sizing:border-box")
         (when (= tag :span) "white-space:pre-wrap")]))))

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
          a1        (-> (dissoc attrs :key :paint :flow :dir :surface :tone :ink :line :border
                                :gap :pad :grow :align :justify :width :w :height :h
                                :max-w :scroll :on-click :on-input :on-keydown.enter :value)
                        (cond->
                          base-look (assoc :look base-look)
                          (:live/region attrs) (dissoc :live/region)
                          (:live/region attrs) (assoc :data-live-region (ec.json/encode (:live/region attrs)))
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
