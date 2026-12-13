(ns continuity.studio
  (:require [ui.components :as p] [ui.patterns.review :as review] [ui.patterns.experiment :as experiment]))

(def flat-price "(defn price [cents] 1500)")
(def surcharge "(defn price [cents] (+ cents 300))")

(defn- trace-view [run step money]
  (let [frames (:frames run) frame (nth frames (or step 0) (first frames))]
    (p/element :experiment-trace
      (p/element :heading "Step through the branch")
      (apply p/element :experiment-steps
        (map-indexed (fn [i f] (review/tab (str "step-" i) (str (:tx f) " · " (:label f))
                                     (= (:tx frame) (:tx f)) [:studio/step i])) frames))
      (p/element :experiment-snapshot {:aria-live "polite"}
        (p/element :group (p/element :review-label "Active price.ec") (p/element :code (:price frame)))
        (p/element :group (p/element :review-label "Ledger total") (p/element :heading (money (:total frame))))
        (p/element :group (p/element :review-label "Invoice") (p/element :heading (name (:invoice frame))))))))

(defn- result-view [run step money]
  (p/element :experiment-results {:key :outcome :role "region" :aria-label "Execution results"}
    (p/element :group
      (p/element :review-label (str "Branch entries " (:basis run) "–" (:head run) "  /  " (:test-count run) (if (= 1 (:test-count run)) " receipt test" " receipt tests")))
      (p/element :title (cond (:missed-test run) "Capture the order the test missed."
                              (:accepted run) "The correction passed the receipt test."
                              :else "The candidate failed the receipt test."))
      (p/element :prose (cond (:missed-test run)
        "The $15 receipt passed. The $30 order exposed a second bug. Turn that order into a regression test and retry the same release."
        (:accepted run) (str "Entry " (:activation run) " activated the tested code. Follow the receipts across the cutover.")
        :else (str "The test for the " (money (:failure-input run)) " order refused activation. The previous revision served the next request."))))
    (p/element :experiment-cards
      (experiment/reading "Replay original receipt" (money (:receipt-charge run))
        "The archived code reproduces the charge at the original data basis.")
      (experiment/reading "New $30 order" (money (:new-charge run))
        (str "Entry " (:new-tx run) " used the branch’s active pricing code."))
      (experiment/reading "Finish queued invoice" (money (:invoice-charge run))
        (str "Work queued before the upgrade finished with revision " (subs (:invoice-revision run) 0 8) ".")))
    (trace-view run step money)
    (p/element :group (p/element :heading "Which price applied on sale day?")
      (p/element :prose (if (:accepted run)
        "The correction covers days 10–19. Compare the price known at the fork with the price known after the correction."
        "The failed candidate wrote no correction. Both reads resolve to the same rule."))
      (p/element :experiment-table
        (p/element :experiment-data {:aria-label "Price by effective day and recorded entry"}
          [:thead [:tr [:th {:scope "col"} "Effective day"] [:th {:scope "col"} (str "At entry " (:basis run))]
                       [:th {:scope "col"} (str "At entry " (:head run))]]]
          (into [:tbody] (mapv (fn [[day was now]]
            [:tr {:data-changed (str (not= was now))} [:th {:scope "row"} (str "Day " day)] [:td (money was)] [:td (money now)]]) (:days run))))))))

(defn view [state receipt money]
  (let [run (:experiment state)
        source (or (:studio-source state) flat-price)
        probe? (and run (or (:missed-test run) (= (:failure-input run) (:probe run))))]

    (p/element :experiment-page {:key :desk}
      (p/element :experiment-wrap
        (p/element :experiment-head (p/element :review-brand "Continuity")
          (p/button {:key :review :weight :plain :on-click [:desk/page :review]} "Open order desk"))
        (p/element :experiment-stage
          (p/element :experiment-hero
            (p/element :stack
              (p/element :experiment-kicker (str "Replay studio  /  Receipt " (:tx receipt)))
              (p/element :experiment-title (cond (nil? run) "Fork a live checkout." (:missed-test run) "A passing test missed a bug." (:accepted run) "Correction activated." :else "Release blocked."))
              (p/element :experiment-copy {:aria-live "polite"}
                (cond (nil? run) (if (= source flat-price) "A flat $15 fixes the disputed receipt. Will it survive a $30 order? Run the edit against a private copy of the checkout." "Run your pricing code against the original $15 receipt, then send a fresh $30 order through the same branch.")
                      (:missed-test run) (str "Your rule passed the $15 receipt test. Then the branch charged " (money (:new-charge run)) " for a $30 order.")
                      (:accepted run) (str "The next $30 order on the branch cost " (money (:new-charge run)) ". Replay the original receipt and it still returns " (money (:receipt-charge run)) ".")
                      :else (str "The " (money (:failure-input run)) " receipt test caught the bug before activation. The next $30 order cost " (money (:new-charge run)) "."))))
            (if probe?
              (experiment/fork-graph "Next order" (money (:probe run)) "Expected charge" (money (:probe run))
                "Candidate charge" (money (if (:missed-test run) (:new-charge run) (:probe-candidate run))) true)
              (experiment/fork-graph "Order received" (money (:input receipt)) "Recorded charge" (money (:recorded receipt))
                "Private replay" (if run (money (:candidate run)) "—") (and run (not (:accepted run))))))
          (p/element :experiment-console
            (p/element :experiment-diff (p/element :experiment-label "price.ec")
              (p/element :experiment-line (str "− " (:source receipt)))
              (p/element :experiment-line {:data-side "proposal"} (str "+ " source)))
            (let [[id command label] (cond
                    (nil? run) [:run-branch :studio/run "▶  Run this branch"]
                    (:missed-test run) [:capture-test :studio/capture "Capture $30 order and rerun"]
                    (not (:accepted run)) [:repair-rule :studio/repair "Run the exact-amount fix"]
                    :else [:reset-run :studio/reset "↻  Start again"])]
              (p/element :experiment-run {:key id :type "button" :on-click [command]} label))))
        (p/element :experiment-controls (p/element :review-label "Candidate rule")
          (review/tab :exact "Exact amount" (= source (:correct receipt)) [:studio/source (:correct receipt)])
          (review/tab :flat "Flat $15.00" (= source flat-price) [:studio/source flat-price])
          (review/tab :surcharge "Add $3.00" (= source surcharge) [:studio/source surcharge])
          (p/button {:key :edit-rule :weight :plain :on-click [:studio/edit]}
            (if (:studio-edit state) "Close editor" "Edit Enchant code")))
        (when (:studio-edit state)
          (p/element :group (p/element :review-label "Candidate source")
            (p/editable {:id "branch-source" :label "Candidate pricing function" :as :line :value source :on-save [:studio/source]})
            (p/element :hint "Press Enter or leave the field to save your rule.")))
        (when (seq (:message state)) (p/element :review-status {:role "alert"} (:message state)))
        (if run (result-view run (:studio-step state) money)
          (p/element :experiment-results
            (p/element :heading "Captured before the disputed charge")
            (p/element :experiment-cards
              (experiment/reading "Saved ledger" (money (:ledger receipt)) (str "The service had already migrated to schema " (:schema receipt) " when this order arrived."))
              (experiment/reading "Incoming order" (money (:input receipt)) "This input and the saved ledger become the release test for your edited code.")
              (experiment/reading "Queued invoice" (money (:invoice receipt)) (str "The invoice still holds revision " (subs (:invoice-revision receipt) 0 8) " from before the upgrade.")))))))))
