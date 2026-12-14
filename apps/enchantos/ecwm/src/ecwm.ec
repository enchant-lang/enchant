;; ecwm.ec — EnchantOS Pure-Enchant Wayland Compositor, Scrolling WM,
;; Noctalia Shell, First-Party Shader Engine & Harness Copilot Server.
;; Compiled to ecwm.ecimg and supervised directly by ecinit PID 1.

(ns ecwm
  (:require [clojure.string :as str]
            [ecwm.render.shaders :as sh]
            [ecwm.wayland :as wl]
            [ecwm.layout :as wm]
            [ecwm.shell :as shell]
            [ecwm.shell.sidebar :as sidebar]
            [ecwm.host :as host]))

(defn- wl-socket-path []
  (let [dir (or (ec.sys/env "XDG_RUNTIME_DIR") "/run/user/0")
        disp (or (ec.sys/env "WAYLAND_DISPLAY") "wayland-1")]
    (str dir "/" disp)))

(defn- wm-rpc-path []
  (or (ec.sys/env "ECWM_SOCKET") "/run/ecinit/wm.sock"))

(defn- env-port
  "TCP port from env var `k`; nil when it is \"0\" or \"off\" (listener disabled).
   RFB and Delta-WS listen on every interface without authentication, so a
   desktop that is reached another way (a host Wayland session) turns them off."
  [k default]
  (let [p (ec.sys/env k)]
    (cond
      (or (nil? p) (str/blank? p)) default
      (contains? #{"0" "off" "none"} (str/trim p)) nil
      :else (try (int (read-string p)) (catch _ default)))))

(defn- vnc-port [] (env-port "ECWM_VNC_PORT" 5900))

(defn- read-sys-telemetry []
  (let [ram-pct
        (try
          (let [txt (ec.io.files/read "/proc/meminfo")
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
          (let [la (ec.io.files/read "/proc/loadavg")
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

(defn- sync-work-x!
  "Keep the window area right of the sidebar."
  [state-atom]
  (let [x (sidebar/work-x @state-atom)]
    (when (not= x (or (:work-x @state-atom) 0))
      (swap! state-atom assoc :work-x x :dirty? true)
      (wm/sync-window-sizes! state-atom))))

(defn- exec-shell-action! [state-atom action]
  (swap! state-atom assoc :last-action action)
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
        (swap! state-atom assoc :copilot-out res :copilot-input arg :dirty? true))

      (= op :sidebar)
      (sidebar/act! state-atom arg)

      (= op :sidebar-toggle)
      (do (sidebar/toggle! state-atom)
          (sync-work-x! state-atom)))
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
        middle-down? (not= 0 (bit-and mask 2))
        prev-middle? (not= 0 (bit-and prev-mask 2))
        middle-pressed? (and middle-down? (not prev-middle?))
        middle-released? (and (not middle-down?) prev-middle?)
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
    ;; The prism cursor is drawn over the composited scene on its own: moving
    ;; it repaints and presents only the rectangles it left and entered.
    (swap! state-atom assoc :ptr-x px :ptr-y py :ptr-mask mask :ptr-in? true :cursor-dirty? true)
    ;; Controls light up under the pointer: one scene frame when the control
    ;; under it changes, none while it moves within one.
    (let [hov (:action (shell/find-hit (:hits @state-atom) px py))]
      (when (not= hov (:hover @state-atom))
        (swap! state-atom assoc :hover hov :dirty? true)))
    (when moved?
      (swap! state-atom update :ptr-trail
        (fn [tr] (vec (take-last 7 (conj (or tr []) {:x old-x :y old-y :ms now-ms}))))))
    (when left-pressed?
      (swap! state-atom update :ptr-ripples
        (fn [rp] (vec (take-last 4 (conj (or rp []) {:x px :y py :ms now-ms}))))))
    (when (and (or scroll-up? scroll-dn?) (sidebar/inside? @state-atom px py))
      (sidebar/wheel! state-atom (if scroll-up? -60 60)))

    ;; 1. Always deliver button releases to the window that originally got the press (prevents stuck drags!)
    (when left-released?
      (when-let [bwid (:ptr-btn-win @state-atom)]
        (swap! state-atom assoc :ptr-btn-win nil)
        (when-let [bw (get-in @state-atom [:windows bwid])]
          (when-let [bc (get-in @state-atom [:clients (:fd bw)])]
            (wl/send-pointer-button! state-atom bc now-ms 272 false)))))
    (when middle-released?
      (when-let [mwid (:ptr-mbtn-win @state-atom)]
        (swap! state-atom assoc :ptr-mbtn-win nil)
        (when-let [mw (get-in @state-atom [:windows mwid])]
          (when-let [mc (get-in @state-atom [:clients (:fd mw)])]
            (wl/send-pointer-button! state-atom mc now-ms 274 false)))))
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

      ;; 3. Strip scroll on top bar (the sidebar scrolled itself above)
      (if (or (sidebar/inside? @state-atom px py)
              (and (or scroll-up? scroll-dn?) (< py wm/bar-h)))
        (if (sidebar/inside? @state-atom px py)
          (send-leave-ptr-win! state-atom)
          (let [st @state-atom
                delta (if scroll-up? -180 180)
                ms (wm/max-scroll st)
                cur (or (:scroll-target st) 0)]
            (swap! state-atom assoc :scroll-target (max 0 (min ms (+ cur delta))) :dirty? true)))

        ;; 4. Wayland window pointer enter / leave / motion / press / scroll
        (let [st @state-atom
              ;; During an active drag, keep forwarding motion to the grabbed window
              active-grab-wid (or (:ptr-btn-win st) (:ptr-rbtn-win st) (:ptr-mbtn-win st))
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
                    (when (or moved? left-pressed? right-pressed? middle-pressed?)
                      (wl/send-pointer-motion! c now-ms sx sy)))
                  (when left-pressed?
                    (swap! state-atom assoc :ptr-btn-win wid)
                    (wl/send-pointer-button! state-atom c now-ms 272 true))
                  (when right-pressed?
                    (swap! state-atom assoc :ptr-rbtn-win wid)
                    (wl/send-pointer-button! state-atom c now-ms 273 true))
                  (when middle-pressed?
                    (swap! state-atom assoc :ptr-mbtn-win wid)
                    (wl/send-pointer-button! state-atom c now-ms 274 true))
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
        ;; Track Shift(1), Ctrl(4), Alt(8), Super(64). A host seat reports
        ;; its own modifier state (see host-mods!), so its keys never do.
        new-mods (cond
                   (:host? ev) mods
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

;; Host seat modifiers are authoritative for its keymap (AltGr, Caps Lock, ...).
(defn- host-mods! [state-atom ev]
  (swap! state-atom assoc :mods (:depressed ev) :host-mods ev)
  (when-let [fw (get-in @state-atom [:windows (:focused @state-atom)])]
    (when-let [c (get-in @state-atom [:clients (:fd fw)])]
      (wl/send-keyboard-mods! state-atom c (:depressed ev) (:latched ev) (:locked ev) (:group ev)))))

;; The host seat's keyboard left our window: nothing is held any more.
(defn- release-keys! [state-atom]
  (when (not= 0 (or (:mods @state-atom) 0))
    (swap! state-atom assoc :mods 0)
    (when-let [fw (get-in @state-atom [:windows (:focused @state-atom)])]
      (when-let [c (get-in @state-atom [:clients (:fd fw)])]
        (wl/send-keyboard-mods! state-atom c 0)))))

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
  (let [t0 (ec.core.time/monotonic)
        st @state-atom
        vw (:width st)
        vh (:height st)
        t (/ (- now-ms (:start-ms st)) 1000.0)
        th (:theme st)
        cfg (:shader-cfg st)
        pal (sh/palette th)]
    ;; 1. First-Party Aurora Mesh Backdrop Shader
    (sh/render-backdrop-cached! state-atom fb vw vh now-ms t th cfg (sidebar/chrome st))

    ;; 2. Composite Wayland Windows (Scrolling Strip / Tile / Monocle)
    (let [layout (wm/compute-layout st)
          fid (:focused st)]
      (when (empty? layout)
        (let [x0 (wm/work-x st)
              cx (+ x0 (max 16 (int (/ (- vw x0 600) 2))))
              cy (max 120 (int (/ (- vh 180) 2)))]
          (sh/island! fb cx cy 600 180 th cfg)
          (sh/glow-text! fb (+ cx 40) (+ cy 45) "ENCHANTOS PURE-ENCHANT WAYLAND COMPOSITOR" (:accent pal)
                         (sh/with-alpha (:accent pal) 0x66))
          (sh/glow-text! fb (+ cx 40) (+ cy 75) "ZERO WLROOTS · ZERO SMITHAY · FIRST-PARTY SHADERS" (:fg pal) nil)
          (sh/glow-text! fb (+ cx 40) (+ cy 105)
                         (if (sidebar/enabled? st)
                           "THE STAGE WINDOW OPENS HERE · ⚙ CTL LAUNCHES APPS"
                           "CLICK ⚙ CTL OR ✦ REPL TO LAUNCH A BROWSER OR SHELL")
                         (:muted pal) nil)))
      (doseq [r layout]
        (let [w (get-in st [:windows (:wid r)])
              ox (:x r) wy (:y r) wh (:h r)
              ;; Windows scrolled left stop at the work area (the sidebar's edge).
              x0 (wm/work-x st)
              wx (max ox x0)
              ww (- (+ ox (:w r)) wx)]
          (when (and w (> ww 0) (< wx vw))
            ;; Focus Aura SDF Glow Shader
            (if (= (:id w) fid)
              (sh/render-focus-aura! fb wx wy ww wh th cfg)
              (ec.gfx/fill-rect fb (- wx 1) (- wy 1) (+ ww 2) (+ wh 2) 0x55334155))
            ;; Window background + Zero-copy wl_shm client buffer blit
            (ec.gfx/fill-rect fb wx wy ww wh 0xff0b1120)
            (when-let [c (get-in st [:clients (:fd w)])]
              (blit-surface-tree! state-atom fb (:fd w) c (:surf-id w) ox wy wx wy ww wh now-ms))
            ;; First-Party Frozen-Tint Shader when window's ecinit cgroup is frozen!
            (when (:frozen? w)
              (sh/render-frozen-overlay! fb wx wy ww wh t cfg))))))

    ;; 2b. The strip's position: a glowing thumb on a track along the bottom.
    (when (and (= (:mode st) :scroll) (> (count (wm/visible-windows st)) 1))
      (let [vis (wm/visible-windows st)
            n (count vis)
            x0 (wm/work-x st)
            track-w 280
            tx (+ x0 (quot (- vw x0 track-w) 2))
            ty (- vh 8)
            seg-w (max 24 (quot (- track-w 40) n))
            idx (or (first (keep-indexed (fn [i w] (when (= (:id w) (:focused st)) i)) vis)) 0)
            sx (+ tx (* idx (quot (- track-w seg-w) (max 1 (dec n)))))]
        (sh/glow-pill! fb tx ty track-w 4 {:radius 2 :fill 0x29ffffff :border 0})
        (sh/glow-pill! fb sx ty seg-w 4 {:radius 2 :fill (:accent pal) :border 0
                                         :glow (sh/with-alpha (:accent pal) 0xcc) :spread 10})))

    ;; 3. Pure-Enchant Noctalia Bar, Control Center & Harness Copilot Overlay
    (swap! state-atom assoc :hits (shell/render-native! fb st))

    ;; 4. First-Party Post-Process Night-Light Shader
    (sh/render-post-process! fb vw vh th cfg)

    ;; 5. Record frame & shader benchmarks
    (let [stats (ec.gfx/stats fb)
          dt-us (* (max 1 (- (ec.core.time/monotonic) t0)) 1000)]
      (swap! state-atom assoc
        :last-shader-us (:shader-us stats)
        :last-blit-us   (:blit-us stats)
        :last-frame-us  dt-us
        :dirty? false))))

;; ── Harness Copilot AF_UNIX RPC Server (/run/ecinit/wm.sock) ─────────────────


(defn- ws-port [] (env-port "ECWM_WS_PORT" 6080))

(defn- viewers? [st]
  (boolean (or (seq (:rfb-clients st)) (host/attached? st))))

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
          (let [packet (ec.data.json/encode shell)]
            (doseq [[cid _] clients] (ec.ws/send-text cid packet))))))))

(defn- send-full-textures! [state-atom cid]
  (let [st @state-atom]
    (ec.ws/send-text cid (scene-json st))
    (ec.ws/send-text cid (ec.data.json/encode (shell/web-frame st)))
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

(defn- host-rpc
  "Host-output requests: (attach-host \"/run/user/1000/wayland-1\"),
   (detach-host), (host). nil for anything else."
  [state-atom req]
  (let [form (try (read-string (str/trim (str req))) (catch _ nil))
        op (when (seq? form) (first form))]
    (cond
      (= op 'attach-host) (host/attach! state-atom (second form))
      (= op 'detach-host) (host/detach! state-atom)
      (= op 'host) (let [st @state-atom h (:host st)]
                     (pr-str {:attached (host/attached? st)
                              :path (:path h)
                              :width (:width st) :height (:height st)
                              :windows (count (:windows st))
                              :pointer [(:x h) (:y h) (:mask h)]
                              :buttons (:buttons h 0)
                              :last-action (:last-action st)}))
      ;; (hit X Y): the shell control under a point, for input tests.
      (= op 'hit) (let [st @state-atom hits (:hits st)]
                    (pr-str {:hits (mapv (fn [h] [(:x h) (:y h) (:w h) (:h h) (:action h)]) hits)
                             :hit (shell/find-hit hits (nth form 1 0) (nth form 2 0))
                             :ptr [(:ptr-x st) (:ptr-y st) (:ptr-mask st)]}))
      :else nil)))

(defn- handle-wm-rpc! [state-atom rpc-fd]
  (when-let [cfd (ec.unix/accept rpc-fd)]
    (try
      (let [req (or (ec.unix/read cfd 8192) "(status)")
            res (or (host-rpc state-atom req) (wm/eval-copilot! state-atom req))]
        (ec.unix/write cfd (str res "\n")))
      (catch e (try (ec.unix/write cfd (str "err: " e "\n")) (catch _ nil))))
    (ec.os/close-fd cfd)))

;; ── Built-in Benchmark Mode (ecwm --bench) ───────────────────────────────────

(defn run-bench! []
  (let [fb (ec.gfx/create 1440 900)
        cfg sh/default-shader-cfg
        iters 60
        t0 (ec.core.time/monotonic)]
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
    (let [dt (max 1 (- (ec.core.time/monotonic) t0))
          stats (ec.gfx/stats fb)
          ms-per-frame (/ (* dt 1.0) iters)
          fps (int (/ 1000.0 ms-per-frame))]
      (println (str "ecwm 1440x900 FULL 5-shader (" iters " frames):   "
                    dt "ms total | " ms-per-frame " ms/frame | " fps " FPS | "
                    "shader-pass=" (int (/ (:shader-us stats) iters)) " us/frame")))
    ;; Interactive cached-backdrop benchmark (typical input/scroll/window frame)
    (sh/render-backdrop! fb 1440 900 0.5 :night cfg)
    (ec.gfx/save-backdrop fb)
    (let [t1 (ec.core.time/monotonic)]
      (dotimes [_ iters]
        (ec.gfx/restore-backdrop fb)
        (sh/render-focus-aura! fb 20 64 900 816 :night cfg)
        (sh/render-glass-pill! fb 12 8 560 38 14 :night cfg false)
        (sh/render-glass-pill! fb 534 8 372 38 14 :night cfg false)
        (sh/render-glass-pill! fb 1022 8 406 38 14 :night cfg false)
        (ec.gfx/shader fb :radial-gauge 1032 15 24 24 {:pct 0.42 :fg 0xff38bdf8 :track 0x33ffffff :thick 3.0}))
      (let [dt2 (max 1 (- (ec.core.time/monotonic) t1))
            stats2 (ec.gfx/stats fb)
            ms2 (/ (* dt2 1.0) iters)
            fps2 (int (/ 1000.0 ms2))]
        (println (str "ecwm 1440x900 INTERACTIVE (" iters " frames):     "
                      dt2 "ms total | " ms2 " ms/frame | " fps2 " FPS | "
                      "shader-pass=" (int (/ (:shader-us stats2) iters)) " us/frame"))))))

;; ── Main Entrypoint ──────────────────────────────────────────────────────────

(defn- fb-for-size!
  "Framebuffers cannot be freed, so keep one per size (and role) ever used."
  ([fbs w h] (fb-for-size! fbs w h :scene))
  ([fbs w h role]
   (or (get @fbs [w h role])
       (let [fb (ec.gfx/create w h)] (swap! fbs assoc [w h role] fb) fb))))

;; ── Output: scene + prism cursor ────────────────────────────────────────────
;; The scene (backdrop, windows, shell) renders into one framebuffer; what
;; viewers see is a copy of it with the prism cursor on top. Moving the
;; pointer restores the rectangle the cursor left from the scene, draws it in
;; the new one, and presents just those two rectangles.

(defn- cursor-on? [st]
  (and (:ptr-in? st) (some? (:ptr-x st))))

(defn- cursor-box
  "Pixels the cursor, its comet trail and its click ripples cover."
  [st]
  (when (cursor-on? st)
    (let [px (:ptr-x st) py (:ptr-y st)
          boxes (concat [[(- px 12) (- py 12) 40 42]]
                        (map (fn [p] [(- (:x p) 8) (- (:y p) 8) 16 16]) (:ptr-trail st))
                        (map (fn [r] [(- (:x r) 36) (- (:y r) 36) 72 72]) (:ptr-ripples st)))
          x0 (max 0 (apply min (map first boxes)))
          y0 (max 0 (apply min (map second boxes)))
          x1 (min (:width st) (apply max (map (fn [[x _ w _]] (+ x w)) boxes)))
          y1 (min (:height st) (apply max (map (fn [[_ y _ h]] (+ y h)) boxes)))]
      (when (and (> x1 x0) (> y1 y0)) [x0 y0 (- x1 x0) (- y1 y0)]))))

(defn- draw-cursor!
  "Age the trail and ripples, draw the cursor on `out`; returns its box."
  [state-atom out now-ms]
  (swap! state-atom
         (fn [st]
           (let [trail (vec (filter (fn [pt] (< (- now-ms (:ms pt)) 160)) (or (:ptr-trail st) [])))
                 ripples (vec (filter (fn [rp] (< (- now-ms (:ms rp)) 240)) (or (:ptr-ripples st) [])))]
             (assoc st :ptr-trail trail :ptr-ripples ripples
                    :cursor-anim? (boolean (or (seq trail) (seq ripples)))))))
  (let [st @state-atom]
    (when (cursor-on? st)
      (sh/render-prism-cursor! out (:ptr-x st) (:ptr-y st) (:ptr-trail st) (:ptr-ripples st) now-ms
                               (:theme st) (some? (shell/find-hit (:hits st) (:ptr-x st) (:ptr-y st)))))
    (cursor-box st)))

(defn- compose-and-present!
  "Bring `out` up to date from `scene` (all of it after a scene frame, else
   only where the cursor was), draw the cursor, and send what changed."
  [state-atom scene out full? now]
  (let [st @state-atom w (:width st) h (:height st)
        old-box (:cursor-box st)]
    (if full?
      (ec.gfx/copy-rect out scene 0 0 w h)
      (when-let [[x y bw bh] old-box] (ec.gfx/copy-rect out scene x y bw bh)))
    (let [new-box (draw-cursor! state-atom out now)
          rects (if full? :all (vec (remove nil? [old-box new-box])))]
      (swap! state-atom assoc :cursor-box new-box :cursor-dirty? false)
      (doseq [[cid _] (:rfb-clients st)]
        (ec.rfb/send-frame cid out))
      (when (or (= rects :all) (seq rects))
        (host/present-damage! state-atom out w h rects now)))))

(defn- adopt-host-size!
  "Once the host has stopped resizing us, make its size ecwm's output size."
  [state-atom fbs fb-atom out-atom now]
  (let [st @state-atom hs (:host st)]
    (when-let [[w h] (:pending-size hs)]
      (when (>= (- now (:resize-at hs 0)) host/resize-settle-ms)
        (host/clear-pending-size! state-atom)
        (when (and (pos? w) (pos? h) (or (not= w (:width st)) (not= h (:height st))))
          (reset! fb-atom (fb-for-size! fbs w h))
          (reset! out-atom (fb-for-size! fbs w h :out))
          (swap! state-atom assoc :width w :height h :backdrop-key nil :dirty? true :cursor-box nil)
          (wm/sync-window-sizes! state-atom))))))

(defn- frame-due? [st now]
  (and (or (:dirty? st) (:cursor-dirty? st))
       (or (seq (:rfb-clients st))
           (and (host/attached? st)
                (:configured? @(get-in st [:host :c]))
                (>= (- now (get-in st [:host :last-present] 0)) host/min-present-ms)))))

(defn main [& args]
  (if (some (fn [a] (= a "--bench")) args)
    (run-bench!)
    (let [w (or (env-port "ECWM_WIDTH" 1440) 1440)  ; initial size until a host
          h (or (env-port "ECWM_HEIGHT" 900) 900)   ; window configures another
          fbs (atom {})
          fb-atom (atom (fb-for-size! fbs w h))
          out-atom (atom (fb-for-size! fbs w h :out))
          wl-path (wl-socket-path)
          wl-fd (ec.wl/listen wl-path)
          rfb-fd (if-let [p (vnc-port)] (ec.rfb/listen p) -1)
          ws-fd  (if-let [p (ws-port)] (ec.ws/listen p) -1)
          rpc-fd (try (ec.unix/listen (wm-rpc-path)) (catch _ -1))
          now0 (ec.core.time/monotonic)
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
                            :sidebar (sidebar/init)
                            :work-x 0
                            :dirty? true})
          host-input {:pointer (fn [ev] (handle-pointer! state-atom ev (ec.core.time/monotonic)))
                      :pointer-leave (fn []
                                       (send-leave-ptr-win! state-atom)
                                       (swap! state-atom assoc :ptr-in? false :cursor-dirty? true
                                              :hover nil :dirty? (or (some? (:hover @state-atom)) (:dirty? @state-atom))))
                      :key (fn [ev] (handle-key! state-atom ev (ec.core.time/monotonic)))
                      :leave-keys (fn [] (release-keys! state-atom))
                      :keymap (fn [ev] (wl/set-keymap! state-atom (:fd ev) (:size ev)))
                      :mods (fn [ev] (host-mods! state-atom ev))
                      :closed (fn [] (println "ecwm: host display closed; running headless"))}]
      (println (str "ecwm pure-Enchant Wayland compositor ready: " wl-path
                    " | VNC " (if (>= rfb-fd 0) (str ":" (vnc-port)) "off")
                    " | DeltaWS " (if (>= ws-fd 0) (str ":" (ws-port)) "off")
                    " | Copilot RPC " (wm-rpc-path)))
      (let [hd (ec.sys/env "ECWM_HOST_DISPLAY")]
        (when (and hd (not (str/blank? hd)))
          (println (str "ecwm: " (host/attach! state-atom hd)))))
      (sync-work-x! state-atom)
      (render-frame! state-atom @fb-atom now0)
      ;; Single non-blocking ec.os/poll event loop
      (loop []
        (let [st @state-atom
              hfd (host/host-fd st)
              lfd (sidebar/fd st)
              fds (vec (concat [wl-fd]
                               (when lfd [lfd])
                               (when (>= rfb-fd 0) [rfb-fd])
                               (when (>= ws-fd 0) [ws-fd])
                               (when (>= rpc-fd 0) [rpc-fd])
                               (when hfd [hfd])
                               (keys (:clients st))
                               (map :fd (vals (:rfb-clients st)))
                               (map :fd (vals (:ws-clients st)))))
              now-a (ec.core.time/monotonic)
              timeout (cond
                        (not (or (viewers? st) (seq (:ws-clients st)))) 250
                        (:rfb-pending? st) 2
                        (:dirty? st) 4
                        (:cursor-dirty? st) 4
                        (:cursor-anim? st) 16
                        :else (min 60 (or (host/wait-ms st now-a) 60)))
              ready (ec.os/poll fds timeout)
              ready? (fn [f] (some (fn [x] (= x f)) ready))
              now (ec.core.time/monotonic)]
          ;; 0. Host display: input, resize, close
          (when (and hfd (ready? hfd))
            (host/pump! state-atom host-input))
          (adopt-host-size! state-atom fbs fb-atom out-atom now)
          ;; 0b. The sidebar: replies, polling, the stage window
          (when (and lfd (ready? lfd))
            (sidebar/on-readable! state-atom now))
          (sidebar/tick! state-atom now)
          (sync-work-x! state-atom)
          ;; 1. Accept new Wayland clients
          (when (ready? wl-fd)
            (loop []
              (when-let [cfd (ec.wl/accept wl-fd)]
                (swap! state-atom assoc-in [:clients cfd] (wl/new-client cfd))
                (recur))))
          ;; 2. Process Wayland client messages
          (doseq [cfd (keys (:clients @state-atom))]
            (when (ready? cfd)
              (let [r (wl/process-client! state-atom cfd
                                          on-window-ready! on-window-closed! on-window-meta!)]
                (when (= r :eof)
                  (close-wl-client! state-atom cfd)))))
          ;; 3. Accept new RFB (VNC) clients
          (when (and (>= rfb-fd 0) (ready? rfb-fd))
            (when-let [rc (ec.rfb/accept rfb-fd (:width @state-atom) (:height @state-atom))]
              (swap! state-atom assoc-in [:rfb-clients (:id rc)] rc)
              (swap! state-atom assoc :dirty? true)))
          ;; 4. Poll RFB client input events
          (doseq [[cid rc] (:rfb-clients @state-atom)]
            (when (ready? (:fd rc))
              (doseq [ev (ec.rfb/poll-events cid)]
                (let [tp (:type ev)]
                  (cond
                    (= tp :closed)  (swap! state-atom update :rfb-clients dissoc cid)
                    (= tp :fb-req)  (swap! state-atom assoc :dirty? true)
                    (= tp :pointer) (handle-pointer! state-atom ev now)
                    (= tp :key)     (handle-key! state-atom ev now))))))
          ;; 4b. Accept & poll native Wayland-Delta WebSocket viewers
          (when (and (>= ws-fd 0) (ready? ws-fd))
            (when-let [wc (ec.ws/accept ws-fd)]
              (swap! state-atom assoc-in [:ws-clients (:id wc)] wc)))
          (doseq [[cid wc] (:ws-clients @state-atom)]
            (when (ready? (:fd wc))
              (doseq [ev (ec.ws/poll cid)]
                (let [tp (:type ev)]
                  (cond
                    (= tp :closed) (swap! state-atom update :ws-clients dissoc cid)
                    (= tp :ready)  (send-full-textures! state-atom cid)
                    (= tp :msg)    (handle-ws-msg! state-atom cid (:text ev) now))))))
          ;; 4c. Push exact Wayland wl_surface.damage deltas straight to WebSocket viewers
          (flush-wayland-deltas! state-atom)
          ;; 5. Copilot / host-control AF_UNIX RPC
          (when (and (>= rpc-fd 0) (ready? rpc-fd))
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
          (when (:cursor-anim? @state-atom) (swap! state-atom assoc :cursor-dirty? true))
          ;; 8. Composite only for someone who sees pixels: RFB viewers and the
          ;;    host window. Headless, clients get no frame callbacks and idle.
          (if (frame-due? @state-atom now)
            (let [scene? (boolean (:dirty? @state-atom))]
              (when scene?
                (render-frame! state-atom @fb-atom now)
                (swap! state-atom update :frame-count inc))
              (compose-and-present! state-atom @fb-atom @out-atom scene? now))
            (when-not (viewers? @state-atom)
              (swap! state-atom assoc :dirty? false :cursor-dirty? false)))
          ;; 8b. Broadcast the JSON scene graph to WebSocket viewers (zero pixels)
          (publish-scenes! state-atom)
          ;; 9. Drain RFB & WebSocket output buffers without stalling
          (let [pending? (or (some (fn [[cid _]] (ec.rfb/flush cid)) (:rfb-clients @state-atom))
                             (some (fn [[cid _]] (ec.ws/flush cid)) (:ws-clients @state-atom)))]
            (swap! state-atom assoc :rfb-pending? (boolean pending?))))
        (recur)))))
