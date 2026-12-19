(ns ^:native design.ux
  "Comprehensive Gestalt, Cognitive Ergonomics & Logic-Proven UX Oracle for Enchant Design.

   Combines:
   1. `logic` (miniKanren) relational proofs for:
      - One Place = One Use (`duplicate-action-proof`, `duplicate-label-proof`)
      - Core User Scenario Reachability & Intuitiveness (`prove-scenarios-intuitive`)
   2. `ui.catalog.audit` (Enchant's structural Hiccup & anti-slop oracle)
   3. Ten weighted Gestalt & UX dimensions (total 100 pts):
      - One Place = One Use (14)
      - Gestalt Figure–Ground (12)
      - Gestalt Prägnanz & Hick's Law (12)
      - Gestalt Proximity & Common Region (10)
      - Gestalt Focal Point & Visual Hierarchy (10)
      - Gestalt Similarity & Affordance Clarity (10)
      - Plain Human Copy & Zero Jargon (10)
      - Gestalt Continuity & Progressive Disclosure (8)
      - Logic-Proven Scenario Intuitiveness (8)
      - Structural & Perceptual Craft via `ui.catalog.audit` (6)"
  (:require [clojure.string   :as str]
            [logic]
            [scenario         :as s]
            [scenario.ux      :as sux]
            [design           :as engine]
            [design.verify    :as ds]
            [ui.catalog.audit :as audit]))

;; ── Lexicons: Jargon, Broken Glyphs & Primary CTA Markers ───────────────────

(def JARGON-TERMS
  ["wasm" "datom" "datoms" "ast" "side session" "agent swarm" "swarms"
   "choreography" "bisect" "nle" "harness" "starter prompts" "oklch"
   "wcag" "span [" "forked @" "program monitor" "orchestrator"
   "designer-a" "speculative" "bitemporal" "source-mapped" "preview mode"])

(def BROKEN-OR-CRYPTIC-GLYPHS
  ["\u2316"   ;; ⌖ position indicator (renders as tofu □ on many Linux fonts)
   "\u23ee"   ;; ⏮
   "\u23ed"   ;; ⏭
   "\u25c0"   ;; ◀
   "\u25b6"   ;; ▶
   "\u26a1"]) ;; ⚡

(defn- node-text [node]
  (cond
    (nil? node) ""
    (string? node) node
    (number? node) (str node)
    (vector? node)
    (let [has-attrs? (and (> (count node) 1) (map? (second node)))
          kids (if has-attrs? (subvec node 2) (subvec node 1))]
      (str/trim (str/join " " (remove str/blank? (map node-text kids)))))
    :else ""))

(defn- has-class? [attrs needle]
  (str/includes? (str (or (:class attrs) "")) needle))

;; ── Shell AST Extractor (Separates Studio Chrome from Designed App Canvas) ──

(defn extract-shell-facts
  "Walk a rendered Enchant Design Hiccup tree and extract structured facts about
   the STUDIO SHELL (excluding the user's designed app inside `.design-canvas`)."
  [tree]
  (let [buttons     (atom [])
        tabs        (atom [])
        bars        (atom [])
        texts       (atom [])
        inputs      (atom [])
        badges      (atom [])
        canvas-tree (atom nil)]
    (letfn [(walk [node region]
              (cond
                (string? node)
                (when (not (str/blank? node))
                  (swap! texts conj {:region region :text (str/trim node)}))

                (and (vector? node) (> (count node) 0) (keyword? (first node)))
                (let [tag (first node)
                      has-attrs? (and (> (count node) 1) (map? (second node)))
                      attrs (if has-attrs? (second node) {})
                      kids  (if has-attrs? (subvec node 2) (subvec node 1))
                      cls   (str (or (:class attrs) ""))]
                  (if (has-class? attrs "design-canvas")
                    (reset! canvas-tree node)
                    (let [next-reg
                          (cond
                            (or (= tag :header) (has-class? attrs "ds-topbar")) :topbar
                            (has-class? attrs "ds-history") :history-bar
                            (has-class? attrs "ds-canvas-bar") :stage-bar
                            (has-class? attrs "ds-side-bar") :context-bar
                            (has-class? attrs "ds-sel-bar") :context-bar
                            (has-class? attrs "ds-replay-bar") :context-bar
                            (has-class? attrs "ds-tabs") :nav
                            (has-class? attrs "ds-left") :left-panel
                            (has-class? attrs "ds-right") :right-stage
                            (has-class? attrs "ds-popover") :popover
                            :else region)]
                      ;; Track horizontal chrome bars above the workspace/canvas
                      (when (or (= tag :header)
                                (has-class? attrs "ds-history")
                                (has-class? attrs "ds-canvas-bar")
                                (has-class? attrs "ds-side-bar")
                                (has-class? attrs "ds-sel-bar")
                                (has-class? attrs "ds-replay-bar"))
                        (let [bar-btns (count (filter (fn [n]
                                                        (and (vector? n)
                                                             (contains? #{:button :select} (first n))))
                                                      (tree-seq sequential? seq node)))]
                          (swap! bars conj {:region next-reg :class cls :controls bar-btns})))

                      ;; Track shell buttons & nav tabs
                      (when (= tag :button)
                        (let [lbl (node-text node)
                              ev  (or (:data-ev-click attrs) (:on-click attrs) "")
                              rec {:region next-reg
                                   :label lbl
                                   :aria (:aria-label attrs)
                                   :ev ev
                                   :primary? (or (has-class? attrs "ds-btn-primary")
                                                 (has-class? attrs "ds-chatgpt-cta"))
                                   :tab? (or (has-class? attrs "ds-tab")
                                             (has-class? attrs "ds-mode-btn")
                                             (= (:role attrs) "tab"))}]
                          (swap! buttons conj rec)
                          (when (:tab? rec)
                            (swap! tabs conj rec))))

                      ;; Track shell inputs/selects
                      (when (contains? #{:input :textarea :select} tag)
                        (swap! inputs conj {:region next-reg
                                            :tag tag
                                            :placeholder (:placeholder attrs)
                                            :aria (:aria-label attrs)
                                            :id (:id attrs)}))

                      ;; Track badges / chips
                      (when (and (= tag :span)
                                 (or (has-class? attrs "ds-chip")
                                     (has-class? attrs "ds-vbadge")
                                     (has-class? attrs "ds-status-pill")))
                        (swap! badges conj {:region next-reg :text (node-text node) :class cls}))

                      (doseq [k kids] (walk k next-reg)))))

                (vector? node)
                (doseq [k node] (walk k region))

                :else nil))]
      (walk tree :root)
      {:buttons @buttons
       :tabs @tabs
       :bars @bars
       :texts @texts
       :inputs @inputs
       :badges @badges
       :canvas @canvas-tree})))

;; ── Logic (miniKanren) Relational Proofs ────────────────────────────────────

(defn- membero [x xs]
  (if (empty? xs)
    logic/fail-goal
    (logic/conde
      [(logic/=== x (first xs))]
      [(membero x (rest xs))])))

(defn prove-one-place-violations
  "Use `logic/run` (miniKanren) to search for any pair of distinct controls on
   screen that dispatch the SAME action (`ev`) or duplicate the SAME non-trivial
   label — formalizing 'One Place = One Use'."
  [buttons]
  (let [indexed (vec (map-indexed (fn [i b] [i (:region b) (:ev b) (str/lower-case (str/trim (or (:label b) "")))])
                                  buttons))
        dup-evs
        (vec
          (distinct
            (logic/run 20 q
              (logic/fresh [a b i1 r1 ev1 l1 i2 r2 ev2 l2]
                (membero a indexed)
                (membero b indexed)
                (logic/=== a [i1 r1 ev1 l1])
                (logic/=== b [i2 r2 ev2 l2])
                (logic/=== ev1 ev2)
                (fn [st]
                  (let [v1 (logic/walk i1 (:subst st))
                        v2 (logic/walk i2 (:subst st))
                        ev (logic/walk ev1 (:subst st))]
                    (if (and (int? v1) (int? v2) (< v1 v2)
                             (string? ev) (not (str/blank? ev)))
                      (logic/unit st)
                      logic/mzero)))
                (logic/=== q [ev1 r1 r2])))))
        dup-labels
        (vec
          (distinct
            (logic/run 20 q
              (logic/fresh [a b i1 r1 ev1 l1 i2 r2 ev2 l2]
                (membero a indexed)
                (membero b indexed)
                (logic/=== a [i1 r1 ev1 l1])
                (logic/=== b [i2 r2 ev2 l2])
                (logic/=== l1 l2)
                (fn [st]
                  (let [v1 (logic/walk i1 (:subst st))
                        v2 (logic/walk i2 (:subst st))
                        lb (logic/walk l1 (:subst st))]
                    (if (and (int? v1) (int? v2) (< v1 v2)
                             (string? lb) (> (count lb) 2))
                      (logic/unit st)
                      logic/mzero)))
                (logic/=== q [l1 r1 r2])))))]
    {:duplicate-actions dup-evs
     :duplicate-labels dup-labels}))

(defn- edgeo [edges from to act lbl]
  (membero [from to act lbl] edges))

(defn prove-scenario-intuitiveness
  "Use `logic/run` (miniKanren) over the live rendered UI's transition graph
   (constructed by actually rendering each mode of `render-fn`!) to PROVE that
   every core user goal is reachable in <= 2 steps with clear plain-English copy."
  [render-mode-fn goals]
  ;; Build real edge graph by inspecting the Hiccup rendered in :prompt, :scenarios, :code (or :create, :check, :code)
  (let [modes (vec (keys render-mode-fn))
        edges (atom [])]
    (doseq [m modes]
      (let [tree ((get render-mode-fn m))
            facts (extract-shell-facts tree)]
        (doseq [b (:buttons facts)]
          (let [ev (:ev b)
                lbl (if (str/blank? (:label b)) (or (:aria b) ev) (:label b))]
            ;; Mode switch edges
            (when (str/starts-with? ev "tab:")
              (let [dst (keyword (subs ev 4))]
                (swap! edges conj [m dst ev lbl])))
            ;; Direct goal edges
            (swap! edges conj [m (keyword (str "act/" ev)) ev lbl])))))
    (let [all-edges @edges
          results
          (mapv
            (fn [{:keys [id title target-evs max-steps]}]
              (let [target-set (set target-evs)
                    ;; 1-step paths from :landing
                    p1 (logic/run 5 q
                         (logic/fresh [dst act lbl]
                           (edgeo all-edges :landing dst act lbl)
                           (fn [st]
                             (if (contains? target-set (logic/walk act (:subst st)))
                               (logic/unit st)
                               logic/mzero))
                           (logic/=== q [[act lbl]])))
                    ;; 2-step paths from :landing via a mode switch
                    p2 (if (seq p1)
                         []
                         (logic/run 5 q
                           (logic/fresh [mid dst act1 lbl1 act2 lbl2]
                             (edgeo all-edges :landing mid act1 lbl1)
                             (edgeo all-edges mid dst act2 lbl2)
                             (fn [st]
                               (if (contains? target-set (logic/walk act2 (:subst st)))
                                 (logic/unit st)
                                 logic/mzero))
                             (logic/=== q [[act1 lbl1] [act2 lbl2]]))))
                    path (or (first p1) (first p2))
                    steps (if path (count path) 99)
                    clear-copy? (and (some? path)
                                     (every? (fn [[_ l]]
                                               (let [low (str/lower-case (str l))]
                                                 (and (not (str/blank? low))
                                                      (not (some #(sux/contains-word? low %) JARGON-TERMS))
                                                      (not (some #(str/includes? (str l) %) BROKEN-OR-CRYPTIC-GLYPHS)))))
                                             path))]
                {:id id
                 :title title
                 :reachable? (<= steps (or max-steps 2))
                 :steps steps
                 :path path
                 :clear-copy? clear-copy?
                 :intuitive? (and (<= steps (or max-steps 2)) clear-copy?)}))
            goals)]
      {:all-intuitive? (every? :intuitive? results)
       :passed (count (filter :intuitive? results))
       :total (count results)
       :scenarios results})))

;; ── Comprehensive 10-Dimension Gestalt UX Scorecard ─────────────────────────

(defn- clamp01 [x] (max 0.0 (min 1.0 (* 1.0 x))))

(defn evaluate-ux
  "Score an Enchant Design screen across all 10 Gestalt, Cognitive Ergonomics,
   `logic`, and `ui.catalog.audit` dimensions.

   `opts`:
     :landing-tree      — Hiccup of default landing screen
     :mode-renderers    — map {:landing (fn []) :check (fn []) :code (fn []) ...}
     :scenario-goals    — core user goals to prove intuitive via `logic/run`
     :app-title         — current designed app title (to detect echo clutter)"
  [{:keys [landing-tree mode-renderers scenario-goals app-title]}]
  (let [facts   (extract-shell-facts landing-tree)
        btns    (:buttons facts)
        tabs    (:tabs facts)
        bars    (:bars facts)
        texts   (:texts facts)
        badges  (:badges facts)
        all-txt (str/lower-case (str/join " " (map :text texts)))
        raw-txt (str/join " " (map :text texts))

        ;; 1. One Place = One Use (logic proof + cross-mode duplicate check)
        landing-dups (prove-one-place-violations btns)
        ;; Also check cross-mode duplicates (e.g. swarm:variants on BOTH Design and Agents!)
        mode-evs (for [[m f] mode-renderers
                       :when (not= m :landing)
                       b (:buttons (extract-shell-facts (f)))
                       :when (and (not (:tab? b))
                                  (not= (:region b) :topbar)
                                  (not= (:region b) :stage-bar)
                                  (not (str/blank? (:ev b))))]
                   [m (:ev b) (:label b)])
        landing-non-chrome-evs (set (keep (fn [b]
                                            (when (and (not (:tab? b))
                                                       (not= (:region b) :topbar)
                                                       (not= (:region b) :stage-bar)
                                                       (not (str/blank? (:ev b))))
                                              (:ev b)))
                                          btns))
        cross-dups (vec (distinct (keep (fn [[m ev lbl]]
                                          (when (contains? landing-non-chrome-evs ev)
                                            [ev m lbl]))
                                        mode-evs)))
        title-echoes (if (and app-title (not (str/blank? app-title)))
                       (count (filter #(str/includes? (:text %) app-title) texts))
                       0)
        dup-count (+ (count (:duplicate-actions landing-dups))
                     (count (:duplicate-labels landing-dups))
                     (count cross-dups))
        one-place-score (clamp01 (- 1.0 (* 0.30 dup-count) (if (> title-echoes 2) 0.25 0.0)))

        ;; 2. Gestalt Figure–Ground
        ;; Count full-width bars stacked above/around workspace (ideal: <= 2 total: topbar + minimal stage-bar, NO history bar at v1!)
        bar-count (count bars)
        shell-btn-count (count btns)
        has-empty-history? (some #(= (:region %) :history-bar) bars)
        fg-score (clamp01 (- 1.0
                             (if has-empty-history? 0.30 0.0)
                             (if (> bar-count 2) (* 0.20 (- bar-count 2)) 0.0)
                             (if (> shell-btn-count 12) (* 0.04 (- shell-btn-count 12)) 0.0)))

        ;; 3. Gestalt Prägnanz & Hick's Law
        tab-count (count tabs)
        non-starter-btns (count (remove #(str/starts-with? (:ev %) "starter:") btns))
        ;; Ideal: <= 3 top-level modes, <= 10 non-starter shell buttons at landing
        pragnanz-score (clamp01 (- 1.0
                                   (if (> tab-count 3) (* 0.22 (- tab-count 3)) 0.0)
                                   (if (> non-starter-btns 11) (* 0.06 (- non-starter-btns 11)) 0.0)))

        ;; 4. Gestalt Proximity & Common Region
        max-bar-controls (reduce max 0 (map :controls bars))
        ;; Ideal: <= 6 controls in any single horizontal bar (before had 10 in stage bar!)
        proximity-score (clamp01 (- 1.0
                                    (if (> max-bar-controls 6) (* 0.16 (- max-bar-controls 6)) 0.0)))

        ;; 5. Gestalt Focal Point & Visual Hierarchy
        primary-btns (filterv :primary? btns)
        primary-cnt (count primary-btns)
        ;; Unmotivated badges at rest (WASM, READY, PROVEN in topbar when idle)
        unmotivated-badges (count badges)
        focal-score (clamp01 (- 1.0
                                (if (= primary-cnt 1) 0.0 0.45)
                                (* 0.25 unmotivated-badges)))

        ;; 6. Gestalt Similarity & Affordance Clarity
        broken-glyphs (vec (filter #(str/includes? raw-txt %) BROKEN-OR-CRYPTIC-GLYPHS))
        missing-lbls (audit/audit-missing-labels landing-tree)
        ;; Check for cryptic single-symbol icon buttons without aria-label
        unlabeled-icon-btns (filterv (fn [b]
                                       (and (<= (count (str/trim (:label b))) 2)
                                            (str/blank? (str (or (:aria b) "")))))
                                     btns)
        wordy-btns (filterv (fn [b]
                              (> (count (remove str/blank? (str/split (str/trim (:label b)) #"\s+"))) 4))
                            btns)
        affordance-score (clamp01 (- 1.0
                                     (* 0.30 (count broken-glyphs))
                                     (* 0.15 (count missing-lbls))
                                     (* 0.20 (count unlabeled-icon-btns))
                                     (* 0.10 (count wordy-btns))))

        ;; 7. Plain Human Copy & Zero Jargon (checked across landing AND all modes!)
        all-mode-txt (str/lower-case
                       (str/join " "
                         (concat (map :text texts)
                                 (for [[m f] mode-renderers
                                       :when (not= m :landing)
                                       t (:texts (extract-shell-facts (f)))]
                                   (:text t)))))
        jargon-hits (vec (filter #(sux/contains-word? all-mode-txt %) JARGON-TERMS))
        ;; Detect noisy ALL-CAPS eyebrow labels (>3 chars, >=85% uppercase)
        eyebrow-texts (filterv (fn [{:keys [text]}]
                                 (let [letters (filter #(and (>= (int %) 65) (<= (int %) 122)) text)
                                       ups     (filter #(and (>= (int %) 65) (<= (int %) 90)) text)]
                                   (and (>= (count letters) 5)
                                        (>= (/ (* 1.0 (count ups)) (max 1 (count letters))) 0.85))))
                               texts)
        copy-score (clamp01 (- 1.0
                               (* 0.18 (count jargon-hits))
                               (* 0.12 (count eyebrow-texts))))

        ;; 8. Gestalt Continuity & Progressive Disclosure
        ;; Contextual bars (selection, side-session, replay) must be 0 at landing rest
        ctx-bars-at-rest (count (filter #(= (:region %) :context-bar) bars))
        disclosure-score (clamp01 (- 1.0
                                     (if has-empty-history? 0.40 0.0)
                                     (* 0.30 ctx-bars-at-rest)))

        ;; 9. Logic-Proven Scenario Intuitiveness (miniKanren)
        scen-proof (if (and mode-renderers scenario-goals)
                     (prove-scenario-intuitiveness mode-renderers scenario-goals)
                     {:all-intuitive? true :passed 0 :total 0 :scenarios []})
        scen-score (if (> (:total scen-proof) 0)
                     (/ (* 1.0 (:passed scen-proof)) (* 1.0 (:total scen-proof)))
                     1.0)

        ;; 10. Structural & Perceptual Craft (`ui.catalog.audit`)
        ast-audit (audit/audit-hiccup landing-tree)
        adherence (audit/audit-design-adherence landing-tree)
        craft-score (clamp01 (+ (if (:no_xss ast-audit) 0.25 0.0)
                                (if (:no_leaks ast-audit) 0.25 0.0)
                                (if (:semantic ast-audit) 0.20 0.0)
                                (if (:a11y ast-audit) 0.15 0.0)
                                (if (:no_emoji ast-audit) 0.15 0.0)))

        weighted (+ (* 14.0 one-place-score)
                    (* 12.0 fg-score)
                    (* 12.0 pragnanz-score)
                    (* 10.0 proximity-score)
                    (* 10.0 focal-score)
                    (* 10.0 affordance-score)
                    (* 10.0 copy-score)
                    (*  8.0 disclosure-score)
                    (*  8.0 scen-score)
                    (*  6.0 craft-score))
        total-100 (int (+ 0.5 weighted))
        diagnostics
        (vec
          (concat
            (map (fn [[ev r1 r2]] (str "[One Place] Duplicate action '" ev "' in " r1 " & " r2)) (:duplicate-actions landing-dups))
            (map (fn [[lb r1 r2]] (str "[One Place] Duplicate button label '" lb "' in " r1 " & " r2)) (:duplicate-labels landing-dups))
            (map (fn [[ev m lb]] (str "[One Place] Action '" ev "' ('" lb "') duplicated across landing & " m)) cross-dups)
            (when (> title-echoes 2) [(str "[One Place] App title '" app-title "' echoed " title-echoes "x in shell chrome")])
            (when has-empty-history? ["[Figure-Ground / Disclosure] Full-width History bar shown even at v1"])
            (when (> bar-count 2) [(str "[Figure-Ground] " bar-count " stacked chrome bars (target <= 2)")])
            (when (> tab-count 3) [(str "[Pragnanz / Hick] " tab-count " top-level tabs (target <= 3)")])
            (when (> non-starter-btns 11) [(str "[Pragnanz / Hick] " non-starter-btns " visible shell buttons at rest (target <= 11)")])
            (when (> max-bar-controls 6) [(str "[Proximity] Crammed toolbar with " max-bar-controls " controls (target <= 6)")])
            (when (not= primary-cnt 1) [(str "[Focal Point] Expected 1 primary CTA at rest, found " primary-cnt)])
            (when (> unmotivated-badges 0) [(str "[Focal Point] " unmotivated-badges " unmotivated badges at rest: " (mapv :text badges))])
            (when (seq broken-glyphs) [(str "[Affordance] Broken/cryptic glyphs detected: " broken-glyphs)])
            (when (seq missing-lbls) [(str "[Affordance] " (count missing-lbls) " form controls missing id/aria-label")])
            (when (seq unlabeled-icon-btns) [(str "[Affordance] Unlabeled icon buttons: " (mapv :label unlabeled-icon-btns))])
            (when (seq jargon-hits) [(str "[Plain Copy] Jargon leaked to user: " jargon-hits)])
            (when (seq eyebrow-texts) [(str "[Plain Copy] Shouty ALL-CAPS eyebrows: " (mapv :text eyebrow-texts))])
            (map (fn [s] (str "[Scenario Logic] Goal '" (:title s) "' not intuitive (steps=" (:steps s) ", clear-copy=" (:clear-copy? s) ")"))
                 (remove :intuitive? (:scenarios scen-proof)))))]
    {:score total-100
     :grade (cond (>= total-100 92) "A"
                  (>= total-100 80) "B"
                  (>= total-100 65) "C"
                  :else "F")
     :pass? (and (>= total-100 92) (empty? diagnostics))
     :breakdown {:one-place           (int (+ 0.5 (* 100 one-place-score)))
                 :figure-ground       (int (+ 0.5 (* 100 fg-score)))
                 :pragnanz-hick       (int (+ 0.5 (* 100 pragnanz-score)))
                 :proximity-region    (int (+ 0.5 (* 100 proximity-score)))
                 :focal-point         (int (+ 0.5 (* 100 focal-score)))
                 :similarity-afford   (int (+ 0.5 (* 100 affordance-score)))
                 :plain-copy          (int (+ 0.5 (* 100 copy-score)))
                 :disclosure          (int (+ 0.5 (* 100 disclosure-score)))
                 :scenario-logic      (int (+ 0.5 (* 100 scen-score)))
                 :craft-audit         (int (+ 0.5 (* 100 craft-score)))}
     :metrics {:shell-buttons shell-btn-count
               :non-starter-buttons non-starter-btns
               :tabs tab-count
               :bars bar-count
               :max-bar-controls max-bar-controls
               :primary-ctas primary-cnt
               :badges-at-rest unmotivated-badges
               :jargon-count (count jargon-hits)
               :broken-glyphs (count broken-glyphs)
               :duplicate-controls dup-count}
     :scenario-proof scen-proof
     :design-adherence adherence
     :diagnostics diagnostics}))

;; ── Page, Whole-Journey & Whole-App UX Metrics (Bridged with `scenario.ux`) ─

(defn evaluate-page-ux
  "Evaluate a single page — either a compiled Enchant Design app map or a raw
   Hiccup tree — via `scenario.ux/score-page`, enriched with broken-glyph
   checks and Enchant Design's plain-copy lexicon."
  ([compiled-or-hiccup] (evaluate-page-ux compiled-or-hiccup {}))
  ([compiled-or-hiccup opts]
   (let [compiled? (and (map? compiled-or-hiccup) (fn? (:view compiled-or-hiccup)))
         view-name (or (:view-name opts)
                       (when compiled? (:title compiled-or-hiccup))
                       "page")
         tree (if compiled?
                (engine/normalize-hiccup-events
                  ((:view compiled-or-hiccup)
                   (or (:state opts) (:init-state compiled-or-hiccup))))
                compiled-or-hiccup)
         ps (sux/score-page tree (merge {:view-name view-name
                                         :jargon-terms JARGON-TERMS}
                                        opts))
         raw-txt (node-text tree)
         broken (vec (filter #(str/includes? raw-txt %) BROKEN-OR-CRYPTIC-GLYPHS))
         overall (if (seq broken)
                   (sux/ux-clamp-100 (- (:overall ps) (* 12 (count broken))))
                   (:overall ps))
         diags (cond-> (:diagnostics ps)
                 (seq broken) (conj (str "[" view-name "/Glyphs] Broken/cryptic glyphs: " broken)))]
     (assoc ps
            :overall overall
            :broken-glyphs broken
            :diagnostics diags
            :pass? (and (:pass? ps) (empty? broken))))))

(defn evaluate-journey-ux
  "Execute a complete interactive `scenario` journey over a compiled Enchant
   Design app (using `design.verify/design-app-world` + `scenario.ux/audit-journey`)
   and score every step along the journey for Page UX, KLM-GOMS efficiency,
   visual/copy continuity, and `logic/run` goal completion & zero dead-ends."
  ([compiled] (evaluate-journey-ux compiled {}))
  ([compiled opts]
   (let [world (ds/design-app-world compiled)
         controls (or (:controls opts) (ds/discover-controls compiled))
         chosen (vec (take (or (:max-actions opts) 3)
                           (concat (filter #(= :input (:kind %)) controls)
                                   (filter #(= :click (:kind %)) controls))))
         steps (vec
                 (concat
                   [(sux/audit-page :user "Landing" {:min-score (or (:min-page-score opts) 80)
                                                     :jargon-terms JARGON-TERMS})]
                   (mapcat
                     (fn [[idx c]]
                       (let [ev (case (:kind c)
                                  :input  [:input (:term c) (or (:sample-val opts) "Quarterly Review")]
                                  :change [:change (:term c) (or (:sample-val opts) "active")]
                                  [:click (:term c)])]
                         [(s/does :user ev)
                          (sux/audit-page :user (str "Step-" (+ idx 1))
                                          {:min-score (or (:min-page-score opts) 80)
                                           :jargon-terms JARGON-TERMS})]))
                     (map-indexed vector chosen))))
         story (or (:scenario opts)
                   (s/scenario (or (:journey-name opts) (str (:title compiled) " — Core Journey"))
                               {:user {:role :designer}}
                               steps))
         res (sux/audit-journey story world
                                {:journey-name (or (:journey-name opts) (:name story))
                                 :min-journey-score (or (:min-journey-score opts) 80)
                                 :jargon-terms JARGON-TERMS})]
     {:ok (:ok res)
      :verdict (if (:ok res) :proven :refuted)
      :journey-ux (:journey-ux res)
      :ux-score (:ux-score res)
      :certificate-html (ds/render-certificate {:result res})
      :run res})))

(defn evaluate-app-ux
  "Evaluate UX across a WHOLE multi-page / multi-journey Enchant Design app
   (or Enchant Design Studio itself) via `scenario.ux/score-app` + `logic/run`
   cross-page navigation reachability & terminology consistency proofs."
  [{:keys [app-name landing-page pages nav-edges terminal-pages journeys
           compiled global-semantics min-app-score]}]
  (let [resolved-pages
        (cond
          (seq pages) pages
          compiled {:landing (engine/normalize-hiccup-events ((:view compiled) (:init-state compiled)))}
          :else {})
        resolved-journeys
        (cond
          (seq journeys) (mapv (fn [j] (or (:journey-ux j) j)) journeys)
          compiled [(:journey-ux (evaluate-journey-ux compiled))]
          :else [])
        app-report (sux/score-app {:app-name (or app-name (when compiled (:title compiled)) "Enchant App")
                                   :landing-page (or landing-page (first (keys resolved-pages)))
                                   :pages resolved-pages
                                   :nav-edges (or nav-edges [])
                                   :terminal-pages terminal-pages
                                   :journeys resolved-journeys
                                   :global-semantics global-semantics
                                   :min-app-score (or min-app-score 82)})
        one-place-app (sux/prove-one-place-app resolved-pages)
        adherence-by-page (into {} (map (fn [[k tree]] [k (audit/audit-design-adherence tree)]) resolved-pages))
        scale-report (when (>= (count resolved-pages) 2)
                       (sux/score-scales (into {} (map (fn [[k tree]] [k {:hiccup tree :view-name (name k)}])
                                                       resolved-pages))
                                         {:jargon-terms JARGON-TERMS}))]
    (assoc app-report
           :one-place-app one-place-app
           :design-adherence adherence-by-page
           :scale-report scale-report)))

;; ── Spatial Orientation, Entity Context & First-Paint Contrast Oracle ───────

(defn evaluate-spatial-and-context
  "Audit higher-order workspace ergonomics across a multi-screen Hiccup map
   `{page-key hiccup-tree}` and optional stylesheet string:
     1. Bird's-Eye Spatial Sidebar (penalizes single-column traps with no <aside>/sidebar)
     2. Gestalt Nav-vs-Filter Separation (penalizes mixing `?filter=`/`?venture=` query
        filters inside sidebar navigation links instead of a dedicated in-page filter bar)
     3. Entity Context Completeness (penalizes dead-end detail panels lacking cross-links)
     4. First-Paint Anti-Washout (penalizes opacity:0 entrance keyframes on hero content)
     5. Zero-Context Page Lede & Clear Entry CTA"
  [{:keys [pages css detail-pages] :or {detail-pages []}}]
  (let [walk-flags
        (fn [tree]
          (let [st (atom {:sidebar? false :mixed-nav-filter? false :context? false :lede? false :cta? false})]
            (letfn [(go [n in-sb?]
                      (cond
                        (and (vector? n) (seq n) (keyword? (first n)))
                        (let [tag (first n)
                              attrs (if (and (> (count n) 1) (map? (second n))) (second n) {})
                              kids (if (and (> (count n) 1) (map? (second n))) (subvec n 2) (subvec n 1))
                              cls (str/lower-case (str (or (:class attrs) "")))
                              href (str (or (:href attrs) ""))
                              now-sb? (or in-sb? (= tag :aside) (str/includes? cls "sidebar"))]
                          (when (or (= tag :aside) (str/includes? cls "sidebar"))
                            (swap! st assoc :sidebar? true))
                          (when (and now-sb? (= tag :a)
                                     (or (str/includes? href "filter=") (str/includes? href "venture=")))
                            (swap! st assoc :mixed-nav-filter? true))
                          (when (or (str/includes? cls "context-links") (str/includes? cls "linked"))
                            (swap! st assoc :context? true))
                          (when (or (str/includes? cls "lede") (str/includes? cls "subtitle"))
                            (swap! st assoc :lede? true))
                          (when (or (str/includes? cls "btn-primary") (= tag :button))
                            (swap! st assoc :cta? true))
                          (doseq [k kids] (go k now-sb?)))
                        (sequential? n) (doseq [k n] (go k in-sb?))))]
              (go tree false)
              @st)))
        per-page (into {} (for [[k t] pages] [k (walk-flags t)]))
        sidebar-ok? (and (seq per-page) (every? :sidebar? (vals per-page)))
        nav-sep-ok? (and (seq per-page) (not-any? :mixed-nav-filter? (vals per-page)))
        context-ok? (if (seq detail-pages)
                      (every? #(:context? (get per-page %)) detail-pages)
                      (boolean (some :context? (vals per-page))))
        lede-ok? (and (seq per-page) (every? :lede? (vals per-page)))
        no-washout? (not (str/includes? (str (or css "")) "from{opacity:0"))
        score (+ (if sidebar-ok? 24 4)
                 (if nav-sep-ok? 22 4)
                 (if context-ok? 20 6)
                 (if no-washout? 18 6)
                 (if lede-ok? 16 6))]
    {:score score
     :passed? (and (>= score 85) sidebar-ok? nav-sep-ok? no-washout?)
     :checks {:birdseye-sidebar sidebar-ok?
              :gestalt-nav-filter-separation nav-sep-ok?
              :entity-context-completeness context-ok?
              :first-paint-anti-washout no-washout?
              :zero-context-lede lede-ok?}}))
