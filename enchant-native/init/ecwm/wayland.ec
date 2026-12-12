;; ecwm/wayland.ec — Pure-Enchant Wayland 1.x Server Protocol Engine.
;; "The protocol is data": zero libwayland-server, zero wlroots, zero Smithay.
;; Supports real Wayland clients (foot, firefox, etc.) over wl_shm + xdg_wm_base.

(ns ecwm.wayland)

(def globals
  [[1 "wl_compositor"          4]
   [2 "wl_shm"                 1]
   [3 "wl_output"              3]
   [4 "wl_seat"                5]
   [5 "xdg_wm_base"            2]
   [6 "wl_subcompositor"       1]
   [7 "wl_data_device_manager" 3]])

(defn- send! [fd obj op words]
  (ec.wl/send fd obj op words []))

(defn- send-fd! [fd obj op words fds]
  (ec.wl/send fd obj op words fds))

(defn new-client [fd]
  (let [cred (try (ec.os/peercred fd) (catch _ {:pid 0 :uid 0}))]
    {:fd        fd
     :pid       (or (:pid cred) 0)
     :uid       (or (:uid cred) 0)
     :objs      {1 {:type :wl_display}}
     :surfaces  {}
     :buffers   {}
     :pools     {}
     :pointer   nil
     :keyboard  nil
     :fds-queue []}))

(defn next-serial! [state-atom]
  (let [s (inc (or (:serial @state-atom) 1))]
    (swap! state-atom assoc :serial s)
    s))

(defn send-toplevel-configure! [state-atom fd xdg-surf-id toplevel-id w h activated?]
  (let [serial (next-serial! state-atom)
        ;; xdg_toplevel states: 4=activated, 5..8=tiled_left/right/top/bottom
        states (if activated? [20 4 5 6 7 8] [16 5 6 7 8])]
    (send! fd toplevel-id 0 (vec (concat [w h] states)))
    (send! fd xdg-surf-id 0 [serial])))

(defn send-toplevel-close! [fd toplevel-id]
  (send! fd toplevel-id 1 []))

(defn send-frame-done! [fd surf-callbacks now-ms]
  (doseq [cb surf-callbacks]
    (send! fd cb 0 [now-ms])
    (send! fd 1 1 [cb])))

(defn send-pointer-enter! [state-atom client surf-id sx sy]
  (when-let [ptr (:pointer client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) ptr 0 [serial surf-id (* sx 256) (* sy 256)])
      (send! (:fd client) ptr 5 []))))

(defn send-pointer-leave! [state-atom client surf-id]
  (when-let [ptr (:pointer client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) ptr 1 [serial surf-id])
      (send! (:fd client) ptr 5 []))))

(defn send-pointer-motion! [client now-ms sx sy]
  (when-let [ptr (:pointer client)]
    (send! (:fd client) ptr 2 [now-ms (* sx 256) (* sy 256)])
    (send! (:fd client) ptr 5 [])))

(defn send-pointer-button! [state-atom client now-ms btn pressed?]
  (when-let [ptr (:pointer client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) ptr 3 [serial now-ms btn (if pressed? 1 0)])
      (send! (:fd client) ptr 5 []))))

(defn send-pointer-axis! [client now-ms value-steps]
  (when-let [ptr (:pointer client)]
    ;; axis 0 = vertical scroll, value in Wayland fixed24.8
    (send! (:fd client) ptr 4 [now-ms 0 (* value-steps 256)])
    (send! (:fd client) ptr 5 [])))

(defn send-keyboard-enter! [state-atom client surf-id]
  (when-let [kbd (:keyboard client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) kbd 1 [serial surf-id 0]))))

(defn send-keyboard-leave! [state-atom client surf-id]
  (when-let [kbd (:keyboard client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) kbd 2 [serial surf-id]))))

(defn send-keyboard-key! [state-atom client now-ms keycode pressed?]
  (when-let [kbd (:keyboard client)]
    (let [serial (next-serial! state-atom)]
      (send! (:fd client) kbd 3 [serial now-ms keycode (if pressed? 1 0)]))))

(defn send-keyboard-mods!
  ([state-atom client depressed] (send-keyboard-mods! state-atom client depressed 0 0 0))
  ([state-atom client depressed latched locked group]
   (when-let [kbd (:keyboard client)]
     (let [serial (next-serial! state-atom)]
       (send! (:fd client) kbd 4 [serial depressed latched locked group])))))

(defn set-keymap!
  "Serve the keymap in `fd` (an xkb_v1 keymap of `size` bytes, owned from now
   on) to every keyboard, current and future — a nested ecwm speaks its host
   seat's layout so forwarded keycodes mean what the user typed."
  [state-atom fd size]
  (when-let [old (:keymap @state-atom)]
    (try (ec.os/close-fd (:fd old)) (catch _ nil)))
  (swap! state-atom assoc :keymap {:fd fd :size size})
  (doseq [[cfd c] (:clients @state-atom)]
    (when-let [kbd (:keyboard c)]
      (send-fd! cfd kbd 0 [1 size] [fd]))))

;; ── Protocol Message Dispatcher ──────────────────────────────────────────────

(defn- handle-bind! [state-atom fd words]
  (let [gname (nth words 0)
        u     (ec.wl/unpack-str words 1)
        iface (:str u)
        nxt   (:next u)
        new-id (nth words (inc nxt))
        kw    (keyword iface)]
    (swap! state-atom assoc-in [:clients fd :objs new-id] {:type kw :name gname})
    (cond
      (= iface "wl_shm")
      (do (send! fd new-id 0 [0])   ;; ARGB8888
          (send! fd new-id 0 [1]))  ;; XRGB8888

      (= iface "wl_output")
      (let [w (:width @state-atom)
            h (:height @state-atom)
            make-w  (ec.wl/pack-str "EnchantOS")
            model-w (ec.wl/pack-str "ecwm-0")]
        (send! fd new-id 0 (vec (concat [0 0 380 240 0] make-w model-w [0])))
        (send! fd new-id 1 [3 w h 60000])
        (send! fd new-id 3 [1])
        (send! fd new-id 2 []))

      (= iface "wl_seat")
      (do (send! fd new-id 0 [3]) ;; pointer(1) | keyboard(2)
          (send! fd new-id 1 (ec.wl/pack-str "seat0"))))))

(defn- handle-msg! [state-atom fd msg on-window-ready! on-window-closed! on-window-meta!]
  (let [obj-id (:obj msg)
        op     (:op msg)
        words  (:words msg)
        client (get-in @state-atom [:clients fd])
        obj    (get-in client [:objs obj-id])
        otype  (:type obj)]
    (cond
      ;; wl_display
      (= otype :wl_display)
      (cond
        (= op 0) ;; sync(cb)
        (let [cb (nth words 0)
              s  (next-serial! state-atom)]
          (send! fd cb 0 [s])
          (send! fd 1 1 [cb]))

        (= op 1) ;; get_registry(reg)
        (let [reg (nth words 0)]
          (swap! state-atom assoc-in [:clients fd :objs reg] {:type :wl_registry})
          (doseq [[gname iface ver] globals]
            (send! fd reg 0 (vec (concat [gname] (ec.wl/pack-str iface) [ver]))))))

      ;; wl_registry
      (= otype :wl_registry)
      (when (= op 0)
        (handle-bind! state-atom fd words))

      ;; wl_compositor
      (= otype :wl_compositor)
      (cond
        (= op 0) ;; create_surface(id)
        (let [sid (nth words 0)]
          (swap! state-atom assoc-in [:clients fd :objs sid] {:type :wl_surface})
          (swap! state-atom assoc-in [:clients fd :surfaces sid]
            {:id sid :buf nil :pending-buf nil :has-pending? false
             :frame-cbs [] :xdg-surf nil :toplevel nil :configured? false}))

        (= op 1) ;; create_region(id)
        (let [rid (nth words 0)]
          (swap! state-atom assoc-in [:clients fd :objs rid] {:type :wl_region})))

      ;; wl_shm
      (= otype :wl_shm)
      (when (= op 0) ;; create_pool(id, size) + fd
        (let [pid-obj (nth words 0)
              sz      (nth words 1)
              fq      (get-in @state-atom [:clients fd :fds-queue])
              shm-fd  (first fq)]
          (swap! state-atom assoc-in [:clients fd :fds-queue] (vec (rest fq)))
          (when shm-fd
            (let [pool-handle (ec.wl/mmap-pool shm-fd sz)]
              (swap! state-atom assoc-in [:clients fd :objs pid-obj]
                {:type :wl_shm_pool :handle pool-handle})
              (swap! state-atom assoc-in [:clients fd :pools pid-obj]
                {:handle pool-handle :size sz})))))

      ;; wl_shm_pool (Wayland spec: keep mmap alive until all wl_buffers from it are destroyed!)
      (= otype :wl_shm_pool)
      (cond
        (= op 0) ;; create_buffer(id, off, w, h, stride, fmt)
        (let [bid    (nth words 0)
              off    (nth words 1)
              w      (nth words 2)
              h      (nth words 3)
              stride (nth words 4)
              fmt    (nth words 5)
              handle (:handle obj)]
          (swap! state-atom assoc-in [:clients fd :objs bid] {:type :wl_buffer :pool handle})
          (swap! state-atom assoc-in [:clients fd :buffers bid]
            {:id bid :pool handle :offset off :w w :h h :stride stride :fmt fmt})
          (swap! state-atom update-in [:clients fd :pool-refs handle] (fn [c] (inc (or c 0)))))

        (= op 1) ;; destroy (defer munmap if buffers still reference this pool!)
        (let [handle (:handle obj)
              refs   (or (get-in @state-atom [:clients fd :pool-refs handle]) 0)]
          (swap! state-atom assoc-in [:clients fd :pool-dead handle] true)
          (when (and handle (<= refs 0))
            (ec.wl/munmap-pool handle)
            (swap! state-atom update-in [:clients fd :pools] dissoc obj-id))
          (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
          (send! fd 1 1 [obj-id]))

        (= op 2) ;; resize(new_size)
        (when (:handle obj)
          (ec.wl/resize-pool (:handle obj) (nth words 0))))

      ;; wl_buffer
      (= otype :wl_buffer)
      (when (= op 0) ;; destroy
        (let [handle (:pool obj)
              refs   (dec (or (get-in @state-atom [:clients fd :pool-refs handle]) 1))
              dead?  (get-in @state-atom [:clients fd :pool-dead handle])]
          (swap! state-atom assoc-in [:clients fd :pool-refs handle] (max 0 refs))
          (when (and handle dead? (<= refs 0))
            (ec.wl/munmap-pool handle))
          (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
          (swap! state-atom update-in [:clients fd :buffers] dissoc obj-id)
          (send! fd 1 1 [obj-id])))

      ;; wl_surface
      (= otype :wl_surface)
      (cond
        (= op 0) ;; destroy
        (do (on-window-closed! state-atom fd obj-id)
            (swap! state-atom update-in [:clients fd :surfaces] dissoc obj-id)
            (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
            (send! fd 1 1 [obj-id]))

        (= op 1) ;; attach(buf_id, x, y)
        (let [bid (nth words 0)]
          (swap! state-atom update-in [:clients fd :surfaces obj-id]
            assoc :pending-buf (if (= bid 0) nil bid) :has-pending? true))

        (or (= op 2) (= op 9)) ;; damage(x, y, w, h) / damage_buffer(x, y, w, h)
        (let [s32 (fn [v] (if (> v 2147483647) (- v 4294967296) v))
              dx (max 0 (s32 (nth words 0)))
              dy (max 0 (s32 (nth words 1)))
              dw (max 0 (s32 (nth words 2)))
              dh (max 0 (s32 (nth words 3)))]
          (when (and (> dw 0) (> dh 0))
            (swap! state-atom update-in [:clients fd :surfaces obj-id :pending-dmg]
              (fn [ds] (conj (or ds []) [dx dy dw dh])))))

        (= op 3) ;; frame(cb_id)
        (let [cb (nth words 0)]
          (swap! state-atom update-in [:clients fd :surfaces obj-id :frame-cbs]
            (fn [cbs] (conj (or cbs []) cb))))

        (= op 6) ;; commit
        (let [surf (get-in @state-atom [:clients fd :surfaces obj-id])]
          (when surf
            ;; Promote pending buffer & release previous buffer
            (when (:has-pending? surf)
              (let [old-buf (:buf surf)
                    new-buf (:pending-buf surf)]
                (when (and old-buf (not= old-buf new-buf)
                           (get-in @state-atom [:clients fd :buffers old-buf]))
                  (send! fd old-buf 0 []))
                (swap! state-atom update-in [:clients fd :surfaces obj-id]
                  assoc :buf new-buf :has-pending? false)))
            ;; Initial xdg_toplevel configure handshake on first commit
            (when (and (:toplevel surf) (not (:configured? surf)))
              (swap! state-atom assoc-in [:clients fd :surfaces obj-id :configured?] true)
              (on-window-ready! state-atom fd obj-id (:xdg-surf surf) (:toplevel surf)))
            ;; Queue exact Wayland damage delta for native WebSocket viewers (zero full-frame scan!)
            (let [s2 (get-in @state-atom [:clients fd :surfaces obj-id])
                  bid (:buf s2)
                  buf (when bid (get-in @state-atom [:clients fd :buffers bid]))
                  dmgs (:pending-dmg s2)]
              (swap! state-atom assoc-in [:clients fd :surfaces obj-id :pending-dmg] [])
              (when buf
                (let [bw (:w buf) bh (:h buf)
                      first-or-resized? (or (not= (:last-w s2) bw) (not= (:last-h s2) bh))
                      rect (if (or first-or-resized? (empty? dmgs))
                             [0 0 bw bh]
                             (let [x0 (apply min (map first dmgs))
                                   y0 (apply min (map second dmgs))
                                   x1 (min bw (apply max (map (fn [[x _ w _]] (+ x w)) dmgs)))
                                   y1 (min bh (apply max (map (fn [[_ y _ h]] (+ y h)) dmgs)))]
                               [x0 y0 (max 0 (- x1 x0)) (max 0 (- y1 y0))]))]
                  (swap! state-atom update-in [:clients fd :surfaces obj-id] assoc :last-w bw :last-h bh)
                  (when (and (> (nth rect 2) 0) (> (nth rect 3) 0))
                    (swap! state-atom update :pending-deltas
                      (fn [q] (conj (or q []) {:fd fd :surf-id obj-id :buf buf :rect rect})))))))
            (swap! state-atom assoc :dirty? true))))

      ;; xdg_wm_base
      (= otype :xdg_wm_base)
      (cond
        (= op 0) (send! fd 1 1 [obj-id])
        (= op 1) ;; create_positioner(id)
        (swap! state-atom assoc-in [:clients fd :objs (nth words 0)] {:type :xdg_positioner})
        (= op 2) ;; get_xdg_surface(id, surf_id)
        (let [xid (nth words 0)
              sid (nth words 1)]
          (swap! state-atom assoc-in [:clients fd :objs xid] {:type :xdg_surface :surf sid})
          (swap! state-atom assoc-in [:clients fd :surfaces sid :xdg-surf] xid)))

      ;; xdg_surface
      (= otype :xdg_surface)
      (cond
        (= op 0) ;; destroy
        (do (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
            (send! fd 1 1 [obj-id]))
        (= op 1) ;; get_toplevel(tl_id)
        (let [tid (nth words 0)
              sid (:surf obj)]
          (swap! state-atom assoc-in [:clients fd :objs tid] {:type :xdg_toplevel :surf sid :xdg-surf obj-id})
          (swap! state-atom assoc-in [:clients fd :surfaces sid :toplevel] tid))
        (= op 2) ;; get_popup(pid, parent, pos)
        (let [pid (nth words 0)]
          (swap! state-atom assoc-in [:clients fd :objs pid] {:type :xdg_popup :surf (:surf obj)}))
        (= op 3) ;; set_window_geometry(x, y, w, h)
        (let [s32 (fn [v] (if (> v 2147483647) (- v 4294967296) v))
              gx (s32 (nth words 0))
              gy (s32 (nth words 1))]
          (swap! state-atom update-in [:clients fd :surfaces (:surf obj)]
            assoc :geo-x gx :geo-y gy)))

      ;; xdg_toplevel
      (= otype :xdg_toplevel)
      (cond
        (= op 0) ;; destroy
        (do (on-window-closed! state-atom fd (:surf obj))
            (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
            (send! fd 1 1 [obj-id]))
        (= op 2) ;; set_title(str)
        (let [title (:str (ec.wl/unpack-str words 0))]
          (do (swap! state-atom assoc-in [:clients fd :surfaces (:surf obj) :title] title)
            (on-window-meta! state-atom fd (:surf obj) :title title)))
        (= op 3) ;; set_app_id(str)
        (let [app (:str (ec.wl/unpack-str words 0))]
          (do (swap! state-atom assoc-in [:clients fd :surfaces (:surf obj) :app-id] app)
            (on-window-meta! state-atom fd (:surf obj) :app-id app))))

      ;; wl_seat
      (= otype :wl_seat)
      (cond
        (= op 0) ;; get_pointer(id)
        (let [pid (nth words 0)]
          (swap! state-atom assoc-in [:clients fd :objs pid] {:type :wl_pointer})
          (swap! state-atom assoc-in [:clients fd :pointer] pid))

        (= op 1) ;; get_keyboard(id)
        (let [kid (nth words 0)
              host-km (:keymap @state-atom)
              km  (or host-km (ec.wl/keymap-fd))]
          (swap! state-atom assoc-in [:clients fd :objs kid] {:type :wl_keyboard})
          (swap! state-atom assoc-in [:clients fd :keyboard] kid)
          (send-fd! fd kid 0 [1 (:size km)] [(:fd km)])
          (when-not host-km (ec.os/close-fd (:fd km)))
          (send! fd kid 5 [25 600]))

        (= op 2) ;; get_touch
        (swap! state-atom assoc-in [:clients fd :objs (nth words 0)] {:type :wl_touch}))

      ;; wl_subcompositor + wl_subsurface (required by Chromium Ozone Wayland!)
      (= otype :wl_subcompositor)
      (when (= op 1) ;; get_subsurface(id, surface, parent)
        (let [sub-id (nth words 0)
              sid    (nth words 1)
              pid    (nth words 2)]
          (swap! state-atom assoc-in [:clients fd :objs sub-id]
            {:type :wl_subsurface :surf sid :parent pid})
          (swap! state-atom assoc-in [:clients fd :surfaces sid :sub-x] 0)
          (swap! state-atom assoc-in [:clients fd :surfaces sid :sub-y] 0)
          (swap! state-atom update-in [:clients fd :surfaces pid :children]
            (fn [ch] (let [v (or ch [])]
                       (if (some (fn [x] (= x sid)) v) v (conj v sid)))))))

      (= otype :wl_subsurface)
      (cond
        (= op 0) ;; destroy
        (let [sid (:surf obj)
              pid (:parent obj)]
          (swap! state-atom update-in [:clients fd :surfaces pid :children]
            (fn [ch] (vec (remove (fn [x] (= x sid)) (or ch [])))))
          (swap! state-atom update-in [:clients fd :objs] dissoc obj-id)
          (send! fd 1 1 [obj-id]))

        (= op 1) ;; set_position(x, y)
        (let [s32 (fn [v] (if (> v 2147483647) (- v 4294967296) v))
              sx  (s32 (nth words 0))
              sy  (s32 (nth words 1))
              sid (:surf obj)]
          (swap! state-atom assoc-in [:clients fd :surfaces sid :sub-x] sx)
          (swap! state-atom assoc-in [:clients fd :surfaces sid :sub-y] sy)
          (swap! state-atom assoc :dirty? true)))

      (= otype :wl_data_device_manager)
      (cond
        (= op 0) (swap! state-atom assoc-in [:clients fd :objs (nth words 0)] {:type :wl_data_source})
        (= op 1) (swap! state-atom assoc-in [:clients fd :objs (nth words 0)] {:type :wl_data_device}))

      :else nil)))

(defn process-client! [state-atom fd on-window-ready! on-window-closed! on-window-meta!]
  (let [res (ec.wl/recv fd)]
    (if (= res :eof)
      :eof
      (do
        (when (seq (:fds res))
          (swap! state-atom update-in [:clients fd :fds-queue]
            (fn [q] (vec (concat (or q []) (:fds res))))))
        (doseq [m (:msgs res)]
          (try
            (handle-msg! state-atom fd m on-window-ready! on-window-closed! on-window-meta!)
            (catch _ nil)))
        (if (:eof res) :eof :ok)))))
