(ns ui.viewport
  "Pure two-pane layout in integer CSS pixels. Supply measurements from the
  same coordinate space on each viewport, keyboard or content size change."
  (:require [logic]))

(defn usable-height
  "Height above a keyboard intersecting [top, top + height). A keyboard
  already excluded by the visual viewport costs no additional space."
  [top height keyboard-top keyboard-height]
  (if (<= height 0) 0
    (if (<= keyboard-height 0) height
      (if (>= keyboard-top (+ top height)) height
        (if (<= (+ keyboard-top keyboard-height) top) height
          (if (<= keyboard-top top) 0 (- keyboard-top top)))))))

(defn fits-axis
  "1 if both minimum extents and their gap fit, 0 otherwise.
  The caller supplies nonnegative extents."
  [extent first-min second-min gap]
  (if (>= extent (+ first-min second-min gap)) 1 0))

(defn allocate
  "Nearest feasible primary extent. If no split fits, keep the full extent."
  [extent preferred first-min second-min gap]
  (if (= 1 (fits-axis extent first-min second-min gap))
    (if (< preferred first-min) first-min
      (if (> preferred (- extent second-min gap)) (- extent second-min gap) preferred))
    extent))

(defn reserve
  "Limit a requested reservation to the nonnegative height available."
  [height requested]
  (if (<= height 0) 0
    (if (<= requested 0) 0
      (if (> requested height) height requested))))

(defn- placement [width height pw sw ph sh gap stack?]
  ;; The first solution wins. On the shared axis both minima must fit
  ;; independently. Solo is always feasible, even with no visible pixels.
  (let [pair (if (>= height (max ph sh)) (fits-axis width pw sw gap) 0)
        stack (if (and stack? (>= width (max pw sw))) (fits-axis height ph sh gap) 0)]
    (first (logic/run 1 q
             (logic/disj* [(logic/=== [q 1] [:pair pair])
                           (logic/=== [q 1] [:stack stack])
                           (logic/=== q :solo)])))))

(defn layout
  "Prefer :pair, then :stack (unless :stack? false), then :solo.
  Supply :width and :height of the visible viewport. Optional :top,
  :keyboard-top, :keyboard-height and :gap default to zero. :primary-width
  and :primary-height prefer half the split axis by default. Pane minima
  use :min-primary-width, :min-primary-height and their secondary peers.
  :composer-height raises the primary minimum as needed, and reserves
  space within that pane. :tier counts height thresholds met in :tiers.
  :typing indicates an active editor with occlusion or little space."
  [opts]
  (let [width (max 0 (get opts :width 0))
        top (get opts :top 0)
        visible (max 0 (get opts :height 0))
        height (usable-height top visible (get opts :keyboard-top 0) (get opts :keyboard-height 0))
        gap (max 0 (get opts :gap 0))
        pw (max 1 (get opts :min-primary-width 272))
        sw (max 1 (get opts :min-secondary-width 252))
        requested (max 0 (get opts :composer-height 0))
        ph (max requested 1 (get opts :min-primary-height 160))
        sh (max 1 (get opts :min-secondary-height 300))
        mode (placement width height pw sw ph sh gap (get opts :stack? true))
        w (if (= mode :pair)
            (allocate width (get opts :primary-width (quot (- width gap) 2)) pw sw gap)
            width)
        h (if (= mode :stack)
            (allocate height (get opts :primary-height (quot (- height gap) 2)) ph sh gap)
            height)
        composer (reserve h requested)]
    {:layout mode :width width :height height :top top
     :primary-width w :primary-height h
     :secondary-width (case mode :pair (- width w gap) :stack width 0)
     :secondary-height (case mode :pair height :stack (- height h gap) 0)
     :composer-height composer :content-height (- h composer)
     :typing (boolean (and (:editing opts)
                           (or (< height visible) (< height (get opts :typing-threshold 360)))))
     :tier (count (filter #(>= height %) (get opts :tiers [230 350 525])))}))
