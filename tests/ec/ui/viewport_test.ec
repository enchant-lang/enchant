(ns ui.viewport-test
  (:require [ui.viewport :as viewport]))

;; ec -p tests/ec prove ui.viewport-test/law-allocation
;; Repeat for the other scalar laws. The proofs use the actual integer helpers.
(defn law-axis-fit [extent a b gap]
  (= (viewport/fits-axis extent a b gap)
     (if (< (- extent gap a) b) 0 1)))

(defn law-reserve [height request]
  (let [used (viewport/reserve height request)]
    (and (>= used 0) (<= used (if (< height 0) 0 height)))))

(defn law-usable-height [top height keyboard size]
  (let [available (viewport/usable-height top height keyboard size)]
    (and (>= available 0)
         (<= available (if (< height 0) 0 height)))))

(defn law-allocation [extent preferred a b gap]
  (let [primary (viewport/allocate extent preferred a b gap)]
    (if (< extent (+ a b gap))
      (= primary extent)
      (and (>= primary a) (>= (- extent primary gap) b)))))

;; A keyboard beginning at the visual bottom has already been excluded.
(defn law-resized [top height size]
  (= (viewport/usable-height top height (+ top height) size)
     (if (< height 0) 0 height)))

;; Exhaust the boundaries of a small configurable layout, including zero
;; extents, exact fits, excess space and a composer larger than the viewport.
(doseq [w (range 0 9) h (range 0 9) gap [0 1] request [0 4 9] stack? [true false]]
  (let [opts {:width w :height h :gap gap :stack? stack?
              :min-primary-width 3 :min-secondary-width 2
              :min-primary-height 2 :min-secondary-height 3
              :primary-width 20 :primary-height -1
              :composer-height request :tiers [2 5]}
        result (viewport/layout opts)
        min-h (max 2 request)
        expected (cond (and (>= w (+ 5 gap)) (>= h (max min-h 3))) :pair
                       (and stack? (>= h (+ min-h gap 3)) (>= w 3)) :stack
                       :else :solo)
        primary (case expected :pair [(- w gap 2) h] :stack [w min-h] [w h])
        secondary (case expected :pair [2 h] :stack [w (- h gap min-h)] [0 0])]
    (assert (= expected (:layout result)) (str opts " -> " result))
    (assert (= primary [(:primary-width result) (:primary-height result)]))
    (assert (= secondary [(:secondary-width result) (:secondary-height result)]))
    (assert (= (min h request) (:composer-height result)))
    (assert (= (second primary) (+ (:content-height result) (:composer-height result))))
    (assert (= (cond (< h 2) 0 (< h 5) 1 :else 2) (:tier result)))))

;; Scroll offsets and OS keyboard policies must not change pane geometry.
(doseq [top [0 19] w [280 375 523 524 820 1440 7680]
        h [0 160 229 230 299 300 349 350 359 360 459 460 524 525 1080 4320]]
  (let [opts {:width w :top top :height h :composer-height 52 :editing true}
        keyboard (assoc opts :keyboard-top (+ top h) :keyboard-height 280)
        resized (viewport/layout opts)
        overlay (viewport/layout (assoc keyboard :height (+ h 280)))]
    (assert (= resized (viewport/layout keyboard)))
    (assert (= (assoc resized :typing true) overlay))
    (assert (= (< h 360) (:typing resized)))
    (assert (= (and (>= w 524) (>= h 300)) (= :pair (:layout resized))))))

;; Partial overlap, touching from above, an empty keyboard and a scrolled
;; viewport whose top lies inside the keyboard.
(assert (= 130 (viewport/usable-height 70 400 200 30)))
(assert (= 400 (viewport/usable-height 70 400 40 30)))
(assert (= 400 (viewport/usable-height 70 400 120 0)))
(assert (= 0 (viewport/usable-height 70 400 40 31)))
(assert (= :solo (:layout (viewport/layout {}))))
(assert (= :stack (:layout (viewport/layout {:width 350 :height 650 :composer-height 350}))))
(assert (= :solo (:layout (viewport/layout {:width 350 :height 650 :composer-height 351}))))
