(ns gaming.thrill
  "Eidolon Mathematical Thrill Formula & Octalysis Sublimation Analyzer.

   Rates any compiled Eidolon level (and optional solution replay) using pure
   Enchant formulas across 5 quantitative dimensions:
     1. Spatial-Topological Tension (T_topo, 0..22): chasms, bridges, portals, gating depth
     2. Temporal Synergy & Anti-Dead-Time Density (T_sync, 0..24): active ratio,
        cooperative overlap, Haste Aura synergy, explicit dead-time penalty
     3. Kinetic Risk & Climax Entropy (T_risk, 0..20): Sentinel threats, laser shields,
        timed switches, wind-slipstreams, Shannon entropy of causal event cadence
     4. Causal 'Aha!' Chain Depth (T_aha, 0..20): cross-mechanic dependency chains
        extracted directly from `datom.db.multiverse`'s causal log
     5. Octalysis 8-Core-Drive Balance (T_oct, 0..14): Yu-kai Chou's White-Hat vs
        Black-Hat & Left-Brain vs Right-Brain balance sublimated into formal metrics!"
  (:require [gaming.dsl :as dsl]
            [gaming.engine :as eng]))

(defn- clamp01 [x] (ec.math/clamp (double x) 0.0 1.0))
(defn- round1 [x] (/ (double (int (+ 0.5 (* (double x) 10.0)))) 10.0))

(defn shannon-entropy
  "Shannon entropy H(X) = -sum(p_i * log2(p_i)) over a sequence of discrete event keys,
   powered by native `ec.math/log2`."
  [xs]
  (let [n (count xs)]
    (if (<= n 1)
      0.0
      (let [freqs (vals (frequencies xs))]
        (reduce (fn [acc c]
                  (let [p (/ (double c) (double n))]
                    (- acc (* p (ec.math/log2 p)))))
                0.0
                freqs)))))

(defn octalysis-profile
  "Compute Yu-kai Chou's 8 Core Drives (0..10 each) + White-Hat / Black-Hat &
   Left-Brain / Right-Brain balance directly from level structure and replay telemetry."
  [level replay]
  (let [echoes    (or (:echoes-used replay) (:par-echoes level) 1)
        has-sent? (boolean (seq (:sentinels level)))
        has-port? (boolean (seq (:portals level)))
        has-wind? (boolean (seq (:windpads level)))
        has-time? (boolean (some :timed? (:switches level)))
        has-key?  (boolean (seq (:keys level)))
        n-mech    (+ (if (seq (:gates level)) 1 0)
                     (if (seq (:bridges level)) 1 0)
                     (if has-sent? 1 0)
                     (if has-key? 1 0)
                     (if has-port? 1 0)
                     (if has-wind? 1 0)
                     (if has-time? 1 0))
        causal    (or (:causal-log replay) [])
        blocked?  (boolean (some #(= (:kind %) :echo-blocked-laser) causal))
        ;; 8 Core Drives (0.0 .. 10.0)
        cd1 (min 10.0 (+ 5.5 (if (seq (:lore level)) 2.5 0.0) (* 0.5 (min 4 echoes))))      ;; Epic Meaning & Calling
        cd2 (min 10.0 (+ 5.0 (* 1.2 n-mech) (if (:par-ticks level) 1.5 0.0)))               ;; Development & Accomplishment
        cd3 (min 10.0 (+ 4.5 (* 1.1 n-mech) (if has-port? 1.5 0.0) (if has-wind? 1.0 0.0))) ;; Empowerment of Creativity & Feedback
        cd4 (min 10.0 (+ 5.0 (* 1.5 (min 3 echoes))))                                       ;; Ownership (your Golden Echoes & Cloak)
        cd5 (min 10.0 (+ 4.0 (* 1.5 (min 3 echoes)) (if blocked? 2.5 0.0)))                 ;; Relatedness (cooperative self-play & sacrifice!)
        cd6 (min 10.0 (+ 3.0 (* 1.4 (:max-echoes level)) (if has-time? 2.8 0.0)))           ;; Scarcity & Impatience (echo budget + timers)
        cd7 (min 10.0 (+ 3.5 (* 1.15 n-mech) (if has-port? 1.2 0.0)))                       ;; Unpredictability & Curiosity
        cd8 (min 10.0 (+ 1.5 (* 2.8 (count (:sentinels level))) (if has-time? 1.8 0.0)))    ;; Loss & Avoidance (lasers & timed bridges)
        white-hat (/ (+ cd1 cd2 cd3) 3.0)
        black-hat (/ (+ cd6 cd7 cd8) 3.0)
        left-brain (/ (+ cd2 cd4 cd6) 3.0)
        right-brain (/ (+ cd3 cd5 cd7) 3.0)]
    {:cd1 (round1 cd1) :cd2 (round1 cd2) :cd3 (round1 cd3) :cd4 (round1 cd4)
     :cd5 (round1 cd5) :cd6 (round1 cd6) :cd7 (round1 cd7) :cd8 (round1 cd8)
     :white-hat (round1 white-hat)
     :black-hat (round1 black-hat)
     :left-brain (round1 left-brain)
     :right-brain (round1 right-brain)}))

(defn rate-level
  "Mathematically rate the thrill (0..100), dead-time %, Octalysis profile, and
   grade (`S+`, `S`, `A`, `B`, `C`) of any compiled Eidolon level (with optional
   verified `solution` map `{:echo-tapes ... :player-tape ...}`)."
  ([level] (rate-level level nil))
  ([level solution]
   (let [replay (when solution (eng/verify-solution! level solution))
         trace  (or (:trace replay) [])
         causal (or (:causal-log replay) [])
         n-ticks (max 1 (count trace))
         ;; 1. Spatial-Topological Tension (0..22)
         br-chans (count (distinct (map :channel (:bridges level))))
         gating   (+ (count (:gates level)) br-chans (count (:vaults level))
                     (count (:sentinels level)) (if (seq (:portals level)) 1 0))
         [sx sz]  (:spawn level)
         [gx gz]  (:goal level)
         span     (+ (abs (- gx sx)) (abs (- gz sz)))
         t-topo   (* 22.0 (clamp01 (+ (* 0.45 (/ (min 6.0 (double gating)) 6.0))
                                      (* 0.30 (/ (min 22.0 (double span)) 22.0))
                                      (* 0.25 (/ (min 3.0 (double (+ br-chans (if (seq (:portals level)) 1 0)))) 3.0)))))
         ;; 2. Temporal Choreography & Anti-Dead-Time Density (0..24)
         active-ticks (if (seq trace)
                        (count (filter #(or (:moving? %) (:echo-blocked? %) (seq (:channels %))) trace))
                        0)
         moving-ticks (if (seq trace) (count (filter :moving? trace)) 0)
         coop-ticks   (if (seq trace)
                        (count (filter #(or (and (pos? (:echo-count %))
                                                 (or (seq (:channels %)) (:echo-blocked? %) (:haste? %)))
                                            (seq (:channels %)))
                                       trace))
                        0)
         active-ratio (if (seq trace) (/ (double moving-ticks) (double n-ticks)) 0.72)
         dead-ratio   (- 1.0 active-ratio)
         coop-ratio   (if (seq trace) (/ (double coop-ticks) (double n-ticks)) 0.55)
         kinetic-bonus (if (or (seq (:windpads level)) (some :timed? (:switches level))) 0.14 0.0)
         t-sync       (* 24.0 (clamp01 (+ (* 0.46 active-ratio)
                                          (* 0.44 (min 1.0 (* coop-ratio 1.45)))
                                          kinetic-bonus
                                          (- (* 0.30 (max 0.0 (- dead-ratio 0.22)))))))
         ;; 3. Kinetic Risk & Climax Entropy (0..20)
         sent-n   (count (:sentinels level))
         wind-n   (count (:windpads level))
         timed-n  (count (filter :timed? (:switches level)))
         port-n   (if (seq (:portals level)) 1 0)
         ev-kinds (map :kind causal)
         ent      (if (seq ev-kinds) (shannon-entropy ev-kinds) (* 0.45 (+ sent-n wind-n timed-n port-n 1)))
         laser-sh (if (some #(= (:kind %) :echo-blocked-laser) causal) 1.0 0.0)
         t-risk   (* 20.0 (clamp01 (+ (* 0.26 (/ (min 2.0 (double sent-n)) 2.0))
                                      (* 0.24 laser-sh)
                                      (* 0.22 (/ (min 2.0 (double (+ wind-n timed-n port-n))) 2.0))
                                      (* 0.28 (/ (min 2.2 ent) 2.2)))))
         ;; 4. Causal 'Aha!' Chain Depth (0..20)
         uniq-ev  (if (seq ev-kinds)
                    (count (set ev-kinds))
                    (+ 1 (count (:switches level)) (count (:vaults level)) sent-n port-n))
         echoes-u (or (:echoes-used replay) (:par-echoes level) 1)
         t-aha    (* 20.0 (clamp01 (+ (* 0.65 (/ (min 5.0 (double uniq-ev)) 5.0))
                                      (* 0.35 (/ (min 3.0 (double (+ echoes-u (if (seq (:windpads level)) 0.5 0.0)))) 3.0)))))
         ;; 5. Octalysis White-Hat Dominant Balance (0..14)
         oct      (octalysis-profile level replay)
         wh       (:white-hat oct)
         bh       (:black-hat oct)
         ;; Peak score when White-Hat is strong (7..10) AND Black-Hat adds healthy tension (4..8) without dominating!
         wh-fit   (clamp01 (/ wh 8.8))
         bh-fit   (clamp01 (- 1.0 (/ (abs (- bh 5.8)) 5.8)))
         wh-lead  (if (>= wh (- bh 0.5)) 1.0 0.72)
         t-oct    (* 14.0 (* wh-lead (+ (* 0.65 wh-fit) (* 0.35 bh-fit))))
         total    (min 100.0 (+ t-topo t-sync t-risk t-aha t-oct))
         grade    (cond
                    (>= total 88.0) "S+"
                    (>= total 80.0) "S"
                    (>= total 70.0) "A"
                    (>= total 58.0) "B"
                    :else           "C")
         tips     (cond-> []
                    (> dead-ratio 0.28)
                    (conj (str "Dead time is " (int (* dead-ratio 100)) "% — add a Wind-Slipstream Pad (W) or Timed Switch (4) to accelerate pacing."))
                    (and (zero? sent-n) (zero? timed-n) (zero? wind-n))
                    (conj "Pure calm tutorial pacing — great for onboarding; add a kinetic element for higher thrill.")
                    (and (pos? sent-n) (zero? laser-sh) (some? replay))
                    (conj "Sentinel laser wasn't blocked by an Echo in this solution — consider rewarding a Shield-of-Light line."))]
     {:level-id (name (:id level))
      :name (:name level)
      :score (round1 total)
      :grade grade
      :dead-time-pct (round1 (* dead-ratio 100.0))
      :active-pct (round1 (* active-ratio 100.0))
      :coop-pct (round1 (* coop-ratio 100.0))
      :entropy (round1 ent)
      :verified? (boolean (:won? replay))
      :stars (or (:stars replay) 0)
      :breakdown {:topology (round1 t-topo)
                  :synergy (round1 t-sync)
                  :risk-entropy (round1 t-risk)
                  :aha-depth (round1 t-aha)
                  :octalysis (round1 t-oct)}
      :octalysis oct
      :suggestions tips})))

(defn choreograph
  "Compile high-level semantic timeline plans into exact 60 Hz input tapes by
   steering live inside `gaming.engine`.
   Supported commands:
     [:to x z]            - steer to tile (x, z)
     [:to-goal]           - steer to the level's Sun-Core (*)
     [:to-key]            - steer to the level's Sun-Key (K)
     [:to-switch ch]      - steer to Sun-Switch on channel `ch`
     [:to-portal slot]    - steer to Sun-Portal (:in or :out)
     [:wait ticks]        - hold empty input for `ticks`
     [:hold ticks ins]    - hold `ins` set for `ticks`"
  [level timeline-plans]
  (let [sess (eng/create-session level)
        n-plans (count timeline-plans)
        steer-to!
        (fn [tx tz limit]
          (let [gx (+ (double tx) 0.5)
                gz (+ (double tz) 0.5)]
            (loop [i 0]
              (let [p (get (:by-id @(:world/state (:mv sess))) :player)
                    dx (- gx (:x p))
                    dz (- gz (:z p))]
                (when (and (< i limit) (:alive? p) (not (:won? p))
                           (> (+ (* dx dx) (* dz dz)) 0.04))
                  (let [ins (cond-> #{}
                              (> dx  0.10) (conj :right)
                              (< dx -0.10) (conj :left)
                              (> dz  0.10) (conj :down)
                              (< dz -0.10) (conj :up))]
                    (eng/step! sess ins)
                    (recur (inc i))))))))
        run-plan!
        (fn [cmds]
          (doseq [cmd cmds]
            (case (first cmd)
              :wait (dotimes [_ (second cmd)] (eng/step! sess #{}))
              :hold (let [[_ ticks ins] cmd]
                      (dotimes [_ ticks] (eng/step! sess ins)))
              :to   (steer-to! (second cmd) (nth cmd 2) (or (nth cmd 3 nil) 380))
              :to-goal (let [[gx gz] (:goal level)] (steer-to! gx gz 420))
              :to-key  (when-let [k (first (:keys level))] (steer-to! (:x k) (:z k) 240))
              :to-switch (when-let [sw (first (filter #(= (:channel %) (second cmd)) (:switches level)))]
                           (steer-to! (:x sw) (:z sw) 360))
              :to-portal (when-let [pt (first (filter #(= (:slot %) (second cmd)) (:portals level)))]
                           (steer-to! (:x pt) (:z pt) 240)))))
        echo-tapes (atom [])]
    (dotimes [idx (dec n-plans)]
      (run-plan! (nth timeline-plans idx))
      (swap! echo-tapes conj (:current-tape @(:state sess)))
      (eng/rewind-and-clone! sess))
    (run-plan! (last timeline-plans))
    {:echo-tapes @echo-tapes
     :player-tape (:current-tape @(:state sess))}))

(defn rate-campaign
  "Rate an entire campaign of `[level canonical-solution]` pairs and return
   ordered thrill telemetry + pacing curve diagnostics."
  [level-solution-pairs]
  (let [ratings (mapv (fn [[lvl sol]] (rate-level lvl sol)) level-solution-pairs)
        avg (/ (reduce + 0.0 (map :score ratings)) (max 1 (count ratings)))
        avg-dead (/ (reduce + 0.0 (map :dead-time-pct ratings)) (max 1 (count ratings)))]
    {:levels ratings
     :avg-thrill (round1 avg)
     :avg-dead-time-pct (round1 avg-dead)
     :pacing-curve (mapv :score ratings)}))
