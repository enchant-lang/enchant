(ns gaming.levels.sunspire
  "ECHOES OF SUNSPIRE — 10-Level Escalating 3D Diorama Time-Cloning Campaign.

   Designed with Yu-kai Chou's 4 Octalysis Experience Phases + Enchant's
   `gaming.thrill` pacing formulas:
     [Phase 1: Discovery & Onboarding]
       I.    Dawn Terrace           (:sunspire-dawn)     — Sun-Switch + Sun-Gate (1 Echo)
       II.   Windward Steps         (:sunspire-dawn)     — Timed Switch (4) + Wind-Slipstreams (W)
     [Phase 2: Scaffolding & Mastery]
       III.  Bellwater Crossing     (:bellwater-autumn)  — Twin Waterfall Bridges (2-Echo relay + Wind!)
       IV.   The Sentinel's Gaze    (:golden-citadel)    — Shield of Light (Echo refracts laser!)
       V.    Twin Mirrors of Light  (:golden-citadel)    — Paired Sun-Portals (O <-> Q) + Echo Gate
       VI.   Starfall Sanctuary     (:starfall-glade)    — Sun-Key + Vault + Bridge + Sweeping Sentinel
       VII.  Ember Cascade          (:bellwater-autumn)  — Timed Bridges + Wind Rush + Sentinel!
     [Phase 3: Mastery & Endgame]
       VIII. Rift of Echoes         (:starfall-glade)    — Portal-Isolated Switch Relay + Key & Vault
       IX.   Citadel of Blades      (:obsidian-eclipse)  — Dual Sentinel Crossfire + Dual Shield Echoes
       X.    The Crown of Sunspire  (:celestial-zenith)  — 3-Echo Grand Celestial Symphony!"
  (:require [gaming.dsl :as dsl]))

;; I · Dawn Terrace — P=(4,3), 1=(5,1), a=(7,3), *=(11,3)
(def level-1
  (dsl/parse-level
    {:id :dawn-terrace
     :name "I · Dawn Terrace"
     :subtitle "Learn the Echo"
     :chapter "Act I · Awakening"
     :lore "Where the first Pilgrim split time upon the morning stones."
     :hint "Step onto Golden Switch (1), then press R to rewind and leave a Golden Echo holding the Sun-Gate open!"
     :mood :sunspire-dawn
     :max-echoes 2 :par-echoes 1 :par-ticks 155
     :tiles ["  ~TTTTTTT~   "
             " ~T#,1,#L#T~  "
             " ~T,.A.#..#T~ "
             "  L.P.,a.,.*T "
             " ~T,.,.#..#T~ "
             "  ~TTT~~~TTT~ "]}))

;; II · Windward Steps — P=(3,2), 4=(4,2) timed switch (ch1, 2.25s!), W=(5,2) wind boost, BBB=(6..8,2), W=(10,2), *=(13,2)
(def level-2
  (dsl/parse-level
    {:id :windward-steps
     :name "II · Windward Steps"
     :subtitle "Momentum & Resonance"
     :chapter "Act I · Awakening"
     :lore "Resonance plates hold their song for two breaths — ride the slipstream before the bridge fades!"
     :hint "Timed Switch (4) holds Bridge 1 for 2.25s after release! Ride Wind-Pad (W) across — or pair with an Echo!"
     :mood :sunspire-dawn
     :max-echoes 1 :par-echoes 0 :par-ticks 140
     :tiles [" ~TTTT~   ~TTTTT~ "
             "~T#L.#T~ ~T#L.L#T~"
             "~L.P4WBBB,.WA.,.*T"
             "~T,.,#T~ ~T#...#T~"
             " ~TTT~~   ~~TTTT~ "]}))

;; III · Bellwater Crossing — P=(3,2), 1=(3,1), BBB=(6..8,2), W=(9,2), 2=(11,1), CCC=(14..16,2), W=(17,2), *=(21,2)
(def level-3
  (dsl/parse-level
    {:id :bellwater-crossing
     :name "III · Bellwater Crossing"
     :subtitle "The Two-Echo Relay"
     :chapter "Act II · The Chasms"
     :lore "Autumn leaves drift over twin turquoise falls where only synchronized selves may cross."
     :hint "Echo #1 holds Switch (1) for Bridge 1. Ride Wind-Pad (W) to Switch (2), press R again, then sprint across BOTH bridges! (Hold SHIFT to fast-forward!)"
     :mood :bellwater-autumn
     :max-echoes 2 :par-echoes 2 :par-ticks 295
     :tiles [" ~TTT~   ~TTT~   ~TTT~ "
             "~T#1#T~ ~T#2#T~ ~T#L#T~"
             "~L.P.WBBB,.A.WCCC,.A.*T"
             "~T,.,T~ ~T,.,T~ ~T#L#T~"
             " ~TT~~   ~TT~~   ~TTT~ "]}))

;; IV · The Sentinel's Gaze — P=(4,2), Z=(7,0), shield=(7,1), A=(7,2), *=(12,2)
(def level-4
  (dsl/parse-level
    {:id :sentinels-gaze
     :name "IV · The Sentinel's Gaze"
     :subtitle "Shield of Light"
     :chapter "Act II · The Chasms"
     :lore "An ancient crimson eye bars the golden arch. Only light itself can fracture light."
     :hint "Step into the Sentinel's crimson beam (north lane) and press R! Your Golden Echo refracts the laser into sparks so you walk safely behind it!"
     :mood :golden-citadel
     :max-echoes 2 :par-echoes 1 :par-ticks 215
     :sentinels [{:dir [0.0 1.0] :range 7.0 :sweep-amp 0.0 :sweep-speed 0.0}]
     :tiles ["  ~TT##Z##TT~  "
             " ~T#L.....L#T~ "
             " ~T.P..A....*T "
             " ~T#,.###.,#T~ "
             "  ~TTT~~~TTT~  "]}))

;; V · Twin Mirrors of Light — P=(3,2), O=(3,1) -> Q=(9,1) (alcove with 1 at (10,1)!), a=(8,2), *=(13,2)
(def level-5
  (dsl/parse-level
    {:id :twin-mirrors
     :name "V · Twin Mirrors of Light"
     :subtitle "Sun-Portals Across Stone"
     :chapter "Act II · The Chasms"
     :lore "Paired amethyst archways fold the citadel in half — your Echo can stand where no door leads."
     :hint "Enter Sun-Portal (O) to warp into the sealed chamber (Q), step onto Switch (1), press R, then run straight through Gate (a)!"
     :mood :golden-citadel
     :max-echoes 2 :par-echoes 1 :par-ticks 185
     :tiles [" ~TTTTT~  ~TTTT~ "
             "~T#O#L####Q1#L#T~"
             "~L.P.,A.a.,W..,*T"
             "~T,.,L#~~~#L.,#T~"
             " ~TTTT~   ~TTTT~ "]}))

;; VI · Starfall Sanctuary — P=(3,2), 1=(3,1), K=(3,3), BBB=(7..9,2), Z=(14,0) sweeping, D=(16,2), *=(20,2)
(def level-6
  (dsl/parse-level
    {:id :starfall-sanctuary
     :name "VI · Starfall Sanctuary"
     :subtitle "Key, Bridge & Beam"
     :chapter "Act III · Twilight Glade"
     :lore "Beneath firefly boughs lies a vault sealed by starlight and patrolled by a restless eye."
     :hint "Send Echo #1 to Switch (1) for the bridge, grab Sun-Key (K), dash or shield past the sweeping Sentinel, and unlock Vault (D)!"
     :mood :starfall-glade
     :max-echoes 2 :par-echoes 2 :par-ticks 340
     :sentinels [{:dir [0.0 1.0] :range 5.5 :sweep-amp 0.14 :sweep-speed 1.10}]
     :tiles [" ~TTT##~   ~##Z##TT~  "
             "~T#1#L.~  ~T#...#L#T~ "
             "~L.P.,WBBB,.A...D.,.*T"
             "~T,K,L.~  ~T#L..#L#T~ "
             " ~TT~~~    ~~TTTTTTT~ "]}))

;; VII · Ember Cascade — P=(3,2), 4=(4,2) timed ch1, W=(5,2), BBB=(6..8,2), Z=(11,0) straight laser, 5=(12,1) timed ch2, CCC=(14..16,2), *=(20,2)
(def level-7
  (dsl/parse-level
    {:id :ember-cascade
     :name "VII · Ember Cascade"
     :subtitle "Fire & Velocity"
     :chapter "Act III · Twilight Glade"
     :lore "Every plate hums on borrowed time. Shield the Sentinel, then ride two burning slipstreams to the core!"
     :hint "Charge Timed Switch (4) + Wind-Pad (W) to cross Bridge 1, place a Shield Echo in the Sentinel's beam (north lane), then hit Timed Switch (5) & fly across Bridge 2!"
     :mood :bellwater-autumn
     :max-echoes 2 :par-echoes 1 :par-ticks 280
     :sentinels [{:dir [0.0 1.0] :range 5.5 :sweep-amp 0.0 :sweep-speed 0.0}]
     :tiles [" ~TTTT~   ~##Z###~  ~TTT~ "
             "~T#L.#T~ ~T#...5#T~ ~T#L#T~"
             "~L.P4WBBB,.A...WCCC,.A.*T  "
             "~T,.,#T~ ~T#L...#T~ ~T#L#T~"
             " ~TTT~~   ~~TTTTT~  ~TTT~ "]}))

;; VIII · Rift of Echoes — Isolated north portal island holds Switch (1)! P=(3,2), O=(3,1) -> Q=(11,1) with 1=(12,1), K=(3,3), BBB=(6..8,2), D=(11,2), *=(15,2)
(def level-8
  (dsl/parse-level
    {:id :rift-of-echoes
     :name "VIII · Rift of Echoes"
     :subtitle "The Isolated Sanctuary"
     :chapter "Act III · Twilight Glade"
     :lore "A switch rests on a severed spire no bridge reaches. Send your past self through the rift."
     :hint "Step into Sun-Portal (O) to warp to the isolated northern spire and hold Switch (1). Press R, grab Sun-Key (K), cross Bridge 1, and unlock Vault (D)!"
     :mood :starfall-glade
     :max-echoes 2 :par-echoes 1 :par-ticks 250
     :tiles [" ~TTTT~   ~TTTTT~  "
             "~T#O#L~  ~T#Q1#L#T~"
             "~L.P.,BBBW.A.D.,.*T"
             "~T,K,L~  ~T#L.#L#T~"
             " ~TTT~~   ~~TTTTT~ "]}))

;; IX · Citadel of Blades — Dual Sentinels at (8,0) and (11,0)! P=(3,2), K=(3,3), Z1=(8,0), Z2=(11,0), D=(14,2), *=(17,2)
(def level-9
  (dsl/parse-level
    {:id :citadel-of-blades
     :name "IX · Citadel of Blades"
     :subtitle "Twin Beams of Eclipse"
     :chapter "Act IV · Eclipse"
     :lore "Two crimson eyes guard the eclipse causeway. Forge twin Shields of Light to carve a path."
     :hint "Forge Echo #1 in the first crimson beam (col 8), Echo #2 in the second beam (col 11), then carry Sun-Key (K) safely behind BOTH Golden Shields through Vault (D)!"
     :mood :obsidian-eclipse
     :max-echoes 3 :par-echoes 2 :par-ticks 320
     :sentinels [{:dir [0.0 1.0] :range 5.5 :sweep-amp 0.0 :sweep-speed 0.0}
                 {:dir [0.0 1.0] :range 5.5 :sweep-amp 0.0 :sweep-speed 0.0}]
     :tiles [" ~TTT###Z##Z##TTT~ "
             "~T#L..........#L#T~"
             "~L.P.,W.A..A..D..*T"
             "~T,K,L##.##.##L.#T~"
             " ~TTTT~~TTT~~TTTT~ "]}))

;; X · The Crown of Sunspire — 3-Echo Celestial Grand Finale!
;; P=(3,2), 1=(3,1), K=(3,3), BBB=(7..9,2), W=(10,2), Z=(14,0), 2=(15,1), D=(17,2), CCC=(18..20,2), W=(21,2), *=(25,2)
(def level-10
  (dsl/parse-level
    {:id :grand-sunspire
     :name "X · The Crown of Sunspire"
     :subtitle "Three Echoes in Celestial Harmony"
     :chapter "Act IV · Eclipse"
     :lore "At the zenith of the sky-sea, three golden echoes converge to mend the Crown of Sunspire."
     :hint "Grand Finale: Echo #1 holds Bridge 1, Echo #2 shields the Sentinel beam, Echo #3 holds Switch (2), then ride the Wind-Pads with Sun-Key (K) through Vault (D)!"
     :mood :celestial-zenith
     :max-echoes 3 :par-echoes 3 :par-ticks 420
     :sentinels [{:dir [0.0 1.0] :range 6.0 :sweep-amp 0.0 :sweep-speed 0.0}]
     :tiles [" ~TTT#~~   ~##Z##~    ~TTT~ "
             "~T#1#L.~  ~T#..2#T~  ~T#L#T~"
             "~L.P.,ABBB,...A.,DCCCW.A.*T "
             "~T,K,L.~  ~T#L..#T~  ~T#L#T~"
             " ~TT~~~    ~~TTTT~    ~TTT~ "]}))

(def campaign
  [level-1 level-2 level-3 level-4 level-5
   level-6 level-7 level-8 level-9 level-10])

(def canonical-plans
  "Verified high-level semantic choreographies for all 10 sanctuaries.
   Used by `gaming.thrill` to compute real simulated Thrill Scores, Dead-Time %,
   and Octalysis profiles — and by `gaming_test.ec` to certify 100% solvability!"
  {:dawn-terrace       [[[:to 5 3] [:to-switch 1]]
                        [[:wait 16] [:to-goal]]]
   :windward-steps     [[[:to-goal]]]
   :bellwater-crossing [[[:to-switch 1]]
                        [[:wait 14] [:to 11 2] [:to-switch 2]]
                        [[:wait 85] [:to-goal]]]
   :sentinels-gaze     [[[:to 6 2] [:to 6 1] [:to 8 1]]
                        [[:wait 56] [:to-goal]]]
   :twin-mirrors       [[[:to-portal :in] [:to-switch 1]]
                        [[:wait 20] [:to-goal]]]
   :starfall-sanctuary [[[:to-switch 1]]
                        [[:wait 10] [:to 13 2] [:to 13 1] [:to 15 1]]
                        [[:to-key] [:to 3 2] [:wait 85] [:to-goal]]]
   :ember-cascade      [[[:to 12 2] [:to 12 1] [:to 14 1]]
                        [[:wait 65] [:to 15 2] [:to-switch 2] [:to 15 2] [:to-goal]]]
   :rift-of-echoes     [[[:to-portal :in] [:to-switch 1]]
                        [[:to-key] [:to 3 2] [:to-goal]]]
   :citadel-of-blades  [[[:to 7 2] [:to 7 1] [:to 9 1]]
                        [[:wait 20] [:to 10 2] [:to 10 1] [:to 12 1]]
                        [[:to-key] [:to 3 2] [:wait 60] [:to-goal]]]
   :grand-sunspire     [[[:to-switch 1]]
                        [[:wait 10] [:to 13 2] [:to 13 1] [:to 15 1]]
                        [[:wait 75] [:to 15 2] [:to-switch 2]]
                        [[:to-key] [:to 3 2] [:wait 105] [:to-goal]]]})

(defn by-id [id]
  (let [kw (if (keyword? id) id (keyword id))]
    (first (filter #(= (:id %) kw) campaign))))
