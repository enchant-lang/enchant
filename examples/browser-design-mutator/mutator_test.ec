(ns examples.browser-design-mutator.mutator-test
  (:require [examples.browser-design-mutator.mutator :as m]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (ex-info (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)) {}))))

(defn assert-true [label v]
  (when (not v)
    (throw (ex-info (str "FAIL " label ": expected truthy") {}))))

;; 1. Parse key:value output (including <think> stripping & bullets)
(let [raw "<think>Choosing a dark CRT palette.</think>
- system: reactor
- mode: dark
- neutralHue: 145
- neutralChroma: 0.022
- accentHue: 52
- accentChroma: 0.21
- layout: terminal
- pattern: grid
- name: Amber Mainframe
- kicker: CRT DECK 1983
- headline: Interfaces pulsing in warm phosphor light.
- subcopy: Every reload recalculates OKLCH ramps in pure Enchant.
- cta: Recompile Now"
      parsed (m/parse-llm-recipe raw)
      san    (m/sanitize-recipe parsed m/DEFAULT-RECIPE)
      rec    (:recipe san)]
  (assert-true "parsed non-nil" (some? parsed))
  (assert-eq "system" "reactor" (:system rec))
  (assert-eq "mode" "dark" (:mode rec))
  (assert-eq "neutral-hue" 145.0 (:neutral-hue rec))
  (assert-eq "accent-hue" 52.0 (:accent-hue rec))
  (assert-eq "layout" "terminal" (:layout rec))
  (assert-eq "name" "Amber Mainframe" (:name rec))
  (assert-true "valid-count >= 4" (>= (:valid-count san) 4)))

;; 1b. Parse numbered + spaced-key output (e.g. "1. Neutral Hue: 0")
(let [raw "1. Neutral Hue: 0\n2. Neutral Chroma: 0.005\n3. Accent Hue: 250\n4. Accent Chroma: 0.23\n5. Layout: Bento\n6. Pattern: mesh\n7. Name: Midnight Track"
      parsed (m/parse-llm-recipe raw)
      rec    (:recipe (m/sanitize-recipe parsed m/DEFAULT-RECIPE))]
  (assert-true "numbered parsed" (some? parsed))
  (assert-eq "numbered neutral-hue" 0.0 (:neutral-hue rec))
  (assert-eq "numbered accent-hue" 250.0 (:accent-hue rec))
  (assert-eq "numbered layout" "bento" (:layout rec))
  (assert-eq "numbered name" "Midnight Track" (:name rec)))

;; 2. Clamp out-of-range hues/chromas & reject placeholders
(let [san (m/sanitize-recipe
            {:system "bogus"
             :mode "ultraviolet"
             :neutral-hue 745.0
             :neutral-chroma 9.0
             :accent-hue -30.0
             :accent-chroma 0.001
             :name "<creative 2-3 word theme title>"
             :headline "choose from list"}
            m/DEFAULT-RECIPE)
      rec (:recipe san)]
  (assert-eq "fallback system" (:system m/DEFAULT-RECIPE) (:system rec))
  (assert-eq "fallback mode" (:mode m/DEFAULT-RECIPE) (:mode rec))
  (assert-eq "wrapped neutral-hue" 25.0 (:neutral-hue rec))
  (assert-eq "clamped neutral-chroma" 0.045 (:neutral-chroma rec))
  (assert-eq "wrapped accent-hue" 330.0 (:accent-hue rec))
  (assert-eq "clamped accent-chroma" 0.1 (:accent-chroma rec))
  (assert-eq "rejected placeholder name" (:name m/DEFAULT-RECIPE) (:name rec))
  (assert-eq "rejected placeholder headline" (:headline m/DEFAULT-RECIPE) (:headline rec)))

;; 3. Compile through real ui.design.systems + ui.design.color + ui.design.styles + ui.render.oracle
(doseq [sys-id m/SYSTEM-IDS
        mode   m/MODES]
  (let [rec (assoc m/DEFAULT-RECIPE
                   :system sys-id
                   :mode mode
                   :neutral-hue (if (= mode "dark") 230.0 75.0)
                   :accent-hue (if (= sys-id "reactor") 128.0 28.0))
        out (m/compile-mutation rec {:source :test})]
    (assert-true (str sys-id "/" mode " all 18 ui.design.color proofs hold") (get-in out [:proof :all-ok?]))
    (assert-true (str sys-id "/" mode " min contrast >= 4.5") (>= (get-in out [:proof :min-contrast]) 4.5))
    (assert-true (str sys-id "/" mode " compact Loom var CSS generated (~4.4 KB)")
                 (and (> (count (:css out)) 2500) (< (count (:css out)) 8000)))
    (assert-true (str sys-id "/" mode " token bg hex") (ec.str/starts-with? (get-in out [:tokens :bg]) "#"))
    (assert-true (str sys-id "/" mode " token accent hex") (ec.str/starts-with? (get-in out [:tokens :accent]) "#"))))

;; 4. 1-shot alternating-chat prompt flips polarity cleanly & rejects echoed copy
(let [msgs (m/build-mutation-messages {:previous-recipe m/DEFAULT-RECIPE :visit-count 3})]
  (assert-eq "4 messages with system" 4 (count msgs))
  (assert-true "flips light -> dark" (ec.str/contains? (:content (nth msgs 3)) "mode: dark"))
  (assert-true "mentions design #3" (ec.str/contains? (:content (nth msgs 3)) "design #3")))

(let [gemma-msgs (m/build-mutation-messages {:previous-recipe m/DEFAULT-RECIPE :single-turn? true})]
  (assert-eq "3 alternating messages for gemma" 3 (count gemma-msgs))
  (assert-eq "first role user" "user" (:role (first gemma-msgs))))

;; 5. Diverse 10-card seed selection covers multiple systems & both modes
(let [picked (loop [i 0 prev m/DEFAULT-RECIPE used [] acc []]
               (if (>= i 10)
                 acc
                 (let [s (m/pick-diverse-seed prev i used)]
                   (recur (+ i 1) (m/seed->baseline-recipe s) (conj used (:vibe s)) (conj acc s)))))
      sys-set  (set (map :system picked))
      mode-set (set (map :mode picked))]
  (assert-eq "10 unique seeds" 10 (count (set (map :vibe picked))))
  (assert-true "uses >= 3 Loom systems" (>= (count sys-set) 3))
  (assert-eq "uses both dark and light" #{"dark" "light"} mode-set))

;; 6. Echoed 1-shot copy is replaced by target baseline copy
(let [base (m/seed->baseline-recipe (nth m/SEED-VIBES 1))
      san  (m/sanitize-recipe {:name "Forest Herbarium"
                               :headline "Living pages that adapt with every quiet visit."
                               :subcopy "Pressed botanical ink paired with crisp editorial margins."}
                              base)]
  (assert-eq "replaced echoed name" (:name base) (get-in san [:recipe :name]))
  (assert-eq "replaced echoed headline" (:headline base) (get-in san [:recipe :headline])))

(println "[mutator-test] ALL PASS (8 Loom system x mode matrices + 10-deck diversity + echo guard + parser verified)")
