;; ecwm/host.ec — present ecwm inside a parent Wayland session.
;;
;; ecwm normally owns the screen (or is watched over RFB / Delta-WS). With a
;; host attached it is also an ordinary xdg_toplevel of a parent compositor:
;; every composited frame goes to the host window, the window's size becomes
;; ecwm's output size, and the host seat's raw evdev keys and pointer buttons
;; drive ecwm exactly like local input. The host is optional and transient:
;; when its connection ends (window closed, waypipe dropped) ecwm keeps running
;; headless with all of its clients, and a later attach shows them again.
;;
;; ECWM_HOST_TRACE=1 prints every host event (input debugging).
(ns ecwm.host
  (:require [clojure.string :as str]
            [ec.display.desktop.wayland :as wlc]))

(def resize-settle-ms 120)
(def min-present-ms 8)

(defn attached? [st] (some? (:host st)))

(defn host-fd [st] (when-let [c (get-in st [:host :c])] (:fd @c)))

(defn attach!
  "Open a toplevel on the Wayland display at `path` (socket path or display
   name). Replaces any current host. Returns a status string."
  [state-atom path]
  (let [st @state-atom
        p (str (or path ""))
        sock (cond
               (str/blank? p) (wlc/socket-path)
               (str/starts-with? p "/") p
               :else (str (or (ec.sys/env "XDG_RUNTIME_DIR") "/tmp") "/" p))]
    (when-let [old (get-in st [:host :c])] (wlc/disconnect! old))
    (try
      (let [c (wlc/connect! {:path sock :title "ecwm" :app-id "ecwm"
                             :width (:width st) :height (:height st)
                             :scale 1.0 :raw-input? true :hide-cursor? true})]
        (swap! state-atom assoc :host {:c c :path sock :mask 0 :x 0 :y 0
                                       :last-present 0}
               :dirty? true)
        (str "attached " sock))
      (catch e
        (swap! state-atom dissoc :host)
        (str "attach failed: " sock ": " e)))))

(defn detach! [state-atom]
  (when-let [c (get-in @state-atom [:host :c])]
    (try (wlc/disconnect! c) (catch _ nil)))
  (swap! state-atom dissoc :host)
  "detached")

(defn- pointer-ev [h ev]
  {:x (:x h) :y (:y h) :mask (:mask ev (:mask h))})

;; RFB button mask, shared with handle-pointer!: 1 left, 2 middle, 4 right,
;; 8 wheel up, 16 wheel down.
(def ^:private button-bit {272 1 274 2 273 4})

(defn- translate
  "Turn one host event into ecwm input. Returns [host' actions] where an action
   is [:pointer ev] | [:pointer-leave] | [:key ev] | [:keymap ev] | [:mods ev] |
   [:leave-keys] | [:closed]; a resize is recorded on the host and adopted
   once it settles."
  [h ev]
  (case (:type ev)
    :mouse
    (cond
      (= (:action ev) :move)
      (let [h (assoc h :x (:x ev) :y (:y ev))]
        [h [[:pointer (pointer-ev h {})]]])
      (= (:action ev) :leave) [h [[:pointer-leave]]]
      :else [h []])

    :raw-button
    (if-let [bit (get button-bit (:button ev))]
      (let [m (if (:down? ev) (bit-or (:mask h) bit) (bit-and (:mask h) (bit-not bit)))
            h (assoc h :mask m :buttons (inc (:buttons h 0)))]
        [h [[:pointer (pointer-ev h {})]]])
      [h []])

    :raw-axis
    (if (and (= 0 (:axis ev)) (not= 0 (:value ev)))
      (let [bit (if (neg? (:value ev)) 8 16)]
        ;; A wheel notch is a press immediately followed by a release.
        [h [[:pointer (pointer-ev h {:mask (bit-or (:mask h) bit)})]
            [:pointer (pointer-ev h {})]]])
      [h []])

    :raw-key
    [h [[:key {:down (:down? ev) :keycode (:code ev) :keysym (:keysym ev 0)}]]]

    :raw-key-leave
    [h [[:leave-keys]]]

    :raw-keymap
    [h [[:keymap ev]]]

    :raw-mods
    [h [[:mods ev]]]

    :resize
    [(assoc h :pending-size [(:width ev) (:height ev)] :resize-at (ec.core.time/monotonic)) []]

    :close
    [h [[:closed]]]

    [h []]))

(defn pump!
  "Drain host events. `on` maps :pointer / :key / :closed to handlers taking the
   translated event. Returns true when the host is still attached."
  [state-atom on]
  (when-let [h (:host @state-atom)]
    (let [evs (try (wlc/poll-events! (:c h)) (catch e [{:type :close}]))
          _ (when (ec.sys/env "ECWM_HOST_TRACE") (doseq [ev evs] (println "[ecwm.host]" (pr-str ev))))
          [h acts] (reduce (fn [[h acc] ev] (let [[h' a] (translate h ev)] [h' (into acc a)]))
                           [h []] evs)]
      (swap! state-atom assoc :host h)
      (doseq [[k ev] acts]
        (cond
          (= k :pointer) ((:pointer on) ev)
          (= k :pointer-leave) ((:pointer-leave on))
          (= k :key) ((:key on) (assoc ev :host? true))
          (= k :keymap) ((:keymap on) ev)
          (= k :mods) ((:mods on) ev)
          (= k :leave-keys) ((:leave-keys on))
          (= k :closed) (do (detach! state-atom) ((:closed on)))))
      (attached? @state-atom))))

(defn clear-pending-size! [state-atom]
  (swap! state-atom update :host (fn [h] (when h (dissoc h :pending-size)))))

(defn wait-ms
  "Poll timeout contribution while a resize is settling."
  [st now]
  (when-let [h (:host st)]
    (when (:pending-size h)
      (max 1 (- (+ (:resize-at h 0) resize-settle-ms) now)))))

(defn present-damage!
  "Show `rects` of framebuffer `fb` (w×h) in the host window, or all of it
   when `rects` is :all. Returns true when a frame was committed."
  [state-atom fb w h rects now]
  (when-let [hs (:host @state-atom)]
    (when (:configured? @(:c hs))
      (try
        (wlc/present-fb-damage! (:c hs) fb w h rects)
        (swap! state-atom assoc-in [:host :last-present] now)
        true
        (catch e
          (println "[ecwm.host] present failed, detaching:" e)
          (detach! state-atom)
          false)))))

(defn present!
  "Show framebuffer `fb` (w×h) in the host window, at most once per
   min-present-ms. Returns true when a frame was committed."
  [state-atom fb w h now]
  (when-let [hs (:host @state-atom)]
    (when (and (:configured? @(:c hs))
               (>= (- now (:last-present hs 0)) min-present-ms))
      (try
        (wlc/present-fb! (:c hs) fb w h w h 1.0)
        (swap! state-atom assoc-in [:host :last-present] now)
        true
        (catch e
          (println "[ecwm.host] present failed, detaching:" e)
          (detach! state-atom)
          false)))))
