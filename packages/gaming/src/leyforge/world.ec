(ns gaming.leyforge.world
  "LEYFORGE: THE ARCANE AUTOMATON — Cel-Shaded Fantasy Factory World, Recipe DAG,
   Harmonic Elements, Tidal Ley-Seasons, and 6-Act / 18-Milestone (3.5-4.25h) Progression.

   Cited Inspirations:
   - Factorio & Shapez 2: belt logistics, multi-tier recipe DAGs, throughput scaling
   - Opus Magnum & Timberborn: Harmonic Ley-Resonance adjacency chords & Tidal Seasons
   - Satisfactory & Monument Valley: parabolic 3D Sky-Catapult item arcs across rivers
   - Into the Breach & Tenet: zero-copy `datom.db.multiverse` 60s Forecast & Chrono-Looms
   - Wind Waker, Tunic & Studio Ghibli: 3-band cel-shaded toon palette & ink outlines")

(def elements
  {:solar  {:name "Solar"  :color [1.00 0.74 0.22] :complements #{:aether :chrono} :clashes #{:lunar :void}}
   :lunar  {:name "Lunar"  :color [0.46 0.68 1.00] :complements #{:aether :chrono} :clashes #{:solar :void}}
   :aether {:name "Aether" :color [0.20 0.92 0.76] :complements #{:solar :lunar}   :clashes #{:void}}
   :void   {:name "Void"   :color [0.68 0.30 0.96] :complements #{:chrono}         :clashes #{:solar :lunar :aether}}
   :chrono {:name "Chrono" :color [1.00 0.88 0.48] :complements #{:solar :lunar :aether :void} :clashes #{}}})

(def seasons
  "4 Tidal Ley-Seasons cycling every ~150s (or accelerated via Forecast), creating
   visual mood shifts + real buffering & flux-engineering challenges."
  [{:id :golden-dawn
    :name "Golden Dawn"
    :desc "Solar veins yield +60% ore. Warm cel-shaded morning sun."
    :solar-mult 1.60 :lunar-mult 0.85 :belt-mult 1.00 :void-mult 0.90 :essence-mult 1.0
    :sky-top [0.16 0.44 0.86] :sky-horizon [1.00 0.84 0.56] :sun-col [1.28 1.06 0.76] :shadow-tint [0.24 0.30 0.52]}
   {:id :silver-moonrise
    :name "Silver Moonrise"
    :desc "Lunar veins yield +60% ore. Crisp indigo moonlight."
    :solar-mult 0.85 :lunar-mult 1.60 :belt-mult 1.00 :void-mult 1.15 :essence-mult 1.0
    :sky-top [0.06 0.14 0.36] :sky-horizon [0.34 0.52 0.84] :sun-col [0.84 0.96 1.24] :shadow-tint [0.10 0.16 0.34]}
   {:id :aether-bloom
    :name "Aether Bloom"
    :desc "Belts & Sky-Catapults surge to 1.8x speed under luminous pollen winds!"
    :solar-mult 1.05 :lunar-mult 1.05 :belt-mult 1.80 :void-mult 1.00 :essence-mult 1.15
    :sky-top [0.08 0.36 0.54] :sky-horizon [0.48 0.94 0.80] :sun-col [1.08 1.22 1.06] :shadow-tint [0.14 0.34 0.44]}
   {:id :eclipse-surge
    :name "Eclipse Surge"
    :desc "Void Condensers run at 2.0x and Ley-Spire awards 2.5x Essence!"
    :solar-mult 0.75 :lunar-mult 0.95 :belt-mult 1.25 :void-mult 2.00 :essence-mult 2.5
    :sky-top [0.12 0.06 0.24] :sky-horizon [0.92 0.32 0.44] :sun-col [1.26 0.66 0.58] :shadow-tint [0.18 0.10 0.28]}])

(def items
  "18 Resource & Arcane Artifact tiers forming a deep branching Factorio-style DAG."
  {:sunstone        {:name "Sunstone Ore"     :tier 0 :element :solar  :color [1.00 0.76 0.18] :essence 1}
   :mooniron        {:name "Mooniron Ore"     :tier 0 :element :lunar  :color [0.56 0.74 0.98] :essence 1}
   :aether-bloom    {:name "Aether Blossom"   :tier 0 :element :aether :color [0.22 0.95 0.74] :essence 2}
   :obsidian        {:name "Obsidian Shard"   :tier 0 :element :void   :color [0.58 0.26 0.88] :essence 3}
   :starlight       {:name "Starlight Core"   :tier 0 :element :chrono :color [0.98 0.92 0.55] :essence 6}
   ;; Tier 1 Refined
   :sun-ingot       {:name "Solar Ingot"      :tier 1 :element :solar  :color [1.00 0.62 0.10] :essence 3}
   :moon-plate      {:name "Lunar Plate"      :tier 1 :element :lunar  :color [0.72 0.84 1.00] :essence 3}
   :mana-thread     {:name "Mana Thread"      :tier 1 :element :aether :color [0.35 1.00 0.88] :essence 4}
   ;; Tier 2 Arcane Mechanisms
   :astral-gear     {:name "Astral Gear"      :tier 2 :element :solar  :color [0.98 0.80 0.34] :essence 9}
   :aether-vial     {:name "Aether Vial"      :tier 2 :element :aether :color [0.18 0.92 0.98] :essence 10}
   :void-glass      {:name "Void-Glass"       :tier 2 :element :void   :color [0.78 0.34 1.00] :essence 14}
   ;; Tier 3 Harmonic Precision
   :chrono-lens     {:name "Chrono-Lens"      :tier 3 :element :chrono :color [1.00 0.86 0.42] :essence 28}
   :flux-capacitor  {:name "Flux Capacitor"   :tier 3 :element :lunar  :color [0.40 0.86 1.00] :essence 26}
   :resonance-prism {:name "Resonance Prism"  :tier 3 :element :aether :color [0.96 0.52 0.94] :essence 48}
   ;; Tier 4 Grand Automata
   :sky-turbine     {:name "Sky-Turbine"      :tier 4 :element :solar  :color [1.00 0.72 0.26] :essence 54}
   :temporal-coil   {:name "Temporal Coil"    :tier 4 :element :chrono :color [1.00 0.95 0.62] :essence 85}
   :aether-engine   {:name "Aether Engine"    :tier 4 :element :aether :color [0.32 1.00 0.92] :essence 140}
   ;; Tier 5 Sovereign Finale
   :sovereign-crown {:name "Sovereign Crown"  :tier 5 :element :chrono :color [1.00 0.90 0.36] :essence 400}})

(def recipes
  "Canonical Recipe DAG: output -> {:inputs {item qty} :ticks craft-ticks :machine kind :element elem}."
  {:sun-ingot       {:inputs {:sunstone 1}                         :ticks 14 :machine :crucible  :element :solar}
   :moon-plate      {:inputs {:mooniron 1}                         :ticks 14 :machine :crucible  :element :lunar}
   :mana-thread     {:inputs {:aether-bloom 1}                     :ticks 16 :machine :crucible  :element :aether}
   :astral-gear     {:inputs {:sun-ingot 1 :moon-plate 1}          :ticks 22 :machine :crucible  :element :solar}
   :aether-vial     {:inputs {:mana-thread 1 :sun-ingot 1}         :ticks 24 :machine :crucible  :element :aether}
   :void-glass      {:inputs {:obsidian 1}                         :ticks 26 :machine :condenser :element :void :needs-dissonance? true}
   :chrono-lens     {:inputs {:astral-gear 1 :void-glass 1}        :ticks 32 :machine :crucible  :element :chrono}
   :flux-capacitor  {:inputs {:aether-vial 1 :moon-plate 1}        :ticks 30 :machine :crucible  :element :lunar}
   :resonance-prism {:inputs {:aether-vial 1 :chrono-lens 1}       :ticks 40 :machine :crucible  :element :aether}
   :sky-turbine     {:inputs {:astral-gear 1 :flux-capacitor 1}    :ticks 42 :machine :crucible  :element :solar}
   :temporal-coil   {:inputs {:chrono-lens 1 :starlight 1}         :ticks 48 :machine :chrono-loom :element :chrono}
   :aether-engine   {:inputs {:resonance-prism 1 :sky-turbine 1}   :ticks 56 :machine :crucible  :element :aether}
   :sovereign-crown {:inputs {:aether-engine 1 :temporal-coil 1 :resonance-prism 1}
                     :ticks 75 :machine :crucible :element :chrono}})

(def machines
  "11 Animated 3D Fantasy Machines with costs, elements, and roles."
  {:belt         {:name "Belt-Rune"           :key "1" :element :aether :cost 0  :unlock-act 1 :desc "Carries items smoothly along glowing stone runes (1.8x in Aether Bloom)."}
   :extractor    {:name "Ley-Extractor"       :key "2" :element :solar  :cost 5  :unlock-act 1 :desc "Extracts raw crystals from resource veins; inherits vein element."}
   :crucible     {:name "Alchemical Crucible" :key "3" :element :solar  :cost 10 :unlock-act 1 :desc "Forges 1- or 2-input arcane recipes (auto-detects recipe from inputs!)."}
   :splitter     {:name "Runic Splitter"      :key "4" :element :aether :cost 8  :unlock-act 1 :desc "Alternates incoming items evenly across Left, Forward, and Right outputs."}
   :tuning-pylon {:name "Tuning Fork Pylon"   :key "5" :element :aether :cost 15 :unlock-act 2 :desc "NOVEL: Creates Harmonic Resonance Chords (+60%..+150% speed) with adjacent machines!"}
   :condenser    {:name "Dissonance Condenser":key "6" :element :void   :cost 25 :unlock-act 2 :desc "NOVEL: Harvests clashing Solar/Lunar dissonance nearby to forge Void-Glass!"}
   :catapult     {:name "Sky-Catapult"        :key "7" :element :solar  :cost 20 :unlock-act 3 :desc "NOVEL: Launches items in parabolic 3D arcs 5 tiles OVER belts & rivers!"}
   :catcher      {:name "Catcher Bowl"        :key "8" :element :lunar  :cost 12 :unlock-act 3 :desc "Catches airborne items from Sky-Catapults and feeds outgoing belts."}
   :silo         {:name "Flux Reservoir Silo" :key "9" :element :lunar  :cost 18 :unlock-act 4 :desc "NOVEL: Buffers 32 items across Tidal Season droughts and auto-releases smoothly."}
   :chrono-loom  {:name "Chrono-Loom"         :key "0" :element :chrono :cost 40 :unlock-act 5 :desc "NOVEL: Duplicates items from 10s in the future (fulfill Temporal Debt before loop closes!)."}
   :spire        {:name "Central Ley-Spire"   :key "-" :element :chrono :cost 0  :unlock-act 1 :desc "Heart of the sanctuary: accepts items from all 4 sides to complete Milestones."}})

(def milestones
  "6-Act, 18-Milestone Campaign architected for 3.5-4.25 hours (210-255 minutes)
   of continuous Csikszentmihalyi Flow & White-Hat-dominant Octalysis progression."
  [;; ── ACT I: AWAKENING FORGE (0 - 25 min · Discovery & Onboarding) ──
   {:id :m1-first-spark :act 1 :act-name "Act I · Awakening Forge"
    :title "1. First Solar Spark" :phase :onboarding
    :lore "Light the first Crucible and feed Solar Ingots into the slumbering Ley-Spire."
    :requires {:sun-ingot 12} :unlocks [:splitter]
    :est-min 6.0 :complexity 1.8 :novelty 8.5 :skill-req 1.5 :challenge 2.0
    :mechanics #{:belt :extractor :crucible}}
   {:id :m2-silver-vein :act 1 :act-name "Act I · Awakening Forge"
    :title "2. Silver Mooniron" :phase :onboarding
    :lore "Tap the cobalt Mooniron veins and forge Lunar Plates alongside Solar Ingots."
    :requires {:sun-ingot 20 :moon-plate 16} :unlocks [:astral-gear]
    :est-min 9.0 :complexity 2.4 :novelty 7.8 :skill-req 2.1 :challenge 2.6
    :mechanics #{:belt :extractor :crucible :splitter}}
   {:id :m3-first-automaton :act 1 :act-name "Act I · Awakening Forge"
    :title "3. The First Astral Gear" :phase :onboarding
    :lore "Merge twin belts of Solar Ingots and Lunar Plates to craft interlocking Astral Gears."
    :requires {:astral-gear 18} :unlocks [:tuning-pylon :mana-thread]
    :est-min 11.0 :complexity 3.2 :novelty 8.4 :skill-req 2.8 :challenge 3.3
    :mechanics #{:belt :extractor :crucible :splitter :two-input}}

   ;; ── ACT II: HARMONIC ALCHEMY (25 - 65 min · Scaffolding I: Resonance & Dissonance!) ──
   {:id :m4-harmonic-chord :act 2 :act-name "Act II · Harmonic Alchemy"
    :title "4. Song of the Tuning Fork" :phase :scaffolding
    :lore "Place Tuning Fork Pylons beside Solar & Aether machines to awaken +100% Resonance Chords!"
    :requires {:astral-gear 30 :mana-thread 24} :unlocks [:aether-vial]
    :est-min 13.0 :complexity 4.1 :novelty 9.2 :skill-req 3.6 :challenge 4.1
    :mechanics #{:tuning-pylon :resonance-chord :aether-bloom}}
   {:id :m5-living-elixirs :act 2 :act-name "Act II · Harmonic Alchemy"
    :title "5. Bottled Aether" :phase :scaffolding
    :lore "Distill Mana Thread and Solar Ingots into glowing Aether Vials at resonant speed."
    :requires {:aether-vial 32} :unlocks [:condenser :void-glass]
    :est-min 13.0 :complexity 4.7 :novelty 8.1 :skill-req 4.2 :challenge 4.7
    :mechanics #{:tuning-pylon :resonance-chord :two-input}}
   {:id :m6-art-of-dissonance :act 2 :act-name "Act II · Harmonic Alchemy"
    :title "6. Harnessing Dissonance" :phase :scaffolding
    :lore "Intentionally clash Solar and Lunar lines beside a Dissonance Condenser to crystallize Void-Glass!"
    :requires {:void-glass 24 :aether-vial 30} :unlocks [:catapult :catcher :chrono-lens]
    :est-min 15.0 :complexity 5.5 :novelty 9.5 :skill-req 5.0 :challenge 5.4
    :mechanics #{:condenser :dissonance-harvest :tuning-pylon}}

   ;; ── ACT III: SKY-CATAPULT LOGISTICS (65 - 110 min · Scaffolding II: Parabolic 3D Airspace!) ──
   {:id :m7-crossing-the-river :act 3 :act-name "Act III · Sky-Catapult Logistics"
    :title "7. Flight Over the River" :phase :scaffolding
    :lore "Arc glowing Astral Gears & Void-Glass over the turquoise river using Sky-Catapults & Catcher Bowls!"
    :requires {:chrono-lens 28} :unlocks [:flux-capacitor]
    :est-min 14.0 :complexity 6.1 :novelty 9.4 :skill-req 5.7 :challenge 6.0
    :mechanics #{:catapult :catcher :river-crossing :condenser}}
   {:id :m8-aerial-weft :act 3 :act-name "Act III · Sky-Catapult Logistics"
    :title "8. The Aerial Loom" :phase :scaffolding
    :lore "Build multi-lane intersecting sky-arcs to supply Flux Capacitors without belt spaghetti."
    :requires {:flux-capacitor 36 :chrono-lens 24} :unlocks [:resonance-prism]
    :est-min 15.0 :complexity 6.7 :novelty 8.2 :skill-req 6.3 :challenge 6.6
    :mechanics #{:catapult :catcher :tuning-pylon :splitter}}
   {:id :m9-prismatic-chorus :act 3 :act-name "Act III · Sky-Catapult Logistics"
    :title "9. Prismatic Chorus" :phase :scaffolding
    :lore "Synthesize Resonance Prisms — the crystalline heart of every grand automaton."
    :requires {:resonance-prism 30} :unlocks [:silo :sky-turbine]
    :est-min 16.0 :complexity 7.2 :novelty 8.8 :skill-req 6.8 :challenge 7.1
    :mechanics #{:catapult :condenser :tuning-pylon :tier-3}}

   ;; ── ACT IV: TIDAL FLUX ENGINEERING (110 - 155 min · Mastering the 4 Seasons!) ──
   {:id :m10-tidal-buffers :act 4 :act-name "Act IV · Tidal Flux Engineering"
    :title "10. Weathering the Eclipse" :phase :scaffolding
    :lore "Build Flux Reservoir Silos so your Solar & Lunar smelters never starve during opposing seasons!"
    :requires {:sky-turbine 32 :flux-capacitor 45} :unlocks [:forecast-overclock]
    :est-min 15.0 :complexity 7.6 :novelty 9.0 :skill-req 7.2 :challenge 7.5
    :mechanics #{:silo :tidal-seasons :catapult :tuning-pylon}}
   {:id :m11-aether-rush :act 4 :act-name "Act IV · Tidal Flux Engineering"
    :title "11. Riding the Aether Bloom" :phase :scaffolding
    :lore "Exploit 1.8x Aether Bloom belt surges and 2.5x Eclipse Essence windows using Multiverse Forecast (T)!"
    :requires {:resonance-prism 45 :sky-turbine 40} :unlocks [:starlight-extraction]
    :est-min 15.0 :complexity 8.0 :novelty 8.7 :skill-req 7.6 :challenge 7.9
    :mechanics #{:silo :tidal-seasons :multiverse-forecast :catapult}}
   {:id :m12-starlight-veins :act 4 :act-name "Act IV · Tidal Flux Engineering"
    :title "12. Awakening Starlight" :phase :scaffolding
    :lore "Tap the outer sanctuary Starlight geodes and arc their radiance back to the central spire."
    :requires {:starlight 40 :resonance-prism 50} :unlocks [:chrono-loom :temporal-coil]
    :est-min 15.0 :complexity 8.3 :novelty 9.1 :skill-req 8.0 :challenge 8.2
    :mechanics #{:starlight :catapult :silo :tidal-seasons}}

   ;; ── ACT V: CHRONO-LOOM PARADOXES (155 - 200 min · Endgame Mechanics!) ──
   {:id :m13-borrowed-time :act 5 :act-name "Act V · Chrono-Loom Paradoxes"
    :title "13. Borrowed From Tomorrow" :phase :endgame
    :lore "Deploy Chrono-Looms to pull Temporal Coils from 10s in the future — close every temporal debt cleanly!"
    :requires {:temporal-coil 32} :unlocks [:aether-engine]
    :est-min 15.0 :complexity 8.8 :novelty 9.6 :skill-req 8.4 :challenge 8.7
    :mechanics #{:chrono-loom :temporal-debt :starlight :silo}}
   {:id :m14-harmonic-engine :act 5 :act-name "Act V · Chrono-Loom Paradoxes"
    :title "14. The Aether Engine" :phase :endgame
    :lore "Unite Sky-Turbines and Resonance Prisms into humming Aether Engines under triple-chord resonance."
    :requires {:aether-engine 28 :temporal-coil 28} :unlocks [:grand-overdrive]
    :est-min 16.0 :complexity 9.1 :novelty 8.8 :skill-req 8.7 :challenge 9.0
    :mechanics #{:chrono-loom :tuning-pylon :catapult :silo :tier-4}}
   {:id :m15-eclipse-symphony :act 5 :act-name "Act V · Chrono-Loom Paradoxes"
    :title "15. Eclipse Symphony" :phase :endgame
    :lore "Sustain simultaneous Chord Resonance, Dissonance Condensation, and Chrono-Loom balance across an Eclipse!"
    :requires {:aether-engine 42 :void-glass 80 :resonance-prism 60} :unlocks [:sovereign-crown]
    :est-min 16.0 :complexity 9.4 :novelty 9.1 :skill-req 9.0 :challenge 9.3
    :mechanics #{:chrono-loom :condenser :tidal-seasons :multiverse-forecast}}

   ;; ── ACT VI: THE SOVEREIGN LEY-SPIRE (200 - 245 min · Grand Mastery Finale!) ──
   {:id :m16-first-crown :act 6 :act-name "Act VI · The Sovereign Ley-Spire"
    :title "16. First Sovereign Crown" :phase :endgame
    :lore "Assemble the 3-input masterpiece: Aether Engine + Temporal Coil + Resonance Prism!"
    :requires {:sovereign-crown 12} :unlocks [:ascension-badge]
    :est-min 14.0 :complexity 9.6 :novelty 9.4 :skill-req 9.2 :challenge 9.5
    :mechanics #{:sovereign-crown :chrono-loom :catapult :silo :tuning-pylon}}
   {:id :m17-astral-megafactory :act 6 :act-name "Act VI · The Sovereign Ley-Spire"
    :title "17. Megafactory of Light" :phase :endgame
    :lore "Scale your valley to steady-state Sovereign Crown automation across all 4 Tidal Seasons."
    :requires {:sovereign-crown 32 :aether-engine 50} :unlocks [:zenith-spire]
    :est-min 15.0 :complexity 9.8 :novelty 8.9 :skill-req 9.5 :challenge 9.7
    :mechanics #{:sovereign-crown :tidal-seasons :multiverse-forecast :chrono-loom}}
   {:id :m18-ascension :act 6 :act-name "Act VI · The Sovereign Ley-Spire"
    :title "18. Ascension of the Ley-Spire" :phase :endgame
    :lore "Ignite the eternal cel-shaded beacon across the sky-sea — master of Arcane Automation!"
    :requires {:sovereign-crown 60 :temporal-coil 60 :aether-engine 60} :unlocks [:master-architect]
    :est-min 16.0 :complexity 10.0 :novelty 9.7 :skill-req 9.7 :challenge 9.9
    :mechanics #{:sovereign-crown :chrono-loom :catapult :condenser :tuning-pylon :silo :tidal-seasons}}])

(def grid-w 20)
(def grid-h 14)

(defn default-world-map
  "Generate the lush 20x14 floating fantasy valley with a winding turquoise river,
   5 elemental resource vein clusters, decorative Ghibli trees, and Central Ley-Spire."
  []
  (let [river-xs {0 11, 1 11, 2 11, 3 10, 4 10, 5 10, 6 10, 7 11, 8 11, 9 12, 10 12, 11 12, 12 12, 13 12}
        veins {[2 3] :sunstone, [2 4] :sunstone, [3 3] :sunstone, [3 4] :sunstone
               [2 9] :mooniron, [2 10] :mooniron, [3 9] :mooniron, [3 10] :mooniron
               [6 2] :aether-bloom, [7 2] :aether-bloom, [6 11] :aether-bloom, [7 11] :aether-bloom
               [14 3] :obsidian, [15 3] :obsidian, [14 4] :obsidian
               [16 9] :starlight, [17 9] :starlight, [16 10] :starlight}
        trees #{[0 0] [1 0] [0 1] [18 0] [19 0] [19 1] [0 12] [0 13] [1 13]
                [18 13] [19 12] [19 13] [5 0] [8 13] [14 0] [15 13] [18 6] [1 6]}]
    {:width grid-w
     :height grid-h
     :spire [8 6]
     :river (vec (for [[z x] river-xs] [x z]))
     :river-set (set (for [[z x] river-xs] [x z]))
     :veins veins
     :trees (vec trees)}))
