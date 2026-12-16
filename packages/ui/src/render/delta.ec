;; Unified Delta Surface Protocol (`ui.render.delta`).
;;
;; One DRY abstraction shared by Wayland Delta (`wl_surface.damage_buffer` +
;; double-buffered SHM slots), E-Ink (`qtfb` partial/full + ghosting budget +
;; low-latency pen fast-path), WebSocket mirrors (color RGB / greyscale with
;; newcomer full-sync), VNC (RFB), and time-travel visual recorders.
;;
;; Every display backend is just a Sink with a policy:
;;   {:id :wayland|:eink|:ws|:vnc|:recorder
;;    :max-rects 32           ; coalesce past N rects into one bounding box
;;    :slots 2                ; 2 for Wayland double-buffered SHM, 1 for E-Ink/WS
;;    :full-refresh-after 28  ; optional e-ink ghosting budget (nil = unbounded)
;;    :present! (fn [fb w h copy-rects damage-rects full? slot] ...)}
(ns ^:native ui.render.delta)

;; ── 1. Rect Algebra (shared by Wayland, E-Ink, WebSocket, and Ink Fast-Path) ──

(defn clamp-rect
  "Clip `[x y w h]` to `[0..fb-w, 0..fb-h]`, returning nil if empty."
  [[x y w h] fb-w fb-h]
  (let [x0 (max 0 (int x))
        y0 (max 0 (int y))
        x1 (min fb-w (+ (int x) (int w)))
        y1 (min fb-h (+ (int y) (int h)))]
    (when (and (< x0 x1) (< y0 y1))
      [x0 y0 (- x1 x0) (- y1 y0)])))

(defn union-rect [[x1 y1 w1 h1] [x2 y2 w2 h2]]
  (let [lx (min x1 x2)
        ly (min y1 y2)
        rx (max (+ x1 w1) (+ x2 w2))
        by (max (+ y1 h1) (+ y2 h2))]
    [lx ly (- rx lx) (- by ly)]))

(defn rects-touch?
  ([r1 r2] (rects-touch? r1 r2 8))
  ([[x1 y1 w1 h1] [x2 y2 w2 h2] pad]
   (and (<= (- x1 pad) (+ x2 w2))
        (<= (- x2 pad) (+ x1 w1))
        (<= (- y1 pad) (+ y2 h2))
        (<= (- y2 pad) (+ y1 h1)))))

(defn bound-rects
  "Collapse damage lists longer than `max-rects` into their bounding box."
  ([rects] (bound-rects rects 32))
  ([rects max-rects]
   (if (<= (count rects) max-rects)
     (vec rects)
     [(reduce union-rect rects)])))

(defn coalesce-damage
  "Clamp, merge overlapping/adjacent rectangles, and bound list length."
  ([rects fb-w fb-h] (coalesce-damage rects fb-w fb-h 16))
  ([rects fb-w fb-h max-rects]
   (let [clean (vec (keep #(clamp-rect % fb-w fb-h) rects))]
     (cond
       (empty? clean) []
       (> (count clean) max-rects) [(reduce union-rect clean)]
       :else
       (reduce (fn [acc r]
                 (let [hit (first (keep-indexed (fn [i a] (when (rects-touch? a r) i)) acc))]
                   (if hit
                     (assoc acc hit (union-rect (nth acc hit) r))
                     (conj acc r))))
               []
               clean)))))

(defn full-damage? [damage w h]
  (or (= damage :all)
      (boolean (some (fn [[x y dw dh]] (and (= x 0) (= y 0) (= dw w) (= dh h))) damage))))

;; ── 2. N-Slot Missed-Damage Ledger (generalizes Wayland 2-slot & E-Ink 1-slot) ──

(defn make-slot-state
  "Create per-sink buffer slot + ghosting tracking state."
  [{:keys [slots max-rects full-refresh-after]
    :or {slots 1 max-rects 16 full-refresh-after nil}}]
  {:slots (max 1 slots)
   :max-rects max-rects
   :full-refresh-after full-refresh-after
   :slot 0
   :size nil
   :missed {}          ; slot-idx -> :all or [[x y w h] ...]
   :partial-count 0})

(defn plan-slot-present
  "Pure transition for one sink receiving `rects` (`:all` or `[[x y w h] ...]`)
   at framebuffer size `[w h]`. When `additive?` is true (e.g. live pen ink
   adding dark strokes onto white paper), the update does not consume the
   sink's ghost-clearing `:full-refresh-after` budget.
   Returns `{:state next-state :slot cur-slot :copy-rects :all|[...] :damage-rects :all|[...] :full? bool}`."
  ([st w h rects force-full?]
   (plan-slot-present st w h rects force-full? false))
  ([st w h rects force-full? additive?]
   (let [n (:slots st)
         slot (:slot st)
         fresh? (not= [w h] (:size st))
         full-in? (or fresh? force-full? (full-damage? rects w h))
         norm-rects (if full-in? :all (coalesce-damage rects w h (:max-rects st)))
         budget (:full-refresh-after st)
         over-budget? (and budget (not additive?) (not= norm-rects :all)
                           (>= (+ (:partial-count st) (count norm-rects)) budget))
         now-full? (or full-in? over-budget?)
         damage-rects (if now-full? :all norm-rects)
         missed-cur (if fresh? :all (get-in st [:missed slot] (if (> n 1) :all [])))
         copy-rects (cond
                      (or now-full? (= missed-cur :all)) :all
                      (empty? missed-cur) damage-rects
                      :else (coalesce-damage (into missed-cur damage-rects) w h (:max-rects st)))
         next-slot (rem (inc slot) n)
         next-missed
         (reduce (fn [m i]
                   (if (= i slot)
                     (assoc m i [])
                     (let [prev (if fresh? :all (get m i :all))]
                       (assoc m i (if (or (= prev :all) now-full?)
                                    :all
                                    (bound-rects (into prev damage-rects) (:max-rects st)))))))
                 (:missed st)
                 (range n))
         next-partial (cond
                        now-full? 0
                        additive? (:partial-count st)
                        :else (+ (:partial-count st) (count damage-rects)))]
     {:state (assoc st
                    :slot next-slot
                    :size [w h]
                    :missed next-missed
                    :partial-count next-partial)
      :slot slot
      :copy-rects copy-rects
      :damage-rects damage-rects
      :full? now-full?})))

;; ── 3. Retained Scene Differ ─────────────────────────────────────────────

(defn diff-scene
  "Compare two retained region scenes `before` and `after`.
   Returns `{:full? bool :changed [region ...] :damage [[x y w h] ...]}`."
  [before after w h]
  (if (or (empty? before)
          (not= (mapv :id before) (mapv :id after)))
    {:full? true :changed (vec after) :damage [[0 0 w h]]}
    (let [changed (reduce (fn [acc [old new]]
                            (if (= old new) acc (conj acc new)))
                          []
                          (map vector before after))
          rects (mapv (fn [r] [(:x r) (:y r) (:w r) (:h r)]) changed)]
      {:full? false
       :changed changed
       :damage (coalesce-damage rects w h)})))

;; ── 4. Multi-Sink Delta Hub ──────────────────────────────────────────────

(defn create-hub
  "Create a multi-sink Delta hub managing one shared framebuffer and any number
   of heterogeneous display sinks (Wayland, E-Ink, WebSocket, VNC, Recorder)."
  [w h]
  {:w (atom w)
   :h (atom h)
   :sinks (atom {})}) ; id -> {:spec sink-spec :state slot-state}

(defn attach-sink!
  "Register a display sink on `hub`. New sinks start uninitialized so they
   automatically receive a full frame on their first present."
  [hub sink-spec]
  (let [id (:id sink-spec)
        st (make-slot-state sink-spec)]
    (swap! (:sinks hub) assoc id {:spec sink-spec :state st})
    id))

(defn detach-sink! [hub id]
  (swap! (:sinks hub) dissoc id)
  true)

(defn broadcast-damage!
  "Fan out `rects` (`:all` or `[[x y w h] ...]`) to every attached sink on `hub`,
   honoring each sink's own slot ledger, max-rects coalescing, and ghosting budget.
   Pass `additive? true` for live ink strokes so they never trigger mid-stroke
   full-screen ghosting flashes."
  ([hub fb rects] (broadcast-damage! hub fb rects false false))
  ([hub fb rects force-full?] (broadcast-damage! hub fb rects force-full? false))
  ([hub fb rects force-full? additive?]
   (let [w @(:w hub)
         h @(:h hub)]
     (when (or force-full? (= rects :all) (seq rects))
       (doseq [[id {:keys [spec state]}] @(:sinks hub)]
         (let [plan (plan-slot-present state w h rects force-full? additive?)]
           (swap! (:sinks hub) assoc-in [id :state] (:state plan))
           ((:present! spec) fb w h (:copy-rects plan) (:damage-rects plan) (:full? plan) (:slot plan)))))
     true)))

(defn sync-newcomers!
  "Ensure any freshly-attached sink (`:size nil`) receives a full frame even when
   the scene itself had zero damage this tick."
  [hub fb]
  (let [w @(:w hub)
        h @(:h hub)]
    (doseq [[id {:keys [spec state]}] @(:sinks hub)]
      (when (nil? (:size state))
        (let [plan (plan-slot-present state w h :all true)]
          (swap! (:sinks hub) assoc-in [id :state] (:state plan))
          ((:present! spec) fb w h :all :all true (:slot plan)))))))

(defn sink-stats
  "Inspect per-sink slot & ghosting budget telemetry."
  [hub]
  (reduce (fn [m [id {:keys [state]}]]
            (assoc m id (select-keys state [:slot :slots :partial-count :full-refresh-after :size])))
          {}
          @(:sinks hub)))
