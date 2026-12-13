;; Enchant Portable UI — 100% Pure-Enchant Wayland 1.x Client (`ec.display.desktop.wayland`).
;;
;; Zero libwayland-client, zero winit, zero smithay! Speaks the Wayland wire
;; protocol directly over `ec.wl/connect`, `ec.wl/send`, `ec.wl/recv`, and
;; `ec.wl/create-shm` (writable memfd shm pool):
;;   - wl_display / wl_registry / wl_compositor / wl_shm / xdg_wm_base / wl_seat
;;   - xdg_surface + xdg_toplevel (title, configure/resize, close)
;;   - wl_pointer (motion, button press/release, scroll axis)
;;   - wl_keyboard (evdev keycode + Shift/Ctrl modifiers -> portable key events)
(ns ^:native ec.display.desktop.wayland
  (:require [clojure.string :as str]))

;; ── Minimal US Evdev Keycode -> Key Event Table ─────────────────────────────

(def ^:private evdev-lower
  {2 "1" 3 "2" 4 "3" 5 "4" 6 "5" 7 "6" 8 "7" 9 "8" 10 "9" 11 "0"
   12 "-" 13 "="
   16 "q" 17 "w" 18 "e" 19 "r" 20 "t" 21 "y" 22 "u" 23 "i" 24 "o" 25 "p"
   26 "[" 27 "]"
   30 "a" 31 "s" 32 "d" 33 "f" 34 "g" 35 "h" 36 "j" 37 "k" 38 "l"
   39 ";" 40 "'" 41 "`" 43 "\\"
   44 "z" 45 "x" 46 "c" 47 "v" 48 "b" 49 "n" 50 "m" 51 "," 52 "." 53 "/"
   57 " "})

(def ^:private evdev-upper
  {2 "!" 3 "@" 4 "#" 5 "$" 6 "%" 7 "^" 8 "&" 9 "*" 10 "(" 11 ")"
   12 "_" 13 "+"
   16 "Q" 17 "W" 18 "E" 19 "R" 20 "T" 21 "Y" 22 "U" 23 "I" 24 "O" 25 "P"
   26 "{" 27 "}"
   30 "A" 31 "S" 32 "D" 33 "F" 34 "G" 35 "H" 36 "J" 37 "K" 38 "L"
   39 ":" 40 "\"" 41 "~" 43 "|"
   44 "Z" 45 "X" 46 "C" 47 "V" 48 "B" 49 "N" 50 "M" 51 "<" 52 ">" 53 "?"
   57 " "})

(defn evdev->key-event
  "Translate a Linux evdev keycode + modifier mask (`shift?`, `ctrl?`, `alt?`) into a
   portable key event matching `ec.display.terminal/parse-input-bytes`."
  ([code shift? ctrl?] (evdev->key-event code shift? ctrl? false))
  ([code shift? ctrl? alt?]
   (let [mods {:shift? (boolean shift?) :ctrl? (boolean ctrl?) :alt? (boolean alt?)}
         base (case code
                1   {:type :key :key :esc}
                14  {:type :key :key :backspace}
                15  {:type :key :key (if shift? :shift-tab :tab)}
                28  {:type :key :key :enter}
                96  {:type :key :key :enter}
                102 {:type :key :key :home}
                103 {:type :key :key :up}
                104 {:type :key :key :pgup}
                105 {:type :key :key :left}
                106 {:type :key :key :right}
                107 {:type :key :key :end}
                108 {:type :key :key :down}
                109 {:type :key :key :pgdn}
                111 {:type :key :key :delete}
                (let [ch (if shift? (get evdev-upper code) (get evdev-lower code))]
                  (when ch
                    {:type :key :key :char :ch (if (or ctrl? alt?) (str/lower-case ch) ch)})))]
     (when base (merge base mods)))))

;; ── Wayland Socket Path Discovery ───────────────────────────────────────────

(defn socket-path
  "Resolve `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` (falling back to `/run/user/<uid>/wayland-0`)."
  ([] (socket-path nil))
  ([explicit]
   (if (and (string? explicit) (not (str/blank? explicit)))
     explicit
     (let [disp (or (ec.sys/env "WAYLAND_DISPLAY") "wayland-0")
           rdir (ec.sys/env "XDG_RUNTIME_DIR")]
       (if (and (string? disp) (str/starts-with? disp "/"))
         disp
         (let [dir (if (and (string? rdir) (not (str/blank? rdir)))
                     rdir
                     (or (some (fn [cand] (when (ec.io.fs/exists? cand) cand))
                               ["/run/user/1000" "/run/user/0"])
                         "/tmp"))]
           (str dir "/" disp)))))))

;; ── Client State & Object ID Allocator ──────────────────────────────────────

(defn- alloc-id! [c]
  (let [id (:next-id @c)]
    (swap! c update :next-id inc)
    id))

(defn- wl-send!
  ([c obj op words] (ec.wl/send (:fd @c) obj op words []))
  ([c obj op words fds] (ec.wl/send (:fd @c) obj op words fds)))

(defn- bind-global! [c gname iface version]
  (let [nid (alloc-id! c)
        words (vec (concat [gname] (ec.wl/pack-str iface) [version nid]))]
    ;; wl_registry.bind (op 0): name, iface(str), version, new_id
    (wl-send! c (:registry-id @c) 0 words)
    nid))

;; ── Window & Double-Buffered SHM Management (Wayland / Niri / Smithay safe) ─

(defn- ensure-shm-buffer! [c w h]
  (let [st @c
        stride (* w 4)
        frame-sz (* stride h)
        total-sz (* frame-sz 2)]
    (if (and (:pool-id st) (>= (:shm-size st 0) total-sz)
             (= (:buf-w st) w) (= (:buf-h st) h)
             (:wl-buffer-0 st) (:wl-buffer-1 st))
      st
      (do
        ;; Release old wl_buffers & pool cleanly
        (when-let [b0 (:wl-buffer-0 st)] (wl-send! c b0 0 []))
        (when-let [b1 (:wl-buffer-1 st)] (wl-send! c b1 0 []))
        (when-let [old-wl-pool (:wl-pool st)] (wl-send! c old-wl-pool 1 []))
        (when-let [old-pid (:pool-id st)]
          (try (ec.wl/munmap-pool old-pid) (catch _ nil)))
        (let [shm     (ec.wl/create-shm total-sz)
              wl-pool (alloc-id! c)
              wl-b0   (alloc-id! c)
              wl-b1   (alloc-id! c)]
          ;; wl_shm.create_pool (op 0): new_id, fd, size
          (wl-send! c (:wl-shm st) 0 [wl-pool total-sz] [(:fd shm)])
          ;; Two distinct wl_buffers in the same pool (slot 0 at 0, slot 1 at frame-sz)
          (wl-send! c wl-pool 0 [wl-b0 0        w h stride 1])
          (wl-send! c wl-pool 0 [wl-b1 frame-sz w h stride 1])
          (swap! c assoc
                 :pool-id (:pool-id shm)
                 :shm-fd (:fd shm)
                 :shm-size total-sz
                 :frame-sz frame-sz
                 :wl-pool wl-pool
                 :wl-buffer-0 wl-b0
                 :wl-buffer-1 wl-b1
                 :buf-slot 0
                 :buf-w w :buf-h h)
          @c)))))

(defn- round-pos [x]
  (max 1 (int (+ 0.5 (double x)))))

(defn phys-dims
  "Compute physical pixel buffer `[phys-w phys-h]` for logical `(lw, lh)` and `scale`."
  [lw lh scale wp-viewport?]
  (let [sc (max 1.0 (double (or scale 1.0)))]
    (if wp-viewport?
      [(round-pos (* lw sc)) (round-pos (* lh sc))]
      (let [isc (max 1 (int (+ 0.5 sc)))]
        [(* lw isc) (* lh isc)]))))

(defn- setup-window-objects! [c]
  (let [st @c]
    (when (and (:wl-compositor st) (:wl-shm st) (:xdg-wm-base st) (not (:wl-surface st)))
      (let [surf     (alloc-id! c)
            xdg-surf (alloc-id! c)
            toplevel (alloc-id! c)]
        ;; wl_compositor.create_surface (op 0)
        (wl-send! c (:wl-compositor st) 0 [surf])
        ;; Attach wp_viewporter & wp_fractional_scale_v1 if advertised by compositor
        (when-let [vp-mgr (:wp-viewporter st)]
          (let [vp (alloc-id! c)]
            ;; wp_viewporter.get_viewport (op 1): id, surface
            (wl-send! c vp-mgr 1 [vp surf])
            (swap! c assoc :wp-viewport vp)))
        (when-let [fs-mgr (:wp-frac-mgr st)]
          (let [fs (alloc-id! c)]
            ;; wp_fractional_scale_manager_v1.get_fractional_scale (op 1): id, surface
            (wl-send! c fs-mgr 1 [fs surf])
            (swap! c assoc :wp-frac-scale fs)))
        ;; xdg_wm_base.get_xdg_surface (op 2): id, surface
        (wl-send! c (:xdg-wm-base st) 2 [xdg-surf surf])
        ;; xdg_surface.get_toplevel (op 1): id
        (wl-send! c xdg-surf 1 [toplevel])
        ;; xdg_toplevel.set_title (op 2) & set_app_id (op 3)
        (wl-send! c toplevel 2 (ec.wl/pack-str (or (:title st) "Enchant")))
        (wl-send! c toplevel 3 (ec.wl/pack-str (or (:app-id st) "enchant.ui")))
        ;; Initial empty commit so compositor sends xdg_surface.configure + preferred_scale
        (wl-send! c surf 6 []) ;; wl_surface.commit
        (swap! c assoc
               :wl-surface surf
               :xdg-surface xdg-surf
               :xdg-toplevel toplevel)))))

(defn- attach-late-hidpi-objects! [c]
  (let [st @c]
    (when-let [surf (:wl-surface st)]
      (when (and (:wp-viewporter st) (not (:wp-viewport st)))
        (let [vp (alloc-id! c)]
          (wl-send! c (:wp-viewporter st) 1 [vp surf])
          (swap! c assoc :wp-viewport vp)))
      (when (and (:wp-frac-mgr st) (not (:wp-frac-scale st)))
        (let [fs (alloc-id! c)]
          (wl-send! c (:wp-frac-mgr st) 1 [fs surf])
          (swap! c assoc :wp-frac-scale fs))))
    (when (and (:wp-cursor-mgr st) (:wl-pointer st) (not (:wp-cursor-dev st)))
      (let [dev (alloc-id! c)]
        ;; wp_cursor_shape_manager_v1.get_pointer (op 1): id, pointer
        (wl-send! c (:wp-cursor-mgr st) 1 [dev (:wl-pointer st)])
        (swap! c assoc :wp-cursor-dev dev)))))

;; Exact values from /usr/share/wayland-protocols/staging/cursor-shape/cursor-shape-v1.xml
(def ^:private cursor-shape-ids
  {:default       1
   :context-menu  2
   :help          3
   :pointer       4
   :progress      5
   :wait          6
   :cell          7
   :crosshair     8
   :text          9
   :vertical-text 10
   :grab          16
   :grabbing      17})

(defonce ACTIVE-CLIENT (atom nil))
(defonce CURSOR-OVERRIDE (atom nil))

(defn set-cursor-shape!
  "Set native Wayland hover cursor shape (`:default`, `:pointer`, `:text`, `:grab`, `:grabbing`)
   via `wp_cursor_shape_device_v1.set_shape` (op 1), deduplicated to avoid redundant wire traffic.
   Respects `CURSOR-OVERRIDE` (e.g. `:default` while a floating context menu is open)."
  [c shape-kw]
  (when c
    (let [st  @c
          sh  (or @CURSOR-OVERRIDE shape-kw :default)
          dev (:wp-cursor-dev st)
          ser (:pointer-serial st)]
      (when (and dev ser (not= sh (:cursor-shape st)))
        (when-let [sid (get cursor-shape-ids sh)]
          ;; wp_cursor_shape_device_v1.set_shape (op 1): serial, shape
          (wl-send! c dev 1 [ser sid])
          (swap! c assoc :cursor-shape sh)
          true)))))

(defn connect!
  "Connect to a Wayland compositor and request an xdg_toplevel window.
   `:raw-input? true` reports the seat as it is — `{:type :raw-key :code :down?
   :keysym}`, `{:type :raw-mods :depressed :latched :locked :group}`,
   `{:type :raw-keymap :format :size :fd}` (the caller owns `fd`),
   `{:type :raw-button :button :down?}`, `{:type :raw-axis :axis :value}` and
   `{:type :raw-key-leave}` — for hosts that forward input to their own
   clients (a nested compositor) instead of interpreting it."
  [{:keys [path title app-id width height scale raw-input? hide-cursor?]}]
  (let [spath (socket-path path)
        fd    (ec.wl/connect spath)
        init-sc (if (and (number? scale) (> scale 0)) (double scale) 1.0)
        c     (atom {:fd fd
                     :path spath
                     :title (or title "Enchant")
                     :app-id app-id
                     :raw-input? (boolean raw-input?)
                     :hide-cursor? (boolean hide-cursor?)
                     :width (or width 1080)
                     :height (or height 720)
                     :scale init-sc
                     :scale-override? (boolean (and (number? scale) (> scale 0)))
                     :next-id 3
                     :registry-id 2
                     :configured? false
                     :closed? false
                     :pointer-x 0
                     :pointer-y 0
                     :pointer-serial nil
                     :cursor-shape nil
                     :mouse-down? false
                     :last-click-ms 0
                     :last-click-x 0
                     :last-click-y 0
                     :click-count 0
                     :shift? false
                     :ctrl? false
                     :alt? false
                     :repeat-rate 25
                     :repeat-delay 400
                     :held-key nil
                     :events []})]
    ;; wl_display.get_registry (obj=1, op=1, new_id=2)
    (wl-send! c 1 1 [2])
    ;; wl_display.sync (obj=1, op=0, callback=3)
    (let [cb (alloc-id! c)]
      (wl-send! c 1 0 [cb])
      (swap! c assoc :sync-cb cb))
    c))

;; ── Incoming Wayland Event Dispatcher ───────────────────────────────────────

(defn- push-ev! [c ev]
  (when ev
    (swap! c update :events conj ev)))

(defn- update-scale! [c new-scale source]
  (let [st @c]
    (when (and (not (:scale-override? st))
               (number? new-scale)
               (>= new-scale 1.0)
               (<= new-scale 4.0)
               ;; Fractional scale takes precedence over coarse integer wl_output/surface scale
               (or (= source :fractional) (not (:has-frac-scale? st))))
      (let [sc (double new-scale)]
        (when (= source :fractional)
          (swap! c assoc :has-frac-scale? true))
        (when (not= sc (:scale @c))
          (swap! c assoc :scale sc)
          (push-ev! c {:type :scale :scale sc :width (:width @c) :height (:height @c)}))))))

(defn- handle-msg! [c msg]
  (let [st    @c
        obj   (:obj msg)
        op    (:op msg)
        words (:words msg)]
    (cond
      ;; wl_display (1): error (0), delete_id (1)
      (= obj 1)
      (when (= op 0)
        (let [err {:obj (nth words 0 0) :code (nth words 1 0)
                   :msg (:str (ec.wl/unpack-str words 2))}]
          (println "[ec.display.desktop.wayland] wl_display error:" err)
          (swap! c assoc :error err)))

      ;; wl_registry (2): global (0)
      (and (= obj (:registry-id st)) (= op 0))
      (let [gname (nth words 0)
            u     (ec.wl/unpack-str words 1)
            iface (:str u)
            ver   (nth words (:next u) 1)]
        (cond
          (= iface "wl_compositor")
          (let [v (min ver 6)]
            (swap! c assoc :wl-compositor (bind-global! c gname iface v) :compositor-ver v))

          (= iface "wl_shm")
          (swap! c assoc :wl-shm (bind-global! c gname iface 1))

          (= iface "xdg_wm_base")
          (swap! c assoc :xdg-wm-base (bind-global! c gname iface (min ver 2)))

          (= iface "wl_seat")
          (swap! c assoc :wl-seat (bind-global! c gname iface (min ver 5)))

          (= iface "wl_output")
          (when-not (:wl-output st)
            (swap! c assoc :wl-output (bind-global! c gname iface (min ver 3))))

          (= iface "wp_viewporter")
          (swap! c assoc :wp-viewporter (bind-global! c gname iface 1))

          (= iface "wp_fractional_scale_manager_v1")
          (swap! c assoc :wp-frac-mgr (bind-global! c gname iface 1))

          (= iface "wp_cursor_shape_manager_v1")
          (swap! c assoc :wp-cursor-mgr (bind-global! c gname iface 1))

          :else nil)
        (setup-window-objects! c)
        (attach-late-hidpi-objects! c))

      ;; wp_fractional_scale_v1: preferred_scale (op 0): scale_120 (uint)
      (and (= obj (:wp-frac-scale st)) (= op 0))
      (let [s120 (nth words 0 120)]
        (when (pos? s120)
          (update-scale! c (/ (double s120) 120.0) :fractional)))

      ;; wl_surface: preferred_buffer_scale (op 2, compositor v6+)
      (and (= obj (:wl-surface st)) (= op 2))
      (let [fac (nth words 0 1)]
        (when (pos? fac)
          (update-scale! c (double fac) :surface)))

      ;; wl_output: scale (op 2)
      (and (= obj (:wl-output st)) (= op 2))
      (let [fac (nth words 0 1)]
        (when (pos? fac)
          (update-scale! c (double fac) :output)))

      ;; xdg_wm_base: ping (0) -> pong (3)
      (and (= obj (:xdg-wm-base st)) (= op 0))
      (wl-send! c (:xdg-wm-base st) 3 [(nth words 0 0)])

      ;; xdg_toplevel: configure (0), close (1)
      (= obj (:xdg-toplevel st))
      (cond
        (= op 0)
        (let [nw (nth words 0 0)
              nh (nth words 1 0)]
          (when (and (pos? nw) (pos? nh))
            (swap! c assoc :pending-w nw :pending-h nh)))

        (= op 1)
        (do (swap! c assoc :closed? true)
            (push-ev! c {:type :close}))

        :else nil)

      ;; xdg_surface: configure (0) -> ack_configure (4)
      (and (= obj (:xdg-surface st)) (= op 0))
      (let [serial (nth words 0 0)
            nw (or (:pending-w st) (:width st))
            nh (or (:pending-h st) (:height st))
            first? (not (:configured? st))
            resized? (or first? (not= nw (:width st)) (not= nh (:height st)))]
        (wl-send! c (:xdg-surface st) 4 [serial])
        (swap! c assoc :configured? true :width nw :height nh)
        (when resized?
          (push-ev! c {:type :resize :width nw :height nh})))

      ;; wl_seat: capabilities (0) — bit 1 = pointer, bit 2 = keyboard
      (and (= obj (:wl-seat st)) (= op 0))
      (let [caps (nth words 0 0)]
        ;; A device that leaves the seat (an unplugged mouse, a virtual
        ;; pointer closed) takes its capability with it; release our object so
        ;; the next one is bound fresh instead of listening to a dead pointer.
        (when (and (zero? (bit-and caps 1)) (:wl-pointer st))
          (when-let [dev (:wp-cursor-dev st)] (wl-send! c dev 0 []))
          (wl-send! c (:wl-pointer st) 1 [])
          (swap! c dissoc :wl-pointer :wp-cursor-dev :pointer-serial))
        (when (and (zero? (bit-and caps 2)) (:wl-keyboard st))
          (wl-send! c (:wl-keyboard st) 0 [])
          (swap! c dissoc :wl-keyboard)
          (when (:raw-input? st) (push-ev! c {:type :raw-key-leave})))
        (when (and (pos? (bit-and caps 1)) (not (:wl-pointer @c)))
          (let [pid (alloc-id! c)]
            (wl-send! c (:wl-seat st) 0 [pid]) ;; get_pointer
            (swap! c assoc :wl-pointer pid)
            (attach-late-hidpi-objects! c)))
        (when (and (pos? (bit-and caps 2)) (not (:wl-keyboard @c)))
          (let [kid (alloc-id! c)]
            (wl-send! c (:wl-seat st) 1 [kid]) ;; get_keyboard
            (swap! c assoc :wl-keyboard kid))))

      ;; wl_pointer: enter(0), leave(1), motion(2), button(3), axis(4)
      ;; Convert Wayland logical fixed24.8 coords -> physical pixel coords accurately!
      (= obj (:wl-pointer st))
      (let [lw      (double (max 1 (or (:width st) 1)))
            lh      (double (max 1 (or (:height st) 1)))
            sc-raw  (double (or (:scale st) 1.0))
            sx-f    (if (:buf-w st) (/ (double (:buf-w st)) lw) sc-raw)
            sy-f    (if (:buf-h st) (/ (double (:buf-h st)) lh) sc-raw)
            to-phys (fn [fx sf]
                      (let [s (if (>= fx 2147483648) (- fx 4294967296) fx)]
                        (max 0 (int (+ 0.5 (* (/ (double s) 256.0) sf))))))]
        (case op
          0 (let [ser (nth words 0 0)
                  sx  (to-phys (nth words 2 0) sx-f)
                  sy  (to-phys (nth words 3 0) sy-f)]
              (swap! c assoc :pointer-serial ser :cursor-shape nil :pointer-x sx :pointer-y sy)
              ;; The caller draws its own pointer: wl_pointer.set_cursor(serial, null).
              (when (:hide-cursor? st)
                (wl-send! c (:wl-pointer st) 0 [ser 0 0 0]))
              (when (:raw-input? st)
                (push-ev! c {:type :mouse :action :move :x sx :y sy})))
          1 (do (swap! c assoc :pointer-serial nil :cursor-shape nil :mouse-down? false)
                (when (:raw-input? st) (push-ev! c {:type :mouse :action :leave})))
          2 (let [sx (to-phys (nth words 1 0) sx-f)
                  sy (to-phys (nth words 2 0) sy-f)]
              (swap! c assoc :pointer-x sx :pointer-y sy)
              (push-ev! c {:type :mouse :action :move :x sx :y sy
                           :down? (boolean (:mouse-down? @c))
                           :shift? (boolean (:shift? @c))}))
          3 (let [t-ms (nth words 1 0)
                  btn  (nth words 2 0)
                  st-v (nth words 3 0)]
              (cond
                (:raw-input? st)
                (push-ev! c {:type :raw-button :button btn :down? (= st-v 1)})

                ;; BTN_LEFT = 272 (0x110)
                (= btn 272)
                (let [down? (= st-v 1)
                      px    (:pointer-x @c)
                      py    (:pointer-y @c)
                      prev  @c
                      near? (and (<= (- px (:last-click-x prev 0)) 12)
                                 (>= (- px (:last-click-x prev 0)) -12)
                                 (<= (- py (:last-click-y prev 0)) 12)
                                 (>= (- py (:last-click-y prev 0)) -12)
                                 (<= (- t-ms (:last-click-ms prev 0)) 380))
                      cc    (if down?
                              (if near? (min 3 (inc (:click-count prev 0))) 1)
                              (:click-count prev 1))]
                  (swap! c assoc :mouse-down? down?)
                  (when down?
                    (swap! c assoc :last-click-ms t-ms :last-click-x px :last-click-y py :click-count cc))
                  (push-ev! c {:type :mouse
                               :action (if down? :down :up)
                               :x px
                               :y py
                               :clicks cc
                               :shift? (boolean (:shift? @c))}))

                ;; BTN_RIGHT = 273 (0x111) -> floating context menu!
                (= btn 273)
                (push-ev! c {:type :mouse
                             :action (if (= st-v 1) :right-down :right-up)
                             :x (:pointer-x @c)
                             :y (:pointer-y @c)
                             :shift? (boolean (:shift? @c))})

                :else nil))
          4 (let [axis (nth words 1 0)
                  val  (nth words 2 0)
                  sval (if (>= val 2147483648) (- val 4294967296) val)]
              (when (:raw-input? st)
                (push-ev! c {:type :raw-axis :axis axis :value sval}))
              (when (and (= axis 0) (not (:raw-input? st)))
                (push-ev! c {:type :mouse
                             :action (if (< sval 0) :wheel-up :wheel-down)
                             :x (:pointer-x @c)
                             :y (:pointer-y @c)})))
          nil))

      ;; wl_keyboard: leave(2), key(3), modifiers(4), repeat_info(5)
      (= obj (:wl-keyboard st))
      (case op
        ;; wl_keyboard.leave: stop key repeat & clear held modifiers immediately!
        2 (do (swap! c assoc :held-key nil :shift? false :ctrl? false :alt? false)
              (when (:raw-input? st) (push-ev! c {:type :raw-key-leave})))

        3 (let [code (nth words 2 0)
                st-v (nth words 3 0)
                mod? (or (= code 42) (= code 54) (= code 29) (= code 97) (= code 56) (= code 100))]
            (when (or (= code 42) (= code 54))
              (swap! c assoc :shift? (not= st-v 0)))
            (when (or (= code 29) (= code 97))
              (swap! c assoc :ctrl? (not= st-v 0)))
            (when (or (= code 56) (= code 100))
              (swap! c assoc :alt? (not= st-v 0)))
            (cond
              ;; Raw seat: every press and release, no client-side repeat
              ;; (the receiving clients repeat for themselves).
              (:raw-input? st)
              (let [kev (evdev->key-event code (:shift? @c) false false)]
                (push-ev! c {:type :raw-key :code code :down? (not= st-v 0)
                             :keysym (if (= :char (:key kev)) (int (first (:ch kev))) 0)}))

              ;; Key release -> cancel active key repeat if matching
              (= st-v 0)
              (when (and (:held-key @c) (= code (:code (:held-key @c))))
                (swap! c assoc :held-key nil))

              ;; Key press (1) or compositor-driven repeat (2)
              (or (= st-v 1) (= st-v 2))
              (when-let [kev (evdev->key-event code (:shift? @c) (:ctrl? @c) (:alt? @c))]
                (push-ev! c kev)
                ;; Schedule OS-native client-side repeat per `wl_keyboard.repeat_info`!
                (when (and (= st-v 1) (not mod?) (not= (:key kev) :esc)
                           (or (and (not (:ctrl? kev)) (not (:alt? kev)))
                               (contains? #{:backspace :delete :left :right :up :down :pgup :pgdn} (:key kev)))
                           (pos? (or (:repeat-rate @c) 0)))
                  (let [now   (ec.core.time/monotonic)
                        delay (max 50 (int (or (:repeat-delay @c) 400)))]
                    (swap! c assoc :held-key {:code code :ev kev :next-at (+ now delay)}))))

              :else nil))

        0 (when (and (:raw-input? st) (:keymap-fd msg))
            (push-ev! c {:type :raw-keymap :format (nth words 0 1) :size (nth words 1 0)
                         :fd (:keymap-fd msg)}))

        4 (let [dep (nth words 1 0)]
            (when (:raw-input? st)
              (push-ev! c {:type :raw-mods :depressed dep :latched (nth words 2 0)
                           :locked (nth words 3 0) :group (nth words 4 0)}))
            (swap! c assoc
                   :shift? (pos? (bit-and dep 1))
                   :ctrl?  (pos? (bit-and dep 4))
                   :alt?   (pos? (bit-and dep 8)))
            ;; Update held-key modifiers cleanly if user presses/releases Shift while holding
            (when-let [hk (:held-key @c)]
              (when-let [kev' (evdev->key-event (:code hk) (:shift? @c) (:ctrl? @c) (:alt? @c))]
                (swap! c assoc-in [:held-key :ev] kev'))))

        ;; wl_keyboard.repeat_info (op 5): rate (keys/sec, 0=disabled), delay (ms)
        5 (let [rate  (max 0 (int (nth words 0 25)))
                delay (max 0 (int (nth words 1 400)))]
            (swap! c assoc :repeat-rate rate :repeat-delay delay)
            (when (zero? rate)
              (swap! c assoc :held-key nil)))

        nil)

      :else nil)))

(defn poll-repeat-events!
  "Generate OS-cadence key-repeat events from `wl_keyboard.repeat_info` (`rate`, `delay`).
   Safe to call every event-loop tick with `(ec.core.time/monotonic)`."
  ([c] (poll-repeat-events! c (ec.core.time/monotonic)))
  ([c now-ms]
   (let [st   @c
         hk   (:held-key st)
         rate (int (or (:repeat-rate st) 0))]
     (if (or (nil? hk) (<= rate 0) (< now-ms (:next-at hk)))
       []
       (let [interval (max 8 (quot 1000 rate))]
         (loop [t (:next-at hk) out []]
           (if (or (> t now-ms) (>= (count out) 4))
             (do
               (swap! c assoc-in [:held-key :next-at]
                      (if (> t now-ms) t (+ now-ms interval)))
               out)
             (recur (+ t interval)
                    (conj out (assoc (:ev hk) :repeat? true))))))))))

(defn next-repeat-wait-ms
  "Return milliseconds until the next scheduled key-repeat tick (or `nil` when idle)."
  ([c] (next-repeat-wait-ms c (ec.core.time/monotonic)))
  ([c now-ms]
   (let [st @c]
     (when (and (:held-key st) (pos? (or (:repeat-rate st) 0)))
       (max 1 (- (:next-at (:held-key st)) now-ms))))))

(defn poll-events!
  "Drain all pending Wayland messages from the compositor + due OS key-repeat ticks."
  [c]
  (reset! ACTIVE-CLIENT c)
  (let [res (ec.wl/recv (:fd @c))]
    (if (= res :eof)
      (do (swap! c assoc :closed? true :held-key nil) [{:type :close}])
      (let [msgs (if (map? res) (:msgs res) (when (vector? res) res))
            fds  (when (map? res) (:fds res))]
        ;; The only fds a client receives here are wl_keyboard.keymap's. A raw
        ;; seat hands them to the caller; otherwise close them (no fd leaks).
        (let [kbd (:wl-keyboard @c)
              raw? (:raw-input? @c)
              left (atom (vec (or fds [])))
              msgs (if (vector? msgs)
                     (mapv (fn [m]
                             (if (and raw? kbd (= (:obj m) kbd) (= (:op m) 0) (seq @left))
                               (let [f (first @left)] (swap! left (comp vec rest)) (assoc m :keymap-fd f))
                               m))
                           msgs)
                     msgs)]
          (doseq [f @left]
            (when (and (number? f) (>= f 0))
              (try (ec.unix/close f) (catch _ nil))))
          (when (vector? msgs)
            (doseq [m msgs]
              (handle-msg! c m))))
        (let [evs  (:events @c)
              reps (poll-repeat-events! c)]
          (swap! c assoc :events [])
          (if (seq reps) (into evs reps) evs))))))

(defn present-fb!
  "Copy `fb-id` physical pixels `(phys-w × phys-h)` into the next double-buffered
   Wayland SHM slot and commit cleanly with HiDPI viewport/buffer_scale +
   `damage_buffer` (op 9) so Niri/Smithay presents razor-sharp 1:1 physical pixels."
  ([c fb-id phys-w phys-h]
   (present-fb! c fb-id phys-w phys-h (:width @c) (:height @c) (:scale @c)))
  ([c fb-id phys-w phys-h logical-w logical-h scale]
   (let [st (ensure-shm-buffer! c phys-w phys-h)]
     (when (and (:wl-surface st) (:wl-buffer-0 st) (:wl-buffer-1 st) (:pool-id st))
       (let [slot   (or (:buf-slot st) 0)
             off    (if (zero? slot) 0 (:frame-sz st))
             wl-buf (if (zero? slot) (:wl-buffer-0 st) (:wl-buffer-1 st))
             lw     (max 1 (int (or logical-w phys-w)))
             lh     (max 1 (int (or logical-h phys-h)))
             sc     (max 1.0 (double (or scale 1.0)))
             isc    (max 1 (int (+ 0.5 sc)))]
         (ec.wl/copy-fb-to-shm fb-id (:pool-id st) off)
         ;; Configure HiDPI mapping: wp_viewport.set_destination (exact fractional or integer!)
         ;; OR fallback to wl_surface.set_buffer_scale (op 8, compositor v3+) for integer HiDPI.
         (let [cver (or (:compositor-ver st) 1)]
           (if-let [vp (:wp-viewport st)]
             (do
               ;; Keep buffer_scale=1 when wp_viewport.set_destination is used (Wayland spec)
               (when (>= cver 3)
                 (wl-send! c (:wl-surface st) 8 [1]))
               (wl-send! c vp 2 [lw lh]))
             (when (>= cver 3)
               (wl-send! c (:wl-surface st) 8 [isc])))
           ;; wl_surface.attach (op 1): buffer, x=0, y=0
           (wl-send! c (:wl-surface st) 1 [wl-buf 0 0])
           ;; wl_surface.damage (logical) + wl_surface.damage_buffer (physical, op 9, compositor v4+)
           (wl-send! c (:wl-surface st) 2 [0 0 lw lh])
           (when (>= cver 4)
             (wl-send! c (:wl-surface st) 9 [0 0 phys-w phys-h])))
         ;; wl_surface.commit (op 6)
         (wl-send! c (:wl-surface st) 6 [])
         (swap! c assoc :buf-slot (- 1 slot))
         true)))))

(defn- bound-rects
  "Keep a damage list short: past 32 rectangles, their bounding box."
  [rects]
  (if (<= (count rects) 32)
    (vec rects)
    (let [x0 (apply min (map first rects)) y0 (apply min (map second rects))
          x1 (apply max (map (fn [[x _ w _]] (+ x w)) rects))
          y1 (apply max (map (fn [[_ y _ h]] (+ y h)) rects))]
      [[x0 y0 (- x1 x0) (- y1 y0)]])))

(defn present-fb-damage!
  "Present only `rects` ([[x y w h] ...], buffer pixels) of `fb-id`, or the
   whole frame when `rects` is :all. Each of the two shm slots remembers what
   it missed while the other was on screen, so a slot is always made whole
   before it is attached, and damage_buffer tells the compositor (and waypipe,
   which then ships only those pixels) exactly what changed."
  [c fb-id phys-w phys-h rects]
  (let [st (ensure-shm-buffer! c phys-w phys-h)]
    (when (and (:wl-surface st) (:wl-buffer-0 st) (:wl-buffer-1 st) (:pool-id st))
      (let [slot (or (:buf-slot st) 0)
            other (- 1 slot)
            off (if (zero? slot) 0 (:frame-sz st))
            wl-buf (if (zero? slot) (:wl-buffer-0 st) (:wl-buffer-1 st))
            full [[0 0 phys-w phys-h]]
            fresh? (not= [phys-w phys-h] (:missed-size st))
            missed (if fresh? full (get-in st [:missed slot] full))
            now-rects (if (= rects :all) full (vec rects))
            to-copy (if (or (= rects :all) (= missed full)) full (into missed now-rects))
            cver (or (:compositor-ver st) 1)]
        (if (= to-copy full)
          (ec.wl/copy-fb-to-shm fb-id (:pool-id st) off)
          (ec.wl/copy-fb-rects-to-shm fb-id (:pool-id st) off (vec (apply concat to-copy))))
        (when (>= cver 3) (wl-send! c (:wl-surface st) 8 [1]))
        (when-let [vp (:wp-viewport st)] (wl-send! c vp 2 [phys-w phys-h]))
        (wl-send! c (:wl-surface st) 1 [wl-buf 0 0])
        (doseq [[x y w h] now-rects]
          (if (>= cver 4)
            (wl-send! c (:wl-surface st) 9 [x y w h])
            (wl-send! c (:wl-surface st) 2 [x y w h])))
        (wl-send! c (:wl-surface st) 6 [])
        (swap! c (fn [m]
                   (-> m
                       (assoc :buf-slot other :missed-size [phys-w phys-h])
                       (assoc-in [:missed slot] [])
                       (assoc-in [:missed other]
                                 (let [prev (if fresh? full (get-in m [:missed other] full))]
                                   (if (or (= prev full) (= now-rects full)) full
                                       (bound-rects (into prev now-rects))))))))
        true))))

(defn rebind-globals!
  "Request a fresh `wl_display.get_registry` on an already-open Wayland connection
   so newly added Wayland protocol bindings take effect LIVE without restarting the window."
  [c]
  (let [reg (alloc-id! c)]
    (swap! c assoc :registry-id reg :cursor-shape nil)
    (wl-send! c 1 1 [reg])
    reg))

(defn disconnect! [c]
  (let [st @c]
    (when-let [pid (:pool-id st)]
      (try (ec.wl/munmap-pool pid) (catch _ nil)))
    (when-let [fd (:fd st)]
      (try (ec.wl/close-client fd) (catch _ nil)))
    true))
