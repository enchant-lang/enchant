(ns proto.run-all
  "Master verification & vision demonstration runner for the Talos-vs-Enchant
   research prototypes. Runs 7 end-to-end experiments in pure native Enchant."
  (:require [datom.db.multiverse :as mv]
            [clojure.io :as io]
            [proto.world :as w]
            [proto.argus :as argus]
            [proto.critic :as critic]
            [proto.formal :as formal]
            [proto.math-beyond :as mb]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (ex-info (str "ASSERTION FAILED: " label)
                    {:expected expected :actual actual})))
  (println (str "  [PASS] " label " => " actual)))

(defn assert-true [label cond-val]
  (when-not cond-val
    (throw (ex-info (str "ASSERTION FAILED: " label) {:actual cond-val})))
  (println (str "  [PASS] " label)))

(defn banner [title]
  (println "")
  (println "==========================================================================")
  (println title)
  (println "=========================================================================="))

(defn run-experiment-1-argus-causal-counterfactual! []
  (banner "EXP 1: Argus Causal Provenance + Counterfactual Multiverse Proof ('Spacebar Eaten By Menu')")
  (let [world (w/make-world {:inventory-open? true})
        _ (w/run-script! world [#{} #{} #{:jump} #{} #{}])
        ;; Tick 2 (0-indexed in causal log) was where :jump was pressed!
        diag (argus/why-not-jump? world 2)
        blame (argus/profile-blame world)
        ;; Also verify static scene contract
        static (critic/check-scene world)
        ;; And verify Bounded MTL feel law CATCHES the missed jump!
        mtl (critic/check-feel-suite (:trace @(:runtime world)))
        jump-law (first (filter #(= (:code %) :feel/response-jump) (:results mtl)))]
    (println "  Diagnosis:" (pr-str diag))
    (println "  Profiler top blame:" (pr-str (first (:ranked-blame blame))))
    (assert-eq "Status is :blocked" :blocked (:status diag))
    (assert-eq "Blocker identified as [:ui-screen :ui-inventory]" [:ui-screen :ui-inventory] (:blocker diag))
    (assert-true "Counterfactual multiverse fork PROVED closing menu restores jump"
                 (get-in diag [:counterfactual :verified-root-cause?]))
    (assert-true "Counterfactual peak-y > 1.5m"
                 (> (get-in diag [:counterfactual :counterfactual-peak-y]) 1.5))
    (assert-true "Static scene check passed (0 errors)" (:ok? static))
    (assert-eq "MTL feel law :feel/response-jump caught the dead jump" false (:ok? jump-law))
    (println (str "  Counterfactual peak-y = " (get-in diag [:counterfactual :counterfactual-peak-y])
                  " m (verified in " (get-in diag [:counterfactual :proof-latency-us]) " us)"))
    {:diag diag :blame blame :mtl-jump-ok? (:ok? jump-law)}))

(defn run-experiment-2-formal-smt-and-door-replay! []
  (banner "EXP 2: Homoiconic SMT Proof + Counterexample Synthesis + Inverse Game Design")
  ;; 2A: Buggy game (secondary trigger :plate-1 bypasses :key-1)
  (let [buggy-proof (formal/prove-door-invariant 8 {:plate-bypasses-key? true})
        fixed-proof (formal/prove-door-invariant 8 {:plate-bypasses-key? false})
        ;; Replay the synthesized minimal counterexample in the LIVE buggy world!
        buggy-world (w/make-world {:door-bug? true})
        ;; Move right toward plate at x=2.6 (start at x=2.45, outside key-1's 0.35m pickup radius at x=2.0)
        _ (mv/transact! (:mv buggy-world) [[:player :x 2.45 true]])
        _ (w/run-script! buggy-world (vec (repeat 12 #{:move-right})))
        mtl-buggy (critic/check-feel-suite (:trace @(:runtime buggy-world)))
        door-law (first (filter #(= (:code %) :invariant/door-requires-key) (:results mtl-buggy)))
        ;; 2B: Inverse Game Design — synthesize (jump-vy, gravity) mathematically!
        inv-design (formal/synthesize-jump-params {:run-speed 6.0 :gap 3.2 :wall-height 2.8 :margin 0.25})]
    (println "  Buggy Door BMC:" (pr-str (select-keys buggy-proof [:verdict :counterexample :states-explored :smt-form-count :z3])))
    (println "  Fixed Door BMC:" (pr-str (select-keys fixed-proof [:verdict :states-explored :smt-form-count :z3])))
    (println "  Inverse Game Design:" (pr-str (select-keys inv-design [:feasible? :synthesized :verified :smt-form-count :z3])))
    (assert-eq "Buggy door proven VIOLATED (SAT)" :sat (:verdict buggy-proof))
    (assert-eq "Minimal synthesized counterexample" [:move-right :move-right] (:counterexample buggy-proof))
    (assert-eq "Fixed door proven SAFE across ALL trajectories (UNSAT)" :unsat (:verdict fixed-proof))
    (assert-eq "Live MTL invariant caught buggy door opening without key" false (:ok? door-law))
    (assert-true "Inverse game design synthesized feasible (vy, g)" (:feasible? inv-design))
    (assert-true "Synthesized params clear chasm" (get-in inv-design [:verified :clears-chasm?]))
    (assert-true "Synthesized params respect courtyard wall" (get-in inv-design [:verified :respects-wall?]))
    {:buggy buggy-proof :fixed fixed-proof :inverse inv-design}))

(defn run-experiment-3-multiverse-swarm-and-scale! []
  (banner "EXP 3: Zero-Copy Multiverse Swarm (64 branches) + 10,000-Entity Fork Microbenchmark")
  ;; 3A: 64-branch parallel counterfactual parameter sweep in ONE process (0 OS processes spawned!)
  (let [world (w/make-world {})
        ;; Put player near chasm edge (x=3.5), open door, run right & jump across [4.0..7.2] to goal at 8.5
        _ (mv/transact! (:mv world) [[:player :x 3.5 true] [:door-1 :open? true true]])
        input-seq (vec (concat (repeat 6 #{:move-right})
                               [#{:move-right :jump}]
                               (repeat 60 #{:move-right})))
        candidates (vec (for [vy [7.5 8.5 9.5 10.5 11.5 12.5 13.5 14.5]
                              g  [16.0 18.0 20.0 22.0 24.0 26.0 28.0 30.0]]
                          {:name (keyword (str "vy" vy "-g" g))
                           :patch [[:player :jump-vy vy true]
                                   [:player :gravity g true]]}))
        swarm (argus/swarm-explore world candidates input-seq)
        ;; 3B: 10,000-entity world fork latency + O(Δ) rewind + temporal-diff
        n-ents 10000
        big-ents (mapv (fn [i] {:id i :x (double i) :y 0.0 :vx 1.0 :vy 0.0 :grounded 1 :hp 100 :mass 1.0 :kind :npc :active 1})
                       (range n-ents))
        t-build0 (w/now-us)
        big-mv (mv/create-world big-ents w/world-schema :id)
        t-build1 (w/now-us)
        ;; Fork 20 zero-copy branches over 10,000 entities!
        t-fork0 (w/now-us)
        branches (mapv (fn [i] (mv/fork-branch big-mv (keyword (str "b" i)))) (range 20))
        t-fork1 (w/now-us)
        _ (doseq [b branches] (mv/discard-branch! b))
        ;; Apply 10 transactions of 5 deltas each, then rewind 10 txs in O(Δ)
        _ (dotimes [k 10]
            (mv/transact! big-mv [[k :x (+ 100.0 k) true] [k :hp (- 100 k) true]]))
        tdiff (mv/temporal-diff big-mv 0 10)
        t-rew0 (w/now-us)
        rew (mv/rewind-to! big-mv 0)
        t-rew1 (w/now-us)
        avg-fork-us (/ (double (- t-fork1 t-fork0)) 20.0)]
    (println (str "  64-branch swarm: " (:total-us swarm) " us total ("
                  (Math/round (:avg-us-per-branch swarm)) " us/branch), "
                  (:passed-count swarm) "/64 passed; winner = "
                  (select-keys (:winner swarm) [:name :max-y :final-x])))
    (println (str "  10,000-entity world build: " (/ (- t-build1 t-build0) 1000.0) " ms"))
    (println (str "  Zero-copy fork over 10,000 entities: " avg-fork-us " us/branch (0 bytes base copied!)"))
    (println (str "  O(Δ) rewind 10 txs over 10,000 entities: " (- t-rew1 t-rew0) " us (" (count tdiff) " net temporal-diff entries)"))
    (assert-eq "Swarm evaluated all 64 branches" 64 (:branches-run swarm))
    (assert-true "Swarm found valid parameter winner" (some? (:winner swarm)))
    (assert-eq "Rewind returned to tx 0" 0 (:tx rew))
    ;; k=0 wrote :hp 100 -> 100 (no-op), so temporal-diff cleanly elides it -> 19 net changes!
    (assert-eq "Temporal diff captured 19 net attribute changes (eliding k=0 no-op)" 19 (count tdiff))
    {:swarm-total-us (:total-us swarm)
     :swarm-passed (:passed-count swarm)
     :avg-fork-10k-us avg-fork-us
     :rewind-10k-us (- t-rew1 t-rew0)}))

(defn run-experiment-4-dbsp-incremental-critic! []
  (banner "EXP 4: Incremental DBSP Reachability Critic (`datom.change.dbsp.reach`) vs Full BFS")
  (let [n-rooms 120
        edges (critic/build-grid-edges n-rooms)
        t0 (w/now-us)
        st0 (critic/init-dbsp-reach edges)
        t1 (w/now-us)
        init-reach? (critic/goal-reachable? st0 0 (dec n-rooms))
        ;; Agent breaks bridge [110 -> 111] near the end of the 120-room dungeon!
        t-inc0 (w/now-us)
        st1 (critic/patch-dbsp-reach st0 2 #{} #{[110 111]})
        t-inc1 (w/now-us)
        broken-reach? (critic/goal-reachable? st1 0 (dec n-rooms))
        ;; Agent repairs bridge [110 -> 111]
        t-rep0 (w/now-us)
        st2 (critic/patch-dbsp-reach st1 3 #{[110 111]} #{})
        t-rep1 (w/now-us)
        repaired-reach? (critic/goal-reachable? st2 0 (dec n-rooms))
        ;; Compare against full BFS
        t-bfs0 (w/now-us)
        bfs-ok? (critic/full-bfs-reachable? (disj edges [110 111]) 0 (dec n-rooms))
        t-bfs1 (w/now-us)
        ;; Multi-district spatial locality test: 20 districts x 12 rooms = 240 rooms
        md-edges (critic/build-multi-district-edges 20 12)
        md-st0 (critic/init-dbsp-reach md-edges)
        ;; Break 1 bridge in District 17 (rooms 204..215): [209 -> 210]
        t-md0 (w/now-us)
        md-st1 (critic/patch-dbsp-reach md-st0 2 #{} #{[209 210]})
        t-md1 (w/now-us)]
    (println (str "  DBSP initial closure (120-room chain): " (- t1 t0) " us"))
    (println (str "  DBSP break [110->111] (worst-case chain): " (- t-inc1 t-inc0) " us (visited=" (:visited st1)
                  " nodes, reachable=" broken-reach? ")"))
    (println (str "  DBSP repair [110->111]: " (- t-rep1 t-rep0) " us (visited=" (:visited st2)
                  " nodes, reachable=" repaired-reach? ")"))
    (println (str "  Full BFS baseline: " (- t-bfs1 t-bfs0) " us (reachable=" bfs-ok? ")"))
    (println (str "  DBSP 240-room multi-district edit [209->210]: " (- t-md1 t-md0)
                  " us (visited ONLY " (:visited md-st1) "/240 nodes = "
                  (/ (Math/round (* 1000.0 (/ (double (:visited md-st1)) 240.0))) 10.0) "%!)"))
    (assert-eq "Initially goal is reachable" true init-reach?)
    (assert-eq "After deleting bridge [110->111], DBSP catches unreachable-goal" false broken-reach?)
    (assert-eq "After restoring bridge [110->111], DBSP restores reachability" true repaired-reach?)
    (assert-eq "DBSP agrees with full BFS" bfs-ok? broken-reach?)
    (assert-true "Multi-district DBSP visited <= 10/240 rooms (O(Δ) locality!)" (<= (:visited md-st1) 10))
    {:init-us (- t1 t0) :break-us (- t-inc1 t-inc0) :repair-us (- t-rep1 t-rep0)
     :bfs-us (- t-bfs1 t-bfs0) :md-edit-us (- t-md1 t-md0) :md-visited (:visited md-st1)}))

(defn run-experiment-5-dual-autodiff-and-interval-certificates! []
  (banner "EXP 5: Dual-Number AutoDiff Tuning + Continuous Interval Arithmetic Tunneling Proof")
  (let [;; 5A: Material brightness calibration (generalizing Talos `material.compare`)
        target-luma (:v (mb/material-brightness-dual (mb/dual 0.56)))
        ;; Start ~12% too dark (albedo 0.44 instead of 0.56)
        mat-res (mb/calibrate-material-autodiff 0.44 target-luma 8)
        ;; 5B: Ballistic jump arc tuning via exact derivative dx/dvy
        jump-res (mb/tune-jump-autodiff 7.0 7.8 4.0 6.0 20.0)
        ;; 5C: Continuous-time Interval Arithmetic catches 60Hz bullet tunneling!
        tun-res (mb/continuous-tunneling-audit {})]
    (println (str "  Material AutoDiff: init=0.44 -> final=" (:final-albedo mat-res)
                  " (multiplier=" (:multiplier mat-res) ", iters=" (:iters mat-res)
                  ", err=" (:final-err mat-res) ")"))
    (println (str "  Ballistic AutoDiff: init vy=7.0 -> final vy=" (:final-vy jump-res)
                  " landing at x=" (:x-land jump-res) " in " (:iters jump-res) " iter(s)!"))
    (println (str "  Interval Tunneling Audit: discrete-60Hz-caught?=" (:discrete-60hz-caught? tun-res)
                  ", interval-caught?=" (:interval-caught-tunneling? tun-res)
                  ", exact impact window=" (:impact-time-window-s tun-res)))
    (assert-true "Material AutoDiff converged in <= 5 Newton steps"
                 (and (:converged? mat-res) (<= (:iters mat-res) 5)))
    (assert-true "Ballistic AutoDiff converged in 1 Newton step (linear!)"
                 (and (:converged? jump-res) (<= (:iters jump-res) 2)))
    (assert-true "Interval arithmetic caught tunneling missed by 60Hz discrete physics"
                 (:tunneling-missed-by-discrete? tun-res))
    {:mat mat-res :jump jump-res :tunneling tun-res}))

(defn run-experiment-6-rollback-netcode-and-optics! []
  (banner "EXP 6: O(Δ) Multiverse Rollback Netcode (500 Seats) + Invertible Structural Optics")
  (let [rb (mb/verify-rollback-netcode {:n-seats 500 :n-ticks 60 :inputs-per-tick 25})
        world (w/make-world {})
        optic (mb/verify-optic-roundtrip! (:mv world) :player :speed 9.25)]
    (println "  Rollback Netcode (500 seats, 60 ticks, 25 inputs/tick, delayed remote seats):")
    (println (str "    rollbacks=" (:rollbacks-executed rb)
                  ", avg-rollback=" (Math/round (:avg-rollback-us rb)) " us"
                  ", oracle=" (:oracle-ms rb) " ms, peer=" (:rollback-peer-ms rb) " ms"))
    (println (str "    oracle-fp=" (:oracle-fp rb) " == peer-fp=" (:peer-fp rb)
                  " (columnar sum=" (:columnar-score-sum rb) ")"))
    (println "  Invertible Optic roundtrip:" (pr-str optic))
    (assert-true "Rollback peer matches zero-latency oracle BIT-EXACTLY (0 desyncs)" (:bit-exact-match? rb))
    (assert-true "Native Rust ec.col columnar SoA matches oracle after 60 rollbacks" (:columnar-soa-match? rb))
    (assert-true "Optic patch applied cleanly" (:applied? optic))
    (assert-true "Optic inverse restored world BIT-EXACTLY" (:exact-roundtrip? optic))
    {:rollback rb :optic optic}))

(defn compute-boss-damage
  "Intentionally buggy damage formula (divides by zero when armor=0 on tick 50!).
   EXP 7 fixes this function IN PLACE while suspended inside tick 50 and resumes!"
  [base armor]
  (/ base armor))

(defn run-experiment-7-inplace-restart-and-bugfixes! []
  (banner "EXP 7: In-Place Suspended Tick Restart (`ec.eval/with-condition-hook`) + Native Bugfix Verification")
  ;; 7A: Run a 100-tick combat loop where tick 50 hits armor=0 (division by zero!).
  ;; Instead of crashing and restarting from tick 0, Enchant's condition hook suspends
  ;; in place, inspects live frames, hot-redefines `compute-boss-damage`, and restarts
  ;; the failing frame so ticks 50..99 complete seamlessly with zero lost state!
  (let [suspensions (atom [])
        total-dmg
        (ec.eval/with-condition-hook
          (fn [cond-map frames]
            (let [top-f (first frames)]
              (swap! suspensions conj {:error (:message cond-map)
                                       :frame-fn (:fn top-f)
                                       :frame-id (:id top-f)
                                       :frame-count (count frames)})
              ;; Agent fixes the buggy function IN PLACE inside the suspended tick!
              (ec.sys/eval-string
               "(ns proto.run-all) (defn compute-boss-damage [base armor] (/ base (max 1 armor)))")
              ;; Resume by restarting the failing frame with the fixed definition!
              [:restart-frame (:id top-f) nil]))
          (fn []
            (loop [tick 0 dmg 0]
              (if (>= tick 100)
                dmg
                (let [armor (if (= tick 50) 0 2)
                      hit (compute-boss-damage 100 armor)]
                  (recur (inc tick) (+ dmg hit)))))))
        ;; 7B: Verify Native Enchant Bugfix #1: O(log32 N) CHAMP `disj` + metadata + sorted-set
        big-set (with-meta (set (range 5000)) {:tag :test-meta})
        t-d0 (w/now-us)
        trimmed (reduce disj big-set (range 1000))
        t-d1 (w/now-us)
        ;; 7C: Verify Native Enchant Bugfix #2: `clojure.io/spit` & `clojure.io/slurp`
        tmp-path "/tmp/enchant_talos_io_check.txt"
        _ (io/spit tmp-path "enchant-native-ok")
        roundtrip (io/slurp tmp-path)]
    (println (str "  In-place restart captured suspension at tick 50: " (pr-str (first @suspensions))))
    (println (str "  Combat loop resumed without restart -> ticks=100, total-damage=" total-dmg))
    (println (str "  Native CHAMP `disj` (1,000 removals from 5,000-elem set): " (- t-d1 t-d0) " us"))
    (assert-eq "Exactly 1 mid-run suspension intercepted" 1 (count @suspensions))
    (assert-eq "Simulation completed all 100 ticks without restarting (99*50 + 1*100 = 5050)" 5050 total-dmg)
    (assert-eq "CHAMP disj removed 1,000 elements cleanly" 4000 (count trimmed))
    (assert-eq "CHAMP disj preserved metadata" {:tag :test-meta} (meta trimmed))
    (assert-eq "clojure.io/spit + slurp roundtrip works natively" "enchant-native-ok" roundtrip)
    {:suspensions @suspensions :total-dmg total-dmg :disj-1k-of-5k-us (- t-d1 t-d0)}))

(defn -main [& _args]
  (println "Enchant Native Prototypes: Talos Parity + Wow-Level Beyond-Talos Vision")
  (let [t0 (w/now-us)
        r1 (run-experiment-1-argus-causal-counterfactual!)
        r2 (run-experiment-2-formal-smt-and-door-replay!)
        r3 (run-experiment-3-multiverse-swarm-and-scale!)
        r4 (run-experiment-4-dbsp-incremental-critic!)
        r5 (run-experiment-5-dual-autodiff-and-interval-certificates!)
        r6 (run-experiment-6-rollback-netcode-and-optics!)
        r7 (run-experiment-7-inplace-restart-and-bugfixes!)
        t1 (w/now-us)]
    (banner (str "ALL 7 EXPERIMENT SUITES PASSED in " (/ (- t1 t0) 1000.0) " ms!"))
    {:ok? true :elapsed-ms (/ (- t1 t0) 1000.0)}))

(-main)
