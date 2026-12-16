(ns ui-delta-surface-test
  (:require [clojure.test :refer [deftest is]]
            [ui.render.delta :as delta]))

(deftest rect-algebra-and-coalescing
  (is (= [0 0 15 15] (delta/clamp-rect [-5 -5 20 20] 100 100)))
  (is (nil? (delta/clamp-rect [120 10 20 20] 100 100)))
  (is (= [10 10 50 40] (delta/union-rect [10 10 20 20] [30 20 30 30])))
  ;; Adjacent rects within default pad (8px) coalesce; distant rects remain distinct.
  (is (= [[10 10 35 20] [80 80 10 10]]
         (delta/coalesce-damage [[10 10 15 20] [29 10 16 20] [80 80 10 10]] 100 100))))

(deftest double-buffered-wayland-slot-ledger
  (let [st0 (delta/make-slot-state {:slots 2 :max-rects 32})
        ;; Frame 1: fresh size -> full copy & full damage on slot 0.
        p1 (delta/plan-slot-present st0 800 600 [[10 10 20 20]] false)
        ;; Frame 2: slot 1 never saw frame 1 -> full copy, partial damage.
        p2 (delta/plan-slot-present (:state p1) 800 600 [[10 10 20 20]] false)
        ;; Frame 3: slot 0 missed frame 2's rect -> copy includes both frame 2 and frame 3 rects.
        p3 (delta/plan-slot-present (:state p2) 800 600 [[200 200 30 30]] false)]
    (is (= 0 (:slot p1)))
    (is (= :all (:copy-rects p1)))
    (is (true? (:full? p1)))
    (is (= 1 (:slot p2)))
    (is (= :all (:copy-rects p2)))
    (is (= [[10 10 20 20]] (:damage-rects p2)))
    (is (false? (:full? p2)))
    (is (= 0 (:slot p3)))
    (is (= [[10 10 20 20] [200 200 30 30]] (:copy-rects p3)))
    (is (= [[200 200 30 30]] (:damage-rects p3)))))

(deftest eink-ghosting-budget-and-additive-ink
  (let [st0 (delta/make-slot-state {:slots 1 :max-rects 16 :full-refresh-after 3})
        p1 (delta/plan-slot-present st0 400 400 [[0 0 10 10]] false)
        p2 (delta/plan-slot-present (:state p1) 400 400 [[10 10 10 10]] false)
        ;; Additive ink stroke must NOT trigger full refresh even at budget threshold.
        p3 (delta/plan-slot-present (:state p2) 400 400 [[30 30 5 5]] false true)
        p4 (delta/plan-slot-present (:state p3) 400 400 [[50 50 10 10]] false)
        p5 (delta/plan-slot-present (:state p4) 400 400 [[70 70 10 10]] false)]
    (is (true? (:full? p1)))
    (is (false? (:full? p2)))
    (is (false? (:full? p3)))
    (is (= 1 (:partial-count (:state p3))))
    (is (false? (:full? p4)))
    (is (true? (:full? p5)))
    (is (= 0 (:partial-count (:state p5))))))

(deftest scene-diff-and-multi-sink-hub
  (let [s1 [{:id :header :x 0 :y 0 :w 200 :h 30 :text "v1"}
            {:id :body :x 0 :y 40 :w 200 :h 100 :text "same"}]
        s2 [{:id :header :x 0 :y 0 :w 200 :h 30 :text "v2"}
            {:id :body :x 0 :y 40 :w 200 :h 100 :text "same"}]
        d (delta/diff-scene s1 s2 200 200)
        events (atom [])
        hub (delta/create-hub 200 200)]
    (is (false? (:full? d)))
    (is (= [[0 0 200 30]] (:damage d)))
    (delta/attach-sink! hub {:id :ws :slots 1
                             :present! (fn [_fb _w _h _copy dmg full? _slot]
                                         (swap! events conj [full? dmg]))})
    (delta/sync-newcomers! hub :fb0)
    (delta/broadcast-damage! hub :fb0 (:damage d))
    (is (= [[true :all] [false [[0 0 200 30]]]] @events))))
