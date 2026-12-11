;; ecwm owns window-manager commands. Loom owns the controls and their geometry.
(ns ecwm.shell
  (:require [loom.motif :as motif] [loom.look :as look] [loom.gl :as gl]
            [ec.ui.scene :as scene] [ec.ui.web :as web] [ecwm.wm :as wm]))

(def find-hit gl/find-hit)

(defn- label [s] {:label s})
(defn- command
  ([s action] (command s action false))
  ([s action selected?] {:label s :action action :selected? selected?}))

(defn- short-title [s length]
  (let [s (str (or s "Window"))]
    (if (> (count s) length) (str (subs s 0 (dec length)) "…") s)))

(defn bar-tree [st]
  (let [window (get-in st [:windows (:focused st)])]
    (motif/action-strip
      (concat [(label "ecwm")]
              (for [[ws title] [[:all "All"] [:apps "Apps"] [:sys "System"] [:heavy "Heavy"]]]
                (command title [:ws ws] (= ws (:workspace st))))
              (for [w (take 3 (wm/visible-windows st))]
                (command (str (when (:frozen? w) "❄ ") (short-title (or (:app-id w) (:title w)) 9))
                         [:focus (:id w)] (= (:id w) (:focused st))))
              (when window
                [(label (str (short-title (:title window) 18) " · " (or (:mem-mb window) 0) "M "
                             (or (:pids window) 1) "p"))
                 (command (if (:frozen? window) "Thaw" "Freeze") [:freeze (:id window)])
                 (command "Width" [:width]) (command "Close" [:close (:id window)])])
              [(label (str "CPU " (or (:cpu-pct st) 0) "% · RAM " (or (:ram-pct st) 0) "% · "
                           (or (:fps st) 0) " fps · shader " (quot (or (:last-shader-us st) 0) 1000) " ms"))
               (command "REPL" [:toggle-copilot] (:copilot? st))
               (command (name (or (:theme st) :night)) [:cycle-theme])
               (command "Controls" [:toggle-control] (:control? st))]))))

(defn control-tree [st]
  (motif/control-panel "Control center"
    [(for [m [:scroll :tile :monocle]] (command (name m) [:mode m] (= m (:mode st))))
     (for [[k title] [[:aurora? "Aurora"] [:glass? "Glass"] [:focus-aura? "Focus aura"] [:frozen-fx? "Frost"]]]
       (command title [:toggle-shader k] (get (:shader-cfg st) k)))
     (for [[app title] [[:browser "Browser"] [:foot "Shell"] [:ectop "ectop"]]]
       (command title [:launch app]))
     [(command (str "Undo (" (count (:undo-stack st)) ")") [:undo])
      (command "Next window" [:focus-next])]
     [(label (str "Shader " (:last-shader-us st) " µs · Blit " (:last-blit-us st) " µs · Frame "
                  (:last-frame-us st) " µs · " (count (:windows st)) " windows"))]]))

(defn copilot-tree [st]
  (motif/control-panel "Compositor REPL"
    [[(label (str "> " (:copilot-input st) "▏"))]
     [(label (str (or (:copilot-out st) "Enter (help) to list commands.")))]
     (for [expr ["(theme :dusk)" "(mode :tile)" "(shader :blur 16)" "(freeze!)" "(launch :browser)" "(undo!)"]]
       (command expr [:copilot-run expr]))]))

(defn- system-id [st]
  (case (:theme st) :day :ledger :dusk :reactor :loom))

(defonce ^:private last-scenes (atom {}))

(defn- project [id tree rect system optics]
  (let [signature [tree rect system optics (look/revision)] previous (get @last-scenes id)]
    (if (= signature (:signature previous)) (:scene previous)
      (let [frame (assoc (scene/project tree rect system optics) :id id
                         :html (delay (ec.html/render (:tree (web/compile-tree tree)))))]
        (swap! last-scenes assoc id {:signature signature :scene frame}) frame))))

(defn- frozen-overlays [st system optics]
  (for [{:keys [wid x y w]} (wm/compute-layout st)
        :when (get-in st [:windows wid :frozen?])]
    (project (str "frozen-" wid)
             (motif/action-strip [(label "Cgroup frozen") (command "Thaw" [:freeze wid])])
             [(+ x 14) (+ y 14) (min 240 w) nil] system optics)))

(defn scenes [st]
  (let [vw (:width st) w (max 1 (- vw 16)) system (system-id st)
        optics (select-keys (:shader-cfg st) [:glass? :blur])
        bar (project :bar (bar-tree st) [8 8 w nil] system optics)
        top (+ 16 (nth (:bounds bar) 3)) panel-width (min w 384) repl-width (min w 680)
        frames (cond-> (conj (vec (frozen-overlays st system optics)) bar)
                 (:control? st) (conj (project :control (control-tree st) [(- vw panel-width 8) top panel-width nil] system optics))
                 (:copilot? st) (conj (project :copilot (copilot-tree st) [(quot (- vw repl-width) 2) top repl-width nil] system optics)))]
    (swap! last-scenes select-keys (mapv :id frames))
    frames))

(defn render! [fb st]
  (let [frames (scenes st)]
    (doseq [frame frames]
      (scene/paint-quads! fb frame)
      (scene/paint-text! fb frame))
    (vec (mapcat :hits frames))))

(defn web-frame [st]
  {:type "shell" :skin (name (system-id st)) :effects (:shader-cfg st)
   :layers (mapv (fn [{:keys [id bounds html]}]
                   {:id (if (keyword? id) (name id) id) :bounds bounds :html (force html)})
                 (scenes st))})

(defn web-action [st term]
  (some (fn [hit] (when (= term (pr-str (:action hit))) (:action hit)))
        (mapcat :hits (scenes st))))
