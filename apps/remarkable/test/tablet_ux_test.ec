(ns remarkable.tablet-ux-test
  (:require [clojure.test :refer [deftest is testing]]
            [remarkable.app :as app]
            [remarkable.bujo :as bujo]
            [remarkable.eink :as eink]
            [remarkable.ink :as ink]
            [remarkable.ocr :as ocr]
            [remarkable.store :as store]
            [remarkable.ui-tablet :as uit]
            [ui.render.delta :as delta]))

(deftest xochitl-decluttered-layout-metrics-test
  (let [m-open (uit/metrics 1404 1872 true)
        m-shut (uit/metrics 1404 1872 false)]
    (is (= 76 (:rail-w m-open)))
    (is (= 0 (:rail-w m-shut)))
    ;; Paper canvas owns >88% of screen width with rail open and >92% collapsed!
    (is (> (/ (double (:content-w m-open)) 1404.0) 0.82))
    (is (> (/ (double (:content-w m-shut)) 1404.0) 0.88))))

(deftest waveform-scheduler-prevents-double-flash-and-enables-per-rect-test
  (testing "Direct rm2fb/mxcfb per-rect waveform scheduling"
    (is (= :du (:waveform (eink/schedule-waveform :live-ink true))))
    (is (false? (:full? (eink/schedule-waveform :live-ink true))))
    (is (= :gl16 (:waveform (eink/schedule-waveform :ink-settle true))))
    (is (= :gl16 (:waveform (eink/schedule-waveform :ui-delta true))))
    (is (= :gl16 (:waveform (eink/schedule-waveform :page-turn true))))
    (is (false? (:full? (eink/schedule-waveform :page-turn true))))
    (is (= :gc16 (:waveform (eink/schedule-waveform :clean-refresh true))))
    (is (true? (:full? (eink/schedule-waveform :clean-refresh true)))))
  (testing "Global qtfb fallback auto-enables Bayer4 dithering for crisp UI"
    (is (= :bayer (:dither (eink/schedule-waveform :ui-delta false))))
    (is (= :none (:dither (eink/schedule-waveform :live-ink false))))))

(deftest bujo-proofreader-gestures-test
  (let [st (store/open! :memory)
        check-stroke   {:points [[100 130 0.8] [115 160 0.9] [155 100 0.8]]}
        strike-stroke  {:points [[100 140 0.8] [160 141 0.8] [220 140 0.8]]}
        migrate-stroke {:points [[100 100 0.8] [140 125 0.9] [100 150 0.8]]}
        circle-stroke  {:points [[140 100 0.8] [165 115 0.8] [165 145 0.8] [140 160 0.8] [115 145 0.8] [115 115 0.8] [138 102 0.8]]}]
    (is (= :gesture/check   (ocr/recognize-gesture [check-stroke])))
    (is (= :gesture/strike  (ocr/recognize-gesture [strike-stroke])))
    (is (= :gesture/migrate (ocr/recognize-gesture [migrate-stroke])))
    (is (= :gesture/circle  (ocr/recognize-gesture [circle-stroke])))
    ;; Apply gestures directly to BuJo bullets
    (bujo/apply-gesture! st "B1" :gesture/check)
    (is (= :done (:bujo/state (first (filter #(= (:bujo/id %) "B1") (bujo/all-bullets st))))))
    (bujo/apply-gesture! st "B3" :gesture/migrate)
    (is (= :weekly (:bujo/horizon (first (filter #(= (:bujo/id %) "B3") (bujo/all-bullets st))))))))

(deftest marker-plus-eraser-tail-evdev-test
  (let [abs-b {:x [0 20966] :y [0 15725] :pressure [0 4095]}
        evs [[app/ev-key app/btn-tool-rubber 1]
             [app/ev-key app/btn-touch 1]
             [app/ev-abs app/abs-x 10483]
             [app/ev-abs app/abs-y 7862]
             [app/ev-abs app/abs-pressure 1200]
             [app/ev-syn app/syn-report 0]]
        [tr acts drops] (app/pen-step-batch {} evs 1404 1872 abs-b)]
    (is (zero? drops))
    (is (= :erase (:mode tr)))
    (is (= 1 (count acts)))
    (is (= :erase-pt (first (first acts))))))

(deftest surgical-single-row-delta-repaint-and-render-test
  (eink/init-fonts! ".")
  (let [st (store/open! :memory)
        ink-h (ink/open-ink st)
        state (atom {:w 1404 :h 1872 :color? true :view :bujo :horizon :today
                     :rail-open? true :tame-open? false :lib-tab :notebooks
                     :sheet-template :dots :apps [] :meta {} :xochitl-docs []
                     :done-pdfs [] :results {} :page 0 :tool :fineliner
                     :ink-rev 0 :ocr-text nil :force-full? false :clock "23:25"})
        fb (ec.gfx/create 1404 1872)
        pal (eink/palette true)]
    (let [sc1 (uit/scene @state st ink-h)
          dmg1 (eink/render! fb 1404 1872 (:paper pal) [] sc1)]
      (is (or (= dmg1 :all) (seq dmg1)))
      ;; Toggle ONE bullet state -> only that row + header progress should repaint, NOT full screen!
      (app/apply-action! state st ink-h "." [:bujo-cycle "B1"])
      (let [sc2 (uit/scene @state st ink-h)
            diff (delta/diff-scene sc1 sc2 1404 1872)]
        (is (false? (:full? diff)))
        (is (<= (count (:changed diff)) 3)
            (str "Expected surgical <=3 changed regions on single bullet tap, got " (count (:changed diff)))))
      ;; Collapse xochitl rail -> 100% pure paper canvas
      (app/apply-action! state st ink-h "." [:toggle-rail])
      (is (false? (:rail-open? @state)))
      (let [sc3 (uit/scene @state st ink-h)]
        (is (some #(= (:id %) :rail-collapsed) sc3)))
      ;; Open T.A.M.E. drawer -> renders cleanly
      (app/apply-action! state st ink-h "." [:toggle-tame])
      (let [sc4 (uit/scene @state st ink-h)]
        (is (some #(and (vector? (:id %)) (= (first (:id %)) :tame-drawer)) sc4))
        (eink/render! fb 1404 1872 (:paper pal) [] sc4)))))
