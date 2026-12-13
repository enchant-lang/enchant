(ns ui.patterns.navigation.dock
  "UI Motif — Magnetic Edge-Snapping Floating Dock (`ui.patterns.navigation.dock`).

   A reusable, domain-agnostic floating toolbar motif for the UI / Enchant
   ecosystem (Dev Pin, PiP controls, quick palettes):
     - Icon-compact floating pill with a hover-revealed drag handle (`dock-handle`)
     - Force-responsive momentum throw & magnetic 4-edge snapping (`bottom`,
       `right`, `top`, `left`), flipping automatically between horizontal and
       vertical orientation depending on the snapped edge.
     - Pure physics functions compile directly to ES-module JS via
       `ec.anf/compile-js` so server and browser share one source of truth.")

;; ---------------------------------------------------------------------------
;; Pure Throw & Magnetic Edge-Snap Physics (Compiled to Browser JS via ANF->JS)
;; ---------------------------------------------------------------------------

(defn clamp-num [v lo hi]
  (if (< v lo)
    lo
    (if (> v hi) hi v)))

(defn project-pos
  "Project a 1D coordinate `pos` with throw velocity `vel` (px/ms) over
   momentum horizon `horizon-ms` (e.g. 165 ms), clamped to `[margin, max-v]`."
  [pos vel horizon-ms margin max-v]
  (clamp-num (+ pos (* vel horizon-ms)) margin max-v))

(defn snap-edge
  "Choose the target viewport edge from projected center `(cx, cy)` inside `(vw, vh)`:
     0 = bottom, 1 = right, 2 = top, 3 = left.
   Momentum throws naturally project `(cx, cy)` across the viewport so a brisk
   flick toward any edge magnetically snaps the dock to that edge."
  [cx cy vw vh]
  (let [d-left cx
        d-right (- vw cx)
        d-top cy
        d-bottom (- vh cy)
        min-h (if (< d-left d-right) d-left d-right)
        min-v (if (< d-top d-bottom) d-top d-bottom)]
    (if (< min-v min-h)
      (if (< d-top d-bottom) 2 0)
      (if (< d-left d-right) 3 1))))

(defn edge-orientation
  "Return 0 (horizontal) for bottom/top edges (0, 2) or 1 (vertical) for right/left (1, 3)."
  [edge]
  (if (= edge 1) 1 (if (= edge 3) 1 0)))

(defn throw-duration-ms
  "Compute spring snap duration (220..400 ms) responsive to throw speed (px/ms)."
  [speed]
  (clamp-num (+ 230 (* speed 95)) 220 400))

;; ---------------------------------------------------------------------------
;; UI Part Constructor (Server / LiveView Hiccup)
;; ---------------------------------------------------------------------------

(defn floating-dock
  "Build a `ui.catalog`-compatible magnetic floating dock Hiccup element.
   `opts`: `{:edge :bottom|:right|:top|:left :label \"Toolbar\" :class \"...\"}`"
  [opts & children]
  (let [edge (or (:edge opts) :bottom)
        edge-s (name edge)
        orient (if (or (= edge :left) (= edge :right)) "vertical" "horizontal")]
    (into [:div {:data-part "floating-dock"
                 :data-edge edge-s
                 :data-orientation orient
                 :role "toolbar"
                 :aria-label (or (:label opts) "Floating Dock")
                 :class (or (:class opts) "loom-floating-dock")}
           [:div {:data-part "dock-handle"
                  :role "button"
                  :tabindex "0"
                  :title "Drag or flick to throw to any edge"
                  :aria-label "Move toolbar"}
            "⠿"]]
          children)))
