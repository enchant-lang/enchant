;; Enchant Standard Library — Reusable Live-Animated Loom Dashboard (`workbench.dashboard.terminal`).
;;
;; Shared terminal progress/status dashboard widget for `ec test`, `ec tasks`,
;; `ec watch`, `ec gate`, and `ectop`. Powered by `ui.render.engine.surface.targets/render-tui-iolist`
;; and `ec.sys/write-iolist` for zero-copy single-syscall terminal flushes.
(ns ^:native workbench.dashboard.terminal
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))

(def spinner-frames ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"])

(defn spinner-frame [tick]
  (nth spinner-frames (rem (max 0 (int tick)) (count spinner-frames))))

(defn progress-bar
  "Render a Unicode progress bar of `width` cells for `done` / `total`."
  [done total width]
  (let [w (max 4 width)
        pct (if (pos? total) (min 1.0 (/ (* 1.0 done) total)) 1.0)
        filled (int (+ 0.5 (* pct w)))
        empty-n (max 0 (- w filled))]
    (str (apply str (repeat filled "█"))
         (apply str (repeat empty-n "░"))
         " " done "/" total)))

(defn- status-badge [st tick]
  (case st
    :pass    [:span {:look {:type :heading :tone :success} :width 8} "PASS"]
    :fail    [:span {:look {:type :heading :tone :danger}  :width 8} "FAIL"]
    :skip    [:span {:look {:ink :muted}                  :width 8} "SKIP"]
    :cached  [:span {:look {:tone :info}                  :width 8} "CACHED"]
    :running [:span {:look {:tone :warning}               :width 8} (str (spinner-frame tick) " RUN")]
    [:span {:look {:ink :muted} :width 8} (str st)]))

(defn grouped-dashboard-view
  "Build a Loom Hiccup dashboard view from:
   `{:title string, :subtitle string, :tick int, :done int, :total int,
     :rows [{:status :pass|:fail|:running|:cached|:skip, :group string, :name string, :detail string, :ms number}],
     :summary {:pass int :fail int :elapsed-ms number :peak-mb number}}`"
  [state]
  (let [tick (or (:tick state) 0)
        rows (or (:rows state) [])
        done (or (:done state) (count (filter #(not= :running (:status %)) rows)))
        total (or (:total state) (count rows))
        summary (:summary state)]
    [:div {:look [:stack]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :title :tone :accent}} (or (:title state) "ec")]
      (when (:subtitle state)
        [:span {:look {:ink :muted}} (:subtitle state)])]
     (when (pos? total)
       [:row {:look [:row :gap :related]}
        [:span {:look {:tone :info}} (progress-bar done total 24)]])
     ""
     [:row {:look [:row :gap :tight :ink :muted]}
      [:span {:width 8}  "STATUS"]
      [:span {:width 16} "GROUP"]
      [:span {:width 32} "NAME"]
      [:span {:width 24} "DETAILS"]
      [:span {:width 10 :align :right} "TIME"]]
     [:div {:look {:ink :muted}} (apply str (repeat 94 "─"))]
     (for [r rows]
       [:row {:look [:row :gap :tight]}
        (status-badge (:status r) tick)
        [:span {:look {:type :mono :tone :info} :width 16} (or (:group r) "")]
        [:span {:width 32} (or (:name r) "")]
        [:span {:look {:ink :muted} :width 24} (or (:detail r) "")]
        [:span {:look {:ink :muted} :width 10 :align :right}
         (if (:ms r) (str (:ms r) " ms") "")]])
     (when summary
       [:div {:look [:stack]}
        [:div {:look {:ink :muted}} (apply str (repeat 94 "─"))]
        [:row {:look [:row :gap :related]}
         [:span {:look {:type :heading :tone (if (pos? (or (:fail summary) 0)) :danger :success)}}
          (if (pos? (or (:fail summary) 0)) "FAIL" "PASS")]
         [:span (str (or (:pass summary) 0) "/" total " passed")]
         [:span (str (or (:fail summary) 0) " failed")]
         (when (:elapsed-ms summary)
           [:span {:look {:ink :muted}} (str (:elapsed-ms summary) " ms")])
         (when (:peak-mb summary)
           [:span {:look {:ink :muted}} (str "peak " (:peak-mb summary) " MB")])]])]))

(defn render-dashboard
  "Render dashboard to a string (for tests/logging)."
  [state & [opts]]
  (tui/render-tui (grouped-dashboard-view state) (merge {:palette :workstation} opts)))

(defn render-dashboard!
  "Render dashboard and flush in one zero-copy `ec.sys/write-iolist` syscall."
  [state & [opts]]
  (tui/print-tui! (grouped-dashboard-view state) (merge {:palette :workstation} opts)))
