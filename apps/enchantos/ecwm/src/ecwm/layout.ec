;; ecwm/wm.ec — Pure-Enchant Stage 3 Scrolling/Tiling WM, Semantic Workspaces,
;; Cgroup Freeze/Telemetry, Time-Travel Undo, and Live-Eval Copilot Engine.

(ns ecwm.layout
  (:require [clojure.string :as str]
            [ecwm.wayland :as wl]
            [ecwm.render.shaders :as sh]))

(def bar-h 54)
(def gap 14)

(defn- to-int [s default]
  (try
    (let [v (read-string (str/trim (str s)))]
      (if (number? v) (int v) default))
    (catch _ default)))

(defn- read-cgroup-path [pid]
  (when (and pid (> pid 0))
    (try
      (let [txt (ec.io.files/read (str "/proc/" pid "/cgroup"))
            line (first (str/split txt "\n"))
            parts (str/split (or line "") ":")
            rel (last parts)]
        (when (and rel (not (str/blank? rel)))
          (str "/sys/fs/cgroup" (str/trim rel))))
      (catch _ nil))))

(defn read-window-cgroup [win]
  (let [cg (or (:cgroup win) (read-cgroup-path (:pid win)))]
    (if (and cg (not= cg "/sys/fs/cgroup/"))
      (let [mem (try (to-int (ec.io.files/read (str cg "/memory.current")) 0) (catch _ 0))
            pids (try (to-int (ec.io.files/read (str cg "/pids.current")) 1) (catch _ 1))
            frz (try (= 1 (to-int (ec.io.files/read (str cg "/cgroup.freeze")) 0)) (catch _ false))]
        {:cgroup cg :mem-mb (int (/ mem 1048576)) :pids pids :frozen? frz})
      {:cgroup nil :mem-mb 0 :pids 1 :frozen? false})))

(defn push-undo! [state-atom]
  (let [st @state-atom
        snap {:mode (:mode st)
              :order (:order st)
              :widths (:widths st)
              :scroll-target (:scroll-target st)}]
    (swap! state-atom update :undo-stack
      (fn [stk] (vec (take-last 32 (conj (or stk []) snap)))))))

(defn undo-layout! [state-atom]
  (let [stk (:undo-stack @state-atom)]
    (if (seq stk)
      (let [snap (last stk)]
        (swap! state-atom assoc
          :mode (:mode snap)
          :order (:order snap)
          :widths (:widths snap)
          :scroll-target (:scroll-target snap)
          :undo-stack (vec (butlast stk))
          :dirty? true)
        "Layout rewound (time-travel undo)")
      "Undo stack empty")))

(defn visible-windows [st]
  (let [ws (:workspace st)
        order (:order st)
        wins (:windows st)]
    (vec
      (filter
        (fn [w]
          (and w
               (cond
                 (= ws :all)    true
                 (= ws :apps)   (let [a (str/lower-case (str (:app-id w) " " (:title w)))]
                                  (or (str/includes? a "chromium")
                                      (str/includes? a "firefox")
                                      (str/includes? a "browser")
                                      (not (str/includes? a "foot"))))
                 (= ws :sys)    (let [a (str/lower-case (str (:app-id w) " " (:title w)))]
                                  (or (str/includes? a "foot")
                                      (str/includes? a "ectop")
                                      (str/includes? a "shell")))
                 (= ws :heavy)  (>= (or (:mem-mb w) 0) 64)
                 (= ws :frozen) (true? (:frozen? w))
                 :else true)))
        (map (fn [wid] (get wins wid)) order)))))

(defn work-x
  "Left edge of the window area (the sidebar sits left of it)."
  [st]
  (or (:work-x st) 0))

(defn- compute-layout* [st]
  (let [vw (:width st)
        vh (:height st)
        work-y (+ bar-h 6)
        work-h (- vh work-y gap)
        wins (visible-windows st)
        n (count wins)
        mode (:mode st)
        scroll-x (int (or (:scroll-x st) 0))]
    (cond
      (= n 0) []

      (= mode :monocle)
      (let [fid (:focused st)
            cur (or (first (filter (fn [w] (= (:id w) fid)) wins)) (first wins))]
        [{:wid (:id cur) :x gap :y work-y :w (- vw (* 2 gap)) :h work-h}])

      (= mode :tile)
      (let [col-w (max 240 (int (/ (- vw (* (inc n) gap)) n)))]
        (vec
          (map-indexed
            (fn [i w]
              {:wid (:id w)
               :x (+ gap (* i (+ col-w gap)))
               :y work-y
               :w col-w
               :h work-h})
            wins)))

      ;; Default: Niri-style infinite horizontal scrolling strip
      :else
      (loop [i 0 cur-x gap out []]
        (if (>= i n)
          out
          (let [w (nth wins i)
                app-lo (str/lower-case (str (:app-id w) " " (:title w)))
                is-browser? (or (str/includes? app-lo "chromium")
                                (str/includes? app-lo "firefox")
                                (str/includes? app-lo "browser"))
                frac (or (get-in st [:widths (:id w)])
                         (cond (and (:app-id w) (= (:app-id w) (get-in st [:sidebar :stage-app-id]))) 1.0
                               is-browser? 0.68
                               :else 0.48))
                cw (max 340 (int (* (- vw (* 2 gap)) frac)))]
            (recur (inc i)
                   (+ cur-x cw gap)
                   (conj out {:wid (:id w)
                              :x (- cur-x scroll-x)
                              :y work-y
                              :w cw
                              :h work-h}))))))))

(defn compute-layout [st]
  (let [x0 (work-x st)
        layout (compute-layout* (assoc st :width (- (:width st) x0)))]
    (if (zero? x0) layout (mapv (fn [r] (update r :x + x0)) layout))))

(defn max-scroll [st]
  (if (not= (:mode st) :scroll)
    0
    (let [layout (compute-layout (assoc st :scroll-x 0))]
      (if (empty? layout)
        0
        (let [last-r (last layout)
              total-w (+ (:x last-r) (:w last-r) gap)]
          (max 0 (- total-w (:width st))))))))

(defn clamp-scroll! [state-atom]
  (let [st @state-atom
        ms (max-scroll st)
        tgt (max 0 (min ms (int (or (:scroll-target st) 0))))
        cur (max 0 (min ms (or (:scroll-x st) 0.0)))]
    (when (or (not= tgt (:scroll-target st)) (> (or (:scroll-x st) 0.0) ms))
      (swap! state-atom assoc :scroll-target tgt :scroll-x cur :dirty? true))))

(defn scroll-to-window! [state-atom wid force-center?]
  (let [st @state-atom]
    (when (= (:mode st) :scroll)
      (let [layout (compute-layout (assoc st :scroll-x 0))
            rec (first (filter (fn [r] (= (:wid r) wid)) layout))
            ms (max-scroll st)
            vw (:width st)
            x0 (work-x st)
            cur-x (or (:scroll-x st) 0.0)]
        (when rec
          (let [vis-l (- (:x rec) cur-x)
                vis-r (+ vis-l (:w rec))
                already-visible? (and (>= vis-l x0) (<= vis-r vw))
                ideal (cond
                        force-center?
                        (max 0 (min ms (- (:x rec) x0 (int (/ (- vw x0 (:w rec)) 2)))))

                        already-visible?
                        (max 0 (min ms (int (or (:scroll-target st) cur-x))))

                        (< vis-l (+ x0 gap))
                        (max 0 (min ms (- (:x rec) x0 gap)))

                        (> vis-r (- vw gap))
                        (max 0 (min ms (- (+ (:x rec) (:w rec) gap) vw)))

                        :else
                        (max 0 (min ms (int (or (:scroll-target st) cur-x)))))]
            (swap! state-atom assoc :scroll-target ideal :dirty? true)))))))

(defn sync-window-sizes! [state-atom]
  (clamp-scroll! state-atom)
  (let [st @state-atom
        layout (compute-layout st)
        fid (:focused st)]
    (doseq [r layout]
      (let [w (get-in st [:windows (:wid r)])]
        (when (and w (or (not= (:conf-w w) (:w r))
                         (not= (:conf-h w) (:h r))))
          (wl/send-toplevel-configure! state-atom (:fd w) (:xdg-surf w) (:toplevel w)
                                       (:w r) (:h r) (= (:id w) fid))
          (swap! state-atom update-in [:windows (:wid r)]
            assoc :conf-w (:w r) :conf-h (:h r)))))
    layout))

(defn focus-window!
  ([state-atom wid] (focus-window! state-atom wid true))
  ([state-atom wid force-center?]
   (let [st @state-atom
         old-fid (:focused st)]
     (when (and wid (get-in st [:windows wid]))
       (when (and old-fid (not= old-fid wid))
         (when-let [ow (get-in st [:windows old-fid])]
           (when-let [oc (get-in st [:clients (:fd ow)])]
             (wl/send-keyboard-leave! state-atom oc (:surf-id ow)))))
       (swap! state-atom assoc :focused wid :dirty? true)
       (scroll-to-window! state-atom wid force-center?)
       (when-let [nw (get-in @state-atom [:windows wid])]
         (when-let [nc (get-in @state-atom [:clients (:fd nw)])]
           (wl/send-keyboard-enter! state-atom nc (:surf-id nw))))))))

(defn focus-delta! [state-atom delta]
  (let [wins (visible-windows @state-atom)
        n (count wins)]
    (when (> n 0)
      (let [fid (:focused @state-atom)
            idx (or (first (keep-indexed (fn [i w] (when (= (:id w) fid) i)) wins)) 0)
            nxt (mod (+ idx delta) n)]
        (focus-window! state-atom (:id (nth wins nxt)) true)))))

(defn cycle-width! [state-atom]
  (when-let [fid (:focused @state-atom)]
    (push-undo! state-atom)
    (let [w (get-in @state-atom [:windows fid])
          app-lo (str/lower-case (str (:app-id w) " " (:title w)))
          def-frac (if (or (str/includes? app-lo "chromium")
                           (str/includes? app-lo "firefox")
                           (str/includes? app-lo "browser"))
                     0.68 0.48)
          cur (or (get-in @state-atom [:widths fid]) def-frac)
          nxt (cond (< cur 0.55) 0.68
                    (< cur 0.80) 0.96
                    :else 0.48)]
      (swap! state-atom assoc-in [:widths fid] nxt)
      (swap! state-atom assoc :dirty? true)
      (scroll-to-window! state-atom fid true)
      (sync-window-sizes! state-atom)
      (str "Column width -> " (int (* nxt 100)) "%"))))

(defn- own-cgroup []
  (try (read-cgroup-path (ec.os/getpid)) (catch _ nil)))

(defn- holds-ecwm?
  "Freezing `cg` would freeze ecwm itself (a window it spawned directly, or
   any cgroup above it): the whole desktop would stop for good."
  [cg]
  (let [own (own-cgroup)]
    (boolean (and own (or (= own cg) (str/starts-with? own (str cg "/")))))))

(defn toggle-freeze! [state-atom wid]
  (if-let [w (get-in @state-atom [:windows wid])]
    (let [cg (or (:cgroup w) (read-cgroup-path (:pid w)))]
      (cond
        (and cg (not (:frozen? w)) (holds-ecwm? cg))
        "Shares ecwm's cgroup: freezing it would freeze the desktop"

        (and cg (not= cg "/sys/fs/cgroup/"))
        (let [new-frz (not (:frozen? w))]
          (try
            (ec.io.files/write (str cg "/cgroup.freeze") (if new-frz "1\n" "0\n"))
            (swap! state-atom update-in [:windows wid] assoc :frozen? new-frz :cgroup cg)
            (swap! state-atom assoc :dirty? true)
            (str (if new-frz "FROZEN " "THAWED ") (or (:app-id w) (:title w)) " (" cg ")")
            (catch e (str "freeze err: " e))))

        :else
        "No isolated cgroup for this window (launch via ecctl run)"))
    "No focused window"))

(defn close-window! [state-atom wid]
  (when-let [w (get-in @state-atom [:windows wid])]
    ;; Thaw first if frozen so the Wayland client can exit cleanly
    (when (and (:frozen? w) (:cgroup w))
      (try (ec.io.files/write (str (:cgroup w) "/cgroup.freeze") "0\n") (catch _ nil))
      (swap! state-atom assoc-in [:windows wid :frozen?] false))
    ;; Tell PID 1 (ecinit) this app-* unit is intentionally stopping (0 forks, 0 false alerts!)
    (when-let [cg (:cgroup w)]
      (let [unit (last (str/split cg "/"))]
        (when (and unit (str/starts-with? unit "app-"))
          (try
            (let [cfd (ec.unix/connect "/run/ecinit/ctl.sock")]
              (when (and cfd (>= cfd 0))
                (ec.unix/write cfd (str (pr-str {:op :stop :name unit}) "\n"))
                (ec.os/close-fd cfd)))
            (catch _ nil)))))
    (wl/send-toplevel-close! (:fd w) (:toplevel w))
    (str "Closed " (or (:title w) (:app-id w)))))

(defn- launch-ecinit-app! [name-slug argv mem-max]
  (let [unit (str "app-" name-slug "-" (mod (ec.core.time/monotonic) 100000))
        cmd (vec (concat ["/run/current-system/sw/bin/ecctl" "run"
                          "--name" unit
                          "--mem" (or mem-max "1G")
                          "--pids" "256"
                          "--env" "XDG_RUNTIME_DIR=/run/user/0"
                          "--env" "WAYLAND_DISPLAY=wayland-1"
                          "--env" "MOZ_ENABLE_WAYLAND=1"
                          "--env" "MOZ_WEBRENDER=0"
                          "--env" "GDK_BACKEND=wayland"
                          "--"]
                         argv))]
    (try
      (ec.os/clone-exec {:argv cmd :env {"XDG_RUNTIME_DIR" "/run/user/0"
                                         "WAYLAND_DISPLAY" "wayland-1"
                                         "ECINIT_RUN_DIR" "/run/ecinit"}})
      (str "Launched " unit " (" (or mem-max "1G") " cgroup)")
      (catch e (str "Launch error: " e)))))

(defn launch-app! [name-slug argv mem-max]
  (if-let [via (let [v (ec.sys/env "ECWM_LAUNCH")] (when-not (str/blank? (str (or v ""))) v))]
    ;; Hosted desktop: the host's launcher owns cgroups and env.
    (try
      (ec.os/clone-exec {:argv (into ["/bin/sh" "-c" (str via " \"$@\"") "ecwm-launch"] argv)})
      (str "Launched " name-slug)
      (catch e (str "Launch error: " e)))
    (launch-ecinit-app! name-slug argv mem-max)))

(defn refresh-cgroups! [state-atom]
  (let [wins (:windows @state-atom)]
    (doseq [[wid w] wins]
      (let [info (read-window-cgroup w)]
        (swap! state-atom update-in [:windows wid] merge info)))))

(defn step-spring! [state-atom]
  (let [st @state-atom
        cur (or (:scroll-x st) 0.0)
        tgt (or (:scroll-target st) 0.0)
        diff (- tgt cur)]
    ;; Pause spring scroll while a mouse button is held so mousedown->mouseup never drifts!
    (if (:ptr-btn-win st)
      false
      (if (> (if (< diff 0) (- diff) diff) 0.8)
        (let [nxt (+ cur (* diff 0.28))]
          (swap! state-atom assoc :scroll-x nxt :dirty? true)
          true)
        (do
          (when (not= cur tgt)
            (swap! state-atom assoc :scroll-x tgt :dirty? true))
          false)))))

;; ── Harness Copilot / Live-Eval Dispatcher ────────────────

(defn eval-copilot! [state-atom expr-str]
  (let [s (str/trim (str expr-str))]
    (try
      (let [form (read-string s)
            op (if (seq? form) (first form) form)
            args (if (seq? form) (rest form) [])]
        (cond
          (= op 'help)
          "Commands: (theme :night|:dusk|:day) (mode :scroll|:tile|:monocle) (ws :all|:apps|:sys|:heavy|:frozen) (shader :blur N | :aurora bool | :glass bool | :warmth F) (width!) (freeze!) (undo!) (launch :firefox|:foot|:ectop) (status)"

          (= op 'theme)
          (let [th (or (first args) :night)]
            (swap! state-atom assoc :theme th :dirty? true)
            (str "Theme -> " th))

          (= op 'mode)
          (let [m (or (first args) :scroll)]
            (push-undo! state-atom)
            (swap! state-atom assoc :mode m :dirty? true)
            (when (= m :scroll)
              (scroll-to-window! state-atom (:focused @state-atom) true))
            (sync-window-sizes! state-atom)
            (str "WM Mode -> " m))

          (= op 'ws)
          (let [w (or (first args) :all)]
            (swap! state-atom assoc :workspace w :scroll-target 0 :dirty? true)
            (sync-window-sizes! state-atom)
            (str "Semantic Workspace -> " w))

          (= op 'shader)
          (let [k (first args) v (second args)]
            (swap! state-atom assoc-in [:shader-cfg k] v)
            (swap! state-atom assoc :dirty? true)
            (str "Shader " k " -> " v))

          (= op 'width!)
          (cycle-width! state-atom)

          (= op 'freeze!)
          (toggle-freeze! state-atom (:focused @state-atom))

          (= op 'undo!)
          (undo-layout! state-atom)

          (= op 'focus)
          (do (focus-delta! state-atom (or (first args) 1))
              (str "Focused -> " (:focused @state-atom)))

          (= op 'launch)
          (let [app (first args)
                url (or (second args) "http://127.0.0.1:8080")]
            (cond
              (or (= app :firefox) (= app :browser) (= app :chromium))
              (launch-app! "browser" [(or (ec.sys/env "ECWM_BROWSER") "chromium") url] "1536M")
              (= app :foot)    (launch-app! "foot" [(or (ec.sys/env "ECWM_TERMINAL") "foot") "-T" "Enchant Shell"] "256M")
              (= app :ectop)   (launch-app! "ectop" [(or (ec.sys/env "ECWM_TERMINAL") "foot") "-T" "ectop" "-e"
                                                     (if (ec.sys/env "ECWM_LAUNCH") "top" "/run/current-system/sw/bin/ectop")] "256M")
              :else            (str "Unknown app: " app)))

          (= op 'status)
          (let [st @state-atom]
            (pr-str {:theme (:theme st)
                     :mode (:mode st)
                     :workspace (:workspace st)
                     :windows (count (:windows st))
                     :focused (:focused st)
                     :shader-us (:last-shader-us st)
                     :blit-us (:last-blit-us st)
                     :frame-us (:last-frame-us st)
                     :fps (:fps st)
                     :undo-depth (count (:undo-stack st))}))

          (= op 'windows)
          (pr-str (vec (map (fn [[id w]]
                              {:id id :app (:app-id w) :title (:title w)
                               :pid (:pid w) :mem-mb (:mem-mb w) :frozen? (:frozen? w)})
                            (:windows @state-atom))))

          :else
          (str "Eval: " (pr-str (eval form)))))
      (catch e (str "Err: " e)))))
