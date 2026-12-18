(ns ui.style-aspects-test
  (:require [ui.style :as look]
            [ui.style.color :as color]
            [ui.layout :as layout]
            [clojure.string :as str]))

(defn- assert! [ok msg]
  (when-not ok (throw (ex-info (str "ASSERT FAILED: " msg) {}))))

;; 1. Verify new scroll, flex, truncation, viewport, safe-area & motion aspects
(let [s (look/look {:flow :stack
                    :h :viewport
                    :max-h [:min "90dvh" 160]
                    :overflow-y :auto
                    :overscroll-y :contain
                    :scrollbar :none
                    :shrink 0
                    :truncate true
                    :tabular-nums true
                    :safe-pad {:top 3 :bottom 2}
                    :motion {:props [:transform :opacity] :speed :slow :ease :spring}
                    :animate :pulse})]
  (assert! (str/includes? s "height:100dvh") (str "expected 100dvh in: " s))
  (assert! (str/includes? s "max-height:min(90dvh,calc(var(--u)*160))") (str "expected min max-height in: " s))
  (assert! (str/includes? s "overflow-y:auto") "expected overflow-y:auto")
  (assert! (str/includes? s "overscroll-behavior-y:contain") "expected overscroll-behavior-y:contain")
  (assert! (str/includes? s "scrollbar-width:none") "expected scrollbar-width:none")
  (assert! (str/includes? s "flex-shrink:0") "expected flex-shrink:0")
  (assert! (str/includes? s "text-overflow:ellipsis") "expected truncate")
  (assert! (str/includes? s "font-variant-numeric:tabular-nums") "expected tabular-nums")
  (assert! (str/includes? s "env(safe-area-inset-top)") "expected safe-area-inset-top")
  (assert! (str/includes? s "cubic-bezier(0.22,1,0.36,1)") "expected spring ease")
  (assert! (str/includes? s "loom-pulse") "expected pulse animation"))

;; 2. Verify css-for compiles scoped rules without global deflook collisions
(let [css (look/css-for {".demo-pane" {:flow :stack :min-h 0 :overflow-y :auto :overscroll-y :contain}
                         ".demo-hdr"  {:flow :row :align :center :justify :between :shrink 0 :pad [2 3]}})]
  (assert! (str/includes? css ":where(.demo-pane){") "css-for emits :where selector")
  (assert! (str/includes? css "flex-shrink:0") "css-for emits shrink"))

;; 3. Verify APCA perceptual contrast
(let [lc-light (color/apca-lc [0.18 0.01 250] [0.97 0.008 90])
      lc-dark  (color/apca-lc [0.95 0.01 250] [0.16 0.012 250])
      lc-bad   (color/apca-lc [0.55 0.01 250] [0.48 0.01 250])]
  (assert! (> lc-light 75.0) (str "light APCA should be > 75, got " lc-light))
  (assert! (< lc-dark -75.0) (str "dark APCA should be < -75, got " lc-dark))
  (assert! (color/apca-passes? [0.18 0.01 250] [0.97 0.008 90] :body) "light passes body APCA")
  (assert! (color/apca-passes? [0.95 0.01 250] [0.16 0.012 250] :body) "dark passes body APCA")
  (assert! (not (color/apca-passes? [0.55 0.01 250] [0.48 0.01 250] :body)) "low contrast fails APCA"))

;; 4. Verify ui.layout alignment with ui.style role tokens and scroll helper
(let [bc (layout/box-css {:dir :col :gap :related :pad [:tight :group] :h :viewport :max-h :full :overflow-y :auto :overscroll :contain})]
  (assert! (= "var(--g-related)" (:gap bc)) (str "expected role gap, got " (:gap bc)))
  (assert! (= "100dvh" (:height bc)) "expected 100dvh")
  (assert! (= "contain" (:overscroll-behavior bc)) "expected overscroll-behavior"))

(println "STYLE_ASPECTS_TEST_OK")
