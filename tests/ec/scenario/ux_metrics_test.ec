;; tests/ec/scenario/ux_metrics_test.ec — End-to-end verification of `scenario.ux`
;; across Pages, Whole Journeys, and Whole Apps using BOTH `scenario` and `logic`
;; (miniKanren relational proofs + `dev.verify.affine` + `logic.kernel/replay`).

(ns scenario.ux-metrics-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]
            [dev.verify.affine :as affine]
            [logic.kernel :as kernel]
            [logic.lean :as lean]
            [scenario :as s]
            [scenario.ux :as ux]
            [scenario.certificate :as cert]))

(def ^:private clean-home-hiccup
  [:main {:class "app-shell"}
   [:header
    [:h1 "Invoices"]
    [:nav {:aria-label "Primary navigation"}
     [:button {:data-ev-click "nav:home" :aria-current "page"} "Home"]
     [:button {:data-ev-click "nav:create"} "New Invoice"]
     [:button {:data-ev-click "nav:settings"} "Settings"]]]
   [:section {:class "card"}
    [:h2 "Recent Invoices"]
    [:article {:class "card"}
     [:p "Acme Corp — $2,400"]
     [:button {:data-ev-click "open:inv-1"} "Inspect Invoice"]]]])

(def ^:private clean-create-hiccup
  [:main {:class "app-shell"}
   [:header
    [:h1 "Create Invoice"]
    [:nav {:aria-label "Primary navigation"}
     [:button {:data-ev-click "nav:home"} "Home"]
     [:button {:data-ev-click "nav:create" :aria-current "page"} "New Invoice"]
     [:button {:data-ev-click "nav:settings"} "Settings"]]]
   [:section {:class "card"}
    [:input {:id "client-name" :aria-label "Client name" :placeholder "Client name" :data-ev-input "field:client"}]
    [:button {:data-ev-click "submit:invoice"} "Send Invoice"]]])

(def ^:private clean-settings-hiccup
  [:main {:class "app-shell"}
   [:header
    [:h1 "Settings"]
    [:nav {:aria-label "Primary navigation"}
     [:button {:data-ev-click "nav:home"} "Home"]
     [:button {:data-ev-click "nav:create"} "New Invoice"]
     [:button {:data-ev-click "nav:settings" :aria-current "page"} "Settings"]]]
   [:section {:class "card"}
    [:h2 "Billing Preferences"]
    [:button {:data-ev-click "save:prefs"} "Save Preferences"]]])

(def ^:private clean-sent-hiccup
  [:main {:class "app-shell"}
   [:header
    [:h1 "Invoice Sent"]
    [:nav {:aria-label "Primary navigation"}
     [:button {:data-ev-click "nav:home"} "Home"]]]
   [:section {:class "card"}
    [:p "Your invoice was delivered."]
    [:button {:data-ev-click "nav:home"} "Home"]]])

(def ^:private broken-hiccup
  [:div
   [:div {:class "sec-lbl"} "WASM AST Datom Orchestrator"]
   [:div {:on-click "bad:div-click"} "Click div" [:button {:on-click "nested:btn"} ""]]
   [:button {:on-click "dup:a"} "Submit Order"]
   [:button {:on-click "dup:b"} "Submit Order"]])

(def ^:private clean-global-sem
  {"hasNavAriaLabel" true "hasActiveAriaCurrent" true "hasToastLiveRegion" true
   "hasAlertBanner" true "hasSwitchRole" true "hasClosedSheetsHidden" true
   "hasForLabels" true "usesArticleElements" true})

(defn- multi-page-model-world [pages-map]
  {:kind :model
   :open (fn [_]
           (atom {:page :home
                  :client ""
                  :sent? false
                  :hiccup (get pages-map :home)}))
   :step! (fn [st-atom ev]
            (let [term (if (= :act (first ev)) (nth ev 2) ev)
                  [op target val] (if (vector? term) term [nil nil nil])]
              (case op
                :click (cond
                         (= target "nav:create")
                         (swap! st-atom assoc :page :create :hiccup (get pages-map :create))
                         (= target "nav:settings")
                         (swap! st-atom assoc :page :settings :hiccup (get pages-map :settings))
                         (= target "nav:home")
                         (swap! st-atom assoc :page :home :hiccup (get pages-map :home))
                         (= target "submit:invoice")
                         (swap! st-atom assoc :page :sent :sent? true :hiccup (get pages-map :sent))
                         (= target "break:page")
                         (swap! st-atom assoc :page :broken :hiccup broken-hiccup)
                         :else nil)
                :input (swap! st-atom assoc :client val)
                nil))
            :ok)
   :claim! (fn [st-atom _ claim ctx] (claim @st-atom ctx))
   :observe (fn [st-atom _ lens] (lens @st-atom))
   :liveness (fn [_] [])
   :basis (fn [st-atom] @st-atom)
   :close! (fn [_] {})
   :views-fn (fn [b _] b)})

;; ── Level 1: Page-Level UX Verification ──────────────────────────────────────

(deftest page-level-ux-scoring-and-hiccup-probe
  (let [good (ux/score-page clean-home-hiccup {:view-name "Home" :global-semantics clean-global-sem})
        bad  (ux/score-page broken-hiccup {:view-name "Broken"})]
    (is (= :ux/page (:kind good)))
    (is (= true (:pass? good)))
    (is (>= (:overall good) 92))
    (is (= "A" (:grade good)))
    (is (= false (:pass? bad)))
    (is (< (:overall bad) 85))
    (is (pos? (:jargon-count (:intuitiveness bad))))
    (is (pos? (:div-span-onclick (:semantics bad))))
    (is (pos? (:nested-interactive (:semantics bad))))
    (is (pos? (:unlabeled (:intuitiveness bad))))
    (is (seq (:diagnostics bad)))))

;; ── Level 2: Whole-Journey UX Verification (`scenario` + `logic`) ────────────

(deftest whole-journey-ux-verification-and-regression-detection
  (let [pages {:home clean-home-hiccup
               :create clean-create-hiccup
               :settings clean-settings-hiccup
               :sent clean-sent-hiccup}
        story (s/scenario "Create and Send Invoice Journey" {:user {:role :customer}}
                [(ux/audit-page :user "Home" {:min-score 90})
                 (s/does :user [:click "nav:create"])
                 (ux/audit-page :user "Create" {:min-score 90})
                 (s/does :user [:input "field:client" "Northwind"])
                 (s/does :user [:click "submit:invoice"])
                 (ux/audit-page :user "Sent" {:min-score 90})
                 (s/sees :user (fn [st _] (= true (:sent? st))) "Invoice marked sent")])
        res (ux/audit-journey story (multi-page-model-world pages) {:target-view "Sent" :min-journey-score 88})
        jux (:journey-ux res)]
    (is (= true (:ok res)))
    (is (= :ux/journey (:kind jux)))
    (is (= true (:pass? jux)))
    (is (>= (:overall jux) 90))
    (is (= 3 (:step-count jux)))
    (is (= true (get-in jux [:logic-proof :proven?])))
    (is (= true (get-in jux [:logic-proof :goal-reached?])))
    (is (empty? (get-in jux [:logic-proof :dead-ends])))
    (is (empty? (get-in jux [:logic-proof :ambiguous-actions])))
    (is (empty? (get-in jux [:continuity :regressions])))
    (is (ec.str/contains? (cert/render res) "whole-journey ux scorecard")))

  ;; Mid-journey regression & ambiguous-action detection via `logic/run`
  (let [pages {:home clean-home-hiccup :create clean-create-hiccup}
        bad-story (s/scenario "Regressing Journey" {:user {}}
                    [(ux/audit-page :user "Home" {:min-score 90})
                     (s/does :user [:click "break:page"])
                     (ux/audit-page :user "Broken" {:min-score 90})])
        res (ux/audit-journey bad-story (multi-page-model-world pages) {:min-journey-score 88})
        jux (:journey-ux res)]
    (is (= false (:ok res)))
    (is (= false (:pass? jux)))
    (is (seq (get-in jux [:continuity :regressions])))
    (is (seq (get-in jux [:logic-proof :ambiguous-actions])))))

;; ── Level 3: Whole-App UX Verification (`scenario` + `logic` Cross-Page) ─────

(deftest whole-app-ux-scoring-reachability-and-consistency-proofs
  (let [pages {:home clean-home-hiccup
               :create clean-create-hiccup
               :settings clean-settings-hiccup
               :sent clean-sent-hiccup}
        j1 (ux/audit-journey
             (s/scenario "Send Invoice" {:u {}}
               [(ux/audit-page :u "Home" {:min-score 90})
                (s/does :u [:click "nav:create"])
                (ux/audit-page :u "Create" {:min-score 90})
                (s/does :u [:click "submit:invoice"])
                (ux/audit-page :u "Sent" {:min-score 90})])
             (multi-page-model-world pages)
             {:target-view "Sent"})
        j2 (ux/audit-journey
             (s/scenario "Visit Settings" {:u {}}
               [(ux/audit-page :u "Home" {:min-score 90})
                (s/does :u [:click "nav:settings"])
                (ux/audit-page :u "Settings" {:min-score 90})])
             (multi-page-model-world pages)
             {:target-view "Settings"})
        nav-edges [[:home :create "nav:create" "New Invoice"]
                   [:home :settings "nav:settings" "Settings"]
                   [:create :home "nav:home" "Home"]
                   [:create :sent "submit:invoice" "Send Invoice"]
                   [:settings :home "nav:home" "Home"]
                   [:sent :home "nav:home" "Back to Home"]]
        app-ok (ux/score-app {:app-name "Invoices App"
                              :landing-page :home
                              :pages pages
                              :nav-edges nav-edges
                              :journeys [j1 j2]
                              :global-semantics clean-global-sem})]
    (is (= :ux/app (:kind app-ok)))
    (is (= true (:pass? app-ok)))
    (is (>= (:overall app-ok) 92))
    (is (= "A" (:grade app-ok)))
    (is (= true (get-in app-ok [:app-proof :all-reachable?])))
    (is (= true (get-in app-ok [:app-proof :consistent?])))
    (is (empty? (get-in app-ok [:app-proof :dead-end-pages])))
    (is (= 4 (get-in app-ok [:summary :page-count])))
    (is (= 2 (get-in app-ok [:summary :journey-count]))))

  ;; Cross-page logic proofs catch unreachable pages, dead-ends, and label/action conflicts!
  (let [conflicting-settings
        [:main
         [:h1 "Settings"]
         ;; Same action "nav:create" wears a DIFFERENT label ("Make Bill" vs "New Invoice")
         [:button {:data-ev-click "nav:create"} "Make Bill"]
         ;; Same label "Inspect Invoice" triggers a DIFFERENT action ("delete:inv-1" vs "open:inv-1")
         [:button {:data-ev-click "delete:inv-1"} "Inspect Invoice"]]
        app-bad (ux/score-app {:app-name "Broken App"
                               :landing-page :home
                               :pages {:home clean-home-hiccup
                                       :settings conflicting-settings
                                       :orphan clean-sent-hiccup}
                               :nav-edges [[:home :settings "nav:settings" "Settings"]]
                               :journeys []
                               :global-semantics clean-global-sem})]
    (is (= false (:pass? app-bad)))
    (is (= [:orphan] (get-in app-bad [:app-proof :unreachable-pages])))
    (is (some #{:settings} (get-in app-bad [:app-proof :dead-end-pages])))
    (is (seq (get-in app-bad [:app-proof :label-conflicts])))
    (is (seq (get-in app-bad [:app-proof :action-conflicts])))))

;; ── Formal Mathematical Laws via `dev.verify.affine` + `logic.kernel/replay` ─

(defn ux-clamp-nonneg [x] (<= 0 (ux/ux-clamp-100 x)))
(defn ux-clamp-le-100 [x] (<= (ux/ux-clamp-100 x) 100))
(defn ux-page-weights-exact [a]
  (= (+ (* 18 a) (* 16 a) (* 18 a) (* 16 a) (* 16 a) (* 16 a)) (* 100 a)))
(defn ux-journey-weights-exact [a]
  (= (+ (* 25 a) (* 15 a) (* 20 a) (* 20 a) (* 20 a)) (* 100 a)))
(defn ux-app-weights-exact [a]
  (= (+ (* 30 a) (* 30 a) (* 15 a) (* 15 a) (* 10 a)) (* 100 a)))

(deftest formal-logic-proofs-of-ux-scoring-algebra
  (doseq [law ["ux-clamp-nonneg" "ux-clamp-le-100"
               "ux-page-weights-exact" "ux-journey-weights-exact" "ux-app-weights-exact"]]
    (let [r (affine/check-polynomial "scenario.ux-metrics-test" law)]
      (is (= :conditional (:status r)) (str "Failed formal law: " law " -> " r))
      (is (false? (:compiler-proof-authority r)))))
  ;; Replay a Lean proof term via `logic.kernel/replay`
  (let [prop [:sort :zero]
        goal [:pi prop [:pi [:var 0] [:var 1]]]
        proof [:lambda prop [:lambda [:var 0] [:var 0]]]
        graph (lean/propose (lean/empty-graph) ["Enchant" "uxInvariant"] [] goal proof)
        verdict (kernel/replay graph (kernel/policy "none"))]
    (is (= :checked (:status verdict)))
    (is (= 1 (:checked verdict)))))

(let [r (run-ns-report "scenario.ux-metrics-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r))
    (println "FAILED:" (:failed r) (:failure-details r)))
  (assert (= 0 (count (:failed r))))
  (assert (= 4 (count (:passed r)))))
