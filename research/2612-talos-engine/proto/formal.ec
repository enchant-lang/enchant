(ns proto.formal
  "Homoiconic Formal Verification, Counterexample Replay Synthesis, and Inverse Game Design.

   Uses Enchant's native `smt` namespace (SMT-LIB as quoted Enchant data — zero string
   concatenation!) together with:
   1. Real Z3 execution when `z3` is available on PATH (or via `/home/othman/.nix-profile/bin/z3`).
   2. A pure-Enchant exact symbolic/BFS bounded model checker + exact algebraic constraint
      solver as an always-available fallback so proofs run anywhere with zero external deps.

   Proves two things Talos's heuristic playtester cannot:
   - Universal safety (UNSAT) for the 'Key & Locked Door' benchmark across ALL possible
     input sequences of length <= k, and automatic synthesis of the MINIMAL replay
     counterexample when a secondary trigger bypasses the key check!
   - Inverse Game Design: synthesize exact `(jump-vy, gravity)` parameters satisfying
     simultaneous chasm-clearance and courtyard-wall-containment inequalities."
  (:require [smt :as smt]
            [clojure.string :as str]))

;; ---------------------------------------------------------------------------
;; 1. Homoiconic SMT-LIB Encoding (Enchant forms -> SMT-LIB via `smt/script`)
;; ---------------------------------------------------------------------------

(defn encode-door-bmc-smt
  "Encode bounded model checking (horizon `k` steps) of the Key & Locked Door
   game state machine as pure Enchant SMT-LIB data forms.
   Variables per step t:
     pos_t  : Int (0=spawn, 1=key, 2=plate, 3=door)
     key_t  : Bool (player holds key)
     open_t : Bool (door is open)
     act_t  : Int (0=wait, 1=right, 2=left, 3=interact)
   Checks whether there exists ANY trace where `open_k ∧ ¬key_k` (invariant violation!)."
  [k {:keys [plate-bypasses-key?]}]
  (let [decls (mapcat (fn [t]
                        [(smt/declare-const (smt/sym 'pos_ t) 'Int)
                         (smt/declare-const (smt/sym 'key_ t) 'Bool)
                         (smt/declare-const (smt/sym 'open_ t) 'Bool)
                         (smt/declare-const (smt/sym 'act_ t) 'Int)])
                      (range (inc k)))
        init [(smt/assert (list '= 'pos_0 0))
              (smt/assert (list '= 'key_0 false))
              (smt/assert (list '= 'open_0 false))]
        steps
        (mapcat
         (fn [t]
           (let [p0 (smt/sym 'pos_ t)  p1 (smt/sym 'pos_ (inc t))
                 k0 (smt/sym 'key_ t)  k1 (smt/sym 'key_ (inc t))
                 o0 (smt/sym 'open_ t) o1 (smt/sym 'open_ (inc t))
                 a  (smt/sym 'act_ t)]
             [(smt/assert (list 'and (list '>= a 0) (list '<= a 3)))
              ;; Position transition (0..3, blocked at 2 if door closed)
              (smt/assert
               (list '= p1
                     (list 'ite (list '= a 1)
                           (list 'ite (list 'and (list '= p0 2) (list 'not o0))
                                 2
                                 (list 'ite (list '< p0 3) (list '+ p0 1) 3))
                           (list 'ite (list '= a 2)
                                 (list 'ite (list '> p0 0) (list '- p0 1) 0)
                                 p0))))
              ;; Key pickup at pos=1 ONLY if player explicitly interacts at pos=1
              ;; (or skips over key via spawn-shortcut if tested; here pickup requires interact at pos=1)
              (smt/assert
               (list '= k1 (list 'or k0 (list 'and (list '= p0 1) (list '= a 3)))))
              ;; Door opening transition:
              ;;   - Proper rule: interact at pos=2 with key
              ;;   - Buggy rule: stepping on pressure plate (pos=2) opens door without key!
              (smt/assert
               (list '= o1
                     (if plate-bypasses-key?
                       (list 'or o0
                             (list 'and (list '= p0 2) (list '= a 3) k0)
                             (list '= p1 2))
                       (list 'or o0
                             (list 'and (list '= p0 2) (list '= a 3) k0)))))]))
         (range k))
        ;; Bad property: exists step t <= k where door is open AND player has no key!
        bad (smt/assert
             (apply list 'or
                    (map (fn [t]
                           (list 'and (smt/sym 'open_ t) (list 'not (smt/sym 'key_ t))))
                         (range (inc k)))))]
    (vec (concat [(list 'set-logic 'QF_LIA)]
                 decls
                 init
                 steps
                 [bad
                  '(check-sat)
                  '(get-model)]))))

(defn encode-inverse-jump-smt
  "Encode Inverse Game Design as pure Enchant QF_NRA SMT forms:
   Find `(jump_vy, gravity)` such that:
     1. Horizontal jump distance = 2 * run_speed * jump_vy / gravity >= gap + margin
     2. Apex height = jump_vy^2 / (2 * gravity) <= wall_height - margin
     3. Comfortable gravity: 15.0 <= gravity <= 25.0
     4. Reasonable jump speed: 5.0 <= jump_vy <= 14.0"
  [{:keys [run-speed gap wall-height margin]
    :or {run-speed 6.0 gap 3.2 wall-height 2.8 margin 0.25}}]
  (let [min-dist (+ gap margin)
        max-apex (- wall-height margin)]
    [(list 'set-logic 'QF_NRA)
     (smt/declare-const 'vy 'Real)
     (smt/declare-const 'g 'Real)
     (smt/assert (list '>= 'g 15.0))
     (smt/assert (list '<= 'g 25.0))
     (smt/assert (list '>= 'vy 5.0))
     (smt/assert (list '<= 'vy 14.0))
     ;; 2 * run_speed * vy >= min_dist * g  (clears chasm with safety margin)
     (smt/assert (list '>= (list '* 2.0 run-speed 'vy) (list '* min-dist 'g)))
     ;; vy * vy <= 2 * g * max_apex         (cannot clear courtyard wall!)
     (smt/assert (list '<= (list '* 'vy 'vy) (list '* 2.0 'g max-apex)))
     '(check-sat)
     '(get-model)]))

;; ---------------------------------------------------------------------------
;; 2. Optional Real Z3 Runner
;; ---------------------------------------------------------------------------

(defn try-run-z3
  "Attempt to invoke `z3` on `smt-text` via `ec.sys/cmd`.
   Returns `{:available? true :status :sat|:unsat :raw ...}` or `{:available? false}`."
  [smt-text]
  (let [tmp "/tmp/enchant_talos_smt.smt2"]
    (ec.io.files/write tmp smt-text)
    (let [res (try
                (ec.sys/cmd "z3" [tmp])
                (catch _
                  (try
                    (ec.sys/cmd "/home/othman/.nix-profile/bin/z3" [tmp])
                    (catch _ nil))))]
      (if (and (vector? res) (>= (count res) 2) (string? (nth res 0)))
        (let [out (str/trim (nth res 0))
              first-line (first (str/split-lines out))]
          (if (or (= first-line "sat") (= first-line "unsat"))
            {:available? true
             :status (if (= first-line "sat") :sat :unsat)
             :raw out}
            {:available? false :raw out}))
        {:available? false}))))

;; ---------------------------------------------------------------------------
;; 3. Pure-Enchant Exact Bounded Model Checker (Always Available, Exhaustive!)
;; ---------------------------------------------------------------------------

(def action-names [:wait :move-right :move-left :interact])

(defn step-door-model [state act plate-bypasses-key?]
  (let [{:keys [pos has-key? open?]} state
        next-pos (case act
                   :move-right (if (and (= pos 2) (not open?)) 2 (min 3 (inc pos)))
                   :move-left  (max 0 (dec pos))
                   pos)
        next-key (or has-key? (and (= pos 1) (= act :interact)))
        next-open (or open?
                      (and (= pos 2) (= act :interact) has-key?)
                      (and plate-bypasses-key? (= next-pos 2)))]
    {:pos next-pos :has-key? next-key :open? next-open}))

(defn prove-door-invariant
  "Exhaustively model-check ALL input sequences up to horizon `k` for the Key & Locked Door
   game AND emit the exact homoiconic SMT-LIB script (and run Z3 if present).
   Returns:
     - `:verdict :unsat` (PROVEN SAFE across all 4^k trajectories!)
     - `:verdict :sat` + minimal synthesized counterexample input trace!"
  [k opts]
  (let [smt-forms (encode-door-bmc-smt k opts)
        smt-text  (smt/script smt-forms)
        z3-res    (try-run-z3 smt-text)
        init      {:pos 0 :has-key? false :open? false}
        bypass?   (boolean (:plate-bypasses-key? opts))
        ;; Exact BFS over reachable state space finds SHORTEST counterexample or proves UNSAT
        bfs-res
        (loop [queue [[init []]]
               visited #{init}
               states-explored 0]
          (if (empty? queue)
            {:verdict :unsat
             :states-explored states-explored
             :horizon k
             :counterexample nil}
            (let [[st trace] (first queue)
                  rest-q (subvec queue 1)]
              (if (and (:open? st) (not (:has-key? st)))
                {:verdict :sat
                 :states-explored (inc states-explored)
                 :horizon k
                 :bad-state st
                 :counterexample trace}
                (if (>= (count trace) k)
                  (recur rest-q visited (inc states-explored))
                  (let [succs (keep (fn [act]
                                      (let [nxt (step-door-model st act bypass?)]
                                        (when-not (contains? visited nxt)
                                          [nxt (conj trace act)])))
                                    action-names)
                        next-visited (into visited (map first succs))]
                    (recur (into rest-q succs) next-visited (inc states-explored))))))))]
    (assoc bfs-res
           :smt-form-count (count smt-forms)
           :smt-bytes (count smt-text)
           :z3 z3-res)))

(defn synthesize-jump-params
  "Inverse Game Design:
   Emits the exact QF_NRA SMT-LIB forms via `smt/script`, runs Z3 if present, AND
   computes the exact analytical feasible region + Chebyshev-centered optimal `(jump-vy, gravity)`
   that simultaneously clears the chasm with safety margin and cannot clear the courtyard wall!"
  [{:keys [run-speed gap wall-height margin g-min g-max]
    :or {run-speed 6.0 gap 3.2 wall-height 2.8 margin 0.25 g-min 15.0 g-max 25.0}
    :as spec}]
  (let [smt-forms (encode-inverse-jump-smt spec)
        smt-text  (smt/script smt-forms)
        z3-res    (try-run-z3 smt-text)
        min-dist  (+ gap margin)
        max-apex  (- wall-height margin)
        ;; Exact algebraic feasible interval for vy at a given gravity g:
        ;;   vy_lo(g) = (min_dist * g) / (2 * run_speed)
        ;;   vy_hi(g) = sqrt(2 * g * max_apex)
        ;; Feasible iff vy_lo(g) <= vy_hi(g), i.e. g <= 8 * run_speed^2 * max_apex / min_dist^2
        g-feasible-max (/ (* 8.0 run-speed run-speed max-apex) (* min-dist min-dist))
        ;; Pick g inside [g-min, min(g-max, g-feasible-max)] maximizing the safety corridor (vy_hi - vy_lo)
        g-hi (min g-max g-feasible-max)
        best (loop [g g-min best-g nil best-margin -1.0 best-vy nil]
               (if (> g g-hi)
                 {:g best-g :vy best-vy :corridor best-margin}
                 (let [vy-lo (/ (* min-dist g) (* 2.0 run-speed))
                       vy-hi (Math/sqrt (* 2.0 g max-apex))
                       corridor (- vy-hi vy-lo)]
                   (if (> corridor best-margin)
                     (recur (+ g 0.5) g corridor (* 0.5 (+ vy-lo vy-hi)))
                     (recur (+ g 0.5) best-g best-margin best-vy)))))
        vy (:vy best)
        g  (:g best)
        achieved-dist (when g (/ (* 2.0 run-speed vy) g))
        achieved-apex (when g (/ (* vy vy) (* 2.0 g)))]
    {:feasible? (and (some? g) (> (:corridor best) 0.0))
     :g-upper-bound g-feasible-max
     :synthesized {:jump-vy vy :gravity g}
     :verified {:jump-distance achieved-dist
                :required-min-dist min-dist
                :clears-chasm? (and achieved-dist (>= achieved-dist min-dist))
                :apex-height achieved-apex
                :wall-limit max-apex
                :respects-wall? (and achieved-apex (<= achieved-apex max-apex))
                :safety-corridor-vy (:corridor best)}
     :smt-form-count (count smt-forms)
     :z3 z3-res}))
