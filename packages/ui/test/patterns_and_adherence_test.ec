(ns ui.patterns-and-adherence-test
  (:require [ui.patterns.shell :as shell]
            [ui.patterns.sheet :as sheet]
            [ui.patterns.feed :as feed]
            [ui.components.prose :as prose]
            [ui.catalog.audit :as audit]
            [ui.style :as look]
            [clojure.string :as str]))

(defn- assert! [ok msg]
  (when-not ok (throw (ex-info (str "ASSERT FAILED: " msg) {}))))

;; 1. Adaptive shell
(let [tree (shell/app-shell
             {:title "Sessions"
              :kicker "STELLAR"
              :tabs [{:id :sessions :label "Sessions" :active? true}
                     {:id :inbox :label "Inbox"}]
              :body (feed/live-feed
                      {:id "agentFeed"
                       :label "Conversation"
                       :at-bottom? false
                       :on-jump [:jump-bottom]
                       :items [{:key "b1" :node (prose/callout {:kind :note :title "Ready" :body "All checks pass."})}
                               {:key "b2" :node (prose/code-card {:lang "ec" :code "(+ 1 2)" :on-copy [:copy "b2"]})}
                               {:key "b3" :node (prose/prose-table {:headers ["A" "B"] :rows [["1" "2"]]})}]})})]
  (let [s (pr-str tree)]
    (assert! (str/includes? s "app-shell") "renders app-shell")
    (assert! (str/includes? s "data-scroll-guard") "renders scroll guard metadata")
    (assert! (str/includes? s "prose-table-wrap") "renders scrollable table wrapper")
    (assert! (str/includes? s "↓ Latest") "renders jump pill when scrolled up")))

;; 2. Mobile sheet & popover
(let [sh (sheet/mobile-sheet {:id "renameSheet" :title "Rename session" :open? true :on-close [:close] :body [:p "Name"]})
      pop (sheet/popover {:id "moreMenu" :open? true :items [{:label "Freeze" :on-click [:freeze]}]})]
  (assert! (str/includes? (pr-str sh) "aria-modal \"true\"") "sheet has aria-modal")
  (assert! (str/includes? (pr-str pop) "menuitem") "popover has menuitem"))

;; 3. Key-hint bar (shared Web + TUI data)
(let [kh (prose/key-hint-bar {:hints [{:key "r" :label "rename" :cmd :rename-tab}
                                      {:key "?" :label "keys" :cmd :help}]})]
  (assert! (str/includes? (pr-str kh) "key-hint-bar") "renders key-hint-bar"))

;; 4. Design-system adherence audit
(let [clean-tree [:main {:data-part "app-shell"} [:h1 "Clean"] [:button {:data-part "button"} "Save"]]
      sloppy-tree [:div [:style ".x{color:#ff0000}"] [:div {:style "color:#ff0000;padding:12px"} "Bad"]]
      a-clean (audit/audit-design-adherence clean-tree)
      a-slop  (audit/audit-design-adherence sloppy-tree {:css-hatches 5 :raw-css-lines 250})]
  (assert! (:pass? a-clean) (str "clean tree should pass adherence: " a-clean))
  (assert! (= 100 (:score a-clean)) "clean tree scores 100")
  (assert! (not (:pass? a-slop)) "sloppy tree should fail adherence")
  (assert! (< (:score a-slop) 80) (str "sloppy tree should score <80, got " (:score a-slop))))

;; 5. Verify compiled stylesheet contains all new looks cleanly
(let [css (look/css)]
  (assert! (str/includes? css "[data-part=app-shell]") "css includes app-shell")
  (assert! (str/includes? css "[data-part=sheet-surface]") "css includes sheet-surface")
  (assert! (str/includes? css "[data-part=live-feed]") "css includes live-feed")
  (assert! (str/includes? css "[data-part=key-hint-bar]") "css includes key-hint-bar"))

(println "PATTERNS_AND_ADHERENCE_TEST_OK")
