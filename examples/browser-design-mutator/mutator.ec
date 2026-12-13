(ns examples.browser-design-mutator.mutator
  (:require [ui.design.color   :as paint]
            [ui.design.systems :as systems]))

;; ============================================================================
;; Browser Design Mutator — Pure Enchant + Loom Perceptual OKLCH Engine
;;
;; Runs identically in native Enchant AND inside `enchant-browser.wasm`:
;;   - Uses Enchant's real `ui.design.systems` (`loom`, `ledger`, `reactor`, `pebble`)
;;   - Uses single-pass transducer-powered `ui.design.color/compile-mode` (18-paint
;;     OKLCH rest/hover/pressed WCAG settlement + proofs + tokens + compact
;;     ~4.4 KB custom-property override CSS in ONE pass!)
;;   - Transducer pipelines for zero-intermediate-allocation recipe parsing &
;;     diverse seed selection.
;; ============================================================================

(def SYSTEM-IDS ["loom" "ledger" "reactor" "pebble"])
(def MODES      ["dark" "light"])
(def LAYOUTS    ["split-hero" "editorial" "bento" "poster" "terminal"])
(def PATTERNS   ["none" "grid" "dots" "diagonal" "mesh"])

;; 16 distinct art directions balanced across all 4 Loom systems, dark/light,
;; layouts, and perceptual hue regions so a 10-design deck is wildly diverse.
(def SEED-VIBES
  [{:vibe "Swiss museum monograph with warm vermilion ink on cream paper"
    :system "ledger"  :mode "light" :layout "editorial"  :pattern "none"     :nh 82.0  :nc 0.012 :ah 27.0  :ac 0.21
    :title "Swiss Monograph" :kicker "EDITION 01 // ARCHIVE"
    :headline "Editorial discipline with living ink."
    :subcopy "Crisp serif hierarchy, hairline rules, and sunlit parchment tone."
    :cta "Next Edition"}
   {:vibe "Amber phosphor 1983 CRT mainframe with crisp scanlines"
    :system "reactor" :mode "dark"  :layout "terminal"   :pattern "grid"     :nh 145.0 :nc 0.018 :ah 74.0  :ac 0.21
    :title "Amber Mainframe" :kicker "SYS-83 // PHOSPHOR"
    :headline "Telemetry etched in warm CRT glass."
    :subcopy "Clipped hardware controls, monospace precision, and glowing amber signals."
    :cta "Cycle Signal"}
   {:vibe "Bioluminescent deep-sea sonar studio in abyssal navy and electric cyan"
    :system "loom"    :mode "dark"  :layout "bento"      :pattern "mesh"     :nh 248.0 :nc 0.026 :ah 202.0 :ac 0.19
    :title "Abyssal Sonar" :kicker "DEPTH 4200M // LIVE"
    :headline "Luminous surfaces rising from midnight water."
    :subcopy "Layered navy elevation paired with cool bioluminescent cyan accents."
    :cta "Descend"}
   {:vibe "Soft ceramic pebble studio in warm lavender clay and springy depth"
    :system "pebble"  :mode "light" :layout "poster"     :pattern "mesh"     :nh 305.0 :nc 0.018 :ah 292.0 :ac 0.20
    :title "Ceramic Pebble" :kicker "ATELIER // TACTILE"
    :headline "Soft geometry built to be pressed."
    :subcopy "Rounded capsules, plush layered shadows, and ambient radial washes."
    :cta "Press Next"}
   {:vibe "Tokyo midnight subway console in obsidian slate and acid lime"
    :system "reactor" :mode "dark"  :layout "split-hero" :pattern "diagonal" :nh 210.0 :nc 0.014 :ah 132.0 :ac 0.22
    :title "Shinjuku Line" :kicker "TRACK 09 // RAPID"
    :headline "High-contrast signage at midnight velocity."
    :subcopy "Razor-sharp monospace instrumentation cut by electric phosphor lime."
    :cta "Next Stop"}
   {:vibe "Sun-bleached Mojave modernist catalog in terracotta and warm limestone"
    :system "ledger"  :mode "light" :layout "bento"      :pattern "dots"     :nh 68.0  :nc 0.016 :ah 36.0  :ac 0.19
    :title "Mojave Catalog" :kicker "FOLIO 06 // DESERT"
    :headline "Architectural calm in limestone and clay."
    :subcopy "Warm mineral paper balanced by baked ochre and disciplined spacing."
    :cta "Turn Page"}
   {:vibe "Midnight jazz vinyl sleeve in deep espresso and warm brass gold"
    :system "loom"    :mode "dark"  :layout "poster"     :pattern "dots"     :nh 45.0  :nc 0.022 :ah 82.0  :ac 0.18
    :title "Blue Note Brass" :kicker "SIDE A // 33 RPM"
    :headline "Warm brass notes against velvet dark."
    :subcopy "Smoky espresso grounds lifted by burnished gold highlights."
    :cta "Spin Next"}
   {:vibe "Mediterranean cobalt ceramics and sunlit chalk plaster"
    :system "pebble"  :mode "light" :layout "split-hero" :pattern "none"     :nh 220.0 :nc 0.014 :ah 252.0 :ac 0.21
    :title "Aegean Cobalt" :kicker "COASTAL // GLAZE"
    :headline "Sunlit plaster glazed in deep cobalt."
    :subcopy "Airy rounded forms steeped in Mediterranean blue and crisp daylight."
    :cta "Switch Glaze"}
   {:vibe "Kyoto matcha teahouse menu in oat paper and forest moss ink"
    :system "ledger"  :mode "light" :layout "editorial"  :pattern "grid"     :nh 108.0 :nc 0.014 :ah 148.0 :ac 0.16
    :title "Kyoto Matcha" :kicker "TEAHOUSE // SEASON"
    :headline "Quiet botanical craft on woven paper."
    :subcopy "Moss green accents and unhurried typographic cadence."
    :cta "Pour Next"}
   {:vibe "Frosted alpine twilight observatory in deep indigo and glacier violet"
    :system "pebble"  :mode "dark"  :layout "bento"      :pattern "mesh"     :nh 268.0 :nc 0.028 :ah 286.0 :ac 0.20
    :title "Alpine Twilight" :kicker "ALT 3400M // DUSK"
    :headline "Velvet twilight wrapped in tactile glass."
    :subcopy "Deep violet night surfaces illuminated by crisp starlight accents."
    :cta "Shift Orbit"}
   {:vibe "Constructivist avant-garde broadside in crimson and stark charcoal"
    :system "loom"    :mode "light" :layout "poster"     :pattern "diagonal" :nh 25.0  :nc 0.010 :ah 18.0  :ac 0.22
    :title "Red Broadside" :kicker "ISSUE 11 // PRINT"
    :headline "Bold geometric print that refuses stillness."
    :subcopy "High-impact crimson anchors over crisp architectural paper."
    :cta "Next Print"}
   {:vibe "Space-age Apollo telemetry deck in deep midnight and phosphor mint"
    :system "reactor" :mode "dark"  :layout "terminal"   :pattern "grid"     :nh 195.0 :nc 0.020 :ah 166.0 :ac 0.19
    :title "Apollo Deck" :kicker "ORBITAL // NOMINAL"
    :headline "Flight-grade telemetry built for live change."
    :subcopy "Dense console cadence with emerald-mint lock indicators."
    :cta "Next Frame"}
   {:vibe "Nordic stoneware studio in soft linen gray and muted sage"
    :system "loom"    :mode "light" :layout "split-hero" :pattern "none"     :nh 140.0 :nc 0.010 :ah 162.0 :ac 0.14
    :title "Nordic Stoneware" :kicker "STUDIO // KILN"
    :headline "Restrained Scandinavian surfaces in cool linen."
    :subcopy "Quiet tonal steps and effortless legibility across every card."
    :cta "Explore Next"}
   {:vibe "High-fashion obsidian runway lookbook with vivid magenta flash"
    :system "ledger"  :mode "dark"  :layout "poster"     :pattern "none"     :nh 330.0 :nc 0.014 :ah 342.0 :ac 0.22
    :title "Obsidian Runway" :kicker "AUTUMN // LOOKBOOK"
    :headline "Stark editorial luxury lit by crimson-magenta."
    :subcopy "Razor-clean serif display set directly on pitch obsidian."
    :cta "Next Look"}
   {:vibe "Paprika and ochre printmaker workshop on warm alabaster"
    :system "pebble"  :mode "light" :layout "bento"      :pattern "dots"     :nh 55.0  :nc 0.018 :ah 30.0  :ac 0.21
    :title "Ochre Workshop" :kicker "PRESS // EDITION"
    :headline "Warm pigment and playful rounded geometry."
    :subcopy "Alabaster surfaces punctuated by sunlit paprika pills."
    :cta "Pull Proof"}
   {:vibe "Cybernetic drafting blueprint in Prussian navy and electric sky"
    :system "reactor" :mode "dark"  :layout "bento"      :pattern "grid"     :nh 242.0 :nc 0.030 :ah 222.0 :ac 0.20
    :title "Prussian Blueprint" :kicker "CAD-04 // VECTOR"
    :headline "Precision blueprint drafting in live silicon."
    :subcopy "Prussian drafting grids energized by crisp cyan-blue control points."
    :cta "Redraw"}])

(def DEFAULT-RECIPE
  (let [s (first SEED-VIBES)]
    {:system         (:system s)
     :mode           (:mode s)
     :neutral-hue    (:nh s)
     :neutral-chroma (:nc s)
     :accent-hue     (:ah s)
     :accent-chroma  (:ac s)
     :layout         "split-hero"
     :pattern        "grid"
     :name           (:title s)
     :kicker         (:kicker s)
     :headline       (:headline s)
     :subcopy        (:subcopy s)
     :cta-label      (:cta s)}))

;; ── Portable Math / String Helpers (Native + enchant-browser.wasm) ──────────

(defn- clamp-f [x lo hi] (max lo (min hi (double x))))

(defn- floor-num [x] (ec.math/floor (double x)))

(defn- wrap-deg [d]
  (let [x (double d)
        m (- x (* 360.0 (floor-num (/ x 360.0))))]
    (/ (double (int (floor-num (+ (* m 10.0) 0.5)))) 10.0)))

(defn- round3 [x]
  (/ (double (int (floor-num (+ (* (double x) 1000.0) 0.5)))) 1000.0))

(defn- str-lower [s]
  (lower-case (str (or s ""))))

(defn- find-substr
  "Portable substring index (native + enchant-browser.wasm without ec.str/index-of)."
  [haystack needle]
  (let [h  (str (or haystack ""))
        nd (str (or needle ""))
        hn (count h)
        nn (count nd)]
    (cond
      (= nn 0) 0
      (> nn hn) nil
      :else
      (let [lim (- hn nn)]
        (loop [i 0]
          (if (> i lim)
            nil
            (if (= (ec.str/subs h i (+ i nn)) nd)
              i
              (recur (+ i 1)))))))))

(defn- parse-float-val [s]
  (let [p (ec.str/parse-float s)]
    (cond (number? p) (double p)
          (and (some? p) (number? (first p))) (double (first p))
          :else nil)))

(defn- digit-char? [ch]
  (or (= ch "0") (= ch "1") (= ch "2") (= ch "3") (= ch "4")
      (= ch "5") (= ch "6") (= ch "7") (= ch "8") (= ch "9")))

(defn- parse-num-loose [s]
  (let [t (ec.str/trim (str (or s "")))
        n (count t)]
    (loop [i 0 started? false dot? false acc ""]
      (if (>= i n)
        (when (and (not= acc "") (not= acc "-") (not= acc "."))
          (parse-float-val acc))
        (let [ch (ec.str/subs t i (+ i 1))]
          (cond
            (digit-char? ch)                 (recur (+ i 1) true dot? (str acc ch))
            (and (= ch ".") (not dot?))      (recur (+ i 1) true true (str acc ch))
            (and (= ch "-") (not started?))  (recur (+ i 1) true dot? (str acc ch))
            started? (when (and (not= acc "-") (not= acc "."))
                       (parse-float-val acc))
            :else (recur (+ i 1) false false acc)))))))

(defn- strip-think [raw]
  (loop [cur (str (or raw ""))]
    (let [lo (str-lower cur)
          a  (find-substr lo "<think>")]
      (if (nil? a)
        cur
        (let [b (find-substr lo "</think>")]
          (if (and (some? b) (>= b a))
            (recur (str (ec.str/subs cur 0 a) (ec.str/subs cur (+ b 8) (count cur))))
            (ec.str/subs cur 0 a)))))))

(defn- strip-quotes [s]
  (let [t (ec.str/trim (str (or s "")))
        t (if (ec.str/ends-with? t ",") (ec.str/trim (ec.str/subs t 0 (- (count t) 1))) t)
        n (count t)]
    (if (and (>= n 2)
             (or (and (ec.str/starts-with? t "\"") (ec.str/ends-with? t "\""))
                 (and (ec.str/starts-with? t "'")  (ec.str/ends-with? t "'"))))
      (ec.str/trim (ec.str/subs t 1 (- n 1)))
      t)))

(defn- strip-bullet [line]
  (let [t (ec.str/trim line)
        n (count t)]
    (cond
      (ec.str/starts-with? t "- ") (ec.str/trim (ec.str/subs t 2 n))
      (ec.str/starts-with? t "* ") (ec.str/trim (ec.str/subs t 2 n))
      (ec.str/starts-with? t "• ") (ec.str/trim (ec.str/subs t 2 n))
      :else
      (let [dig-end (loop [i 0]
                      (if (and (< i n) (digit-char? (ec.str/subs t i (+ i 1))))
                        (recur (+ i 1))
                        i))]
        (if (and (> dig-end 0) (< dig-end n)
                 (let [sep (ec.str/subs t dig-end (+ dig-end 1))]
                   (or (= sep ".") (= sep ")"))))
          (ec.str/trim (ec.str/subs t (+ dig-end 1) n))
          t)))))

(defn- normalize-key [s]
  (-> s
      strip-quotes
      str-lower
      (ec.str/replace " " "")
      (ec.str/replace "-" "")
      (ec.str/replace "_" "")
      (ec.str/replace "*" "")))

(def ^:private KEY-ALIASES
  {"system"        :system
   "theme"         :system
   "mode"          :mode
   "neutralhue"    :neutral-hue
   "neutralchroma" :neutral-chroma
   "accenthue"     :accent-hue
   "accentchroma"  :accent-chroma
   "layout"        :layout
   "pattern"       :pattern
   "name"          :name
   "title"         :name
   "kicker"        :kicker
   "tag"           :kicker
   "headline"      :headline
   "subcopy"       :subcopy
   "subtitle"      :subcopy
   "cta"           :cta-label
   "ctalabel"      :cta-label})

(def ^:private NUMERIC-KEYS
  #{:neutral-hue :neutral-chroma :accent-hue :accent-chroma})

(defn- line->kv-entry
  "Parse a single cleaned LLM output line into `[key parsed-val]` or nil."
  [line]
  (let [idx (find-substr line ":")]
    (when (and (some? idx) (> idx 0))
      (let [rk (normalize-key (ec.str/subs line 0 idx))
            mk (get KEY-ALIASES rk)
            rv (strip-quotes (ec.str/subs line (+ idx 1) (count line)))]
        (when (and (some? mk) (not= rv "") (not= rv "{") (not= rv "}"))
          (if (contains? NUMERIC-KEYS mk)
            (when-let [num (parse-num-loose rv)] [mk num])
            [mk rv]))))))

(def ^:private recipe-line-xf
  "Single-pass transducer pipeline: strip bullets -> keep non-empty -> parse `[k v]`."
  (comp
    (map strip-bullet)
    (filter (fn [s] (not= s "")))
    (keep line->kv-entry)))

(defn parse-llm-recipe
  "Parse compact key: value lines (including numbered/bulleted/markdown/JSON
   variants) from the in-browser LLM into a raw Loom mutation recipe map
   using a single-pass transducer."
  [raw-text]
  (when (and (string? raw-text) (not= (ec.str/trim raw-text) ""))
    (let [cleaned (-> raw-text
                      strip-think
                      (ec.str/replace "\r\n" "\n")
                      (ec.str/replace "\r" "\n"))
          parsed  (transduce
                    recipe-line-xf
                    (fn
                      ([acc] acc)
                      ([acc kv] (assoc acc (nth kv 0) (nth kv 1))))
                    {}
                    (ec.str/split cleaned "\n"))]
      (when (>= (count parsed) 3)
        parsed))))

(defn- echoed-example? [s]
  (let [lo (str-lower (ec.str/trim (str (or s ""))))]
    (or (= lo "")
        (and (ec.str/starts-with? lo "<") (ec.str/ends-with? lo ">"))
        (ec.str/contains? lo "choose from")
        (ec.str/contains? lo "2-3 word")
        (ec.str/contains? lo "short uppercase")
        (ec.str/contains? lo "forest herbarium")
        (ec.str/contains? lo "field archive 09")
        (ec.str/contains? lo "living pages that adapt with every quiet")
        (ec.str/contains? lo "pressed botanical ink")
        (ec.str/contains? lo "deep abyssal")
        (ec.str/contains? lo "sonar deck 04")
        (ec.str/contains? lo "ocean trench below")
        (ec.str/contains? lo "bioluminescent cyan telemetry"))))

(defn- trim-word-safe [s max-len]
  (let [t (ec.str/trim s)]
    (if (<= (count t) max-len)
      t
      (let [cut   (ec.str/subs t 0 max-len)
            parts (ec.str/split cut " ")]
        (if (> (count parts) 1)
          (ec.str/join " " (subvec (vec parts) 0 (- (count parts) 1)))
          cut)))))

(defn- clean-text [v fallback max-len]
  (if (or (not (string? v)) (echoed-example? v))
    fallback
    (let [t (ec.str/trim v)]
      (if (= t "") fallback (trim-word-safe t max-len)))))

(defn- pick-enum [v allowed fallback]
  (if (not (string? v))
    fallback
    (let [lo    (str-lower (strip-quotes v))
          exact (some (fn [opt] (when (= opt lo) opt)) allowed)]
      (or exact
          (when (>= (count lo) 3)
            (some (fn [opt] (when (or (ec.str/contains? lo opt) (ec.str/contains? opt lo)) opt)) allowed))
          fallback))))

(defn seed->baseline-recipe [seed]
  (if (map? seed)
    {:system         (or (:system seed) "loom")
     :mode           (or (:mode seed) "dark")
     :neutral-hue    (or (:nh seed) 240.0)
     :neutral-chroma (or (:nc seed) 0.018)
     :accent-hue     (or (:ah seed) 210.0)
     :accent-chroma  (or (:ac seed) 0.19)
     :layout         (or (:layout seed) "split-hero")
     :pattern        (or (:pattern seed) "grid")
     :name           (or (:title seed) "Living System")
     :kicker         (or (:kicker seed) "LOOM // LIVE")
     :headline       (or (:headline seed) "A design system evolving in real time.")
     :subcopy        (or (:subcopy seed) "Perceptual OKLCH tones compiled and proved on every mutation.")
     :cta-label      (or (:cta seed) "Next Design")}
    DEFAULT-RECIPE))

(defn infer-hint-baseline
  "Derive a smart Loom fallback recipe for a free-form user vibe hint."
  [hint prev-recipe]
  (let [lo  (str-lower (str (or hint "")))
        hit (some (fn [s] (when (= (str-lower (:vibe s)) lo) s)) SEED-VIBES)]
    (if hit
      (seed->baseline-recipe hit)
      (let [sys  (cond
                   (or (ec.str/contains? lo "crt") (ec.str/contains? lo "terminal")
                       (ec.str/contains? lo "cyber") (ec.str/contains? lo "arcade")
                       (ec.str/contains? lo "mainframe") (ec.str/contains? lo "neon")) "reactor"
                   (or (ec.str/contains? lo "paper") (ec.str/contains? lo "swiss")
                       (ec.str/contains? lo "book") (ec.str/contains? lo "print")
                       (ec.str/contains? lo "editorial") (ec.str/contains? lo "kyoto")) "ledger"
                   (or (ec.str/contains? lo "pebble") (ec.str/contains? lo "glass")
                       (ec.str/contains? lo "soft") (ec.str/contains? lo "ceramic")
                       (ec.str/contains? lo "pastel")) "pebble"
                   :else (if (= (:system prev-recipe) "loom") "reactor" "loom"))
            mode (cond
                   (or (ec.str/contains? lo "light") (ec.str/contains? lo "paper")
                       (ec.str/contains? lo "cream") (ec.str/contains? lo "sun")
                       (ec.str/contains? lo "day") (ec.str/contains? lo "chalk")) "light"
                   (or (ec.str/contains? lo "dark") (ec.str/contains? lo "night")
                       (ec.str/contains? lo "midnight") (ec.str/contains? lo "crt")
                       (ec.str/contains? lo "neon") (ec.str/contains? lo "obsidian")
                       (ec.str/contains? lo "abyss")) "dark"
                   :else (if (= (:mode prev-recipe) "dark") "light" "dark"))]
        (assoc (or prev-recipe DEFAULT-RECIPE) :system sys :mode mode)))))

(defn sanitize-recipe
  "Clamp a parsed LLM recipe against Loom's valid systems, modes, OKLCH bounds,
   and layout/pattern enums, using the target seed baseline when fields are omitted."
  ([raw] (sanitize-recipe raw DEFAULT-RECIPE))
  ([raw baseline]
   (let [inp (if (map? raw) raw {})
         fb  (or baseline DEFAULT-RECIPE)
         rec {:system         (pick-enum (:system inp) SYSTEM-IDS (:system fb))
              :mode           (pick-enum (:mode inp) MODES (:mode fb))
              :neutral-hue    (wrap-deg (or (:neutral-hue inp) (:neutral-hue fb)))
              :neutral-chroma (round3 (clamp-f (or (:neutral-chroma inp) (:neutral-chroma fb)) 0.004 0.045))
              :accent-hue     (wrap-deg (or (:accent-hue inp) (:accent-hue fb)))
              :accent-chroma  (round3 (clamp-f (or (:accent-chroma inp) (:accent-chroma fb)) 0.10 0.24))
              :layout         (pick-enum (:layout inp) LAYOUTS (:layout fb))
              :pattern        (pick-enum (:pattern inp) PATTERNS (:pattern fb))
              :name           (clean-text (:name inp) (:name fb) 34)
              :kicker         (clean-text (:kicker inp) (:kicker fb) 40)
              :headline       (clean-text (:headline inp) (:headline fb) 86)
              :subcopy        (clean-text (:subcopy inp) (:subcopy fb) 160)
              :cta-label      (clean-text (:cta-label inp) (:cta-label fb) 18)}
         valid-count (+ (if (number? (:accent-hue inp)) 1 0)
                        (if (number? (:neutral-hue inp)) 1 0)
                        (if (and (string? (:system inp))
                                 (some (fn [s] (ec.str/contains? (str-lower (:system inp)) s)) SYSTEM-IDS))
                          1 0)
                        (if (and (string? (:name inp)) (not (echoed-example? (:name inp)))) 1 0)
                        (if (and (string? (:headline inp)) (not (echoed-example? (:headline inp)))) 1 0))]
     {:recipe rec :valid-count valid-count})))

;; ── Single-Pass Transducer Loom Compilation (Native + Browser WASM) ─────────

(defn build-loom-system [recipe]
  (let [base-sys (systems/by-id (:system recipe))
        mode-kw  (if (= (:mode recipe) "light") :light :dark)
        ah       (:accent-hue recipe)
        ac       (:accent-chroma recipe)
        tones0   (:tones base-sys)
        tones1   (assoc tones0
                        :accent {:hue ah :chroma ac}
                        :info   {:hue (wrap-deg (+ ah 165.0)) :chroma (round3 (clamp-f (* ac 0.72) 0.10 0.17))})]
    (assoc base-sys
           :mode    mode-kw
           :neutral {:hue (:neutral-hue recipe) :chroma (:neutral-chroma recipe)}
           :tones   tones1)))

(defn compile-vars-css
  "Wrap a compiled Loom CSS declaration block into a compact ~4.4 KB scoped
   override that cleanly supersedes the static precompiled `loom_base.css`."
  [recipe css-block]
  (let [sid  (or (:system recipe) "ledger")
        mode (or (:mode recipe) "light")]
    (str ":root,.bdm-shell[data-theme=" sid "][data-mode=" mode "]{" css-block "}")))

(defn compile-mutation
  "Turn a sanitized Loom recipe into a complete, mathematically verified design
   payload in a SINGLE transducer pass via `ui.design.color/compile-mode` (~4.4 KB
   CSS override instead of ~50 KB full stylesheet, ~5x faster OKLCH settling)."
  [recipe meta-map]
  (let [sys      (build-loom-system recipe)
        mode-kw  (:mode sys)
        compiled (paint/compile-mode sys mode-kw)]
    {:recipe recipe
     :tokens (:tokens compiled)
     :css    (compile-vars-css recipe (:css-block compiled))
     :proof  (:summary compiled)
     :meta   (or meta-map {})}))

;; ── Diverse Seed Picker & 1-Shot Alternating-Chat Prompt Builder ────────────

(def ^:private ONE-SHOT-LIGHT
  (ec.str/join "\n"
    ["system: ledger"
     "mode: light"
     "neutralHue: 82"
     "neutralChroma: 0.014"
     "accentHue: 152"
     "accentChroma: 0.16"
     "layout: editorial"
     "pattern: dots"
     "name: Forest Herbarium"
     "kicker: FIELD ARCHIVE 09"
     "headline: Living pages that adapt with every quiet visit."
     "subcopy: Pressed botanical ink paired with crisp editorial margins."
     "cta: Mutate Again"]))

(def ^:private ONE-SHOT-DARK
  (ec.str/join "\n"
    ["system: reactor"
     "mode: dark"
     "neutralHue: 222"
     "neutralChroma: 0.024"
     "accentHue: 196"
     "accentChroma: 0.20"
     "layout: terminal"
     "pattern: mesh"
     "name: Deep Abyssal"
     "kicker: SONAR DECK 04"
     "headline: Interfaces glowing from the ocean trench below."
     "subcopy: Bioluminescent cyan telemetry cut across dark marine slate."
     "cta: Dive Deeper"]))

(defn pick-diverse-seed
  "Pick a curated SEED-VIBES entry that avoids `exclude-vibes` and contrasts
   the last system/mode using single-pass transducers."
  [last-recipe seed-idx exclude-vibes]
  (let [ex-set    (set (or exclude-vibes []))
        want-mode (if (= (:mode last-recipe) "dark") "light" "dark")
        last-sys  (:system last-recipe)
        c1        (into []
                        (filter (fn [s]
                                  (and (not (contains? ex-set (:vibe s)))
                                       (= (:mode s) want-mode)
                                       (not= (:system s) last-sys))))
                        SEED-VIBES)
        pool      (if (> (count c1) 0)
                    c1
                    (let [c2 (into [] (filter (fn [s] (not (contains? ex-set (:vibe s))))) SEED-VIBES)]
                      (if (> (count c2) 0) c2 SEED-VIBES)))
        n         (int (or seed-idx 0))
        idx       (rem (if (< n 0) (- n) n) (count pool))]
    (nth pool idx)))

(defn pick-seed-vibe [prev-recipe seed-idx exclude-vibe]
  (:vibe (pick-diverse-seed prev-recipe seed-idx [exclude-vibe])))

(defn build-mutation-messages
  [{:keys [previous-recipe target-seed seed-vibe user-hint visit-count single-turn?]}]
  (let [prev        (or previous-recipe DEFAULT-RECIPE)
        hint        (ec.str/trim (str (or user-hint "")))
        seed        (or target-seed
                        (when (= hint "") (pick-diverse-seed prev visit-count [])))
        direction   (if (not= hint "") hint (or seed-vibe (:vibe seed)))
        want-mode   (cond
                      (and seed (= hint "")) (:mode seed)
                      (= (:mode prev) "dark") "light"
                      :else "dark")
        want-dark?  (= want-mode "dark")
        want-sys    (when (and seed (= hint "")) (:system seed))
        want-layout (when (and seed (= hint "")) (:layout seed))
        visit       (or visit-count 1)
        alt-systems (into [] (filter (fn [s] (not= s (:system prev)))) SYSTEM-IDS)
        alt-layouts (into [] (filter (fn [l] (not= l (:layout prev)))) LAYOUTS)
        ex-prompt   (if want-dark?
                      "Design a Loom OKLCH theme for: Victorian botanical notebook on parchment. Reply ONLY with the 13 key: value lines."
                      "Design a Loom OKLCH theme for: Bioluminescent deep-sea sonar console. Reply ONLY with the 13 key: value lines.")
        ex-reply    (if want-dark? ONE-SHOT-LIGHT ONE-SHOT-DARK)
        target      (ec.str/join "\n"
                      [(str "Now design a brand-new Loom OKLCH theme for page design #" visit ".")
                       (str "Art direction: " direction ".")
                       (if want-sys
                         (str "Use system: " want-sys ", mode: " want-mode ", layout: " want-layout ".")
                         (str "Set mode: " want-mode ". Pick system from: " (ec.str/join ", " alt-systems)
                              ". Pick layout from: " (ec.str/join ", " alt-layouts) "."))
                       (str "Pick pattern from: " (ec.str/join ", " PATTERNS) ".")
                       "Choose original OKLCH neutralHue (0-360), neutralChroma (0.005-0.04), accentHue (0-360), accentChroma (0.12-0.23) matching the art direction."
                       "Write original name, kicker, headline, subcopy, and 2-word cta. Do NOT copy the example."
                       "Reply ONLY with the 13 key: value lines (no numbering, no markdown)."])]
    (if single-turn?
      [{:role "user" :content ex-prompt}
       {:role "assistant" :content ex-reply}
       {:role "user" :content target}]
      [{:role "system"
        :content "You are an avant-garde art director for Enchant Loom. Reply ONLY with 13 plain key: value lines using perceptual OKLCH hues and original copy."}
       {:role "user" :content ex-prompt}
       {:role "assistant" :content ex-reply}
       {:role "user" :content target}])))
