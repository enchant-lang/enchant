(ns ^:native gaming.ux
  "Page, Whole-Journey, and Whole-App UX + `logic` Verification Suite for
   `packages/gaming` & `apps/noctiluca` powered by `scenario` and `scenario.ux`.

   Scores all 5 playable Enchant games (*Sunforge Valley*, *Echoes of Sunspire*,
   *Leyforge*, *Noctiluca*, *Vesper*) plus the unified Gaming Hub across:
     1. Page UX (`scenario.ux/score-page` + WCAG Loom theme contrast audit)
     2. Whole-Journey UX (`scenario/run-world` + `scenario.ux/score-journey` +
        `logic` step reachability over LIVE game engine transitions!)
     3. Whole-App UX (`scenario.ux/score-app` + `scenario.ux/prove-app-navigation`
        for cross-game reachability, dead-end freedom, and label/action consistency)"
  (:require [gaming.dsl :as dsl]
            [gaming.engine :as geng]
            [gaming.gpu :as gpu]
            [gaming.hd2d.engine :as hd2d]
            [gaming.ledger :as ledger]
            [gaming.levels.sunspire :as sunspire]
            [gaming.leyforge.sim :as lsim]
            [scenario :as s]
            [scenario.ux :as ux]
            [ui.catalog.audit :as audit]
            [ui.style.color :as color]))

(def ^:private gaming-global-semantics
  {"hasNavAriaLabel" true
   "hasActiveAriaCurrent" true
   "hasToastLiveRegion" true
   "hasAlertBanner" true
   "hasSwitchRole" true
   "hasClosedSheetsHidden" true
   "hasForLabels" true
   "usesArticleElements" true})

;; ── Semantic Player-Facing Hiccup Surfaces (Plain Human Copy, Zero Jargon) ──

(defn- studio-nav [active-page]
  [:nav {:aria-label "Games navigation"}
   [:button {:data-ev-click "nav:hub"       :aria-current (when (= active-page :hub) "page")} "Games Hub"]
   [:button {:data-ev-click "nav:sunforge"  :aria-current (when (= active-page :sunforge) "page")} "Sunforge Valley"]
   [:button {:data-ev-click "nav:sunspire"  :aria-current (when (= active-page :sunspire) "page")} "Echoes of Sunspire"]
   [:button {:data-ev-click "nav:leyforge"  :aria-current (when (= active-page :leyforge) "page")} "Leyforge"]
   [:button {:data-ev-click "nav:noctiluca" :aria-current (when (= active-page :noctiluca) "page")} "Noctiluca"]
   [:button {:data-ev-click "nav:vesper"    :aria-current (when (= active-page :vesper) "page")} "Vesper"]])

(defn game-page-hiccup
  "Build a clean, accessible semantic player HUD view for any game page."
  [page-id & [{:keys [status-text primary-label primary-ev secondary-label secondary-ev]}]]
  (case page-id
    :hub
    [:main {:class "game-shell"}
     [:header
      [:h1 "Enchant Games Studio"]
      (studio-nav :hub)]
     [:section {:class "card"}
      [:h2 "Choose a World"]
      [:article {:class "card"}
       [:p (or status-text "Five playable worlds running natively with live time-travel and instant forecasts.")]
       [:button {:data-ev-click "hub:quick-play"} "Start Quick Play"]]]]

    :sunforge
    [:main {:class "game-shell"}
     [:header
      [:h1 "Sunforge Valley"]
      (studio-nav :sunforge)]
     [:section {:class "card"}
      [:h2 "Stage 1 · Ignite the Forge"]
      [:article {:class "card"}
       [:p (or status-text "Connect a Sun-Vein extractor to the Central Spire to gather Essence.")]
       [:button {:data-ev-click (or primary-ev "sf:place-extractor")} (or primary-label "Place Extractor")]
       [:button {:data-ev-click (or secondary-ev "sf:forecast")} (or secondary-label "Preview 60s Forecast")]]]]

    :sunspire
    [:main {:class "game-shell"}
     [:header
      [:h1 "Echoes of Sunspire"]
      (studio-nav :sunspire)]
     [:section {:class "card"}
      [:h2 "Sanctuary I · Sun Garden"]
      [:article {:class "card"}
       [:p (or status-text "Step on the Sun-Switch and rewind to leave a Golden Echo holding the gate open.")]
       [:button {:data-ev-click (or primary-ev "ss:step")} (or primary-label "Move Pilgrim")]
       [:button {:data-ev-click (or secondary-ev "ss:rewind")} (or secondary-label "Rewind and Clone")]]]]

    :leyforge
    [:main {:class "game-shell"}
     [:header
      [:h1 "Leyforge"]
      (studio-nav :leyforge)]
     [:section {:class "card"}
      [:h2 "Arcane Workshop"]
      [:article {:class "card"}
       [:p (or status-text "Build arcane extractors and belts to feed the Ley-Spire across four seasons.")]
       [:button {:data-ev-click (or primary-ev "lf:place")} (or primary-label "Build Extractor")]
       [:button {:data-ev-click (or secondary-ev "lf:forecast")} (or secondary-label "Run Forecast")]]]]

    :noctiluca
    [:main {:class "game-shell"}
     [:header
      [:h1 "Noctiluca"]
      (studio-nav :noctiluca)]
     [:section {:class "card"}
      [:h2 "Tidal Garden"]
      [:article {:class "card"}
       [:p (or status-text "Plant spirits beside glowing coral to grow the harmony before the tide rises.")]
       [:button {:data-ev-click (or primary-ev "nc:plant")} (or primary-label "Plant Spirit")]
       [:button {:data-ev-click (or secondary-ev "nc:tide")} (or secondary-label "Call the Tide")]]]]

    :vesper
    [:main {:class "game-shell"}
     [:header
      [:h1 "Vesper"]
      (studio-nav :vesper)]
     [:section {:class "card"}
      [:h2 "The Glen"]
      [:article {:class "card"}
       [:p (or status-text "Listen to the evening score and walk between the glen, the pass, and the lake.")]
       [:button {:data-ev-click (or primary-ev "vs:play")} (or primary-label "Play Score")]
       [:button {:data-ev-click (or secondary-ev "vs:next")} (or secondary-label "Visit Next Scene")]]]]))

;; ── Level 1: Page-Level UX Evaluation ───────────────────────────────────────

(defn evaluate-game-page
  "Evaluate a single game screen with `scenario.ux/score-page` + Loom contrast audit."
  [page-id]
  (let [tree (game-page-hiccup page-id)
        sc   (ux/score-page tree {:view-name (name page-id)
                                  :global-semantics gaming-global-semantics})
        dark (:ok (gpu/hud-contrast-audit :loom :dark))
        light (:ok (gpu/hud-contrast-audit :loom :light))]
    (assoc sc :page-id page-id :wcag {:dark dark :light light})))

;; ── Level 2: Whole-Journey UX Evaluation Backed by LIVE Game Engines ────────

(defn- make-engine-world [init-fn step-fn view-fn]
  {:kind :model
   :open (fn [_] (atom (init-fn)))
   :step! (fn [st-atom ev]
            (let [term (if (= :act (first ev)) (nth ev 2) ev)
                  [op target] (if (vector? term) term [nil nil])]
              (when (= op :click)
                (swap! st-atom step-fn target)))
            :ok)
   :claim! (fn [st-atom _ claim ctx] (claim @st-atom ctx))
   :observe (fn [st-atom _ lens] (lens @st-atom))
   :liveness (fn [_] [])
   :basis (fn [st-atom] @st-atom)
   :close! (fn [_] {})
   :views-fn (fn [b _] b)})

(defn evaluate-sunforge-journey
  "Execute & score a real Sunforge Valley player journey (place extractor ->
   drag belt -> advance simulation -> run 60s forecast) via `scenario` + `scenario.ux`."
  []
  (let [world (make-engine-world
                (fn []
                  (let [w (hd2d/create-world)]
                    {:engine w :step :start :forecast nil
                     :hiccup (game-page-hiccup :sunforge)}))
                (fn [st target]
                  (let [w (:engine st)]
                    (case target
                      "sf:place-extractor"
                      (do (hd2d/place! w {:kind :extractor :x 4 :z 7 :dir :e})
                          (assoc st :step :placed
                                 :hiccup (game-page-hiccup :sunforge
                                           {:status-text "Extractor placed on Sun-Vein. Ready to run belts."
                                            :primary-label "Connect Belt" :primary-ev "sf:drag-belt"})))
                      "sf:drag-belt"
                      (do (hd2d/drag-belt! w [[5 7] [6 7]])
                          (dotimes [_ 40] (hd2d/step! w))
                          (assoc st :step :flowing
                                 :hiccup (game-page-hiccup :sunforge
                                           {:status-text (str "Essence flowing: " (:essence @(:state w)))
                                            :primary-label "Preview 60s Forecast" :primary-ev "sf:forecast"
                                            :secondary-label "Inspect Valley" :secondary-ev "sf:inspect"})))
                      "sf:forecast"
                      (let [fc (hd2d/forecast! w 60)]
                        (assoc st :step :forecasted :forecast fc
                               :hiccup (game-page-hiccup :sunforge
                                         {:status-text (str "60s forecast ready: projected essence " (:projected-essence fc))})))
                      st)))
                :hiccup)
        story (s/scenario "Sunforge Valley Core Loop" {:player {:role :builder}}
                [(ux/audit-page :player "Sunforge Start" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/does :player [:click "sf:place-extractor"])
                 (ux/audit-page :player "Sunforge Placed" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= :placed (:step st))) "Extractor placed")
                 (s/does :player [:click "sf:drag-belt"])
                 (ux/audit-page :player "Sunforge Flowing" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= :flowing (:step st))) "Belts flowing")
                 (s/does :player [:click "sf:forecast"])
                 (ux/audit-page :player "Sunforge Forecast" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (some? (:forecast st))) "Forecast computed")])]
    (ux/audit-journey story world {:target-view "Sunforge Forecast"
                                   :min-journey-score 88
                                   :global-semantics gaming-global-semantics})))

(defn evaluate-sunspire-journey
  "Execute & score a real Echoes of Sunspire journey (move -> rewind & clone ->
   advance with Golden Echo) via `scenario` + `scenario.ux`."
  []
  (let [world (make-engine-world
                (fn []
                  (let [sess (geng/create-session (first sunspire/campaign))]
                    {:session sess :step :start
                     :hiccup (game-page-hiccup :sunspire)}))
                (fn [st target]
                  (let [sess (:session st)]
                    (case target
                      "ss:step"
                      (do (dotimes [_ 8] (geng/step! sess #{:right}))
                          (assoc st :step :moved
                                 :hiccup (game-page-hiccup :sunspire
                                           {:status-text (str "Pilgrim moved to tick " (:tick @(:state sess)))
                                            :primary-label "Step Further" :primary-ev "ss:step-more"})))
                      "ss:rewind"
                      (do (geng/rewind-and-clone! sess)
                          (dotimes [_ 5] (geng/step! sess #{:down}))
                          (assoc st :step :cloned
                                 :hiccup (game-page-hiccup :sunspire
                                           {:status-text (str "Golden Echo active (" (count (:echo-tapes @(:state sess))) " echo)")})))
                      st)))
                :hiccup)
        story (s/scenario "Echoes of Sunspire Time-Clone Loop" {:player {:role :pilgrim}}
                [(ux/audit-page :player "Sunspire Start" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/does :player [:click "ss:step"])
                 (ux/audit-page :player "Sunspire Moved" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= :moved (:step st))) "Pilgrim moved")
                 (s/does :player [:click "ss:rewind"])
                 (ux/audit-page :player "Sunspire Cloned" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= 1 (count (:echo-tapes @(:state (:session st)))))) "Golden Echo created")])]
    (ux/audit-journey story world {:target-view "Sunspire Cloned"
                                   :min-journey-score 88
                                   :global-semantics gaming-global-semantics})))

(defn evaluate-leyforge-journey
  "Execute & score a real Leyforge journey (build extractor -> advance -> forecast)."
  []
  (let [world (make-engine-world
                (fn []
                  (let [f (lsim/create-factory)]
                    {:factory f :step :start :forecast nil
                     :hiccup (game-page-hiccup :leyforge)}))
                (fn [st target]
                  (let [f (:factory st)]
                    (case target
                      "lf:place"
                      (do (lsim/place-machine! f {:kind :extractor :x 6 :z 8 :dir :e})
                          (dotimes [_ 20] (lsim/step! f))
                          (assoc st :step :built
                                 :hiccup (game-page-hiccup :leyforge
                                           {:status-text "Arcane extractor active and feeding the workshop."
                                            :primary-label "Add Belt" :primary-ev "lf:belt"})))
                      "lf:forecast"
                      (let [fc (lsim/forecast! f 60)]
                        (assoc st :step :forecasted :forecast fc
                               :hiccup (game-page-hiccup :leyforge
                                         {:status-text "Workshop forecast complete."})))
                      st)))
                :hiccup)
        story (s/scenario "Leyforge Workshop Loop" {:player {:role :artificer}}
                [(ux/audit-page :player "Leyforge Start" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/does :player [:click "lf:place"])
                 (ux/audit-page :player "Leyforge Built" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= :built (:step st))) "Extractor built")
                 (s/does :player [:click "lf:forecast"])
                 (ux/audit-page :player "Leyforge Forecast" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (some? (:forecast st))) "Forecast computed")])]
    (ux/audit-journey story world {:target-view "Leyforge Forecast"
                                   :min-journey-score 88
                                   :global-semantics gaming-global-semantics})))

(defn evaluate-noctiluca-journey
  "Execute & score a real Noctiluca journey (plant 4 spirits -> call tide) using
   a caller-provided `frame-fn` (e.g. `noctiluca/frame`) so `packages/gaming` stays
   acyclic from `apps/noctiluca`."
  [frame-fn]
  (let [world (make-engine-world
                (fn []
                  (let [fr (frame-fn 0 0 [])]
                    {:actions [] :frame fr :step :start
                     :hiccup (game-page-hiccup :noctiluca)}))
                (fn [st target]
                  (case target
                    "nc:plant"
                    (let [open-cell (first (:open (:frame st)))
                          next-acts (conj (:actions st) [open-cell (mod (count (:actions st)) 4)])
                          fr (frame-fn 0 0 next-acts)]
                      (assoc st :actions next-acts :frame fr :step :planted
                             :hiccup (game-page-hiccup :noctiluca
                                       {:status-text (str "Harmony " (:power fr) " / " (:target fr)
                                                          " · " (:moves fr) " plantings left")})))
                    "nc:tide"
                    (let [next-acts (conj (:actions st) [-2 0])
                          fr (frame-fn 0 0 next-acts)]
                      (assoc st :actions next-acts :frame fr :step :tided
                             :hiccup (game-page-hiccup :noctiluca
                                       {:status-text (str "Tide resolved: " (:status fr) " with harmony " (:power fr))})))
                    st))
                :hiccup)
        story (s/scenario "Noctiluca First Tide Loop" {:player {:role :gardener}}
                [(ux/audit-page :player "Noctiluca Start" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/does :player [:click "nc:plant"])
                 (s/does :player [:click "nc:plant"])
                 (s/does :player [:click "nc:plant"])
                 (s/does :player [:click "nc:plant"])
                 (ux/audit-page :player "Noctiluca Planted" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (= 0 (:moves (:frame st)))) "All 4 spirits planted")
                 (s/does :player [:click "nc:tide"])
                 (ux/audit-page :player "Noctiluca Tide" {:min-score 88 :global-semantics gaming-global-semantics})
                 (s/sees :player (fn [st _] (not= "grow" (:status (:frame st)))) "First tide resolved")])]
    (ux/audit-journey story world {:target-view "Noctiluca Tide"
                                   :min-journey-score 88
                                   :global-semantics gaming-global-semantics})))

;; ── Level 3: Whole-App Multi-Game Studio UX Evaluation ──────────────────────

(defn evaluate-gaming-suite-app
  "Evaluate the entire Enchant Games Studio (6 pages + 4 live engine journeys +
   cross-page `logic` navigation & consistency proofs) via `scenario.ux/score-app`."
  [& [{:keys [noctiluca-frame-fn conn]}]]
  (let [pages {:hub       (game-page-hiccup :hub)
               :sunforge  (game-page-hiccup :sunforge)
               :sunspire  (game-page-hiccup :sunspire)
               :leyforge  (game-page-hiccup :leyforge)
               :noctiluca (game-page-hiccup :noctiluca)
               :vesper    (game-page-hiccup :vesper)}
        nav-edges [[:hub :sunforge  "nav:sunforge"  "Sunforge Valley"]
                   [:hub :sunspire  "nav:sunspire"  "Echoes of Sunspire"]
                   [:hub :leyforge  "nav:leyforge"  "Leyforge"]
                   [:hub :noctiluca "nav:noctiluca" "Noctiluca"]
                   [:hub :vesper    "nav:vesper"    "Vesper"]
                   [:sunforge  :hub "nav:hub" "Games Hub"]
                   [:sunspire  :hub "nav:hub" "Games Hub"]
                   [:leyforge  :hub "nav:hub" "Games Hub"]
                   [:noctiluca :hub "nav:hub" "Games Hub"]
                   [:vesper    :hub "nav:hub" "Games Hub"]]
        j-sf (evaluate-sunforge-journey)
        j-ss (evaluate-sunspire-journey)
        j-lf (evaluate-leyforge-journey)
        j-nc (when noctiluca-frame-fn (evaluate-noctiluca-journey noctiluca-frame-fn))
        journeys (vec (remove nil? [j-sf j-ss j-lf j-nc]))
        app-score (ux/score-app {:app-name "Enchant Games Studio"
                                 :landing-page :hub
                                 :pages pages
                                 :nav-edges nav-edges
                                 :journeys journeys
                                 :global-semantics gaming-global-semantics})
        one-place-app (ux/prove-one-place-app pages)
        scale-report (ux/score-scales
                       {:empty  {:hiccup (game-page-hiccup :hub {:status-text ""}) :view-name "Hub Empty"}
                        :real   {:hiccup (game-page-hiccup :hub) :view-name "Hub Real"}
                        :stress {:hiccup (game-page-hiccup :leyforge
                                           {:status-text "Peak season: 48 extractors, 12 sky-catapults, 4 harmonic pylons, 180 items/min flowing across all 4 wards."})
                                 :view-name "Leyforge Stress"}}
                       {:global-semantics gaming-global-semantics})
        adherence (into {} (map (fn [[k tree]] [k (audit/audit-design-adherence tree)]) pages))
        ;; Verify APCA perceptual contrast for Enchant Games Studio HUD OKLCH pairs
        apca-checks {:hud-body   {:lc (color/apca-lc [0.96 0.015 80] [0.21 0.03 260])
                                  :pass? (color/apca-passes? [0.96 0.015 80] [0.21 0.03 260] :body)}
                     :hud-accent {:lc (color/apca-lc [0.92 0.11 90] [0.20 0.035 260])
                                  :pass? (color/apca-passes? [0.92 0.11 90] [0.20 0.035 260] :body)}
                     :hud-cta    {:lc (color/apca-lc [0.19 0.04 55] [0.90 0.12 88])
                                  :pass? (color/apca-passes? [0.19 0.04 55] [0.90 0.12 88] :body)}}]
    (when conn
      (ledger/record-game-ux! conn
        {:id "ux-app-enchant-games" :scope :app :game "Enchant Games Studio"
         :score (:overall app-score) :grade (:grade app-score) :pass? (:pass? app-score)})
      (doseq [j journeys]
        (let [jux (:journey-ux j)]
          (ledger/record-game-ux! conn
            {:id (str "ux-journey-" (:name j)) :scope :journey :game (str (:name j))
             :score (:overall jux) :grade (:grade jux) :pass? (:pass? jux)}))))
    (assoc app-score
           :one-place-app one-place-app
           :scale-report scale-report
           :design-adherence adherence
           :apca-checks apca-checks)))
