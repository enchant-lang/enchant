;; packages/scenario/test/ux_test.ec — Unit & contract tests for scenario,
;; scenario.ux (7-dimension UX/Gestalt/Semantic scoring) & scenario.certificate.

(ns scenario.ux-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [scenario :as s]
            [scenario.ux :as ux]
            [scenario.certificate :as cert]))

(def ^:private clean-view
  {"view" "Sessions" "choiceCount" 12 "hickBits" 3.7 "meanFittsID" 2.4
   "thumbComfortPct" 62 "under44" 0 "under40" 0 "overlaps" 0 "tightGaps" 0
   "unlabeled" 0 "contentRatio" 0.78 "horizOverflow" false
   "contrastChecked" 48 "contrastFails" 0 "jargonHits" []
   "proxRatio" 2.2 "proxViolations" 0 "minGroupGap" 14
   "commonRegionPct" 100 "figureGroundPct" 100 "simCv" 0.01 "contAxes" 2
   "divClick" 0 "nestedInter" 0 "missPressed" 0 "divHeadings" 0 "dialogOk" nil})

(def ^:private clean-dialog
  (assoc clean-view "view" "NewSession" "choiceCount" 11 "hickBits" 3.58
         "contentRatio" nil "minGroupGap" nil "dialogOk" true))

(def ^:private poor-view
  {"view" "Broken" "choiceCount" 28 "hickBits" 4.86 "meanFittsID" 3.6
   "under44" 14 "under40" 8 "overlaps" 2 "tightGaps" 4
   "unlabeled" 3 "contentRatio" 0.55 "horizOverflow" true
   "contrastChecked" 40 "contrastFails" 9 "jargonHits" ["YOLO" "PSI"]
   "proxRatio" 1.0 "proxViolations" 3 "minGroupGap" 4
   "commonRegionPct" 60 "figureGroundPct" 70 "simCv" 0.25 "contAxes" 7
   "divClick" 9 "nestedInter" 4 "missPressed" 10 "divHeadings" 5 "dialogOk" false})

(def ^:private clean-global-sem
  {"hasNavAriaLabel" true "hasActiveAriaCurrent" true "hasToastLiveRegion" true
   "hasAlertBanner" true "hasSwitchRole" true "hasClosedSheetsHidden" true
   "hasForLabels" true "usesArticleElements" true})

(defn- mock-browser-world [actor views-by-name global-sem doherty-ms]
  {:kind :browser
   :open (fn [_]
           {:evaluate! (fn [script]
                         (cond
                           (ec.str/contains? script "hasNavAriaLabel") global-sem
                           (ec.str/contains? script "MutationObserver") doherty-ms
                           :else (or (some (fn [[k v]] (when (ec.str/contains? script (str "\"" k "\"")) v)) views-by-name)
                                     clean-view)))})
   :step! (fn [_ _] :ok)
   :claim! (fn [page _ claim ctx] (claim page ctx))
   :observe (fn [page _ lens] (lens page))
   :liveness (fn [_] [])
   :basis (fn [_] {:ok true})
   :close! (fn [_] {})
   :views-fn (fn [b _] b)})

(deftest scenario-ux-clean-run-scores-high-and-renders-certificate
  (let [story (s/scenario "Stellar Mobile UX Verification" {:phone {:role :mobile}}
                [(s/does :phone [:click ".group-add"])
                 (ux/audit :phone "Sessions")
                 (ux/audit :phone "NewSession" {:max-choices 12})
                 (ux/audit-theme :phone "Garden-Light")
                 (ux/audit-semantics :phone)
                 (ux/audit-doherty :phone "document.getElementById('vtSend').click()" ".optimistic" 100)])
        world (mock-browser-world :phone
                                  {"Sessions" clean-view
                                   "NewSession" clean-dialog
                                   "Garden-Light" clean-view}
                                  clean-global-sem
                                  4)
        res (ux/attach-score (s/run-world story world))
        sc (:ux-score res)
        html (cert/render res)]
    (is (= true (:ok res)))
    (is (s/all-proven? res))
    (is (>= (:overall sc) 95))
    (is (= 100 (:score (:ergonomics sc))))
    (is (= 100 (:score (:gestalt sc))))
    (is (= 100 (:score (:semantics sc))))
    (is (= 100 (:score (:delight sc))))
    (is (= 1 (:actions (:efficiency sc))))
    (is (= 1.9 (:klm-sec (:efficiency sc))))
    (is (every? #(some? (:duration-ms %)) (:trace res)))
    (is (ec.str/contains? html "quantitative ux, gestalt"))
    (is (ec.str/contains? html "Semantics"))
    (is (ec.str/contains? html "Gestalt"))))

(deftest scenario-ux-refutes-gestalt-and-semantic-regressions
  (let [story (s/scenario "Regression Detection" {:phone {}}
                [(ux/audit :phone "Broken")
                 (ux/audit-semantics :phone)])
        world (mock-browser-world :phone {"Broken" poor-view}
                                  (assoc clean-global-sem "hasNavAriaLabel" false "hasSwitchRole" false)
                                  240)
        res (ux/attach-score (s/run-world story world))
        sc (:ux-score res)]
    (is (= false (:ok res)))
    (is (= 2 (count (s/refuted res))))
    (is (< (:score (:ergonomics sc)) 50))
    (is (< (:score (:gestalt sc)) 65))
    (is (< (:score (:semantics sc)) 40))))

(let [r (run-ns-report "scenario.ux-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (assert (= 0 (count (:failed r))))
  (assert (= 2 (count (:passed r)))))
