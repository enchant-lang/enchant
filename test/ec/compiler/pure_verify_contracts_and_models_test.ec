(ns ec.compiler.pure-verify-contracts-and-models-test
  (:require [ec.dev.check.verify :as v]
            [ec.dev.check.verify.model :as m]
            [ec.dev.check.test :as t]))

;; ============================================================================
;; 1. Inline Contracts on Ordinary Enchant Source (`verify-source`)
;; ============================================================================

(let [src "
(ns prod.billing)

(defn ^:pure clamp-amount
  {:requires [(>= amt 0) (>= cap 0)]
   :ensures  [(>= % 0) (<= % cap)]
   :bound    {:base 64 :per-elem 0 :max-n 0 :budget 128}}
  [amt cap]
  (if (> amt cap) cap amt))

(defn ^:pure apply-discount
  {:requires [(>= price 0) (>= disc 0) (<= disc price)]
   :ensures  [(>= % 0) (<= % price)]}
  [price disc]
  (let [net (- price disc)]
    net))

(defn ^:pure grant-admin
  {:requires [(= (:tenant u) :acme)]
   :ensures  [(= (get % :role) :admin)
              (= (get % :tenant) :acme)]}
  [u]
  (assoc u :role :admin))

(defn safe-ratio [a b]
  (if (not= b 0) (quot a b) 0))

(defn buggy-ratio [a b]
  (quot a b))

(defn buggy-discount
  {:requires [(>= price 0) (>= disc 0)]
   :ensures  [(>= % 0)]}
  [price disc]
  (- price disc))

(defn ^:pure leaky-pure [st x]
  (swap! st conj x))

(defn counted-sum
  {:requires [(>= n 0)]
   :invariants [(>= i 0) (>= acc 0)]}
  [n]
  (loop [i 0 acc 0]
    (if (< i n)
      (recur (+ i 1) (+ acc 3))
      acc)))
"
      rep (v/verify-source "billing.ec" src)
      by-name (into {} (map (fn [r] [(:name r) r]) (:reports rep)))]
  (t/assert-eq! "clamp-amount fully proven (postconditions + pure + AARA)" (:modality (get by-name "clamp-amount")) :proven)
  (t/assert-eq! "apply-discount fully proven" (:modality (get by-name "apply-discount")) :proven)
  (t/assert-eq! "grant-admin map preservation proved" (:modality (get by-name "grant-admin")) :proven)
  (t/assert-eq! "safe-ratio proved division safe" (:modality (get by-name "safe-ratio")) :proven)
  (t/assert-eq! "buggy-ratio refuted with b = 0 witness" (:modality (get by-name "buggy-ratio")) :refuted)
  (t/assert-eq! "buggy-ratio witness has b=0" (get (:witness (first (:checks (get by-name "buggy-ratio")))) 'b) 0)
  (t/assert-eq! "buggy-discount refuted" (:modality (get by-name "buggy-discount")) :refuted)
  (let [chk (first (:checks (get by-name "buggy-discount")))
        w (:witness chk)
        p (get w 'price)
        d (get w 'disc)]
    (assert (and (>= p 0) (>= d 0) (< (- p d) 0))
            (str "buggy-discount counterexample must violate (>= (- price disc) 0): " w))
    (assert (ec.str/contains? (:defexample (:replay chk)) "ec.dev.check.test/defexample")
            "replay must synthesize defexample"))
  (t/assert-eq! "leaky-pure effect violation refuted" (:modality (get by-name "leaky-pure")) :refuted)
  (t/assert-eq! "counted-sum loop invariants proved by induction" (:modality (get by-name "counted-sum")) :proven)
  ;; Loom verdict view renders cleanly
  (let [vw (v/verdict-view (get by-name "clamp-amount"))]
    (t/assert-eq! "verdict-view root is :div" (first vw) :div)))

;; ============================================================================
;; 2. Verify Live Enchant Closures Directly (`verify-fn`) + Escalation
;; ============================================================================

(defn live-abs [x]
  (if (>= x 0) x (- 0 x)))

(defn live-buggy-sub [a b]
  (- a b))

(defn live-square [x]
  (* x x))

(let [ok-r  (v/verify-fn live-abs {:ensures ['(>= % 0)] :effects #{}})
      bad-r (v/verify-fn live-buggy-sub {:requires ['(>= a 0) '(>= b 0)] :ensures ['(>= % 0)]})
      esc-r (v/verify-fn live-square {:ensures ['(>= % 0)]
                                      :domain {'x (m/gen-int -20 20)}
                                      :ensures-fn (fn [_ out] (>= out 0))})]
  (t/assert-eq! "live-abs proved directly from live closure" (:modality ok-r) :proven)
  (t/assert-eq! "live-buggy-sub refuted directly from live closure" (:modality bad-r) :refuted)
  (let [live-res (:live (first (:checks bad-r)))]
    (assert (< (:returned live-res) 0)
            (str "live execution of SMT witness must confirm negative return, got " live-res)))
  (t/assert-eq! "nonlinear live-square escalates from SMT to bounded exhaustive proof"
                (:modality esc-r) :proven-bounded))

;; ============================================================================
;; 3. Native Veritas — Domain-Aware Shrinking, Retained Witnesses & Models
;; ============================================================================

;; Shrinking MUST stay inside generator domain [10, 500]!
(let [g (m/gen-int 10 500)
      r (v/forall g (fn [x] (< x 42)) {:force-sample true :seed 13})]
  (t/assert-eq! "property refuted" (:modality r) :refuted)
  (t/assert-eq! "shrunk to exact minimal failing boundary inside [10,500]" (:shrunk r) 42)
  (t/assert-eq! "shrunk stays inside generator domain" ((:in-domain? g) (:shrunk r)) true))

;; Finite generator exhaustively proved -> :proven-bounded
(let [g (m/gen-int 0 15)
      r (v/forall g (fn [x] (= (* x 2) (+ x x))) {})]
  (t/assert-eq! "finite domain exhaustively proved" (:modality r) :proven-bounded)
  (t/assert-eq! "tried all 16 values" (:tried r) 16))

;; Retained witness in :found is replayed FIRST
(let [g (m/gen-int 0 1000000)
      r (v/forall g (fn [x] (not= x 777777)) {:found [777777] :trials 5})]
  (t/assert-eq! "retained witness immediately caught" (:modality r) :refuted)
  (t/assert-eq! "engine is retained-witness" (:engine r) :retained-witness)
  (t/assert-eq! "exact retained witness" (:witness r) 777777))

;; Symbolic 1-Induction on Stateful Model (`prove-model`)
(let [ok-ind (v/prove-model
               {:state-vars   ['bal] :inputs ['amt]
                :init-formula '(= bal 0)
                :inv-formula  '(>= bal 0)
                :transitions  [{:name :deposit  :guard '(>= amt 0) :step '(= bal_next (+ bal amt))}
                               {:name :withdraw :guard '(and (>= amt 0) (<= amt bal)) :step '(= bal_next (- bal amt))}]})
      bad-ind (v/prove-model
                {:state-vars   ['bal] :inputs ['amt]
                 :init-formula '(= bal 10)
                 :inv-formula  '(>= bal 0)
                 :transitions  [{:name :overdraw :guard '(>= amt 0) :step '(= bal_next (- bal amt))}]})]
  (t/assert-eq! "safe bank state machine proved by induction" (:modality ok-ind) :proven)
  (t/assert-eq! "unsafe overdraw transition refuted at consecution" (:modality bad-ind) :refuted)
  (t/assert-eq! "failing transition identified" (:transition bad-ind) :overdraw))

;; Stateful Model Fuzzing + History Shrinking (catches buggy withdrawal & shrinks history!)
(let [buggy-model
      {:state {:bal 0}
       :init  (fn [] (atom {:bal 0}))
       :commands
       {:deposit  {:args (m/gen-int 1 10)
                   :next (fn [s amt] (update s :bal + amt))
                   :run  (fn [sys amt] (swap! sys update :bal + amt))}
        :withdraw {:args (m/gen-int 1 10)
                   :pre  (fn [s amt] (<= amt (:bal s)))
                   :next (fn [s amt] (update s :bal - amt))
                   ;; Bug: withdraws twice when amt >= 5!
                   :run  (fn [sys amt] (swap! sys update :bal - (if (>= amt 5) (* amt 2) amt)))}}
       :invariants
       {:matches-model (fn [s sys] (= (:bal s) (:bal @sys)))
        :non-negative  (fn [_ sys] (>= (:bal @sys) 0))}}
      res (v/check-model buggy-model {:histories 80 :max-len 12 :seed 5})]
  (t/assert-eq! "buggy stateful model refuted" (:modality res) :refuted)
  (assert (<= (count (:shrunk res)) 2)
          (str "history shrinker should shrink failing sequence to <= 2 steps, got " (:shrunk res)))
  ;; Replaying the shrunk history deterministically reproduces the failure
  (t/assert-eq! "shrunk history replays failure" (:ok (v/replay-history buggy-model (:shrunk res))) false))

;; Concurrent Wing-Gong Linearizability Checker
(let [step (fn [s op]
             (case (first op)
               :push [(conj s (second op)) :ok]
               :pop  (if (empty? s) [s :empty] [(subvec s 1) (first s)])))
      ;; Valid concurrent interleaving (push 1, push 2 overlap; pop returns 2 -> push 2 linearized before push 1)
      ok-ops [{:id 1 :op [:push 1] :ret :ok :start 0 :end 5}
              {:id 2 :op [:push 2] :ret :ok :start 1 :end 4}
              {:id 3 :op [:pop]    :ret 2   :start 6 :end 8}]
      ;; Invalid non-linearizable history: push 1 finishes BEFORE push 2 starts, yet pop returns 2!
      bad-ops [{:id 1 :op [:push 1] :ret :ok :start 0 :end 2}
               {:id 2 :op [:push 2] :ret :ok :start 3 :end 5}
               {:id 3 :op [:pop]    :ret 2   :start 6 :end 8}]]
  (t/assert-eq! "valid concurrent queue history is linearizable" (:modality (v/check-linearizable [] step ok-ops)) :proven-bounded)
  (t/assert-eq! "FIFO violation is refuted as non-linearizable" (:modality (v/check-linearizable [] step bad-ops)) :refuted))

;; Two-Run Product Non-Interference (Tenant Isolation)
(let [isolated (v/check-non-interference
                 {:public-gen (m/gen-int 1 5)
                  :secret-gen (m/gen-elements ["firm-a-secret" "firm-b-secret"])
                  :system-fn  (fn [pub sec] {:firm-a {:folder sec} :firm-b {:id pub}})
                  :observe-fn (fn [w] (:firm-b w))}
                 {:seed 1})
      leaky    (v/check-non-interference
                 {:public-gen (m/gen-int 1 5)
                  :secret-gen (m/gen-elements ["firm-a-secret" "firm-b-secret"])
                  :system-fn  (fn [pub sec] {:firm-a {:folder sec} :firm-b {:id pub :log sec}})
                  :observe-fn (fn [w] (:firm-b w))}
                 {:seed 1})]
  (t/assert-eq! "isolated multi-tenant system passes non-interference" (:modality isolated) :proven-bounded)
  (t/assert-eq! "leaky tenant log refuted by non-interference" (:modality leaky) :refuted)
  (assert (not= (:obs-1 (:leak leaky)) (:obs-2 (:leak leaky))) "leak witness must show differing observations"))

(println "ALL pure_verify_contracts_and_models_test checks passed!")
