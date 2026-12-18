(ns scenario.ux-extended-test
  (:require [scenario.ux :as ux]))

(defn- assert! [ok msg]
  (when-not ok (throw (ex-info (str "ASSERT FAILED: " msg) {}))))

;; 1. Scroll stability scoring
(let [good (ux/score-scroll-stability {:found true :scrollDriftPx 0 :domPreserved true :focusPreserved true :detailsPreserved true :cls 0.0 :maxFrameMs 12})
      bad  (ux/score-scroll-stability {:found true :scrollDriftPx 45 :domPreserved false :focusPreserved false :detailsPreserved true :cls 0.12 :maxFrameMs 140})]
  (assert! (and (:pass? good) (= 100 (:score good))) (str "good scroll should pass 100: " good))
  (assert! (and (not (:pass? bad)) (< (:score bad) 40)) (str "bad scroll should fail: " bad)))

;; 2. Three-scale state audit
(let [ok-tree [:main [:header [:h1 "Sessions"]] [:section {:class "card"} [:button "Open"]]]
      scales (ux/score-scales {:empty ok-tree :real ok-tree :stress ok-tree})]
  (assert! (:pass? scales) (str "clean 3-scale should pass: " scales))
  (assert! (>= (:score scales) 85) (str "clean 3-scale score >= 85: " (:score scales))))

;; 3. App-level One Place = One Use (cross-tab entity redundancy)
(let [dup-app (ux/prove-one-place-app
                {:tab-entities {:today ["p1" "p2" "p3"]
                                :sessions ["p1" "p2" "p3" "p4"]
                                :inbox ["m1" "m2"]}
                 :page-controls {:sessions [{:ev "new-sess" :label "New"} {:ev "open:p1" :label "Open"}]}})
      clean-app (ux/prove-one-place-app
                  {:tab-entities {:sessions ["p1" "p2" "p3"]
                                  :inbox ["m1" "m2"]}
                   :page-controls {:sessions [{:ev "new-sess" :label "New"} {:ev "open:p1" :label "Open"}]}})]
  (assert! (not (:proven? dup-app)) "overlapping today/sessions tabs must fail one-place-app")
  (assert! (= 1 (count (:redundant-tabs dup-app))) "flags [:sessions :today] overlap")
  (assert! (:proven? clean-app) (str "distinct sessions/inbox tabs pass: " clean-app)))

;; 4. Anti-Goodhart core-job reachability & menu-depth
(let [edges [[:sessions :session "open" "Open session" 0]
             [:session :rename "rename-tab" "Rename" 0]
             [:session :freeze "freeze-pane" "Freeze" 2]]
      jobs [{:id :rename :title "Rename session" :target-evs ["rename-tab"] :max-steps 2 :max-menu-depth 1 :weight 3}
            {:id :freeze :title "Freeze session" :target-evs ["freeze-pane"] :max-steps 2 :max-menu-depth 1 :weight 1}]
      res (ux/prove-core-jobs :sessions edges jobs)]
  (assert! (not (:proven? res)) "deep menu-depth=2 freeze should fail max-menu-depth=1")
  (assert! (= 1 (:passed res)) "rename passes, freeze fails")
  (assert! (= 75 (:score res)) (str "weighted 3/(3+1)=75, got " (:score res))))

;; 5. Focus & Resilience scoring
(let [f-ok (ux/score-focus {:focusableCount 8 :dialogTrapOk true :escReturnOk true})
      f-bad (ux/score-focus {:focusableCount 8 :dialogTrapOk true :escReturnOk false})
      r-ok (ux/score-resilience {:pending-ms 40 :error-clear? true :rollback-clean? true :draft-preserved? true})
      r-bad (ux/score-resilience {:pending-ms 250 :error-clear? true :rollback-clean? true :draft-preserved? false})]
  (assert! (:pass? f-ok) "focus ok passes")
  (assert! (not (:pass? f-bad)) "esc failure fails focus")
  (assert! (:pass? r-ok) "resilience ok passes")
  (assert! (not (:pass? r-bad)) "lost draft fails resilience"))

;; 6. Cross-surface TUI discoverability proof
(let [tui-state {:view :sessions
                 :hints [{:key "Enter" :label "open" :cmd :open-session}
                         {:key "r" :label "rename" :cmd :rename-tab}
                         {:key "n" :label "new" :cmd :new-agent}
                         {:key "?" :label "keys" :cmd :help}]
                 :help-overlay [{:key "f" :label "freeze" :cmd :freeze-pane}
                                {:key "p" :label "park" :cmd :park-session}]}
      jobs [{:id :rename :title "Rename session" :target-evs ["rename-tab"] :max-steps 1 :max-menu-depth 0 :weight 2}
            {:id :freeze :title "Freeze session" :target-evs ["freeze-pane"] :max-steps 2 :max-menu-depth 2 :weight 1}]
      proof (ux/prove-tui-discoverability tui-state jobs {:forbidden-terms ["triage" "buffers"]})]
  (assert! (:proven? proof) (str "TUI discoverability should pass: " proof))
  (assert! (= 100 (:score proof)) "TUI score should be 100"))

;; 7. Extended weighted integer combinator bounds
(assert! (= 100 (ux/ux-weighted-extended-score 100 100 100 100 100 100 100 100)) "all 100 -> 100")
(assert! (= 0 (ux/ux-weighted-extended-score 0 0 0 0 0 0 0 0)) "all 0 -> 0")

(println "SCENARIO_UX_EXTENDED_TEST_OK")
