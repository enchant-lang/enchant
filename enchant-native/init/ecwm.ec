;; ecwm.ec — EnchantOS Pure-Enchant Wayland Compositor, Scrolling WM,
;; Noctalia Shell, First-Party Shader Engine & Harness Copilot Server.
;; Compiled to ecwm.ecimg and supervised directly by ecinit PID 1.

(ns ecwm
  (:require [clojure.string :as str]
            [ecwm.shaders :as sh]
            [ecwm.wayland :as wl]
            [ecwm.wm :as wm]
            [ecwm.shell :as shell]))

(defn- wl-socket-path []
  (let [dir (or (ec.sys/env "XDG_RUNTIME_DIR") "/run/user/0")
        disp (or (ec.sys/env "WAYLAND_DISPLAY") "wayland-1")]
    (str dir "/" disp)))

(defn- wm-rpc-path []
  (or (ec.sys/env "ECWM_SOCKET") "/run/ecinit/wm.sock"))

(defn- vnc-port []
  (let [p (ec.sys/env "ECWM_VNC_PORT")]
    (if (and p (not (str/blank? p)))
      (try (int (read-string p)) (catch _ 5900))
      5900)))

(defn- read-sys-telemetry []
  (let [ram-pct
        (try
          (let [txt (ec.fs/read "/proc/meminfo")
                lines (str/split txt "\n")
                get-kb (fn [prefix]
                         (let [l (first (filter (fn [x] (str/starts-with? x prefix)) lines))]
                           (if l
                             (let [toks (remove str/blank? (str/split l " "))]
                               (try (int (read-string (nth toks 1))) (catch _ 0)))
                             0)))
                tot (max 1 (get-kb "MemTotal:"))
                avail (get-kb "MemAvailable:")]
            (int (/ (* (- tot avail) 100) tot)))
          (catch _ 15))
        cpu-pct
        (try
          (let [la (ec.fs/read "/proc/loadavg")
                tok (first (remove str/blank? (str/split la " ")))
                v (try (read-string tok) (catch _ 0.1))]
            (min 100 (int (* v 40))))
          (catch _ 8))]
    {:cpu-pct cpu-pct :ram-pct ram-pct}))

;; ── Window Lifecycle Callbacks from Pure-Enchant Wayland Server ──────────────

(defn- on-window-ready! [state-atom fd surf-id xdg-surf toplevel]
  (let [wid (str fd ":" surf-id)
        pid (or (get-in @state-atom [:clients fd :pid]) 0)
        cg  (wm/read-window-cgroup {:pid pid})]
    (when-not (get-in @state-atom [:windows wid])
      (wm/push-undo! state-atom)
      (let [surf (get-in @state-atom [:clients fd :surfaces surf-id])]
        (swap! state-atom assoc-in [:windows wid]
          (merge {:id wid :fd fd :surf-id surf-id :xdg-surf xdg-surf
                  :toplevel toplevel :pid pid
                  :title (or (:title surf) "Window")
                  :app-id (or (:app-id surf) "app")
                  :conf-w 0 :conf-h 0}
                 cg)))
      (swap! state-atom update :order (fn [o] (conj (or o []) wid)))
      (wm/focus-window! state-atom wid)
      (wm/sync-window-sizes! state-atom))))

(defn- on-window-closed! [state-atom fd surf-id]
  (let [wid (str fd ":" surf-id)]
    (when (get-in @state-atom [:windows wid])
      (swap! state-atom update :windows dissoc wid)
      (swap! state-atom update :order (fn [o] (vec (remove (fn [x] (= x wid)) o))))
      (when (= (:focused @state-atom) wid)
        (let [nxt (first (:order @state-atom))]
          (swap! state-atom assoc :focused nxt)))
      (wm/sync-window-sizes! state-atom)
      (swap! state-atom assoc :dirty? true))))

(defn- on-window-meta! [state-atom fd surf-id k v]
  (let [wid (str fd ":" surf-id)]
    (when (get-in @state-atom [:windows wid])
      (swap! state-atom assoc-in [:windows wid k] v)
      (swap! state-atom assoc :dirty? true))))

(defn- close-wl-client! [state-atom fd]
  (let [wids (vec (keep (fn [[wid w]] (when (= (:fd w) fd) wid)) (:windows @state-atom)))]
    (doseq [wid wids]
      (swap! state-atom update :windows dissoc wid)
      (swap! state-atom update :order (fn [o] (vec (remove (fn [x] (= x wid)) o))))
      (when (= (:focused @state-atom) wid)
        (swap! state-atom assoc :focused (first (:order @state-atom))))
      (when (= (:ptr-win @state-atom) wid)
        (swap! state-atom assoc :ptr-win nil))
      (when (= (:ptr-btn-win @state-atom) wid)
        (swap! state-atom assoc :ptr-btn-win nil))
      (when (= (:ptr-rbtn-win @state-atom) wid)
        (swap! state-atom assoc :ptr-rbtn-win nil))))
  (when-let [c (get-in @state-atom [:clients fd])]
    (doseq [[_ p] (:pools c)]
      (when (:handle p) (try (ec.wl/munmap-pool (:handle p)) (catch _ nil)))))
  (ec.wl/close-client fd)
  (swap! state-atom update :clients dissoc fd)
  (swap! state-atom assoc :dirty? true))

;; ── Shell Hit Action Executor ────────────────────────────────────────────────

(defn- exec-shell-action! [state-atom action]
  (let [op (first action)
        arg (second action)]
    (cond
      (= op :ws)
      (do (swap! state-atom assoc :workspace arg :scroll-target 0 :dirty? true)
          (wm/sync-window-sizes! state-atom))

      (= op :focus)
      (wm/focus-window! state-atom arg)

      (= op :freeze)
      (let [res (wm/toggle-freeze! state-atom arg)]
        (swap! state-atom assoc :copilot-out res :dirty? true))

      (= op :width)
      (let [res (wm/cycle-width! state-atom)]
        (swap! state-atom assoc :copilot-out res :dirty? true))

      (= op :close)
      (wm/close-window! state-atom arg)

      (= op :toggle-copilot)
      (swap! state-atom update :copilot? not)

      (= op :toggle-control)
      (swap! state-atom update :control? not)

      (= op :cycle-theme)
      (let [cur (:theme @state-atom)
            nxt (cond (= cur :night) :dusk (= cur :dusk) :day :else :night)]
        (swap! state-atom assoc :theme nxt :dirty? true))

      (= op :mode)
      (do (wm/push-undo! state-atom)
          (swap! state-atom assoc :mode arg :dirty? true)
          (when (= arg :scroll)
            (wm/scroll-to-window! state-atom (:focused @state-atom) true))
          (wm/sync-window-sizes! state-atom))

      (= op :toggle-shader)
      (swap! state-atom update-in [:shader-cfg arg] not)

      (= op :launch)
      (let [res (wm/eval-copilot! state-atom (str "(launch " arg ")"))]
        (swap! state-atom assoc :copilot-out res :control? false :dirty? true))

      (= op :undo)
      (let [res (wm/undo-layout! state-atom)]
        (wm/sync-window-sizes! state-atom)
        (swap! state-atom assoc :copilot-out res :dirty? true))

      (= op :focus-next)
      (wm/focus-delta! state-atom 1)

      (= op :copilot-run)
      (let [res (wm/eval-copilot! state-atom arg)]
        (swap! state-atom assoc :copilot-out res :copilot-input arg :dirty? true)))
    (swap! state-atom assoc :dirty? true)))

;; ── RFB Input -> Shell / WM / Wayland Client Forwarding ──────────────────────

(defn- find-hit-window [st px py]
  (let [layout (wm/compute-layout st)
        fid (:focused st)
        in-rect? (fn [r]
                   (and (>= px (:x r)) (< px (+ (:x r) (:w r)))
                        (>= py (:y r)) (< py (+ (:y r) (:h r)))))]
    ;; Prefer focused window first if rects ever touch/overlap, then layout order
    (or (first (filter (fn [r] (and (= (:wid r) fid) (in-rect? r))) layout))
        (first (filter in-rect? layout)))))

(defn- surface-coords [st hit-win px py]
  (let [w (get-in st [:windows (:wid hit-win)])
        surf (when w (get-in st [:clients (:fd w) :surfaces (:surf-id w)]))
        gx (or (:geo-x surf) 0)
        gy (or (:geo-y surf) 0)
        sx (+ (max 0 (min (dec (:w hit-win)) (- px (:x hit-win)))) gx)
        sy (+ (max 0 (min (dec (:h hit-win)) (- py (:y hit-win)))) gy)]
    [sx sy]))

(defn- send-leave-ptr-win! [state-atom]
  (when-let [old-wid (:ptr-win @state-atom)]
    (when-let [ow (get-in @state-atom [:windows old-wid])]
      (when-let [oc (get-in @state-atom [:clients (:fd ow)])]
        (wl/send-pointer-leave! state-atom oc (:surf-id ow))))
    (swap! state-atom assoc :ptr-win nil)))

(defn- handle-pointer! [state-atom ev now-ms]
  (let [px (:x ev)
        py (:y ev)
        mask (:mask ev)
        from-ws? (true? (:from-ws? ev))
        prev-mask (or (:ptr-mask @state-atom) 0)
        left-down? (not= 0 (bit-and mask 1))
        prev-left? (not= 0 (bit-and prev-mask 1))
        right-down? (not= 0 (bit-and mask 4))
        prev-right? (not= 0 (bit-and prev-mask 4))
        scroll-up? (not= 0 (bit-and mask 8))
        scroll-dn? (not= 0 (bit-and mask 16))
        old-x (or (:ptr-x @state-atom) px)
        old-y (or (:ptr-y @state-atom) py)
        moved? (or (not= old-x px) (not= old-y py))
        left-pressed? (and left-down? (not prev-left?))
        left-released? (and (not left-down?) prev-left?)
        right-pressed? (and right-down? (not prev-right?))
        right-released? (and (not right-down?) prev-right?)]
    ;; Update pointer state (only mark RFB framebuffer dirty when RFB clients are attached)
    (swap! state-atom assoc :ptr-x px :ptr-y py :ptr-mask mask)
    (when (seq (:rfb-clients @state-atom))
      (swap! state-atom assoc :dirty? true)
      (when moved?
        (swap! state-atom update :ptr-trail
          (fn [tr] (vec (take-last 7 (conj (or tr []) {:x px :y py :ms now-ms}))))))
      (when left-pressed?
        (swap! state-atom update :ptr-ripples
          (fn [rp] (vec (take-last 4 (conj (or rp []) {:x px :y py :ms now-ms})))))))

    ;; 1. Always deliver button releases to the window that originally got the press (prevents stuck drags!)
    (when left-released?
      (when-let [bwid (:ptr-btn-win @state-atom)]
        (swap! state-atom assoc :ptr-btn-win nil)
        (when-let [bw (get-in @state-atom [:windows bwid])]
          (when-let [bc (get-in @state-atom [:clients (:fd bw)])]
            (wl/send-pointer-button! state-atom bc now-ms 272 false)))))
    (when right-released?
      (when-let [rwid (:ptr-rbtn-win @state-atom)]
        (swap! state-atom assoc :ptr-rbtn-win nil)
        (when-let [rw (get-in @state-atom [:windows rwid])]
          (when-let [rc (get-in @state-atom [:clients (:fd rw)])]
            (wl/send-pointer-button! state-atom rc now-ms 273 false)))))

    ;; 2. RFB-only Noctalia shell hitboxes (WebSocket viewer handles its own DOM shell!)
    (if (and (not from-ws?) left-pressed? (shell/find-hit (:hits @state-atom) px py))
      (let [h (shell/find-hit (:hits @state-atom) px py)]
        (exec-shell-action! state-atom (:action h)))

      ;; 3. Strip scroll on top bar
      (if (and (or scroll-up? scroll-dn?) (< py wm/bar-h))
        (let [st @state-atom
              delta (if scroll-up? -180 180)
              ms (wm/max-scroll st)
              cur (or (:scroll-target st) 0)]
          (swap! state-atom assoc :scroll-target (max 0 (min ms (+ cur delta))) :dirty? true))

        ;; 4. Wayland window pointer enter / leave / motion / press / scroll
        (let [st @state-atom
              ;; During an active drag, keep forwarding motion to the grabbed window
              active-grab-wid (or (:ptr-btn-win st) (:ptr-rbtn-win st))
              hit-win (if active-grab-wid
                        (or (first (filter (fn [r] (= (:wid r) active-grab-wid)) (wm/compute-layout st)))
                            (find-hit-window st px py))
                        (find-hit-window st px py))]
          (if hit-win
            (let [wid (:wid hit-win)
                  [sx sy] (surface-coords st hit-win px py)]
              (when (or left-pressed? right-pressed?)
                (wm/focus-window! state-atom wid false))
              (when-let [w (get-in @state-atom [:windows wid])]
                (when-let [c (get-in @state-atom [:clients (:fd w)])]
                  (if (not= (:ptr-win @state-atom) wid)
                    (do
                      (send-leave-ptr-win! state-atom)
                      (swap! state-atom assoc :ptr-win wid)
                      (wl/send-pointer-enter! state-atom c (:surf-id w) sx sy))
                    (when (or moved? left-pressed? right-pressed?)
                      (wl/send-pointer-motion! c now-ms sx sy)))
                  (when left-pressed?
                    (swap! state-atom assoc :ptr-btn-win wid)
                    (wl/send-pointer-button! state-atom c now-ms 272 true))
                  (when right-pressed?
                    (swap! state-atom assoc :ptr-rbtn-win wid)
                    (wl/send-pointer-button! state-atom c now-ms 273 true))
                  (when scroll-up?
                    (wl/send-pointer-axis! c now-ms -15))
                  (when scroll-dn?
                    (wl/send-pointer-axis! c now-ms 15)))))
            ;; Pointer moved off all windows -> send wl_pointer.leave
            (send-leave-ptr-win! state-atom)))))))

(defn- handle-key! [state-atom ev now-ms]
  (let [down? (:down ev)
        ks (:keysym ev)
        kc (:keycode ev)
        mods (or (:mods @state-atom) 0)
        ;; Track Shift(1), Ctrl(4), Alt(8), Super(64)
        new-mods (cond
                   (or (= kc 42) (= kc 54)) (if down? (bit-or mods 1) (bit-and mods (bit-not 1)))
                   (= kc 29)                (if down? (bit-or mods 4) (bit-and mods (bit-not 4)))
                   (= kc 56)                (if down? (bit-or mods 8) (bit-and mods (bit-not 8)))
                   (= kc 125)               (if down? (bit-or mods 64) (bit-and mods (bit-not 64)))
                   :else mods)
        super? (not= 0 (bit-and new-mods 64))
        alt?   (not= 0 (bit-and new-mods 8))]
    (swap! state-atom assoc :mods new-mods)
    (cond
      ;; Global WM / Copilot shortcuts (Alt or Super)
      (and down? (or super? alt?) (= kc 53)) ;; Super+/ or Alt+/ -> Copilot REPL
      (swap! state-atom update :copilot? not)

      (and down? (or super? alt?) (= kc 106)) ;; Right -> next column
      (wm/focus-delta! state-atom 1)

      (and down? (or super? alt?) (= kc 105)) ;; Left -> prev column
      (wm/focus-delta! state-atom -1)

      (and down? (or super? alt?) (= kc 33)) ;; F -> freeze focused cgroup
      (let [res (wm/toggle-freeze! state-atom (:focused @state-atom))]
        (swap! state-atom assoc :copilot-out res :dirty? true))

      (and down? (or super? alt?) (= kc 17)) ;; W -> cycle column width
      (wm/cycle-width! state-atom)

      (and down? (or super? alt?) (= kc 44)) ;; Z -> time-travel undo
      (do (wm/undo-layout! state-atom) (wm/sync-window-sizes! state-atom))

      ;; Copilot REPL text input when overlay is open
      (:copilot? @state-atom)
      (when down?
        (cond
          (= kc 1) ;; Escape closes Copilot
          (swap! state-atom assoc :copilot? false :dirty? true)

          (= kc 28) ;; Enter evaluates live Enchant expression!
          (let [inp (:copilot-input @state-atom)
                res (wm/eval-copilot! state-atom inp)]
            (swap! state-atom assoc :copilot-out res :dirty? true))

          (= kc 14) ;; Backspace
          (let [inp (or (:copilot-input @state-atom) "")]
            (when (> (count inp) 0)
              (swap! state-atom assoc :copilot-input (subs inp 0 (dec (count inp))) :dirty? true)))

          (and (>= ks 32) (<= ks 126))
          (swap! state-atom update :copilot-input (fn [s] (str (or s "") (char ks))))))

      ;; Forward real keyboard events directly to focused Wayland client (Firefox / foot)!
      :else
      (when-let [fw (get-in @state-atom [:windows (:focused @state-atom)])]
        (when-let [c (get-in @state-atom [:clients (:fd fw)])]
          (when (not= mods new-mods)
            (wl/send-keyboard-mods! state-atom c new-mods))
          (when (> kc 0)
            (wl/send-keyboard-key! state-atom c now-ms kc down?)))))))

;; ── Frame Compositor Pass ────────────────────────────────────────────────────

(defn- blit-surface-tree! [state-atom fb fd c surf-id base-x base-y clip-x clip-y clip-w clip-h now-ms]
  (when-let [surf (get-in c [:surfaces surf-id])]
    (let [dx (+ base-x (or (:sub-x surf) 0))
          dy (+ base-y (or (:sub-y surf) 0))]
      (when-let [buf (when (:buf surf) (get-in c [:buffers (:buf surf)]))]
        (ec.gfx/blit-shm fb (:pool buf) (:offset buf) (:w buf) (:h buf)
                         (:stride buf) (:fmt buf) dx dy clip-x clip-y clip-w clip-h))
      (when (seq (:frame-cbs surf))
        (wl/send-frame-done! fd (:frame-cbs surf) now-ms)
        (swap! state-atom assoc-in [:clients fd :surfaces surf-id :frame-cbs] []))
      (doseq [child-id (or (:children surf) [])]
        (blit-surface-tree! state-atom fb fd c child-id dx dy clip-x clip-y clip-w clip-h now-ms)))))

(defn- render-frame! [state-atom fb now-ms]
  (let [t0 (ec.time/monotonic)
        st @state-atom
        vw (:width st)
        vh (:height st)
        t (/ (- now-ms (:start-ms st)) 1000.0)
        th (:theme st)
        cfg (:shader-cfg st)
        pal (sh/palette th)]
    ;; 1. First-Party Aurora Mesh Backdrop Shader
    (sh/render-backdrop-cached! state-atom fb vw vh now-ms t th cfg)

    ;; 2. Composite Wayland Windows (Scrolling Strip / Tile / Monocle)
    (let [layout (wm/compute-layout st)
          fid (:focused st)]
      (when (empty? layout)
        (sh/render-glass-pill! fb 420 340 600 180 18 th cfg false)
        (ec.gfx/draw-text fb 460 385 "ENCHANTOS PURE-ENCHANT WAYLAND COMPOSITOR" (:accent pal) 1)
        (ec.gfx/draw-text fb 460 415 "Zero wlroots · Zero Smithay · First-Party Shaders" (:fg pal) 1)
        (ec.gfx/draw-text fb 460 445 "Click [⚙ CTL] or [✦ REPL] to launch Firefox / Shell" (:muted pal) 1))
      (doseq [r layout]
        (let [w (get-in st [:windows (:wid r)])
              wx (:x r) wy (:y r) ww (:w r) wh (:h r)]
          (when (and w (> (+ wx ww) 0) (< wx vw))
            ;; Focus Aura SDF Glow Shader
            (if (= (:id w) fid)
              (sh/render-focus-aura! fb wx wy ww wh th cfg)
              (ec.gfx/fill-rect fb (- wx 1) (- wy 1) (+ ww 2) (+ wh 2) 0x55334155))
            ;; Window background + Zero-copy wl_shm client buffer blit
            (ec.gfx/fill-rect fb wx wy ww wh 0xff0b1120)
            (when-let [c (get-in st [:clients (:fd w)])]
              (blit-surface-tree! state-atom fb (:fd w) c (:surf-id w) wx wy wx wy ww wh now-ms))
            ;; First-Party Frozen-Tint Shader when window's ecinit cgroup is frozen!
            (when (:frozen? w)
              (sh/render-frozen-overlay! fb wx wy ww wh t cfg)
              (sh/render-glass-pill! fb (+ wx 16) (+ wy 16) 270 30 10 th cfg true)
              (ec.gfx/draw-text fb (+ wx 28) (+ wy 27) "❄ CGROUP FROZEN · 0.0% CPU" (:fg pal) 1))))))

    ;; 2b. Subtle bottom scrolling-strip position indicator (Niri-style)
    (when (and (= (:mode st) :scroll) (> (count (wm/visible-windows st)) 1))
      (let [n (count (wm/visible-windows st))
            bar-w 240
            bx (int (/ (- vw bar-w) 2))
            by (- vh 6)
            seg-w (max 24 (int (/ bar-w n)))
            idx (or (first (keep-indexed (fn [i w] (when (= (:id w) (:focused st)) i))
                                         (wm/visible-windows st))) 0)
            sx (+ bx (* idx seg-w))]
        (ec.gfx/fill-rect fb bx by bar-w 3 0x33ffffff)
        (ec.gfx/fill-rect fb sx by seg-w 3 (:accent pal))))

    ;; 3. Pure-Enchant Noctalia Bar, Control Center & Harness Copilot Overlay
    (swap! state-atom assoc :hits (shell/render! fb st))

    ;; 4. First-Party Post-Process Night-Light Shader
    (sh/render-post-process! fb vw vh th cfg)

    ;; 4b. First-Party Enchanted Prism Pointer + Comet Trail + Click Shockwaves
    (let [px (or (:ptr-x st) 720)
          py (or (:ptr-y st) 450)
          hover? (some? (shell/find-hit (:hits @state-atom) px py))
          trail (vec (filter (fn [pt] (< (- now-ms (:ms pt)) 160)) (or (:ptr-trail st) [])))
          ripples (vec (filter (fn [rp] (< (- now-ms (:ms rp)) 240)) (or (:ptr-ripples st) [])))]
      (sh/render-prism-cursor! fb px py trail ripples now-ms th hover?)
      (swap! state-atom assoc :ptr-trail trail :ptr-ripples ripples
        :cursor-anim? (or (seq trail) (seq ripples))))

    ;; 5. Record frame & shader benchmarks
    (let [stats (ec.gfx/stats fb)
          dt-us (* (max 1 (- (ec.time/monotonic) t0)) 1000)]
      (swap! state-atom assoc
        :last-shader-us (:shader-us stats)
        :last-blit-us   (:blit-us stats)
        :last-frame-us  dt-us
        :dirty? false))))

;; ── Harness Copilot AF_UNIX RPC Server (/run/ecinit/wm.sock) ─────────────────


(defn- ws-port []
  (let [p (ec.sys/env "ECWM_WS_PORT")]
    (if (and p (not (str/blank? p)))
      (try (int (read-string p)) (catch _ 6080))
      6080)))

(defn- jesc [s]
  (-> (str (or s ""))
      (str/replace "\\" "\\\\")
      (str/replace "\"" "\\\"")
      (str/replace "\n" " ")))

(defn- scene-json [st]
  (let [layout (wm/compute-layout st)
        win-js (map (fn [r]
                      (let [w (get-in st [:windows (:wid r)])]
                        (str "{\"id\":\"" (jesc (:wid r)) "\""
                             ",\"app\":\"" (jesc (:app-id w)) "\""
                             ",\"title\":\"" (jesc (:title w)) "\""
                             ",\"x\":" (:x r) ",\"y\":" (:y r)
                             ",\"w\":" (:w r) ",\"h\":" (:h r)
                             ",\"mem\":" (or (:mem-mb w) 0)
                             ",\"pids\":" (or (:pids w) 1)
                             ",\"frozen\":" (if (:frozen? w) "true" "false") "}")))
                    layout)]
    (str "{\"type\":\"scene\""
         ",\"w\":" (:width st) ",\"h\":" (:height st)
         ",\"theme\":\"" (name (or (:theme st) :night)) "\""
         ",\"mode\":\"" (name (or (:mode st) :scroll)) "\""
         ",\"ws\":\"" (name (or (:workspace st) :all)) "\""
         ",\"focused\":\"" (jesc (:focused st)) "\""
         ",\"cpu\":" (or (:cpu-pct st) 0)
         ",\"ram\":" (or (:ram-pct st) 0)
         ",\"fps\":" (or (:fps st) 0)
         ",\"shader_us\":" (or (:last-shader-us st) 0)
         ",\"blit_us\":" (or (:last-blit-us st) 0)
         ",\"raw_kb\":" (int (/ (or (:delta-raw-b st) 0) 1024))
         ",\"wire_kb\":" (int (/ (or (:delta-wire-b st) 0) 1024))
         ",\"deltas\":" (or (:delta-cnt st) 0)
         ",\"undo\":" (count (:undo-stack st))
         ",\"copilot_out\":\"" (jesc (:copilot-out st)) "\""
         ",\"windows\":[" (str/join "," win-js) "]}")))

(defn- publish-scenes! [state-atom]
  (let [st @state-atom clients (:ws-clients st)]
    (when (seq clients)
      (let [scene (scene-json st) shell (shell/web-frame st)]
        (when (not= scene (:last-scene-json st))
          (swap! state-atom assoc :last-scene-json scene)
          (doseq [[cid _] clients] (ec.ws/send-text cid scene)))
        (when (not= shell (:last-shell-frame st))
          (swap! state-atom assoc :last-shell-frame shell)
          (let [packet (ec.json/encode shell)]
            (doseq [[cid _] clients] (ec.ws/send-text cid packet))))))))

(defn- send-full-textures! [state-atom cid]
  (let [st @state-atom]
    (ec.ws/send-text cid (scene-json st))
    (ec.ws/send-text cid (ec.json/encode (shell/web-frame st)))
    (doseq [[wid w] (:windows st)]
      (let [c (get-in st [:clients (:fd w)])
            surf (get-in c [:surfaces (:surf-id w)])
            buf (when (:buf surf) (get-in c [:buffers (:buf surf)]))]
        (when buf
          (ec.ws/send-damage cid wid (:pool buf) (:offset buf) (:w buf) (:h buf)
                             (:stride buf) (:fmt buf) 0 0 (:w buf) (:h buf)))))))

(defn- flush-wayland-deltas! [state-atom]
  (let [st @state-atom
        deltas (:pending-deltas st)
        wsc (:ws-clients st)]
    (when (seq deltas)
      (swap! state-atom assoc :pending-deltas [])
      (when (seq wsc)
        (doseq [d deltas]
          (let [wid (str (:fd d) ":" (:surf-id d))
                buf (:buf d)
                [dx dy dw dh] (:rect d)]
            (when (get-in st [:windows wid])
              (doseq [[cid _] wsc]
                (let [res (ec.ws/send-damage cid wid (:pool buf) (:offset buf)
                                             (:w buf) (:h buf) (:stride buf) (:fmt buf)
                                             dx dy dw dh)]
                  (swap! state-atom update :delta-raw-b (fn [x] (+ (or x 0) (or (:raw res) 0))))
                  (swap! state-atom update :delta-wire-b (fn [x] (+ (or x 0) (or (:wire res) 0))))
                  (swap! state-atom update :delta-cnt (fn [x] (inc (or x 0)))))))))))))

(defn- handle-ws-msg! [state-atom cid txt now-ms]
  ;; Minimal EDN/command protocol from browser viewer:
  ;;  "PTR x y mask" | "KEY down ks kc" | "SHELL [:ws :apps]" | "ACT :ws :apps" | "COPILOT (theme :dusk)" | "SYNC"
  (let [toks (vec (remove str/blank? (str/split (str/trim (str txt)) " ")))
        op (first toks)]
    (cond
      (= op "PTR")
      (let [x (int (read-string (nth toks 1)))
            y (int (read-string (nth toks 2)))
            m (int (read-string (nth toks 3)))]
        (handle-pointer! state-atom {:x x :y y :mask m :from-ws? true} now-ms))

      (= op "KEY")
      (let [dn (= (nth toks 1) "1")
            ks (int (read-string (nth toks 2)))
            kc (int (read-string (nth toks 3)))]
        (handle-key! state-atom {:down dn :keysym ks :keycode kc} now-ms))

      (= op "SHELL")
      (when-let [action (shell/web-action @state-atom (str/trim (subs (str/trim txt) (count op))))]
        (exec-shell-action! state-atom action))

      (= op "ACT")
      (let [a1 (keyword (nth toks 1))
            a2 (when (> (count toks) 2)
                 (let [s2 (nth toks 2)]
                   (if (str/starts-with? s2 ":") (keyword (subs s2 1)) s2)))]
        (exec-shell-action! state-atom (if a2 [a1 a2] [a1])))

      (= op "COPILOT")
      (let [expr (str/trim (subs txt 8))
            res (wm/eval-copilot! state-atom expr)]
        (swap! state-atom assoc :copilot-out res :dirty? true))

      (= op "SYNC")
      (send-full-textures! state-atom cid))
    (publish-scenes! state-atom)))

(defn- handle-wm-rpc! [state-atom rpc-fd]
  (when-let [cfd (ec.unix/accept rpc-fd)]
    (try
      (let [req (ec.unix/read cfd 8192)
            res (wm/eval-copilot! state-atom (or req "(status)"))]
        (ec.unix/write cfd (str res "\n")))
      (catch e (try (ec.unix/write cfd (str "err: " e "\n")) (catch _ nil))))
    (ec.os/close-fd cfd)))

;; ── Built-in Benchmark Mode (ecwm --bench) ───────────────────────────────────

(defn run-bench! []
  (let [fb (ec.gfx/create 1440 900)
        cfg sh/default-shader-cfg
        iters 60
        t0 (ec.time/monotonic)]
    (dotimes [i iters]
      (let [tm (* i 0.05)]
        (sh/render-backdrop! fb 1440 900 tm :dusk cfg)
        (sh/render-focus-aura! fb 20 64 900 816 :dusk cfg)
        (sh/render-frozen-overlay! fb 940 64 480 816 tm cfg)
        (sh/render-glass-pill! fb 12 8 560 38 14 :dusk cfg false)
        (sh/render-glass-pill! fb 534 8 372 38 14 :dusk cfg false)
        (sh/render-glass-pill! fb 1022 8 406 38 14 :dusk cfg false)
        (ec.gfx/shader fb :radial-gauge 1032 15 24 24 {:pct 0.42 :fg 0xff38bdf8 :track 0x33ffffff :thick 3.0})
        (sh/render-post-process! fb 1440 900 :dusk cfg)))
    (let [dt (max 1 (- (ec.time/monotonic) t0))
          stats (ec.gfx/stats fb)
          ms-per-frame (/ (* dt 1.0) iters)
          fps (int (/ 1000.0 ms-per-frame))]
      (println (str "ecwm 1440x900 FULL 5-shader (" iters " frames):   "
                    dt "ms total | " ms-per-frame " ms/frame | " fps " FPS | "
                    "shader-pass=" (int (/ (:shader-us stats) iters)) " us/frame")))
    ;; Interactive cached-backdrop benchmark (typical input/scroll/window frame)
    (sh/render-backdrop! fb 1440 900 0.5 :night cfg)
    (ec.gfx/save-backdrop fb)
    (let [t1 (ec.time/monotonic)]
      (dotimes [_ iters]
        (ec.gfx/restore-backdrop fb)
        (sh/render-focus-aura! fb 20 64 900 816 :night cfg)
        (sh/render-glass-pill! fb 12 8 560 38 14 :night cfg false)
        (sh/render-glass-pill! fb 534 8 372 38 14 :night cfg false)
        (sh/render-glass-pill! fb 1022 8 406 38 14 :night cfg false)
        (ec.gfx/shader fb :radial-gauge 1032 15 24 24 {:pct 0.42 :fg 0xff38bdf8 :track 0x33ffffff :thick 3.0}))
      (let [dt2 (max 1 (- (ec.time/monotonic) t1))
            stats2 (ec.gfx/stats fb)
            ms2 (/ (* dt2 1.0) iters)
            fps2 (int (/ 1000.0 ms2))]
        (println (str "ecwm 1440x900 INTERACTIVE (" iters " frames):     "
                      dt2 "ms total | " ms2 " ms/frame | " fps2 " FPS | "
                      "shader-pass=" (int (/ (:shader-us stats2) iters)) " us/frame"))))))

;; ── Main Entrypoint ──────────────────────────────────────────────────────────

(defn main [& args]
  (if (some (fn [a] (= a "--bench")) args)
    (run-bench!)
    (let [w 1440
          h 900
          fb (ec.gfx/create w h)
          wl-path (wl-socket-path)
          wl-fd (ec.wl/listen wl-path)
          rfb-fd (ec.rfb/listen (vnc-port))
          ws-fd  (ec.ws/listen (ws-port))
          rpc-fd (try (ec.unix/listen (wm-rpc-path)) (catch _ -1))
          now0 (ec.time/monotonic)
          state-atom (atom {:width w :height h
                            :start-ms now0
                            :theme :night
                            :mode :scroll
                            :workspace :all
                            :shader-cfg sh/default-shader-cfg
                            :clients {}
                            :windows {}
                            :order []
                            :widths {}
                            :focused nil
                            :scroll-x 0.0
                            :scroll-target 0.0
                            :undo-stack []
                            :rfb-clients {}
                            :ws-clients {}
                            :pending-deltas []
                            :delta-raw-b 0 :delta-wire-b 0 :delta-cnt 0
                            :hits []
                            :copilot? false
                            :copilot-input ""
                            :copilot-out nil
                            :control? false
                            :cpu-pct 8
                            :ram-pct 15
                            :fps 30
                            :frame-count 0
                            :last-fps-ms now0
                            :last-cg-ms now0
                            :dirty? true})]
      (println (str "ecwm pure-Enchant Wayland compositor ready: " wl-path
                    " | VNC :" (vnc-port) " | DeltaWS :" (ws-port) " | Copilot RPC " (wm-rpc-path)))
      ;; Render initial frame immediately
      (render-frame! state-atom fb now0)
      ;; Single non-blocking ec.os/poll event loop
      (loop []
        (let [st @state-atom
              fds (vec (concat [wl-fd rfb-fd ws-fd]
                               (when (>= rpc-fd 0) [rpc-fd])
                               (keys (:clients st))
                               (map :fd (vals (:rfb-clients st)))
                               (map :fd (vals (:ws-clients st)))))
              has-viewers? (or (seq (:rfb-clients st)) (seq (:ws-clients st)))
              timeout (cond
                        (not has-viewers?) 250
                        (:rfb-pending? st) 2
                        (:dirty? st) 4
                        (:cursor-anim? st) 16
                        :else 60)
              ready (ec.os/poll fds timeout)
              now (ec.time/monotonic)]
          ;; 1. Accept new Wayland clients
          (when (some (fn [f] (= f wl-fd)) ready)
            (loop []
              (when-let [cfd (ec.wl/accept wl-fd)]
                (swap! state-atom assoc-in [:clients cfd] (wl/new-client cfd))
                (recur))))
          ;; 2. Process Wayland client messages
          (doseq [cfd (keys (:clients @state-atom))]
            (when (some (fn [f] (= f cfd)) ready)
              (let [r (wl/process-client! state-atom cfd
                                          on-window-ready! on-window-closed! on-window-meta!)]
                (when (= r :eof)
                  (close-wl-client! state-atom cfd)))))
          ;; 3. Accept new RFB (VNC) clients
          (when (some (fn [f] (= f rfb-fd)) ready)
            (when-let [rc (ec.rfb/accept rfb-fd w h)]
              (swap! state-atom assoc-in [:rfb-clients (:id rc)] rc)
              (swap! state-atom assoc :dirty? true)))
          ;; 4. Poll RFB client input events
          (doseq [[cid rc] (:rfb-clients @state-atom)]
            (when (some (fn [f] (= f (:fd rc))) ready)
              (doseq [ev (ec.rfb/poll-events cid)]
                (let [tp (:type ev)]
                  (cond
                    (= tp :closed)  (swap! state-atom update :rfb-clients dissoc cid)
                    (= tp :fb-req)  (swap! state-atom assoc :dirty? true)
                    (= tp :pointer) (handle-pointer! state-atom ev now)
                    (= tp :key)     (handle-key! state-atom ev now))))))
          ;; 4b. Accept & poll native Wayland-Delta WebSocket viewers (:6080)
          (when (some (fn [f] (= f ws-fd)) ready)
            (when-let [wc (ec.ws/accept ws-fd)]
              (swap! state-atom assoc-in [:ws-clients (:id wc)] wc)))
          (doseq [[cid wc] (:ws-clients @state-atom)]
            (when (some (fn [f] (= f (:fd wc))) ready)
              (doseq [ev (ec.ws/poll cid)]
                (let [tp (:type ev)]
                  (cond
                    (= tp :closed) (swap! state-atom update :ws-clients dissoc cid)
                    (= tp :ready)  (send-full-textures! state-atom cid)
                    (= tp :msg)    (handle-ws-msg! state-atom cid (:text ev) now))))))
          ;; 4c. Push exact Wayland wl_surface.damage deltas straight to WebSocket viewers!
          (flush-wayland-deltas! state-atom)
          ;; 5. Harness Copilot AF_UNIX RPC
          (when (and (>= rpc-fd 0) (some (fn [f] (= f rpc-fd)) ready))
            (handle-wm-rpc! state-atom rpc-fd))
          ;; 6. Periodic cgroup + system telemetry (every 1s)
          (when (> (- now (:last-cg-ms @state-atom)) 1000)
            (wm/refresh-cgroups! state-atom)
            (let [sys (read-sys-telemetry)
                  fc (:frame-count @state-atom)]
              (swap! state-atom assoc
                :cpu-pct (:cpu-pct sys)
                :ram-pct (:ram-pct sys)
                :fps fc
                :frame-count 0
                :last-cg-ms now
                :dirty? true)))
          ;; 7. Step scrolling spring physics & cursor ripple/trail decay
          (wm/step-spring! state-atom)
          (when (:cursor-anim? @state-atom) (swap! state-atom assoc :dirty? true))
          ;; 8. Composite frame & push dirty Zlib/RRE tiles ONLY when an RFB viewer is connected
          (when (and (:dirty? @state-atom) (seq (:rfb-clients @state-atom)))
            (render-frame! state-atom fb now)
            (swap! state-atom update :frame-count inc)
            (doseq [[cid _] (:rfb-clients @state-atom)]
              (ec.rfb/send-frame cid fb)))
          (when (and (:dirty? @state-atom) (empty? (:rfb-clients @state-atom)))
            (swap! state-atom assoc :dirty? false))
          ;; 8b. Broadcast ~300-byte JSON scene-graph delta to WebSocket viewers (zero pixels!)
          (publish-scenes! state-atom)

          ;; 9. Always drain any remaining RFB & WebSocket TCP output buffers without stalling
          (let [pending? (or (some (fn [[cid _]] (ec.rfb/flush cid)) (:rfb-clients @state-atom))
                             (some (fn [[cid _]] (ec.ws/flush cid)) (:ws-clients @state-atom)))]
            (swap! state-atom assoc :rfb-pending? (boolean pending?))))
        (recur)))))
