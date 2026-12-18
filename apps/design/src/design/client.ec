(ns design.client
  (:require [ec.data.history       :as img]
            [ui.render.web.browser :as br]
            [design                :as engine]
            [design.sourcemap      :as sm]
            [design.verify         :as ds]))

;; ============================================================================
;; Enchant Design — Calm, Gestalt-Aligned Browser WASM Interface Builder
;;
;; One Place = One Use:
;;   - Top bar: Brand + (Versions when >1) | Create / Check / Code | Model + Account
;;   - Create:  Prompt, examples (when fresh), parallel style comparison & live steering
;;   - Check:   Automatic & recorded `scenario` verification, step replay & report export
;;   - Code:    Live `.ec` editor, source-mapped element snippet splicer & state drawer
;;   - Stage:   Quiet 4-control bar (Edit element, Theme popover, Size popover, Reset)
;; ============================================================================

(def STORAGE-KEY "enchant-design-v1")

(def DEFAULT-MODELS
  [["gpt-6.3-astra" "GPT-6.3 Astra"]
   ["gpt-6.2-sol"   "GPT-6.2 Sol"]
   ["gpt-6.1-terra" "GPT-6.1 Terra"]
   ["gpt-6-luna"    "GPT-6 Luna"]])

(def DEFAULT-MODEL-ID "gpt-6.2-sol")

(def SYSTEMS
  [[:atelier "Atelier"] [:ledger "Ledger"] [:reactor "Reactor"] [:pebble "Pebble"]])

(def EXAMPLES
  [["Budget tracker" (second (nth engine/STARTER-PROMPTS 0))]
   ["Focus timer"    (second (nth engine/STARTER-PROMPTS 1))]
   ["Launch board"   (second (nth engine/STARTER-PROMPTS 2))]
   ["Status monitor" (second (nth engine/STARTER-PROMPTS 3))]])

(def COMPILED-CACHE (atom {:key nil :res nil}))
(def INDEX-CACHE (atom {:src nil :idx nil}))
(def LAST-CANVAS-CSS (atom ""))
(def CMD-SEQ (atom 0))

(defn- next-id [] (swap! CMD-SEQ inc))

(defn- apply-canvas-css! [css]
  (when (and (string? css) (not= css "") (not= css @LAST-CANVAS-CSS))
    (try
      (ec.dom/set-style! css)
      (reset! LAST-CANVAS-CSS css)
      (catch _ nil))))

(defn- get-compiled [source override]
  (let [k [source override]
        c @COMPILED-CACHE]
    (if (= (:key c) k)
      (:res c)
      (let [r (engine/compile-ui-source source override)]
        (reset! COMPILED-CACHE {:key k :res r})
        r))))

(defn- get-source-index [source]
  (let [c @INDEX-CACHE]
    (if (= (:src c) source)
      (:idx c)
      (let [idx (sm/index-source source)]
        (reset! INDEX-CACHE {:src source :idx idx})
        idx))))

(defn- safe-render-app [compiled app-state src-index selected-path inspect?]
  (try
    (let [norm (engine/normalize-hiccup-events ((:view compiled) app-state))]
      (sm/annotate-hiccup norm src-index selected-path inspect?))
    (catch e
      [:div {:class "app-card"}
       [:div {:class "app-card-title"} "Could not render preview"]
       [:div {:class "app-mono" :style "color:#f87171"} (str e)]])))

(defn- build-timeline [current-tx max-tx]
  (let [st @br/STATE
        image (:image st)]
    (if (nil? image)
      []
      (let [start (max 1 (- max-tx 9))]
        (vec
          (keep
            (fn [tx]
              (let [w (img/as-of image tx)
                    meta (get-in w [:design/meta :val])]
                (when (and (map? meta) (:title meta))
                  {:tx tx
                   :title (:title meta)
                   :system (or (:system meta) :atelier)
                   :mode (or (:mode meta) :dark)
                   :accent (or (:accent-css meta) "#d97706")
                   :current? (= tx current-tx)})))
            (range start (+ max-tx 1))))))))

(defn- active-code-and-state [w locals]
  (let [ss (:side-session locals)]
    (if ss
      (let [bw (img/current-world (:branch-image ss))]
        {:code (or (get-in bw [:design/code :val]) (:source ss) "")
         :app-state (or (get-in bw [:design/app-state :val]) {})
         :side? true})
      {:code (or (get-in w [:design/code :val]) "")
       :app-state (or (get-in w [:design/app-state :val]) {})
       :side? false})))

(defn- make-side-session
  "Fork a speculative branch from main `ec.data.history` at `basis-tx`."
  [image basis-tx label kind source target agent-id verdict]
  (let [base-branch (if image
                      (img/branch-from image basis-tx)
                      {:backend :memory :tx-log [] :next-tx 1 :current {}})
        comp-r (engine/compile-ui-source source nil)
        comp (:ok comp-r)
        init-s (if comp (:init-state comp) {})
        txr (img/transact-memory base-branch
              [[:add :design/code :val (if comp (:source comp) source)]
               [:add :design/app-state :val init-s]])]
    {:id (str "ss-" (next-id))
     :label label
     :kind kind
     :basis-tx basis-tx
     :branch-image (:image txr)
     :source (if comp (:source comp) source)
     :target target
     :agent-id agent-id
     :verdict verdict}))

(defn- human-status [st]
  (cond
    (= st "starting")  "Starting"
    (= st "running")   "Designing"
    (= st "verifying") "Checking"
    (= st "done")      "Ready"
    (= st "cancelled") "Stopped"
    (= st "failed")    "Error"
    :else              "Idle"))

(defn- human-role-name [role]
  (cond
    (= role "Atelier Variant")      "Warm Dark"
    (= role "Ledger Variant")       "Crisp Light"
    (= role "Reactor Variant")      "High Contrast"
    (= role "Element Polish")       "Subtle polish"
    (= role "Element Bold")         "Bold rework"
    (= role "Visual Designer")      "Visual polish"
    (= role "Interaction Engineer") "Richer actions"
    (= role "Scenario QA")          "Reliability"
    :else                           (or role "Option")))

(defn- human-step-label [lbl]
  (let [s (str (or lbl ""))]
    (cond
      (ec.str/starts-with? s "witness ")     "Save starting state"
      (ec.str/starts-with? s "sees: ")       (ec.str/subs s 6 (count s))
      (ec.str/starts-with? s "click app:")   (str "Click " (ec.str/replace (ec.str/subs s 10 (count s)) "-" " "))
      (ec.str/starts-with? s "input app:")   (str "Type in " (ec.str/replace (ec.str/subs s 10 (count s)) "-" " "))
      (ec.str/starts-with? s "change app:")  (str "Change " (ec.str/replace (ec.str/subs s 11 (count s)) "-" " "))
      :else s)))

;; ── Clean Sign in with ChatGPT Modal ────────────────────────────────────────

(defn- render-auth-modal [locals]
  (let [auth       (or (:auth locals) {:mode "offline" :connected? false})
        connected? (:connected? auth)
        awaiting?  (boolean (:awaiting-callback? locals))
        cb-draft   (or (:callback-draft locals) "")
        tok        (or (:manual-token locals) "")
        show-key?  (boolean (:show-api-key? locals))
        err        (:auth-error locals)]
    [:div {:class "ds-modal-backdrop"}
     [:div {:class "ds-modal" :role "dialog" :aria-label "ChatGPT account"}
      [:button {:class "ds-modal-close" :data-ev-click "close-auth" :aria-label "Close"} "×"]
      (cond
        connected?
        [:div {:class "ds-modal-body"}
         [:h2 {:class "ds-modal-title"} "Connected to ChatGPT"]
         [:p {:class "ds-modal-sub"}
          (str "Signed in as " (or (:label auth) "ChatGPT") ". Your prompts use your ChatGPT plan directly.")]
         [:div {:class "ds-account-box"}
          [:div {:class "ds-account-row"}
           [:span {:class "ds-account-k"} "Account"]
           [:span {:class "ds-account-v"} (or (:label auth) "ChatGPT")]]
          [:div {:class "ds-account-row"}
           [:span {:class "ds-account-k"} "Storage"]
           [:span {:class "ds-account-v"}
            (cond (= (:mode auth) "server") "Local encrypted vault"
                  (= (:mode auth) "browser-oauth") "Browser session"
                  :else "API key")]]]
         [:div {:class "ds-modal-actions"}
          [:button {:class "ds-chatgpt-cta" :data-ev-click "close-auth"} "Done"]
          [:div {:class "ds-modal-footer"}
           [:button {:class "ds-link-muted" :data-ev-click "refresh-models"} "Refresh models"]
           [:button {:class "ds-link-danger" :data-ev-click "disconnect-auth"} "Sign out"]]]]

        awaiting?
        [:div {:class "ds-modal-body"}
         [:h2 {:class "ds-modal-title"} "Finish signing in"]
         [:p {:class "ds-modal-sub"}
          "Approve access in the ChatGPT tab, then paste the 127.0.0.1 redirect URL below."]
         (when (and (string? err) (not= "" err))
           [:div {:class "ds-modal-err"} err])
         [:div {:class "ds-setup-field"}
          [:input {:id "design-oauth-cb"
                   :aria-label "ChatGPT redirect URL"
                   :class "ds-modal-input"
                   :placeholder "Paste http://127.0.0.1:4141/oauth/chatgpt/callback?code=..."
                   :value cb-draft
                   :data-ev-input "set-callback-url"}]]
         [:button {:class "ds-chatgpt-cta" :data-ev-click "submit-callback-url"} "Complete sign-in"]
         [:div {:class "ds-modal-footer"}
          [:button {:class "ds-link-muted" :data-ev-click "start-chatgpt-oauth"} "Reopen ChatGPT"]
          [:button {:class "ds-link-muted" :data-ev-click "cancel-awaiting"} "Back"]]]

        :else
        [:div {:class "ds-modal-body"}
         [:h2 {:class "ds-modal-title"} "Sign in with ChatGPT"]
         [:p {:class "ds-modal-sub"}
          "Use your ChatGPT plan to create and refine interactive interfaces with zero setup."]
         (when (and (string? err) (not= "" err))
           [:div {:class "ds-modal-err"} err])
         [:button {:class "ds-chatgpt-cta" :data-ev-click "start-chatgpt-oauth"}
          "Continue with ChatGPT"]
         [:div {:class "ds-trust-line"} "Uses your ChatGPT plan · Revoke anytime"]
         [:div {:class "ds-modal-footer"}
          [:button {:class "ds-link-muted" :data-ev-click "toggle-api-key"}
           (if show-key? "Hide API key" "Use an API key instead")]]
         (when show-key?
           [:div {:class "ds-key-box"}
            [:input {:id "design-api-key"
                     :aria-label "OpenAI API key"
                     :class "ds-modal-input"
                     :type "password"
                     :placeholder "Paste OpenAI API key"
                     :value tok
                     :data-ev-input "set-manual-token"}]
            [:button {:class "ds-btn ds-btn-primary" :data-ev-click "save-manual-token"} "Connect"]])])]]))

;; ── Panel 1: Create (Prompt + Examples + Inline Parallel Comparison) ────────

(defn- render-compare-tray [locals]
  (let [runs   (vec (or (:agent-runs locals) []))
        active (or (:agents-active locals) 0)
        steer-drafts (or (:steer-drafts locals) {})
        show-team? (and (= active 0) (> (count runs) 0))]
    [:div {:class "ds-compare-tray"}
     [:div {:class "ds-between"}
      [:div {:class "ds-row"}
       [:span {:class "ds-section-h"}
        (if (> active 0)
          (str "Exploring " active " options...")
          (str (count runs) " options ready"))]]
      [:div {:class "ds-row"}
       (when show-team?
         [:button {:class "ds-link-muted" :data-ev-click "swarm:squad"} "Try 3-role team"])
       [:button {:class "ds-link-muted" :data-ev-click "agents-clear"} "Clear"]]]
     [:div {:class "ds-option-list"}
      (mapv (fn [r]
              (let [rid   (:id r)
                    st    (or (:status r) "idle")
                    live? (or (= st "starting") (= st "running") (= st "verifying"))
                    done? (= st "done")
                    sd    (or (get steer-drafts rid) "")
                    ok?   (= (:verdict r) "proven")]
                [:div {:key rid :class (str "ds-option-card is-" st)}
                 [:div {:class "ds-between"}
                  [:span {:class "ds-option-name"} (human-role-name (:role r))]
                  [:span {:class (str "ds-option-meta" (if (and done? ok?) " is-ok" ""))}
                   (if done?
                     (if ok? "Ready · Checked" "Ready")
                     (human-status st))]]
                 (when (and (:error r) (not= "" (:error r)))
                   [:div {:class "ds-alert-err"} (:error r)])
                 [:div {:class "ds-option-actions"}
                  (when done?
                    [:button {:class "ds-btn" :data-ev-click (str "agent-preview:" rid)} "Preview"])
                  (when done?
                    [:button {:class "ds-btn ds-btn-soft-accent" :data-ev-click (str "agent-merge:" rid)} "Use this"])
                  (when live?
                    [:button {:class "ds-btn" :data-ev-click (str "agent-cancel:" rid)} "Stop"])]
                 (when (or live? done?)
                   [:div {:class "ds-steer-row"}
                    [:input {:id (str "steer-" rid)
                             :aria-label (str "Adjust " (human-role-name (:role r)))
                             :class "ds-input ds-steer-in"
                             :placeholder "Ask for a tweak..."
                             :value sd
                             :data-ev-input (str "set-steer:" rid)}]
                    [:button {:class "ds-btn" :data-ev-click (str "agent-steer:" rid)} "Tweak"]])]))
            runs)]]))

(defn- render-create-panel [locals msgs connected? model sel draft busy? stream]
  (let [runs   (vec (or (:agent-runs locals) []))
        fresh? (and (<= (count msgs) 1) (empty? runs) (not busy?))]
    [:div {:class "ds-panel-body"}
     (if fresh?
       ;; Calm, unmistakable first-run welcome (zero dead space, zero jargon)
       [:div {:class "ds-welcome"}
        [:h1 {:class "ds-welcome-h"} "What do you want to build?"]
        [:p {:class "ds-welcome-p"}
         "Describe any app below, or click Edit element on the right to adjust part of the preview."]
        [:div {:class "ds-example-group"}
         [:span {:class "ds-muted-sm"} "Or start from an example"]
         [:div {:class "ds-example-grid"}
          (mapv (fn [[label _p]]
                  [:button {:key label
                            :class "ds-example-chip"
                            :data-ev-click (str "starter:" label)}
                   label])
                EXAMPLES)]]]

       ;; Active conversation + inline parallel comparison tray
       [:div {:class "ds-feed"}
        (when (> (count runs) 0)
          (render-compare-tray locals))
        (mapv (fn [m]
                [:div {:key (str "m-" (:id m))
                       :class (if (= (:role m) :user) "ds-msg ds-msg-user" "ds-msg")}
                 [:div {:class "ds-msg-txt"} (:text m)]])
              (if (> (count runs) 0)
                (filterv (fn [m] (not= (:id m) 1)) msgs)
                msgs))
        (when busy?
          [:div {:class "ds-msg ds-msg-busy"}
           [:div {:class "ds-msg-txt"} (or (:status-text locals) "Building your interface...")]
           (when (not= "" stream)
             [:pre {:class "ds-stream-pre"} stream])])])

     (when-let [err (:eval-error locals)]
       [:div {:class "ds-alert-err"} err])

     ;; Unified bottom composer — ONE primary CTA, ONE parallel explore action
     [:div {:class "ds-composer"}
      (when sel
        [:div {:class "ds-sel-chip"}
         [:span (str "Editing " (:tag sel) " (line " (:line sel) ")")]
         [:button {:class "ds-link-muted" :data-ev-click "clear-selection"} "Clear"]])
      [:textarea {:id "design-prompt"
                  :aria-label "Describe what to build or change"
                  :class "ds-textarea"
                  :rows "3"
                  :placeholder (if sel
                                 (str "Tell me how to change this " (:tag sel) "...")
                                 "Describe what to build, or what to change...")
                  :data-ev-input "set-prompt"}
       draft]
      [:div {:class "ds-composer-bar"}
       [:button {:class "ds-btn"
                 :data-ev-click (if sel "swarm:element" "swarm:variants")}
        (if sel "Try 2 ideas" "Compare 3 styles")]
       [:button {:class "ds-btn ds-btn-primary"
                 :data-ev-click "generate"}
        (cond busy? "Working..."
              sel   "Apply edit"
              fresh? "Create"
              :else "Update")]]
      (when-not connected?
        [:button {:class "ds-inline-signin" :data-ev-click "quick-sign-in"}
         "Sign in with ChatGPT for live AI generation"])]]))

;; ── Panel 2: Check (Dynamic Loop Templates & Human Contracts) ───────────────

(def ^:private DEFAULT-LOOP-TEMPLATES
  [{:id "inner-repair"   :label "Auto-fix"     :summary "Fixes flow, clarity, and copy issues until clean." :needs-note? false :allow-browser? false}
   {:id "pixel-geometry" :label "Screen fit"   :summary "Checks phone and desktop fit, fixing tight spots." :needs-note? false :allow-browser? true}
   {:id "pareto-swarm"   :label "Best of 3"    :summary "Explores 3 directions and blends the best parts."  :needs-note? false :allow-browser? false}
   {:id "human-contract" :label "Guided tweak" :summary "Applies your note while protecting pinned flows."  :needs-note? true  :allow-browser? false}])

(defn- render-loop-review-card [locals]
  (let [busy? (boolean (:loop-busy? locals))
        lr    (:loop-result locals)
        lerr  (:loop-error locals)
        ov    (or (:loop-override locals) "")]
    (cond
      busy?
      [:div {:class "ds-card ds-loop-busy"}
       [:div {:class "ds-between"}
        [:span {:class "ds-section-h"} (str "Running " (or (:loop-busy-label locals) "design loop") "...")]
        [:span {:class "ds-muted-sm"} "Checking flows & layout"]]]

      (and (string? lerr) (not= "" lerr))
      [:div {:class "ds-alert-err"}
       [:div {:class "ds-between"}
        [:span lerr]
        [:button {:class "ds-link-muted" :data-ev-click "loop-dismiss"} "Dismiss"]]]

      lr
      (let [bef   (or (:before-score lr) 0)
            aft   (or (:after-score lr) 0)
            delta (- aft bef)
            ds    (if (>= delta 0) (str "+" delta) (str delta))
            axes  (or (:after-axes lr) {})
            turns (vec (or (:turns lr) []))
            chks  (vec (or (:check-results lr) []))
            cands (vec (or (:candidates lr) []))
            vps   (vec (or (:viewports lr) []))
            ck    (or (:contracts-kept lr) 0)
            ct    (or (:contracts-total lr) 0)
            rat?  (not= false (:ratchet-ok? lr))]
        [:div {:class (if (and rat? (= ck ct)) "ds-card ds-card-ok" "ds-card ds-card-err")}
         [:div {:class "ds-between"}
          [:span {:class "ds-section-h"} (str (or (:loop-label lr) "Loop") " · Ready to review")]
          [:span {:class (if (>= delta 0) "ds-loop-delta is-up" "ds-loop-delta")}
           (str bef " -> " aft " (" ds ")")]]

         ;; 4-Axis Scorecard Grid
         [:div {:class "ds-axis-grid"}
          [:div {:class "ds-axis-cell"} [:span {:class "ds-axis-k"} "Flows"]   [:strong {:class "ds-axis-v"} (str (or (:functional axes) aft))]]
          [:div {:class "ds-axis-cell"} [:span {:class "ds-axis-k"} "Clarity"] [:strong {:class "ds-axis-v"} (str (or (:clarity axes) aft))]]
          [:div {:class "ds-axis-cell"} [:span {:class "ds-axis-k"} "Layout"]  [:strong {:class "ds-axis-v"} (str (or (:ergonomics axes) aft))]]
          [:div {:class "ds-axis-cell"} [:span {:class "ds-axis-k"} "Speed"]   [:strong {:class "ds-axis-v"} (str (or (:efficiency axes) aft))]]]

         ;; Pinned contract protection status
         (when (> ct 0)
           [:div {:class (if (= ck ct) "ds-option-meta is-ok" "ds-alert-err")}
            (if (= ck ct)
              (str "All " ct " pinned flow(s) protected")
              (str (- ct ck) " of " ct " pinned flow(s) need attention"))])

         ;; Viewport summary for Loop 2
         (when (> (count vps) 0)
           [:div {:class "ds-muted-sm"}
            (ec.str/join " · "
              (mapv (fn [v] (str (:viewport v) " " (:size v) " (" (:score v) ")")) vps))])

         ;; Pareto candidates for Loop 3
         (when (> (count cands) 0)
           [:div {:class "ds-turn-list"}
            (mapv (fn [c]
                    [:div {:key (:id c) :class "ds-turn-row"}
                     [:span (str (if (= (:role c) (:champion-role lr)) "Best · " "") (:role c))]
                     [:span {:class "ds-muted-sm"} (str (:overall c) "/100")]])
                  cands)])

         ;; Monitor & guard summary (plain English, zero internal jargon)
         (when (or (> (or (:spans-touched lr) 0) 0) (:oscillation-halted? lr) (> (or (:elapsed-ms lr) 0) 0))
           [:div {:class "ds-guard-strip"}
            [:span (str (or (:spans-touched lr) 0) " line(s) edited")]
            [:span "·"]
            [:span (if (= 0 (or (:locked-violations lr) 0))
                     "Locked elements untouched"
                     (str (:locked-violations lr) " locked element(s) protected"))]
            (when (:oscillation-halted? lr)
              [:span "· Repeat cycle stopped"])
            (when (> (or (:elapsed-ms lr) 0) 0)
              [:span (str "· " (:elapsed-ms lr) "ms")])])

         ;; Reviewer lens findings & design trade-offs
         (let [findings  (vec (or (:critique-findings lr) []))
               tradeoffs (vec (or (:tradeoffs lr) []))]
           (when (or (> (count findings) 0) (> (count tradeoffs) 0))
             [:div {:class "ds-turn-list"}
              (mapv (fn [f]
                      [:div {:key (str (:lens f) "-" (:issue f)) :class "ds-finding-row"}
                       [:span {:class "ds-lens-tag"} (:lens f)]
                       [:span (:issue f)]])
                    (take 4 findings))
              (mapv (fn [t]
                      [:div {:key (:axis t) :class "ds-finding-row is-tradeoff"}
                       [:span {:class "ds-lens-tag"} "Trade-off"]
                       [:span (str (:axis t) ": " (:option-a t) " vs. " (:option-b t))]])
                    tradeoffs)]))

         ;; Template checks & verifiable claims (plain English + intentional craft waiver)
         (when (> (count chks) 0)
           [:div {:class "ds-turn-list"}
            (mapv (fn [ck-item]
                    (let [wv? (or (:waived? ck-item)
                                  (some (fn [w] (= w (:id ck-item))) (or (:waived-checks locals) [])))]
                      [:div {:key (:id ck-item) :class "ds-turn-row"}
                       [:span {:class "ds-row"}
                        [:span {:class (if (or (:ok? ck-item) wv?) "ds-dot-ok" "ds-dot-err")}]
                        [:span (if wv? (str (:label ck-item) " (waived)") (:label ck-item))]]
                       (when (and (not (:ok? ck-item)) (not wv?))
                         [:button {:class "ds-link-muted"
                                   :data-ev-click (str "check-waive:" (:id ck-item))} "Waive"])]))
                  chks)])

         ;; Turn progression
         (when (> (count turns) 0)
           [:div {:class "ds-turn-list"}
            (mapv (fn [t]
                    [:div {:key (str "t-" (:turn t)) :class "ds-turn-row"}
                     [:span (str (:phase t) " · " (:summary t))]
                     [:span {:class "ds-muted-sm"} (str (:score t))]])
                  turns)])

         ;; Monotonic ratchet guard when score falls below floor
         (when-not rat?
           [:div {:class "ds-steer-row"}
            [:input {:id "design-loop-override"
                     :aria-label "Reason to approve below target"
                     :class "ds-input ds-steer-in"
                     :placeholder "Reason to keep anyway..."
                     :value ov
                     :data-ev-input "set-loop-override"}]])

         ;; Explicit human approval actions (zero format jargon!)
         [:div {:class "ds-row"}
          [:button {:class "ds-btn" :data-ev-click "loop-preview"} "Preview result"]
          [:button {:class "ds-btn ds-btn-primary" :data-ev-click "loop-approve"}
           (if rat? "Approve & use" "Keep anyway")]
          (when (and (string? (:certificate-html lr)) (not= "" (:certificate-html lr)))
            [:button {:class "ds-btn" :data-ev-click "loop-export-report"} "Export report"])
          [:button {:class "ds-link-muted" :data-ev-click "loop-dismiss"} "Discard loop"]]])

      :else nil)))

(defn- render-check-panel [locals compiled]
  (let [ver        (:verification locals)
        recording? (boolean (:recording? locals))
        recorded   (vec (or (:recorded-steps locals) []))
        asserts    (vec (or (:scenario-asserts locals) []))
        contracts  (vec (or (:pinned-contracts locals) []))
        a-draft    (or (:assert-draft locals) "")
        loop-note  (or (:loop-note locals) "")
        sel        (:selection locals)
        at         (:scenario-at locals)
        steps      (vec (or (:steps ver) []))
        claims     (vec (or (:claims ver) []))
        n-steps    (count steps)]
    [:div {:class "ds-panel-body ds-scroll-col"}
     [:div {:class "ds-panel-head"}
      [:h2 {:class "ds-panel-h"} "Check & refine"]
      [:p {:class "ds-muted-sm"}
       "Run quality loops, pin flows you want protected, or step through every action."]]

     ;; Dynamic Design Loops Card (populated live from templates — zero hardcoded list!)
     (let [tpls  (let [lt (:loop-templates locals)]
                   (if (and (vector? lt) (> (count lt) 0)) lt DEFAULT-LOOP-TEMPLATES))
           dials (merge {:density 0.45 :emphasis 0.55} (or (:loop-dials locals) {}))
           dens  (or (:density dials) 0.45)
           emph  (or (:emphasis dials) 0.55)
           locks (vec (or (:locked-spans locals) []))
           taste (vec (or (:taste-rules locals) []))]
       [:div {:class "ds-card"}
        [:div {:class "ds-between"}
         [:span {:class "ds-section-h"} "Design loops"]
         [:span {:class "ds-muted-sm"}
          (cond at  (str "Anchored to step " at)
                sel (str "Anchored to " (:tag sel))
                :else "Reviews before applying")]]
        [:div {:class "ds-loop-grid"}
         (mapv (fn [tpl]
                 [:button {:key (:id tpl)
                           :class "ds-loop-tile"
                           :data-ev-click (str "loop-run:" (:id tpl))}
                  [:span {:class "ds-loop-name"} (:label tpl)]
                  [:span {:class "ds-loop-desc"} (:summary tpl)]])
               tpls)]
        ;; Calm semantic craft dials (Spacing & Contrast)
        [:div {:class "ds-dial-box"}
         [:div {:class "ds-dial-row"}
          [:span {:class "ds-muted-sm"} "Spacing"]
          [:div {:class "ds-dial-seg"}
           [:button {:class (if (< dens 0.35) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:density:0.25"} "Airy"]
           [:button {:class (if (and (>= dens 0.35) (<= dens 0.65)) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:density:0.45"} "Balanced"]
           [:button {:class (if (> dens 0.65) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:density:0.80"} "Compact"]]]
         [:div {:class "ds-dial-row"}
          [:span {:class "ds-muted-sm"} "Contrast"]
          [:div {:class "ds-dial-seg"}
           [:button {:class (if (< emph 0.40) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:emphasis:0.30"} "Quiet"]
           [:button {:class (if (and (>= emph 0.40) (<= emph 0.70)) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:emphasis:0.55"} "Balanced"]
           [:button {:class (if (> emph 0.70) "ds-dial-btn is-on" "ds-dial-btn") :data-ev-click "dial-set:emphasis:0.85"} "Bold"]]]]
        [:input {:id "design-loop-note"
                 :aria-label "Guidance for loop"
                 :class "ds-input ds-loop-in"
                 :placeholder (if at
                                (str "What should improve at step " at "?")
                                "Optional note to guide the loop...")
                 :value loop-note
                 :data-ev-input "set-loop-note"}]
        ;; Compact summary of saved designer locks & style rules (only when present)
        (when (or (> (count locks) 0) (> (count taste) 0))
          [:div {:class "ds-turn-list"}
           (mapv (fn [lk]
                   [:div {:key (:id lk) :class "ds-turn-row"}
                    [:span (str "Locked <" (:tag lk) "> · line " (:line lk))]
                    [:button {:class "ds-link-muted" :data-ev-click (str "lock-remove:" (:id lk))} "Unlock"]])
                 locks)
           (mapv (fn [tr]
                   [:div {:key (:id tr) :class "ds-turn-row"}
                    [:span (str (if (= (:kind tr) "avoid") "Avoid · " "Prefer · ") (:rule tr))]
                    [:button {:class "ds-link-muted" :data-ev-click (str "taste-remove:" (:id tr))} "Remove"]])
                 taste)])])

     ;; Active / Completed Loop Review Card (Awaiting Human Approval)
     (render-loop-review-card locals)

     ;; Clean action row (yield primary focal accent to Approve & use while a loop awaits review)
     [:div {:class "ds-row"}
      [:button {:class (if (:loop-result locals) "ds-btn" "ds-btn ds-btn-primary")
                :data-ev-click "scen-run-auto"} "Run check"]
      [:button {:class (if recording? "ds-btn ds-btn-danger" "ds-btn")
                :data-ev-click "scen-toggle-rec"}
       (if recording? (str "Stop (" (count recorded) ")") "Record clicks")]
      (when (> (count recorded) 0)
        [:button {:class "ds-btn" :data-ev-click "scen-run-recorded"} "Run recorded"])
      (when (> (count recorded) 0)
        [:button {:class "ds-btn ds-btn-soft-accent" :data-ev-click "contract-pin"} "Pin flow"])
      (when ver
        [:button {:class "ds-btn" :data-ev-click "scen-export-cert"} "Save report"])]

     ;; Pinned Human Flow Contracts
     (when (> (count contracts) 0)
       [:div {:class "ds-card"}
        [:div {:class "ds-between"}
         [:span {:class "ds-section-h"} (str "Pinned flows (" (count contracts) ")")]
         [:span {:class "ds-muted-sm"} "Protected on every loop"]]
        [:div {:class "ds-turn-list"}
         (mapv (fn [c]
                 [:div {:key (:id c) :class "ds-turn-row"}
                  [:span (str (:name c) " · " (count (:steps c)) " clicks")]
                  [:button {:class "ds-link-muted" :data-ev-click (str "contract-remove:" (:id c))} "Remove"]])
               contracts)]])

     ;; Verdict summary + Checks
     (when ver
       [:div {:class (if (:ok ver) "ds-card ds-card-ok" "ds-card ds-card-err")}
        [:div {:class "ds-between"}
         [:span {:class "ds-section-h"}
          (if (:ok ver)
            (str "All " (:proven-count ver) " checks passed")
            (str (:refuted-count ver) " issue found"))]
         [:span {:class "ds-muted-sm"} (str n-steps " steps")]]
        (when-not (:ok ver)
          [:button {:class "ds-btn ds-btn-primary" :data-ev-click "scen-fix-refuted"}
           "Fix this issue"])
        [:div {:class "ds-claim-list"}
         (mapv (fn [c]
                 (let [ok? (= (:verdict c) :proven)]
                   [:button {:key (str "cl-" (:step c) "-" (:msg c))
                             :class (if ok? "ds-claim-row" "ds-claim-row is-refuted")
                             :data-ev-click (str "scen-at:" (:step c))}
                    [:span {:class (if ok? "ds-dot-ok" "ds-dot-err")}]
                    [:span {:class "ds-claim-msg"} (:msg c)]]))
               claims)]])

     ;; Interactive Step Replay (scenario/bisect drives live canvas)
     (when (and ver (> n-steps 0))
       [:div {:class "ds-card"}
        [:div {:class "ds-between"}
         [:span {:class "ds-section-h"}
          (if at (str "Step " at " of " n-steps) "Step through actions")]
         [:span {:class "ds-muted-sm"} (if at "Use bar on right to exit" "Click any step")]]
        [:div {:class "ds-row"}
         [:button {:class "ds-btn" :data-ev-click "scen-at:prev"} "Previous"]
         [:button {:class "ds-btn" :data-ev-click "scen-at:next"} "Next"]]
        [:div {:class "ds-step-strip"}
         (mapv (fn [st]
                 (let [i (:i st)
                       on? (= at i)]
                   [:button {:key (str "st-" i)
                             :class (if on? "ds-step-chip is-cur" "ds-step-chip")
                             :data-ev-click (str "scen-at:" i)}
                    [:span {:class "ds-step-num"} (str i)]
                    [:span {:class "ds-step-txt"} (human-step-label (:label st))]]))
               steps)]])

     ;; Optional custom expectation when recording
     [:div {:class "ds-card"}
      [:div {:class "ds-between"}
       [:span {:class "ds-section-h"} "Custom check"]
       (when (or (> (count recorded) 0) (> (count asserts) 0))
         [:button {:class "ds-link-muted" :data-ev-click "scen-clear-rec"} "Reset"])]
      [:div {:class "ds-steer-row"}
       [:input {:id "design-assert"
                :aria-label "Text expected in preview"
                :class "ds-input ds-steer-in"
                :placeholder "Text that should appear in preview..."
                :value a-draft
                :data-ev-input "set-assert-draft"}]
       [:button {:class "ds-btn" :data-ev-click "scen-add-assert"} "Add"]]
      (when (> (count asserts) 0)
        [:div {:class "ds-muted-sm"}
         (str (count asserts) " custom expectation(s) · " (count recorded) " recorded click(s)")])]]))

;; ── Panel 3: Code (Live Source + Selected Element Splice + State Drawer) ────

(defn- render-code-panel [locals code-ed sel splice-d display-st compiled]
  (let [show-state? (boolean (:show-state? locals))]
    [:div {:class "ds-panel-body"}
     [:div {:class "ds-between"}
      [:span {:class "ds-section-h"} "Enchant source"]
      [:div {:class "ds-row"}
       [:button {:class "ds-btn" :data-ev-click "copy-code"} "Copy"]
       [:button {:class "ds-btn" :data-ev-click "download-code"} "Export"]
       [:button {:class "ds-btn ds-btn-primary" :data-ev-click "apply-code"} "Apply"]]]

     (when sel
       [:div {:class "ds-splice-card"}
        [:div {:class "ds-between"}
         [:span {:class "ds-muted-sm"} (str "Selected " (:tag sel) " · line " (:line sel))]
         [:div {:class "ds-row"}
          [:button {:class "ds-btn" :data-ev-click "walk:2"} "Parent"]
          [:button {:class "ds-btn" :data-ev-click "walk:1"} "Child"]
          (when (:last-inverse locals)
            [:button {:class "ds-btn" :data-ev-click "undo-splice"} "Undo"])]]
        [:textarea {:id "design-snippet"
                    :aria-label "Selected element source"
                    :class "ds-splice-editor"
                    :rows "3"
                    :spellcheck "false"
                    :data-ev-input "set-splice-draft"}
         splice-d]
        [:div {:class "ds-between"}
         [:span {:class "ds-muted-sm"} "Updates only this element"]
         [:button {:class "ds-btn" :data-ev-click "apply-splice"} "Apply snippet"]]])

     (when-let [err (:eval-error locals)]
       [:div {:class "ds-alert-err"} err])

     [:textarea {:id "design-code"
                 :aria-label "Enchant source code"
                 :class "ds-code-editor"
                 :spellcheck "false"
                 :data-ev-input "set-code-draft"}
      code-ed]

     ;; Collapsible Live Data drawer (replaces the old 5th State tab!)
     [:div {:class "ds-state-drawer"}
      [:button {:class "ds-link-muted" :data-ev-click "toggle-state-drawer"}
       (if show-state? "Hide live data" "Inspect live data")]
      (when show-state?
        [:pre {:class "ds-inspect-pre"} (pr-str display-st)])]]))

;; ── Main Workspace View ─────────────────────────────────────────────────────

(defn render-design [ctx]
  (let [w        (:world ctx)
        locals   (or (:locals ctx) {})
        tx       (:tx ctx)
        max-tx   (:latest-tx ctx)
        as-of    (:as-of ctx)
        rewound? (and (some? as-of) (< as-of max-tx))
        active   (active-code-and-state w locals)
        code     (:code active)
        app-st0  (:app-state active)
        side-s   (:side-session locals)
        msgs     (vec (or (get-in w [:design/messages :val]) []))
        req      (get-in w [:design/req :val])
        override (:theme-override locals)
        compiled-r (get-compiled code override)
        compiled (:ok compiled-r)
        src-idx  (get-source-index code)
        _        (when compiled (apply-canvas-css! (get-in compiled [:theme :css])))
        auth     (or (:auth locals) {:mode "offline" :connected? false})
        connected? (:connected? auth)
        ;; Normalize tab into strictly 3 clear places: :prompt (Create), :scenarios (Check), :code (Code)
        raw-tab  (or (:left-tab locals) :prompt)
        left-tab (cond (= raw-tab :scenarios) :scenarios
                       (= raw-tab :code)      :code
                       :else                  :prompt)
        viewport (or (:viewport locals) :desktop)
        inspect? (boolean (:inspect-mode? locals))
        sel      (:selection locals)
        ver      (:verification locals)
        scen-at  (:scenario-at locals)
        bisect-frame (when (and ver scen-at) (ds/frame-at ver scen-at))
        display-st (if bisect-frame (:state bisect-frame) app-st0)
        models   (let [lm (:live-models locals)]
                   (if (and (vector? lm) (> (count lm) 0)) lm DEFAULT-MODELS))
        model    (or (:model locals) (first (first models)) DEFAULT-MODEL-ID)
        draft    (if (contains? locals :prompt-draft) (:prompt-draft locals) "")
        code-ed  (if (contains? locals :code-draft) (:code-draft locals) code)
        splice-d (if (contains? locals :splice-draft) (:splice-draft locals) (or (:snippet sel) ""))
        busy?    (= (:phase locals) "busy")
        stream   (or (:stream-text locals) "")
        toast    (:toast locals)
        active-agents (or (:agents-active locals) 0)
        popover  (:open-popover locals)
        timeline (build-timeline tx max-tx)
        cur-sys  (or (:system override)
                     (if (= (:system compiled) :loom) :atelier (:system compiled))
                     :atelier)
        cur-mode (or (:mode override) (:mode compiled) :dark)
        vp-label (case viewport :tablet "Tablet" :mobile "Mobile" "Desktop")
        bridge-model {:req req
                      :auth-cmd (:auth-cmd locals)
                      :export-cmd (:export-cmd locals)
                      :models-cmd (:models-cmd locals)
                      :agent-cmd (:agent-cmd locals)
                      :loop-cmd (:loop-cmd locals)
                      :craft-cmd (:craft-cmd locals)
                      :agents-poll (> active-agents 0)
                      :system-prompt engine/SYSTEM-PROMPT
                      :model model}]
    [:div {:class "ds-shell"}
     ;; Hidden region bridging WASM <-> OAuth / Responses API / Parallel Workers / Export
     [:div {:key "design-bridge-mount"
            :style "display:none"
            :data-live-region (ec.data.json/encode {:kind "design-bridge" :id "design" :model bridge-model})}]

     ;; ── ONE Calm Top Bar (3 Modes + Account) ──
     [:header {:class "ds-topbar"}
      [:div {:class "ds-brand-wrap"}
       [:span {:class "ds-logo-dot"}]
       [:span {:class "ds-brand"} "Enchant Design"]
       (when (> max-tx 1)
         [:button {:class (if (= popover :history) "ds-ghost-btn is-open" "ds-ghost-btn")
                   :data-ev-click "toggle-pop:history"}
          (if rewound? (str "Version " tx " of " max-tx) (str "History (v" max-tx ")"))])]

      [:nav {:class "ds-mode-seg" :aria-label "Workspace mode"}
       [:button {:class (if (= left-tab :prompt) "ds-mode-btn is-active" "ds-mode-btn")
                 :data-ev-click "tab:prompt"}
        (if (> active-agents 0) (str "Design (" active-agents ")") "Design")]
       [:button {:class (if (= left-tab :scenarios) "ds-mode-btn is-active" "ds-mode-btn")
                 :data-ev-click "tab:scenarios"}
        "Check"]
       [:button {:class (if (= left-tab :code) "ds-mode-btn is-active" "ds-mode-btn")
                 :data-ev-click "tab:code"}
        "Code"]]

      [:div {:class "ds-top-controls"}
       (when connected?
         [:select {:id "design-model" :class "ds-select" :value model :data-ev-change "set-model" :aria-label "Model"}
          (mapv (fn [[id label]]
                  [:option {:key id :value id :selected (= id model)} label])
                models)])
       (if connected?
         [:button {:class "ds-account-pill" :data-ev-click "open-auth"}
          [:span {:class "ds-dot-live"}]
          [:span (or (:label auth) "ChatGPT")]]
         [:button {:class "ds-chatgpt-btn" :data-ev-click "quick-sign-in"}
          "Sign in with ChatGPT"])]]

     ;; Version History Popover (only opened when user clicks History!)
     (when (= popover :history)
       [:div {:class "ds-popover ds-pop-history"}
        [:div {:class "ds-between"}
         [:span {:class "ds-section-h"} "Version history"]
         (when rewound?
           [:button {:class "ds-link-muted" :data-ev-click "scrub:live"} "Back to latest"])]
        [:div {:class "ds-pop-list"}
         (mapv (fn [item]
                 [:button {:key (str "tx-" (:tx item))
                           :class (if (:current? item) "ds-pop-item is-cur" "ds-pop-item")
                           :data-ev-click (str "scrub:" (:tx item))}
                  [:span {:class "ds-hist-dot" :style (str "background:" (:accent item))}]
                  [:span (:title item)]
                  [:span {:class "ds-muted-sm"} (str "v" (:tx item))]])
               timeline)]])

     ;; Sign-In / Account Modal
     (when (:auth-open? locals)
       (render-auth-modal locals))

     ;; Gentle Toast
     (when (and (string? toast) (not= "" toast))
       [:div {:class "ds-toast"}
        [:span toast]
        [:button {:class "ds-toast-x" :aria-label "Dismiss notice" :data-ev-click "dismiss-toast"} "×"]])

     ;; ── Clean 2-Column Workspace (Left Studio | Right Live Stage) ──
     [:main {:class "ds-workspace"}
      [:aside {:class "ds-pane ds-left" :aria-label "Design controls"}
       (cond
         (= left-tab :prompt)    (render-create-panel locals msgs connected? model sel draft busy? stream)
         (= left-tab :scenarios) (render-check-panel locals compiled)
         :else                   (render-code-panel locals code-ed sel splice-d display-st compiled))]

      [:section {:class "ds-pane ds-right" :aria-label "Live preview"}
       ;; Quiet 4-control stage bar (Theme & Size tucked cleanly into popovers!)
       [:div {:class "ds-canvas-bar"}
        [:button {:class (if inspect? "ds-btn ds-btn-blue" "ds-btn")
                  :data-ev-click "toggle-inspect"}
         (if inspect? "Done picking" "Edit element")]

        [:div {:class "ds-row"}
         [:div {:class "ds-pop-wrap"}
          [:button {:class (if (= popover :theme) "ds-btn is-open" "ds-btn")
                    :data-ev-click "toggle-pop:theme"}
           (str (engine/system-label cur-sys) " · " (if (= cur-mode :dark) "Dark" "Light"))]
          (when (= popover :theme)
            [:div {:class "ds-popover ds-pop-right"}
             [:div {:class "ds-section-h"} "Palette"]
             [:div {:class "ds-pop-grid"}
              (mapv (fn [[sk label]]
                      [:button {:key (name sk)
                                :class (if (= cur-sys sk) "ds-pop-chip is-cur" "ds-pop-chip")
                                :data-ev-click (str "sys:" (name sk))}
                       label])
                    SYSTEMS)]
             [:div {:class "ds-between ds-pop-row"}
              [:span {:class "ds-muted-sm"} "Appearance"]
              [:button {:class "ds-btn" :data-ev-click "toggle-mode"}
               (if (= cur-mode :dark) "Switch to Light" "Switch to Dark")]]])]

         [:div {:class "ds-pop-wrap"}
          [:button {:class (if (= popover :size) "ds-btn is-open" "ds-btn")
                    :data-ev-click "toggle-pop:size"}
           vp-label]
          (when (= popover :size)
            [:div {:class "ds-popover ds-pop-right"}
             [:button {:class (if (= viewport :desktop) "ds-pop-item is-cur" "ds-pop-item") :data-ev-click "vp:desktop"} "Desktop"]
             [:button {:class (if (= viewport :tablet) "ds-pop-item is-cur" "ds-pop-item") :data-ev-click "vp:tablet"} "Tablet"]
             [:button {:class (if (= viewport :mobile) "ds-pop-item is-cur" "ds-pop-item") :data-ev-click "vp:mobile"} "Mobile"]])]

         [:button {:class "ds-btn" :data-ev-click "reset-app-state"} "Reset"]]]

       ;; Contextual Strip (Strictly at most ONE strip, ONLY when active!)
       (cond
         side-s
         [:div {:class "ds-side-bar"}
          [:span {:class "ds-side-title"} (str "Previewing: " (:label side-s))]
          [:div {:class "ds-row"}
           [:button {:class "ds-btn ds-btn-primary" :data-ev-click "promote-side-session"} "Use this version"]
           [:button {:class "ds-btn" :data-ev-click "discard-side-session"} "Keep original"]]]

         bisect-frame
         [:div {:class "ds-replay-bar"}
          [:span (str "Replaying step " (:step bisect-frame) " of " (:total bisect-frame))]
          [:button {:class "ds-btn" :data-ev-click "scen-at:live"} "Back to live"]]

         sel
         (let [locked? (boolean (some (fn [lk] (= (:snippet lk) (:snippet sel)))
                                      (or (:locked-spans locals) [])))]
           [:div {:class "ds-sel-bar"}
            [:span {:class "ds-sel-label"} (str "Selected " (:tag sel) " (line " (:line sel) ")")]
            [:div {:class "ds-row"}
             [:button {:class (if locked? "ds-btn ds-btn-soft-accent" "ds-btn")
                       :data-ev-click "span-lock-toggle"}
              (if locked? "Unlock" "Lock")]
             [:button {:class "ds-btn" :data-ev-click "taste-save:prefer"} "More like this"]
             [:button {:class "ds-btn" :data-ev-click "taste-save:avoid"} "Avoid this"]
             [:button {:class "ds-btn" :data-ev-click "walk:2"} "Select parent"]
             [:button {:class "ds-btn" :data-ev-click "tab:code"} "Edit code"]
             [:button {:class "ds-btn" :data-ev-click "clear-selection"} "Done"]]]))

       [:div {:class "ds-stage-wrap"}
        [:div {:class (str "design-canvas ds-vp-" (name viewport) (if inspect? " is-inspecting" ""))}
         (if compiled
           (safe-render-app compiled display-st src-idx (when sel (:path sel)) inspect?)
           [:div {:class "app-card"}
            [:div {:class "app-card-title"} "Could not evaluate interface"]
            [:div {:class "app-mono" :style "color:#f87171"} (or (:error compiled-r) "Unknown error")]])]]]]]))

;; ── Event Dispatcher (Runs 100% inside enchant-browser.wasm) ────────────────

(defn- commit-generated-app [w prompt source source-kind model]
  (let [res (engine/compile-ui-source source nil)]
    (if (:error res)
      {:locals {:phase "error" :stream-text "" :eval-error (:error res) :code-draft source}}
      (let [comp (:ok res)
            ver  (try (ds/run-verification comp) (catch _ nil))
            msgs (vec (or (get-in w [:design/messages :val]) []))
            nid (+ 1 (count msgs))
            new-msgs (conj msgs
                           {:id nid :role :user :text prompt}
                           {:id (+ nid 1) :role :assistant :source source-kind
                            :text (str "Updated \"" (:title comp) "\" ("
                                       (engine/system-label (:system comp)) " · "
                                       (name (:mode comp)) ").")})
            meta-map {:title (:title comp)
                      :tagline (:tagline comp)
                      :system (:system comp)
                      :mode (:mode comp)
                      :accent-hue (:accent-hue comp)
                      :accent-css (get-in comp [:theme :accent-css])
                      :source-kind source-kind
                      :model model}]
        {:locals {:phase "idle"
                  :stream-text ""
                  :eval-error nil
                  :prompt-draft ""
                  :code-draft (:source comp)
                  :theme-override nil
                  :side-session nil
                  :open-popover nil
                  :verification ver
                  :scenario-at nil
                  :as-of nil}
         :datoms [[:add :design/code      :val (:source comp)]
                  [:add :design/prompt    :val prompt]
                  [:add :design/app-state :val (:init-state comp)]
                  [:add :design/meta      :val meta-map]
                  [:add :design/messages  :val new-msgs]
                  [:add :design/req       :val nil]]}))))

(defn- next-req-seq [w]
  (+ 1 (or (get-in w [:design/meta :val :req-seq]) 0)))

(defn- dispatch-prompt [w locals prompt-text]
  (let [p (ec.str/trim (str (or prompt-text "")))]
    (if (= "" p)
      {}
      (let [auth  (or (:auth locals) {:mode "offline" :connected? false})
            model (or (:model locals) DEFAULT-MODEL-ID)
            active (active-code-and-state w locals)
            cur-code (:code active)
            sel (:selection locals)
            effective-p (if sel (sm/build-scoped-prompt cur-code sel p) p)]
        (if (:connected? auth)
          (let [rid (str "req-" (next-req-seq w) "-" (next-id))
                req {:id rid
                     :prompt effective-p
                     :display-prompt p
                     :current-code (if sel "" cur-code)
                     :model model}]
            {:locals {:phase "busy"
                      :status-text (if sel
                                     (str "Updating " (:tag sel) "...")
                                     "Designing your interface...")
                      :stream-text ""
                      :eval-error nil
                      :prompt-draft ""
                      :open-popover nil
                      :as-of nil}
             :datoms [[:add :design/req :val req]]})
          (let [src (engine/synthesize-for-prompt p)]
            (commit-generated-app w p src "Design" "synthesizer")))))))

(defn- parse-agent-runs-payload [raw]
  (let [s (str (or raw ""))
        top (vec (ec.str/split s "\u001d"))
        hdr (if (> (count top) 0) (vec (ec.str/split (nth top 0) "\u001f")) [])
        active (try (int (read-string (or (get hdr 0) "0"))) (catch _ 0))
        roles  (let [rstr (or (get hdr 1) "")]
                 (if (= "" rstr) [] (vec (ec.str/split rstr ","))))
        body   (if (> (count top) 1) (nth top 1) "")
        rows   (if (= "" body) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split body "\u001e"))))]
    {:active active
     :roles roles
     :runs (mapv (fn [row]
                   (let [fs (vec (ec.str/split row "\u001f"))
                         at (fn [i] (if (< i (count fs)) (nth fs i) ""))
                         p-int (fn [i] (try (int (read-string (let [v (at i)] (if (= "" v) "0" v)))) (catch _ 0)))]
                     {:id (at 0)
                      :role (at 1)
                      :title (at 2)
                      :status (at 3)
                      :compiled-title (let [v (at 4)] (when (not= "" v) v))
                      :verdict (let [v (at 5)] (when (not= "" v) v))
                      :proven (p-int 6)
                      :refuted (p-int 7)
                      :steps (p-int 8)
                      :elapsed-ms (p-int 9)
                      :turn (max 1 (p-int 10))
                      :merged? (= "1" (at 11))
                      :harness-doc (let [v (at 12)] (when (not= "" v) v))
                      :error (let [v (at 13)] (when (not= "" v) v))
                      :target-tag (let [v (at 14)] (when (not= "" v) v))
                      :target-line (let [v (at 15)] (when (not= "" v) v))
                      :partial (at 16)}))
                 rows)}))

(defn handle-design-event [kind term raw-val st]
  (let [image  (:image st)
        latest (img/latest-tx image)
        w      (img/as-of image latest)
        locals (or (:locals st) {})
        active (active-code-and-state w locals)
        code   (:code active)
        app-st (:app-state active)
        side-s (:side-session locals)
        override (:theme-override locals)]
    (cond
      ;; ── Live interactive events from INSIDE the designed app ──
      (ec.str/starts-with? term "app:")
      (let [comp (:ok (get-compiled code override))]
        (if (nil? comp)
          {}
          (let [r (engine/dispatch-app-event comp app-st kind term raw-val)]
            (if (:error r)
              {:locals {:eval-error (:error r) :last-event (:event r)}}
              (let [rec-entry {:kind kind :term term :val raw-val}
                    next-rec (if (:recording? locals)
                               (conj (vec (or (:recorded-steps locals) [])) rec-entry)
                               (:recorded-steps locals))]
                (if side-s
                  (let [txr (img/transact-memory (:branch-image side-s)
                              [[:add :design/app-state :val (:ok r)]])]
                    {:locals {:eval-error nil
                              :last-event (:event r)
                              :recorded-steps next-rec
                              :scenario-at nil
                              :open-popover nil
                              :side-session (assoc side-s :branch-image (:image txr))}})
                  {:locals {:eval-error nil
                            :last-event (:event r)
                            :recorded-steps next-rec
                            :scenario-at nil
                            :open-popover nil
                            :as-of nil}
                   :datoms [[:add :design/app-state :val (:ok r)]]}))))))

      ;; ── Compact Popovers (Theme, Size, History) ──
      (ec.str/starts-with? term "toggle-pop:")
      (let [p (keyword (ec.str/subs term 11 (count term)))]
        {:locals {:open-popover (if (= (:open-popover locals) p) nil p)}})

      (= term "toggle-state-drawer")
      {:locals {:show-state? (not (:show-state? locals))}}

      ;; ── Visual Source-Mapped Element Selection & AST Walking ──
      (= term "toggle-inspect")
      (let [nxt (not (:inspect-mode? locals))]
        {:locals {:inspect-mode? nxt
                  :open-popover nil
                  :selection (if nxt (:selection locals) nil)}})

      (ec.str/starts-with? term "select-node:")
      (let [payload (ec.str/subs term 12 (count term))
            parts   (vec (ec.str/split payload "|"))
            path    (or (get parts 0) "0")
            nid     (try (int (read-string (or (get parts 1) "0"))) (catch _ 0))
            idx     (get-source-index code)
            sel     (sm/resolve-selection idx path nid)]
        {:locals {:selection sel
                  :splice-draft (:snippet sel)
                  :open-popover nil}})

      (ec.str/starts-with? term "walk:")
      (let [dir (try (int (read-string (ec.str/subs term 5 (count term)))) (catch _ 2))
            idx (get-source-index code)
            cur (:selection locals)]
        (if cur
          (let [nxt (sm/walk-selection idx cur dir)]
            {:locals {:selection nxt :splice-draft (:snippet nxt)}})
          {}))

      (= term "clear-selection")
      {:locals {:selection nil :splice-draft "" :inspect-mode? false}}

      (= term "set-splice-draft")
      {:locals {:splice-draft (str (or raw-val ""))}}

      (= term "apply-splice")
      (let [cur (:selection locals)
            rep (or (:splice-draft locals) "")]
        (if (nil? cur)
          {}
          (let [ed (sm/apply-span-edit code cur rep)
                res (engine/compile-ui-source (:source ed) override)]
            (if (:error res)
              {:locals {:eval-error (:error res)}}
              (let [comp (:ok res)
                    ver (try (ds/run-verification comp) (catch _ nil))]
                (if side-s
                  (let [txr (img/transact-memory (:branch-image side-s)
                              [[:add :design/code :val (:source comp)]
                               [:add :design/app-state :val (:init-state comp)]])]
                    {:locals {:eval-error nil
                              :code-draft (:source comp)
                              :selection (:selection ed)
                              :splice-draft (:snippet (:selection ed))
                              :last-inverse (:inverse ed)
                              :verification ver
                              :side-session (assoc side-s
                                              :branch-image (:image txr)
                                              :source (:source comp)
                                              :verdict (when ver (:verdict ver)))
                              :toast "Updated element."}})
                  {:locals {:eval-error nil
                            :code-draft (:source comp)
                            :selection (:selection ed)
                            :splice-draft (:snippet (:selection ed))
                            :last-inverse (:inverse ed)
                            :verification ver
                            :toast "Updated element."}
                   :datoms [[:add :design/code :val (:source comp)]
                            [:add :design/app-state :val (:init-state comp)]]}))))))

      (= term "undo-splice")
      (if-let [inv (:last-inverse locals)]
        (let [prev-src (dev.source.change/apply-change code inv)
              res (engine/compile-ui-source prev-src override)]
          (if (:error res)
            {:locals {:eval-error (:error res)}}
            (let [comp (:ok res)]
              {:locals {:eval-error nil :code-draft (:source comp) :last-inverse nil :toast "Reverted edit."}
               :datoms [[:add :design/code :val (:source comp)]
                        [:add :design/app-state :val (:init-state comp)]]})))
        {})

      ;; ── Speculative Branching (ec.data.history/branch-from) ──
      (= term "fork-selection-side")
      (let [sel (:selection locals)
            lbl (if sel (str (:tag sel) " (line " (:line sel) ")") "Draft")
            ss  (make-side-session image latest lbl :element code sel nil nil)]
        {:locals {:side-session ss
                  :code-draft (:source ss)
                  :toast (str "Opened draft branch for " lbl ".")}})

      (= term "promote-side-session")
      (if-let [ss (:side-session locals)]
        (let [r (commit-generated-app w (str "Use " (:label ss)) (:source ss) "Design" (or (:model locals) DEFAULT-MODEL-ID))]
          (assoc-in r [:locals :toast] (str "Switched to " (:label ss) ".")))
        {})

      (= term "discard-side-session")
      {:locals {:side-session nil
                :code-draft (or (get-in w [:design/code :val]) "")
                :scenario-at nil
                :toast "Kept original version."}}

      ;; ── Check Mode (`scenario` Verification & Bisect Replay) ──
      (= term "scen-run-auto")
      (if-let [comp (:ok (get-compiled code override))]
        (let [ver (ds/run-verification comp)]
          {:locals {:verification ver
                    :scenario-at nil
                    :left-tab :scenarios
                    :toast (if (:ok ver)
                             (str "All " (:proven-count ver) " checks passed.")
                             "Found an issue — click Fix this issue.")}})
        {:locals {:eval-error "Fix the code error before running checks."}})

      (= term "scen-toggle-rec")
      (let [on? (not (:recording? locals))]
        {:locals {:recording? on?
                  :inspect-mode? (if on? false (:inspect-mode? locals))
                  :toast (if on?
                           "Recording clicks on the preview..."
                           (str "Recorded " (count (or (:recorded-steps locals) [])) " clicks."))}})

      (= term "scen-clear-rec")
      {:locals {:recorded-steps [] :scenario-asserts [] :assert-draft "" :scenario-at nil}}

      (= term "set-assert-draft")
      {:locals {:assert-draft (str (or raw-val ""))}}

      (= term "scen-add-assert")
      (let [txt (ec.str/trim (str (or (:assert-draft locals) "")))]
        (if (= "" txt)
          {}
          {:locals {:scenario-asserts (conj (vec (or (:scenario-asserts locals) [])) {:text txt :msg (str "Shows \"" txt "\"")})
                    :assert-draft ""}}))

      (= term "scen-run-recorded")
      (if-let [comp (:ok (get-compiled code override))]
        (let [scen (ds/recorded->scenario (:title comp) (:recorded-steps locals) (:scenario-asserts locals))
              ver  (ds/run-verification comp scen)]
          {:locals {:verification ver
                    :scenario-at nil
                    :recording? false
                    :toast (if (:ok ver) "Recorded flow passed." "Recorded flow found an issue.")}})
        {})

      (ec.str/starts-with? term "scen-at:")
      (let [arg (ec.str/subs term 8 (count term))
            ver (:verification locals)
            n   (or (:step-count ver) 0)
            cur (or (:scenario-at locals) 1)]
        (cond
          (= arg "live") {:locals {:scenario-at nil}}
          (= n 0)        {}
          (= arg "prev") {:locals {:scenario-at (max 1 (- cur 1))}}
          (= arg "next") {:locals {:scenario-at (min n (+ cur 1))}}
          :else          (let [k (try (int (read-string arg)) (catch _ 1))]
                           {:locals {:scenario-at (max 1 (min n k))}})))

      (= term "scen-export-cert")
      (if-let [ver (:verification locals)]
        (let [html (ds/render-certificate ver)]
          {:locals {:toast "Saved check report (.html)."
                    :export-cmd {:id (next-id)
                                 :op "download-html"
                                 :title (str (or (:name ver) "check") "-report")
                                 :code html}}})
        {})

      (= term "scen-fix-refuted")
      (let [comp (:ok (get-compiled code override))
            ver  (:verification locals)]
        (if (and comp ver)
          (dispatch-prompt w (assoc locals :selection nil :left-tab :prompt) (ds/refutation-repair-prompt comp ver))
          {}))

      ;; ── Org-Schema 4-Loop Design Engine & Pinned Human Contracts ──
      (= term "set-loop-note")
      {:locals {:loop-note (str (or raw-val ""))}}

      (= term "set-loop-override")
      {:locals {:loop-override (str (or raw-val ""))}}

      (ec.str/starts-with? term "dial-set:")
      (let [parts (vec (ec.str/split (ec.str/subs term 9 (count term)) ":"))
            dk    (keyword (or (get parts 0) "density"))
            dv    (try (double (read-string (or (get parts 1) "0.5"))) (catch _ 0.5))]
        {:locals {:loop-dials (assoc (merge {:density 0.45 :emphasis 0.55} (or (:loop-dials locals) {})) dk dv)}})

      (= term "span-lock-toggle")
      (if-let [sel (:selection locals)]
        (let [cur (vec (or (:locked-spans locals) []))
              snip (or (:snippet sel) "")
              exists? (boolean (some (fn [lk] (= (:snippet lk) snip)) cur))]
          (if exists?
            {:locals {:locked-spans (filterv (fn [lk] (not= (:snippet lk) snip)) cur)
                      :toast (str "Unlocked <" (:tag sel) ">.")}}
            (let [entry {:id (str "lock-" (next-id))
                         :tag (or (:tag sel) "element")
                         :line (or (:line sel) 1)
                         :snippet snip}]
              {:locals {:locked-spans (conj cur entry)
                        :craft-cmd {:id (next-id) :kind "span.locked"
                                    :tag (:tag entry) :line (:line entry) :snippet snip}
                        :toast (str "Locked <" (:tag entry) "> — protected from loop edits.")}})))
        {})

      (ec.str/starts-with? term "lock-remove:")
      (let [lid (ec.str/subs term 12 (count term))]
        {:locals {:locked-spans (filterv (fn [lk] (not= (:id lk) lid)) (vec (or (:locked-spans locals) [])))
                  :toast "Unlocked element."}})

      (ec.str/starts-with? term "taste-save:")
      (let [kind (ec.str/subs term 11 (count term))
            sel  (:selection locals)
            tag  (or (:tag sel) "screen")
            rule (if (= kind "avoid")
                   (str "Avoid style like <" tag "> (line " (or (:line sel) 1) ")")
                   (str "Keep crisp rhythm of <" tag "> (line " (or (:line sel) 1) ")"))
            entry {:id (str "taste-" (next-id))
                   :kind (if (= kind "avoid") "avoid" "prefer")
                   :rule rule
                   :tag tag}]
        {:locals {:taste-rules (conj (vec (or (:taste-rules locals) [])) entry)
                  :craft-cmd {:id (next-id) :kind "taste.saved"
                              :taste-kind (:kind entry) :rule rule :tag tag}
                  :toast (if (= kind "avoid") "Saved avoid style rule." "Saved preferred style rule.")}})

      (ec.str/starts-with? term "taste-remove:")
      (let [tid (ec.str/subs term 13 (count term))]
        {:locals {:taste-rules (filterv (fn [tr] (not= (:id tr) tid)) (vec (or (:taste-rules locals) [])))
                  :toast "Removed style rule."}})

      (ec.str/starts-with? term "check-waive:")
      (let [cid (ec.str/subs term 12 (count term))
            cur (vec (or (:waived-checks locals) []))]
        {:locals {:waived-checks (if (some (fn [x] (= x cid)) cur) cur (conj cur cid))
                  :craft-cmd {:id (next-id) :kind "waiver.added" :check-id cid :label cid}
                  :toast "Waived check for intentional craft."}})

      (= term "contract-pin")
      (let [rec (vec (or (:recorded-steps locals) []))
            ass (vec (or (:scenario-asserts locals) []))
            cur (vec (or (:pinned-contracts locals) []))]
        (if (empty? rec)
          {:locals {:toast "Record at least one click first."}}
          (let [cid (str "flow-" (+ 1 (count cur)) "-" (next-id))
                entry {:id cid
                       :name (str "Pinned flow " (+ 1 (count cur)))
                       :steps rec
                       :asserts ass}]
            {:locals {:pinned-contracts (conj cur entry)
                      :recording? false
                      :toast (str "Pinned \"" (:name entry) "\" — protected on every loop.")}})))

      (ec.str/starts-with? term "contract-remove:")
      (let [cid (ec.str/subs term 16 (count term))]
        {:locals {:pinned-contracts (filterv (fn [c] (not= (:id c) cid))
                                             (vec (or (:pinned-contracts locals) [])))
                  :toast "Removed pinned flow."}})

      (= term "loops-templates-loaded")
      (let [rows (let [s (str (or raw-val ""))]
                   (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
            tpls (mapv (fn [r]
                         (let [fs (vec (ec.str/split r "\u001f"))
                               at (fn [i d] (if (< i (count fs)) (let [x (nth fs i)] (if (= "" x) d x)) d))]
                           {:id (at 0 "inner-repair")
                            :label (at 1 "Loop")
                            :summary (at 2 "")
                            :needs-note? (= "1" (at 3 "0"))
                            :allow-browser? (= "1" (at 4 "0"))}))
                       rows)]
        (if (> (count tpls) 0)
          {:locals {:loop-templates tpls}}
          {}))

      (ec.str/starts-with? term "loop-run:")
      (let [lid (ec.str/subs term 9 (count term))
            tpls (let [lt (:loop-templates locals)]
                   (if (and (vector? lt) (> (count lt) 0)) lt DEFAULT-LOOP-TEMPLATES))
            tpl  (some (fn [t] (when (= (:id t) lid) t)) tpls)
            lbl  (or (:label tpl) "Design loop")
            sel (:selection locals)
            t-map (when sel
                    {:path (:path sel) :node_id (:node-id sel)
                     :span_start (first (:span sel)) :span_end (second (:span sel))
                     :line (:line sel) :col (:col sel) :tag (:tag sel) :snippet (:snippet sel)})
            contracts (vec (or (:pinned-contracts locals) []))
            dials     (merge {:density 0.45 :emphasis 0.55} (or (:loop-dials locals) {}))
            taste     (vec (or (:taste-rules locals) []))
            locks     (vec (or (:locked-spans locals) []))
            waivers   (vec (or (:waived-checks locals) []))]
        {:locals {:left-tab :scenarios
                  :loop-busy? true
                  :loop-busy-label lbl
                  :loop-error nil
                  :loop-override ""
                  :loop-cmd {:id (next-id)
                             :op "run"
                             :loop-id lid
                             :code code
                             :prompt (or (get-in w [:design/prompt :val]) "")
                             :note (or (:loop-note locals) "")
                             :step-n (:scenario-at locals)
                             :target t-map
                             :contracts contracts
                             :dials dials
                             :taste-rules taste
                             :locked-spans locks
                             :waivers waivers
                             :allow-browser (boolean (or (:allow-browser? tpl) (= lid "pixel-geometry")))
                             :model (or (:model locals) DEFAULT-MODEL-ID)}}})

      (= term "loop-result")
      (let [raw  (str (or raw-val ""))
            secs (vec (ec.str/split raw "\u001d"))
            hdr  (if (> (count secs) 0) (vec (ec.str/split (nth secs 0) "\u001f")) [])
            at   (fn [v i d] (if (< i (count v)) (let [x (nth v i)] (if (= "" x) d x)) d))
            pint (fn [v i d] (try (int (read-string (at v i (str d)))) (catch _ d)))]
        (if (< (count hdr) 7)
          {:locals {:loop-busy? false :loop-error "Loop did not finish."}}
          (let [vp-rows   (let [s (if (> (count secs) 1) (nth secs 1) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                cand-rows (let [s (if (> (count secs) 2) (nth secs 2) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                turn-rows (let [s (if (> (count secs) 3) (nth secs 3) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                chk-rows  (let [s (if (> (count secs) 4) (nth secs 4) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                src-str   (if (> (count secs) 5) (nth secs 5) code)
                cert-str  (if (> (count secs) 6) (nth secs 6) "")
                find-rows (let [s (if (> (count secs) 7) (nth secs 7) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                trd-rows  (let [s (if (> (count secs) 8) (nth secs 8) "")]
                            (if (= "" s) [] (filterv (fn [x] (not= "" x)) (vec (ec.str/split s "\u001e")))))
                res {:id (at hdr 0 "loop")
                     :loop-id (at hdr 1 "inner-repair")
                     :loop-label (at hdr 2 "Loop")
                     :title (at hdr 3 "Interface")
                     :org-state (at hdr 4 "AWAITING_HUMAN")
                     :before-score (pint hdr 5 0)
                     :after-score (pint hdr 6 0)
                     :delta (pint hdr 7 0)
                     :after-axes {:functional (pint hdr 8 0)
                                  :clarity    (pint hdr 9 0)
                                  :ergonomics (pint hdr 10 0)
                                  :efficiency (pint hdr 11 0)}
                     :contracts-kept (pint hdr 12 0)
                     :contracts-total (pint hdr 13 0)
                     :ratchet-floor (pint hdr 14 85)
                     :ratchet-ok? (not= "0" (at hdr 15 "1"))
                     :champion-role (let [c (at hdr 16 "")] (when (not= "" c) c))
                     :spans-touched (pint hdr 17 0)
                     :locked-violations (pint hdr 18 0)
                     :oscillation-halted? (= "1" (at hdr 19 "0"))
                     :elapsed-ms (pint hdr 20 0)
                     :viewports (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                                {:viewport (at fs 0 "") :size (at fs 1 "") :score (pint fs 2 0)}))
                                      vp-rows)
                     :candidates (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                                 {:id (at fs 0 "") :role (at fs 1 "") :overall (pint fs 2 0)}))
                                       cand-rows)
                     :turns (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                            {:turn (pint fs 0 0) :phase (at fs 1 "") :score (pint fs 2 0) :summary (at fs 3 "")}))
                                  turn-rows)
                     :check-results (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                                    {:id (at fs 0 "chk") :label (at fs 1 "")
                                                     :ok? (= "1" (at fs 2 "1"))
                                                     :waived? (= "1" (at fs 3 "0"))}))
                                          chk-rows)
                     :critique-findings (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                                        {:lens (at fs 0 "Review") :severity (at fs 1 "info") :issue (at fs 2 "")}))
                                              find-rows)
                     :tradeoffs (mapv (fn [r] (let [fs (vec (ec.str/split r "\u001f"))]
                                                {:axis (at fs 0 "") :option-a (at fs 1 "") :option-b (at fs 2 "")}))
                                      trd-rows)
                     :source (if (= "" src-str) code src-str)
                     :certificate-html cert-str}]
            {:locals {:loop-busy? false
                      :loop-error nil
                      :loop-result res
                      :side-session nil
                      :toast (str (:loop-label res) " finished: " (:before-score res) " -> " (:after-score res) " (review before applying).")}})))

      (= term "loop-error")
      {:locals {:loop-busy? false :loop-error (str (or raw-val "Loop failed."))}}

      (= term "loop-preview")
      (if-let [lr (:loop-result locals)]
        (let [ss (make-side-session image latest (str (:loop-label lr) " (" (:after-score lr) "/100)")
                                    :loop (:source lr) nil (:id lr) :proven)
              comp (:ok (engine/compile-ui-source (:source ss) nil))
              ver  (when comp (try (ds/run-verification comp) (catch _ nil)))]
          {:locals {:side-session ss
                    :code-draft (:source ss)
                    :verification ver
                    :scenario-at nil
                    :toast "Previewing loop result — approve when happy."}})
        {})

      (= term "loop-approve")
      (if-let [lr (:loop-result locals)]
        (let [rat? (not= false (:ratchet-ok? lr))
              ov   (ec.str/trim (str (or (:loop-override locals) "")))]
          (if (and (not rat?) (= "" ov))
            {:locals {:loop-error "Score is below target — add a brief reason to keep anyway."}}
            (let [r (commit-generated-app w (str "Apply " (:loop-label lr)) (:source lr)
                                          (:loop-label lr) (or (:model locals) DEFAULT-MODEL-ID))]
              (-> r
                  (assoc-in [:locals :loop-result] nil)
                  (assoc-in [:locals :loop-note] "")
                  (assoc-in [:locals :loop-override] "")
                  (assoc-in [:locals :loop-cmd] {:id (next-id) :op "approve" :loop-id (:id lr) :override-reason ov})
                  (assoc-in [:locals :toast] (str "Approved " (:loop-label lr) " (" (:after-score lr) "/100)."))))))
        {})

      (= term "loop-export-report")
      (if-let [lr (:loop-result locals)]
        {:locals {:toast "Saved loop report (.html)."
                  :export-cmd {:id (next-id)
                               :op "download-html"
                               :title (str (or (:title lr) "design") "-" (or (:loop-id lr) "loop") "-report")
                               :code (or (:certificate-html lr) "")}}}
        {})

      (= term "loop-dismiss")
      {:locals {:loop-result nil :loop-error nil :loop-busy? false :loop-override "" :side-session nil}}

      ;; ── Parallel Style Exploration (Supervised Concurrent Workers) ──
      (ec.str/starts-with? term "swarm:")
      (let [preset (ec.str/subs term 6 (count term))
            p-txt  (let [d (ec.str/trim (str (or (:prompt-draft locals) "")))]
                     (if (= "" d)
                       (or (get-in w [:design/prompt :val]) "Create a clean interactive app")
                       d))
            sel    (:selection locals)
            t-map  (when sel
                     {:path (:path sel) :node_id (:node-id sel)
                      :span_start (first (:span sel)) :span_end (second (:span sel))
                      :line (:line sel) :col (:col sel) :tag (:tag sel) :snippet (:snippet sel)})]
        {:locals {:left-tab :prompt
                  :prompt-draft ""
                  :open-popover nil
                  :agents-active (if (= preset "element") 2 3)
                  :agent-cmd {:id (next-id)
                              :op "spawn"
                              :preset preset
                              :prompt p-txt
                              :current-code code
                              :model (or (:model locals) DEFAULT-MODEL-ID)
                              :base-rev latest
                              :target t-map}}})

      (ec.str/starts-with? term "set-steer:")
      (let [rid (ec.str/subs term 10 (count term))]
        {:locals {:steer-drafts (assoc (or (:steer-drafts locals) {}) rid (str (or raw-val "")))}})

      (ec.str/starts-with? term "agent-steer:")
      (let [rid  (ec.str/subs term 12 (count term))
            note (ec.str/trim (str (or (get-in locals [:steer-drafts rid]) "")))]
        (if (= "" note)
          {}
          {:locals {:steer-drafts (assoc (or (:steer-drafts locals) {}) rid "")
                    :agents-active (max 1 (or (:agents-active locals) 0))
                    :agent-cmd {:id (next-id) :op "steer" :run-id rid :note note}}}))

      (ec.str/starts-with? term "agent-cancel:")
      (let [rid (ec.str/subs term 13 (count term))]
        {:locals {:agent-cmd {:id (next-id) :op "cancel" :run-id rid}}})

      (ec.str/starts-with? term "agent-preview:")
      (let [rid (ec.str/subs term 14 (count term))]
        {:locals {:agent-cmd {:id (next-id) :op "preview" :run-id rid}}})

      (ec.str/starts-with? term "agent-merge:")
      (let [rid (ec.str/subs term 12 (count term))]
        {:locals {:agent-cmd {:id (next-id) :op "merge" :run-id rid :current-rev latest}}})

      (= term "agents-clear")
      {:locals {:agent-runs [] :agents-active 0 :agent-cmd {:id (next-id) :op "clear"}}}

      (= term "agents-sync")
      (let [parsed (parse-agent-runs-payload raw-val)]
        {:locals {:agent-runs (:runs parsed)
                  :agents-active (:active parsed)}})

      (= term "agent-preview-ready")
      (let [parts (vec (ec.str/split (str (or raw-val "")) "\u001f"))
            rid   (or (get parts 0) "option")
            role  (human-role-name (or (get parts 1) "Option"))
            verd  (let [v (get parts 2)] (when (and (string? v) (not= "" v)) (keyword v)))
            src   (if (> (count parts) 3) (ec.str/join "\u001f" (subvec parts 3 (count parts))) "")
            ss    (make-side-session image latest role :agent src nil rid verd)
            comp  (:ok (engine/compile-ui-source (:source ss) nil))
            ver   (when comp (try (ds/run-verification comp) (catch _ nil)))]
        {:locals {:side-session ss
                  :code-draft (:source ss)
                  :verification ver
                  :scenario-at nil}})

      (= term "agent-merge-ready")
      (let [parts (vec (ec.str/split (str (or raw-val "")) "\u001f"))
            role  (human-role-name (or (get parts 0) "Option"))
            src   (if (> (count parts) 1) (ec.str/join "\u001f" (subvec parts 1 (count parts))) "")
            r     (commit-generated-app w (str "Use " role) src role (or (:model locals) DEFAULT-MODEL-ID))]
        (assoc-in r [:locals :toast] (str "Switched to " role ".")))

      ;; ── Prompt & Example Actions ──
      (= term "set-prompt")
      {:locals {:prompt-draft (str (or raw-val ""))}}

      (= term "generate")
      (dispatch-prompt w locals (:prompt-draft locals))

      (ec.str/starts-with? term "starter:")
      (let [label (ec.str/subs term 8 (count term))
            hit   (or (some (fn [[l p]] (when (= l label) p)) EXAMPLES)
                      (some (fn [[l p]] (when (= l label) p)) engine/STARTER-PROMPTS))]
        (if hit (dispatch-prompt w (assoc locals :selection nil) hit) {}))

      ;; ── Code Editor Live Eval ──
      (= term "set-code-draft")
      {:locals {:code-draft (str (or raw-val ""))}}

      (= term "apply-code")
      (let [draft (or (:code-draft locals) code)
            res   (engine/compile-ui-source draft override)]
        (if (:error res)
          {:locals {:eval-error (:error res)}}
          (let [comp (:ok res)
                ver  (try (ds/run-verification comp) (catch _ nil))
                prev-meta (or (get-in w [:design/meta :val]) {})]
            (if side-s
              (let [txr (img/transact-memory (:branch-image side-s)
                          [[:add :design/code :val (:source comp)]
                           [:add :design/app-state :val (:init-state comp)]])]
                {:locals {:eval-error nil :code-draft (:source comp) :verification ver
                          :side-session (assoc side-s :branch-image (:image txr) :source (:source comp))}})
              {:locals {:eval-error nil :code-draft (:source comp) :verification ver :as-of nil}
               :datoms [[:add :design/code      :val (:source comp)]
                        [:add :design/app-state :val (:init-state comp)]
                        [:add :design/meta      :val (assoc prev-meta
                                                       :title (:title comp)
                                                       :system (:system comp)
                                                       :mode (:mode comp)
                                                       :accent-hue (:accent-hue comp)
                                                       :accent-css (get-in comp [:theme :accent-css])
                                                       :source-kind "Edited")]]}))))

      (= term "reset-app-state")
      (if-let [comp (:ok (get-compiled code override))]
        (if side-s
          (let [txr (img/transact-memory (:branch-image side-s)
                      [[:add :design/app-state :val (:init-state comp)]])]
            {:locals {:last-event :reset :scenario-at nil :open-popover nil
                      :side-session (assoc side-s :branch-image (:image txr))}})
          {:locals {:as-of nil :last-event :reset :scenario-at nil :open-popover nil}
           :datoms [[:add :design/app-state :val (:init-state comp)]]})
        {})

      ;; ── Theme / Appearance / Viewport ──
      (ec.str/starts-with? term "sys:")
      (let [sk (keyword (ec.str/subs term 4 (count term)))
            cur (or override {})]
        {:locals {:theme-override (assoc cur :system sk)}})

      (= term "toggle-mode")
      (let [comp (:ok (get-compiled code override))
            cur-mode (or (:mode override) (:mode comp) :dark)
            nxt (if (= cur-mode :dark) :light :dark)]
        {:locals {:theme-override (assoc (or override {}) :mode nxt)}})

      (ec.str/starts-with? term "vp:")
      {:locals {:viewport (keyword (ec.str/subs term 3 (count term)))
                :open-popover nil}}

      (ec.str/starts-with? term "tab:")
      (let [t (keyword (ec.str/subs term 4 (count term)))]
        (cond
          (= t :code)      {:locals {:left-tab t :code-draft code :open-popover nil}}
          (= t :scenarios) (if (nil? (:verification locals))
                             (let [comp (:ok (get-compiled code override))
                                   ver  (when comp (try (ds/run-verification comp) (catch _ nil)))]
                               {:locals {:left-tab t :verification ver :open-popover nil}})
                             {:locals {:left-tab t :open-popover nil}})
          :else            {:locals {:left-tab :prompt :open-popover nil}}))

      (= term "set-model")
      (let [m (str (or raw-val DEFAULT-MODEL-ID))]
        {:locals {:model m
                  :models-cmd {:id (next-id) :op "save-model" :model m}}})

      (= term "refresh-models")
      {:locals {:models-cmd {:id (next-id) :op "refresh"}}}

      (= term "models-loaded")
      (let [parts (vec (ec.str/split (str (or raw-val "")) "\u001f"))
            raw-selected (when (> (count parts) 0) (nth parts 0))
            entries (if (> (count parts) 1) (filterv (fn [x] (not= "" x)) (subvec parts 1)) [])
            pairs (mapv (fn [entry]
                          (let [kv (vec (ec.str/split entry "\u001e"))
                                id (first kv)
                                lbl (if (> (count kv) 1) (second kv) id)]
                            [id lbl]))
                        entries)
            ids (mapv first pairs)
            cur-m (or (when (and (string? raw-selected) (not= "" raw-selected)) raw-selected)
                      (:model locals))
            chosen (cond
                     (and cur-m (some (fn [id] (= id cur-m)) ids)) cur-m
                     (> (count ids) 0) (first ids)
                     :else (or cur-m DEFAULT-MODEL-ID))]
        (if (> (count pairs) 0)
          {:locals {:live-models pairs :model chosen}}
          {}))

      ;; ── Version History Scrubbing ──
      (ec.str/starts-with? term "scrub:")
      (let [arg (ec.str/subs term 6 (count term))]
        (if (= arg "live")
          {:locals {:as-of nil :open-popover nil}}
          (let [tx (try (int (read-string arg)) (catch _ nil))]
            {:locals {:as-of tx :side-session nil :open-popover nil}})))

      ;; ── Seamless Sign in with ChatGPT ──
      (= term "quick-sign-in")
      {:locals {:auth-open? true :auth-error nil :awaiting-callback? false :open-popover nil}}

      (= term "open-auth")
      {:locals {:auth-open? true :auth-error nil :open-popover nil}}

      (= term "close-auth")
      {:locals {:auth-open? false :auth-error nil :show-api-key? false :awaiting-callback? false :callback-draft ""}}

      (= term "cancel-awaiting")
      {:locals {:awaiting-callback? false :auth-error nil :callback-draft ""}}

      (= term "toggle-api-key")
      {:locals {:show-api-key? (not (:show-api-key? locals))}}

      (= term "dismiss-toast")
      {:locals {:toast nil}}

      (= term "set-manual-token")
      {:locals {:manual-token (str (or raw-val ""))}}

      (= term "set-callback-url")
      (let [v (ec.str/trim (str (or raw-val "")))]
        (if (and (ec.str/contains? v "code=") (ec.str/contains? v "state="))
          {:locals {:callback-draft v
                    :auth-error nil
                    :auth-cmd {:id (next-id) :op "oauth-complete" :callback-url v}}}
          {:locals {:callback-draft v}}))

      (= term "submit-callback-url")
      {:locals {:auth-error nil
                :auth-cmd {:id (next-id)
                           :op "oauth-complete"
                           :callback-url (or (:callback-draft locals) "")}}}

      (= term "start-chatgpt-oauth")
      {:locals {:auth-error nil
                :auth-cmd {:id (next-id) :op "oauth-start"}}}

      (= term "oauth-awaiting")
      {:locals {:auth-open? true :awaiting-callback? true :auth-error nil :callback-draft ""}}

      (= term "save-manual-token")
      {:locals {:auth-error nil
                :auth-open? false
                :show-api-key? false
                :toast "Connected to ChatGPT."
                :auth-cmd {:id (next-id)
                           :op "set-token"
                           :token (or (:manual-token locals) "")}}}

      (= term "disconnect-auth")
      {:locals {:auth-error nil
                :auth-open? false
                :awaiting-callback? false
                :toast "Signed out."
                :auth-cmd {:id (next-id)
                           :op "disconnect"}}}

      ;; ── Export / Copy ──
      (= term "copy-code")
      {:locals {:toast "Copied code to clipboard."
                :export-cmd {:id (next-id)
                             :op "copy"
                             :code (or (:code-draft locals) code)}}}

      (= term "download-code")
      (let [comp (:ok (get-compiled code override))
            nm   (if comp (:title comp) "enchant_app")]
        {:locals {:export-cmd {:id (next-id)
                               :op "download"
                               :title nm
                               :code (or (:code-draft locals) code)}}})

      ;; ── Bridge Callbacks ──
      (= term "auth-state")
      (let [parts (vec (ec.str/split (str (or raw-val "")) "\u001f"))
            at (fn [i] (let [v (when (< i (count parts)) (nth parts i))] (when (and (string? v) (not= "" v)) v)))
            conn? (= "1" (at 1))]
        {:locals {:auth {:mode (or (at 0) "offline")
                         :connected? conn?
                         :server-available? (= "1" (at 2))
                         :label (at 3)
                         :client-id (at 4)}
                  :auth-open? (if conn? false (:auth-open? locals))
                  :awaiting-callback? (if conn? false (:awaiting-callback? locals))
                  :auth-error (at 5)
                  :toast (or (at 6) (:toast locals))}})

      (= term "llm-delta")
      {:locals {:phase "busy" :stream-text (str (or raw-val ""))}}

      (= term "llm-done")
      (let [parts (vec (ec.str/split (str (or raw-val "")) "\u001f"))
            at (fn [i] (when (< i (count parts)) (nth parts i)))
            p (or (at 0) "Updated interface")
            mdl (or (at 1) (:model locals) DEFAULT-MODEL-ID)
            via (or (at 2) "ChatGPT")
            src (if (> (count parts) 3) (ec.str/join "\u001f" (subvec parts 3 (count parts))) "")]
        (if side-s
          (let [comp-r (engine/compile-ui-source src nil)]
            (if (:error comp-r)
              {:locals {:phase "error" :stream-text "" :eval-error (:error comp-r)}}
              (let [comp (:ok comp-r)
                    ver  (try (ds/run-verification comp) (catch _ nil))
                    txr  (img/transact-memory (:branch-image side-s)
                           [[:add :design/code :val (:source comp)]
                            [:add :design/app-state :val (:init-state comp)]])]
                {:locals {:phase "idle" :stream-text "" :eval-error nil :prompt-draft ""
                          :code-draft (:source comp) :verification ver
                          :side-session (assoc side-s :branch-image (:image txr) :source (:source comp)
                                               :verdict (when ver (:verdict ver)))}
                 :datoms [[:add :design/req :val nil]]})))
          (commit-generated-app w p src via mdl)))

      (= term "llm-error")
      {:locals {:phase "error" :stream-text "" :eval-error (str (or raw-val "Request failed"))}
       :datoms [[:add :design/req :val nil]]}

      :else {})))

(defn boot-app!
  "Boot Enchant Design inside `enchant-browser.wasm`."
  ([]
   (let [init-prompt (second (first engine/STARTER-PROMPTS))
         init-src    (engine/synthesize-for-prompt init-prompt)
         init-comp   (:ok (engine/compile-ui-source init-src nil))]
     (boot-app! init-prompt init-src init-comp)))
  ([init-prompt init-src init-comp]
   (br/boot!
     {:mode        :local
      :storage-key STORAGE-KEY
      :seed-datoms [[:add :design/code      :val (:source init-comp)]
                    [:add :design/prompt    :val init-prompt]
                    [:add :design/app-state :val (:init-state init-comp)]
                    [:add :design/meta      :val {:title (:title init-comp)
                                                  :tagline (:tagline init-comp)
                                                  :system (:system init-comp)
                                                  :mode (:mode init-comp)
                                                  :accent-hue (:accent-hue init-comp)
                                                  :accent-css (get-in init-comp [:theme :accent-css])
                                                  :source-kind "Starter"
                                                  :model DEFAULT-MODEL-ID}]
                    [:add :design/messages  :val [{:id 1 :role :assistant :source "Enchant Design"
                                                   :text "Describe what you want to build below, or pick any element on the preview to change it."}]]
                    [:add :design/req       :val nil]]
      :view        render-design
      :on-event    handle-design-event})))
