(ns portable-grid-test
  (:require [ui.components :as p]
            [ui.components.controls :as controls]
            [ui.style :as look]
            [clojure.string :as str]
            [ui.render.session :as live]
            [ui.render.terminal :as tui]
            [ui.render.desktop.gpu :as gui]
            [ui.render.web :as web]
            [ui.render.portable :as portable]
            [ui.render.engine.layout :as layout]))

(look/deflook :test-panes
  {:flow :grid :gap [4 3] :cols 1
   [:screen 880] {:cols [{:fr 1.75} {:fr 1 :min 82}] :align :start}})
(look/deflook :test-command :tag :pre {:pad 1 :line :normal})
(def command (apply str (repeat 100 "x")))
(def panes (p/element :test-panes
             (p/element :test-command {:key :logs} command)
             (p/element :text {:key :tools} "Tools")
             (p/element :text {:key :more} "More")))

(defn- parts [tree width metrics]
  (into {} (keep (fn [nd] (when (:key nd) [(:key nd) nd])))
        (layout/layout-in tree [0 0 width nil] (assoc metrics :theme :ledger) {})))

(doseq [[metrics width gap minimum] [[layout/tui-metrics 110 2 41]
                                     [(layout/gui-metrics-for :retro 1) 880 12 328]
                                     [(layout/gui-metrics-for :modern 2) 1760 24 656]]]
  (let [nodes (parts panes width metrics)
        logs (:logs nodes)
        [x y w h] (:rect logs)
        [xx yy ww] (:rect (:tools nodes))
        [mx my mw] (:rect (:more nodes))
        narrow (parts panes (dec width) metrics)]
    (assert (= y yy) "wide panels share a row")
    (assert (= xx (+ x w gap)) "column gap uses the horizontal scale")
    (assert (= width (+ xx ww)) "no rounding loss")
    (assert (= minimum ww) "minimum overrides the smaller fractional share")
    (assert (= [x w] [mx mw]) "incomplete last row keeps its column width")
    (assert (> my (+ y h)) "next row clears wrapped content")
    (assert (= :mono (get-in logs [:ir :type])) "custom preformatted parts default to mono")
    (assert (= command (apply str (:lines logs))) "no missing characters")
    (assert (> (count (:lines logs)) 1) "unbroken text wraps")
    (assert (pos? (second (:rect (:tools narrow)))) "below the breakpoint panels stack")))

(assert (= "grid-template-columns:minmax(0,1.75fr) minmax(calc(var(--u)*82),1fr)"
           ((:cols look/aspects) [{:fr 1.75} {:fr 1 :min 82}])))
(let [tree (controls/facts {:cols 2} [["Owner" "A"] ["Build" "42"]])
      nodes (parts tree 600 (layout/gui-metrics-for :retro 1 :ledger))]
  (assert (pos? (first (:rect (get nodes "Build")))))
  (assert (str/includes? (str (web/compile-tree tree)) "grid-template-columns:repeat(2,minmax(0,1fr))")))
(assert (= ["abcd" "efgh" "ij"]
           (layout/wrap-line-px "abcdefghij" 4 (assoc layout/gui-modern-metrics :measure-text (fn [s _] (count s))) {})))

(look/deflook :test-host {:container true :pad 1})
(look/deflook :test-cards {:flow :stack :gap 2
                           [:at 400] {:flow :grid :cols 3}})
(look/deflook :test-action :tag :button
  {:flow :none [:in :test-host :open :test-cards :at 400] {:flow :inline :radius 6}})
(defn cards [open?]
  (p/element :test-host (if open? {:data-open ""} {})
    (p/element :test-cards
      (p/element :test-action {:key :action} "Edit")
      (p/element :text {:key :a} "A")
      (p/element :text {:key :b} "B"))))

;; The two containers have different content widths in the same viewport.
(let [tree [:stack [:row {:width 800}
                     [:stack {:width 407} (cards true)]
                     [:stack {:width 408} (cards true)]]]
      metrics (layout/gui-metrics-for :retro 1 :ledger)
      nodes (layout/layout-in tree [0 0 820 nil] metrics {})
      action (first (filter #(= :action (:key %)) nodes))
      [x y w] (:rect action)
      [a b] (filter #(= :a (:key %)) nodes)]
  (assert (= [:action] (layout/focusable-keys nodes)) "hidden controls do not receive focus")
  (assert (= 6 (get-in action [:ir :radius])))
  (assert (= 399 (nth (:rect a) 2)))
  (assert (= 128 w) "three columns fill the container minus two gaps")
  (assert (= [(+ x w 8) y w] (take 3 (:rect b))))
  (assert (= :action (:key (layout/hit-test nodes (inc x) (inc y)))))
  (assert (empty? (layout/focusable-keys (layout/layout-in (cards false) [0 0 820 nil] metrics {})))))

(doseq [bad [0 -1 [] [0] {:auto-fit 0} [{:fr 0}] [{:fr 1 :min -2}]]]
  (assert (try (look/check-look! :bad {:cols bad}) false (catch _ true))))

(let [m (layout/gui-metrics-for :retro 1 :ledger)
      hidden (p/element :test-action {:key :invisible} "Unavailable")]
  (assert (empty? (layout/layout-tree hidden 300 100 m)))
  (assert (empty? (layout/layout-popover hidden [40 40] 300 100 m)))
  (let [tree [:stack [:stack {:width 480}
                      (p/element :browse (p/element :text {:key :index} "Items")
                                         (p/element :text {:key :main} "Details"))]]
        nodes (parts tree 1000 m)]
    (assert (pos? (second (:rect (:main nodes)))) "a narrow panel inside a large window stacks")))

;; The grid can allocate less than the first width offered to a container.
(let [tree [:stack {:flow :grid :cols 2} (cards true) (cards true)]
      m (layout/gui-metrics-for :retro 1 :ledger)]
  (assert (nil? (:action (parts tree 814 m))))
  (assert (:action (parts tree 816 m))))

;; The shorthand and plain attributes use the same tracks as a registered look.
(let [children [[:span {:key :a} "a"] [:span {:key :b} "b"] [:span {:key :c} "c"]]
      m (layout/gui-metrics-for :retro 1 :ledger)
      at (fn [attrs w] (parts (into [:stack attrs] children) w m))]
  (doseq [attrs [{:flow :grid :cols {:auto-fit 20} :gap 4}
                 {:look [:grid {:cols {:auto-fit 20} :gap 4}]}]]
    (let [narrow (at attrs 163) wide (at attrs 164) full (at attrs 500)
          page (web/compile-tree (into [:stack attrs] children))]
      (assert (pos? (second (:rect (:b narrow)))))
      (assert (= [84 0 80] (take 3 (:rect (:b wide)))))
      (assert (= 164 (nth (:rect (:a full)) 2)) "empty auto-fit columns collapse")
      (assert (str/includes? (str page) "repeat(auto-fit,minmax(min(100%,calc(var(--u)*20)),1fr))"))))
  (assert (= 80 (nth (:rect (:a (at {:flow :grid :cols [20]} 200))) 2))))

(look/deflook :test-record :tag :button
  {:flow :grid :w :fill :cols [{:fr 2} {:fr 1}] :line-b :normal
   [:variant :compact] {:cols [10 {:fr 1}]}})
(defn record-row [key variant]
  (p/element :test-record {:key key :on-click [:select key] :data-variant variant}
    (p/element :text {:key :start} "A") (p/element :text {:key :end} "B")))
(let [widths (fn [width variant]
               (let [nodes (parts [:stack (record-row :record variant)] width (layout/gui-metrics-for :retro 1))]
                 (mapv #(nth (:rect (get nodes %)) 2) [:record :start :end])))]
  (assert (= [300 200 100] (widths 300 "normal")) "clickable records fill the stack")
  (assert (= [300 40 260] (widths 300 "compact")) "fixed widths use the design unit")
  (assert (= [30 30 30] (widths 30 "compact")) "fall back to a stack if a minimum cannot fit"))

(let [s (live/create-session {:view (fn [_] panes) :theme :ledger :color-mode :light :private-view true})
      screen (tui/render-headless s 110 16)
      gui-frame (gui/render-headless s {:width 880 :height 260})
      web (portable/render-web-frame s)]
  (doseq [frame [screen gui-frame]]
    (let [nodes (:nodes frame)
          [logs tools] (mapv #(tui/find-node-by-key nodes %) [:logs :tools])]
      (assert (= (second (:rect logs)) (second (:rect tools))))
      (assert (= 4 (count nodes)) "layout-only rows are absent from the hit-test tree")))
  (assert (str/includes? (:css web) "@media (min-width:880px)"))
  (assert (str/includes? (:css web) "minmax(0,1.75fr) minmax(calc(var(--u)*82),1fr)")))

(let [view (fn [_] [:stack [:button {:key :first :on-click [:first]} "First"]
                     [:pre "1\n2\n3\n4\n5\n6"] [:button {:key :last :on-click [:last]} "Last"]])
      s (live/create-session {:view view :initial-focus :first :color-mode :light :private-view true})
      terminal (fn [] (tui/render-headless s 24 4))
      send-key (fn [key] (tui/handle-input-event! s (:nodes (terminal)) {:type :key :source :tui :key key}))]
  (assert (not (str/includes? (:text (terminal)) "Last")))
  (send-key :tab)
  (assert (= :last (:focus @(:ui s))))
  (assert (str/includes? (:text (terminal)) "Last"))
  (send-key :home)
  (assert (str/includes? (:text (terminal)) "First"))
  (send-key :pgdn)
  (assert (= 3 (get-in @(:ui s) [:page-offset :tui])))
  (let [frame (gui/render-headless s {:width 240 :height 84})]
    (gui/handle-gui-event! s (:nodes frame) {:type :mouse :source :gui :action :wheel-down :x 1 :y 1})
    (assert (pos? (get-in @(:ui s) [:page-offset :gui])))
    (assert (= 3 (get-in @(:ui s) [:page-offset :tui])) "scroll offsets use per-surface units")))
:ok
