(ns gaming.dsl
  "Eidolon v0.3 Ergonomic Declarative Game-Authoring DSL.

   Designed so a human OR an AI agent can author a rich, visually stunning 3D
   diorama level with switches, timed resonance plates, gates, energy bridges,
   wind slipstreams, sun-portals, keys, vaults, sentinels, foliage, lanterns,
   waterfalls, par targets, and lore in ~18 lines of pure Enchant data!"
  (:require [clojure.string :as str]))

(def moods
  "6 curated painterly art-direction palettes inspired by Monument Valley, Tunic,
   Bellwater, Starfall Weald, Sunspire Aerie, and Celestial Sky Sanctuaries."
  {:sunspire-dawn
   {:name "Sunspire Dawn"
    :sky-zenith  [0.07 0.14 0.34]
    :sky-mid     [0.28 0.22 0.44]
    :sky-horizon [0.95 0.52 0.38]
    :sun-dir     [-0.55 0.56 -0.62]
    :sun-color   [1.22 0.96 0.72]
    :amb-sky     [0.22 0.28 0.48]
    :amb-ground  [0.14 0.10 0.16]
    :stone-top   [0.84 0.75 0.62]
    :stone-side  [0.54 0.44 0.39]
    :cliff-color [0.28 0.22 0.25]
    :wall-color  [0.74 0.63 0.52]
    :foliage-a   [0.88 0.24 0.44]
    :foliage-b   [0.98 0.52 0.64]
    :water-col   [0.04 0.56 0.68]
    :fog-color   [0.42 0.30 0.44]
    :fog-density 0.011
    :petal-color [1.0 0.62 0.76]}

   :bellwater-autumn
   {:name "Bellwater Autumn"
    :sky-zenith  [0.06 0.13 0.28]
    :sky-mid     [0.24 0.20 0.36]
    :sky-horizon [0.98 0.50 0.22]
    :sun-dir     [-0.62 0.48 -0.62]
    :sun-color   [1.30 0.88 0.52]
    :amb-sky     [0.18 0.24 0.42]
    :amb-ground  [0.16 0.10 0.08]
    :stone-top   [0.78 0.67 0.54]
    :stone-side  [0.48 0.38 0.32]
    :cliff-color [0.24 0.19 0.18]
    :wall-color  [0.66 0.54 0.44]
    :foliage-a   [0.86 0.16 0.08]
    :foliage-b   [0.96 0.48 0.08]
    :water-col   [0.04 0.48 0.56]
    :fog-color   [0.34 0.24 0.32]
    :fog-density 0.011
    :petal-color [1.0 0.46 0.12]}

   :golden-citadel
   {:name "Golden Citadel"
    :sky-zenith  [0.05 0.11 0.26]
    :sky-mid     [0.24 0.16 0.34]
    :sky-horizon [0.96 0.44 0.20]
    :sun-dir     [0.58 0.52 -0.62]
    :sun-color   [1.32 0.92 0.52]
    :amb-sky     [0.18 0.22 0.40]
    :amb-ground  [0.15 0.10 0.10]
    :stone-top   [0.84 0.74 0.56]
    :stone-side  [0.54 0.44 0.32]
    :cliff-color [0.26 0.20 0.18]
    :wall-color  [0.76 0.64 0.46]
    :foliage-a   [0.12 0.44 0.26]
    :foliage-b   [0.78 0.56 0.14]
    :water-col   [0.04 0.50 0.64]
    :fog-color   [0.32 0.22 0.30]
    :fog-density 0.011
    :petal-color [1.0 0.78 0.32]}

   :starfall-glade
   {:name "Starfall Glade"
    :sky-zenith  [0.02 0.06 0.14]
    :sky-mid     [0.05 0.15 0.24]
    :sky-horizon [0.12 0.38 0.42]
    :sun-dir     [-0.45 0.66 -0.58]
    :sun-color   [0.72 1.05 0.98]
    :amb-sky     [0.10 0.22 0.30]
    :amb-ground  [0.06 0.10 0.11]
    :stone-top   [0.48 0.56 0.54]
    :stone-side  [0.28 0.34 0.36]
    :cliff-color [0.13 0.18 0.20]
    :wall-color  [0.38 0.46 0.46]
    :foliage-a   [0.08 0.46 0.30]
    :foliage-b   [0.18 0.68 0.48]
    :water-col   [0.04 0.68 0.64]
    :fog-color   [0.08 0.20 0.26]
    :fog-density 0.012
    :petal-color [0.45 1.0 0.80]}

   :obsidian-eclipse
   {:name "Obsidian Eclipse"
    :sky-zenith  [0.04 0.04 0.14]
    :sky-mid     [0.20 0.10 0.30]
    :sky-horizon [0.96 0.36 0.22]
    :sun-dir     [-0.50 0.54 -0.66]
    :sun-color   [1.36 0.86 0.48]
    :amb-sky     [0.16 0.16 0.38]
    :amb-ground  [0.12 0.08 0.14]
    :stone-top   [0.72 0.64 0.60]
    :stone-side  [0.42 0.36 0.40]
    :cliff-color [0.18 0.15 0.22]
    :wall-color  [0.60 0.52 0.50]
    :foliage-a   [0.86 0.22 0.40]
    :foliage-b   [0.96 0.62 0.16]
    :water-col   [0.08 0.58 0.74]
    :fog-color   [0.28 0.16 0.30]
    :fog-density 0.011
    :petal-color [1.0 0.76 0.28]}

   :celestial-zenith
   {:name "Celestial Zenith"
    :sky-zenith  [0.04 0.10 0.30]
    :sky-mid     [0.14 0.24 0.52]
    :sky-horizon [0.96 0.78 0.44]
    :sun-dir     [-0.48 0.62 -0.62]
    :sun-color   [1.38 1.14 0.76]
    :amb-sky     [0.22 0.32 0.56]
    :amb-ground  [0.14 0.12 0.22]
    :stone-top   [0.88 0.86 0.82]
    :stone-side  [0.54 0.56 0.64]
    :cliff-color [0.22 0.26 0.38]
    :wall-color  [0.78 0.78 0.76]
    :foliage-a   [0.18 0.46 0.82] ;; sapphire-celestial & gold-leaf flora!
    :foliage-b   [0.98 0.76 0.24]
    :water-col   [0.08 0.66 0.92]
    :fog-color   [0.26 0.34 0.56]
    :fog-density 0.010
    :petal-color [1.0 0.88 0.48]}})

(defn parse-level
  "Compile a declarative ASCII + metadata level map into canonical Eidolon Level IR.
   Legend:
     '.' sandstone floor      ',' mossy garden terrace   '#' carved temple wall
     'T' raised tree planter  'L' sanctuary lantern      'A' grand temple archway
     '~' turquoise canal/fall ' ' open sky chasm         'P' player spawn
     '*' Sun-Core goal        '1'/'2'/'3' Sun-Switches   '4'/'5' Timed Switches (ch 1/2, 2.25s hold!)
     'a'/'b'/'c' Sun-Gates    'B'/'C'/'E' Energy Bridges (ch 1/2/3)
     'W' Wind-Slipstream Pad  'O'/'Q' Paired Sun-Portals (instant bidirectional warp!)
     'K' Floating Sun-Key     'D' Locked Vault Gate      'Z' Sentinel Laser Obelisk"
  [{:keys [id name subtitle chapter lore hint mood max-echoes par-echoes par-ticks tiles sentinels]
    :or {mood :sunspire-dawn max-echoes 2 sentinels [] chapter "Sanctuary" lore ""}}]
  (let [rows (vec tiles)
        h    (count rows)
        w    (apply max (map count rows))
        grid (atom [])
        spawn (atom nil)
        goal  (atom nil)
        switches (atom [])
        gates    (atom [])
        bridges  (atom [])
        keys-v   (atom [])
        vaults   (atom [])
        trees    (atom [])
        lanterns (atom [])
        arches   (atom [])
        waters   (atom [])
        windpads (atom [])
        portals  (atom [])
        sent-pos (atom [])]
    (dotimes [rz h]
      (let [line (nth rows rz)]
        (dotimes [rx w]
          (let [ch (if (< rx (count line)) (subs line rx (inc rx)) " ")
                base-kind (case ch
                            " " :void
                            "~" :water
                            "#" :wall
                            "T" :tree
                            "L" :lantern
                            "Z" :sentinel
                            "," :garden
                            "A" :arch
                            "W" :wind
                            "O" :portal
                            "Q" :portal
                            "B" :bridge
                            "C" :bridge
                            "E" :bridge
                            :floor)]
            (swap! grid conj {:x rx :z rz :kind base-kind :ch ch})
            (case ch
              "P" (reset! spawn [rx rz])
              "*" (reset! goal  [rx rz])
              "1" (swap! switches conj {:id (keyword (str "sw-1-" rx "-" rz)) :channel 1 :x rx :z rz :hold-ticks 0})
              "2" (swap! switches conj {:id (keyword (str "sw-2-" rx "-" rz)) :channel 2 :x rx :z rz :hold-ticks 0})
              "3" (swap! switches conj {:id (keyword (str "sw-3-" rx "-" rz)) :channel 3 :x rx :z rz :hold-ticks 0})
              "4" (swap! switches conj {:id (keyword (str "tsw-1-" rx "-" rz)) :channel 1 :x rx :z rz :hold-ticks 135 :timed? true})
              "5" (swap! switches conj {:id (keyword (str "tsw-2-" rx "-" rz)) :channel 2 :x rx :z rz :hold-ticks 135 :timed? true})
              "a" (swap! gates    conj {:id (keyword (str "gate-1-" rx "-" rz)) :channel 1 :x rx :z rz})
              "b" (swap! gates    conj {:id (keyword (str "gate-2-" rx "-" rz)) :channel 2 :x rx :z rz})
              "c" (swap! gates    conj {:id (keyword (str "gate-3-" rx "-" rz)) :channel 3 :x rx :z rz})
              "B" (swap! bridges  conj {:id (keyword (str "br-1-" rx "-" rz)) :channel 1 :x rx :z rz})
              "C" (swap! bridges  conj {:id (keyword (str "br-2-" rx "-" rz)) :channel 2 :x rx :z rz})
              "E" (swap! bridges  conj {:id (keyword (str "br-3-" rx "-" rz)) :channel 3 :x rx :z rz})
              "K" (swap! keys-v   conj {:id (keyword (str "key-" rx "-" rz)) :x rx :z rz})
              "D" (swap! vaults   conj {:id (keyword (str "vault-" rx "-" rz)) :x rx :z rz})
              "T" (swap! trees    conj {:x rx :z rz :variant (mod (+ (* rx 7) (* rz 13)) 3)})
              "L" (swap! lanterns conj {:x rx :z rz})
              "A" (swap! arches   conj {:x rx :z rz})
              "~" (swap! waters   conj {:x rx :z rz})
              "W" (swap! windpads conj {:id (keyword (str "wind-" rx "-" rz)) :x rx :z rz})
              "O" (swap! portals  conj {:id (keyword (str "portal-o-" rx "-" rz)) :pair :a :slot :in  :x rx :z rz})
              "Q" (swap! portals  conj {:id (keyword (str "portal-q-" rx "-" rz)) :pair :a :slot :out :x rx :z rz})
              "Z" (swap! sent-pos conj {:x rx :z rz})
              nil)))))
    (let [merged-sentinels
          (mapv (fn [idx sp]
                  (let [ov (get sentinels idx {})]
                    (merge {:id (keyword (str "sent-" (inc idx)))
                            :x (:x sp) :z (:z sp)
                            :dir (or (:dir ov) [0.0 1.0])
                            :sweep-amp (or (:sweep-amp ov) 0.0)
                            :sweep-speed (or (:sweep-speed ov) 0.0)
                            :range (or (:range ov) 8.5)}
                           ov)))
                (range (count @sent-pos))
                @sent-pos)]
      {:id id
       :name name
       :subtitle (or subtitle "")
       :chapter chapter
       :lore lore
       :hint (or hint "")
       :mood mood
       :palette (get moods mood (:sunspire-dawn moods))
       :max-echoes max-echoes
       :par-echoes (or par-echoes max-echoes)
       :par-ticks (or par-ticks 360)
       :width w
       :height h
       :tiles @grid
       :spawn (or @spawn [1 1])
       :goal  (or @goal  [(dec w) (dec h)])
       :switches @switches
       :gates @gates
       :bridges @bridges
       :keys @keys-v
       :vaults @vaults
       :trees @trees
       :lanterns @lanterns
       :arches @arches
       :waters @waters
       :windpads @windpads
       :portals @portals
       :sentinels merged-sentinels})))

(defn validate-level
  "Static contract critic over a compiled Eidolon level (checks spawn, goal,
   orphan gates/bridges, key-vault pairing, and portal pairing)."
  [lvl]
  (let [findings (atom [])
        sw-chans (set (map :channel (:switches lvl)))
        portal-o (filter #(= (:slot %) :in) (:portals lvl))
        portal-q (filter #(= (:slot %) :out) (:portals lvl))]
    (when-not (:spawn lvl)
      (swap! findings conj {:code :missing-spawn :severity :error}))
    (when-not (:goal lvl)
      (swap! findings conj {:code :missing-goal :severity :error}))
    (doseq [g (:gates lvl)]
      (when-not (contains? sw-chans (:channel g))
        (swap! findings conj {:code :orphan-gate :severity :error :entity (:id g)
                              :message (str "Gate " (:id g) " listens to channel " (:channel g) " with no switch")})))
    (doseq [b (:bridges lvl)]
      (when-not (contains? sw-chans (:channel b))
        (swap! findings conj {:code :orphan-bridge :severity :error :entity (:id b)})))
    (when (and (seq (:vaults lvl)) (empty? (:keys lvl)))
      (swap! findings conj {:code :vault-without-key :severity :error}))
    (when (not= (count portal-o) (count portal-q))
      (swap! findings conj {:code :unpaired-portal :severity :error
                            :message "Sun-Portals O and Q must be paired"}))
    {:ok? (empty? @findings) :findings @findings}))
