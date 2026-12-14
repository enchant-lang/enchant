(ns ec.system.sim-dst-test
  (:require [ec.system.concurrent.simulation :as sim]))

;; Test Deterministic Simulation Testing (ec.system.concurrent.simulation) on a 3-actor replicated counter
;; across live v1 -> v2 generation swaps, verifying 100 clean seeds + bit-exact bug replay.

(defn make-handler [inject-bug?]
  (fn [actor st msg ctx]
    (let [id (:id msg)]
      (if (contains? (:seen st) id)
        {:state st :emit []}
        (let [nst {:sum (+ (:sum st) (+ id 1))
                   :seen (conj (:seen st) id)}]
          (if (= actor :leader)
            (let [drop-f2? (and inject-bug? (= (:gen ctx) 2) (= id 4))
                  em (if drop-f2?
                       [{:to :f1 :msg msg}]
                       [{:to :f1 :msg msg} {:to :f2 :msg msg}])]
              {:state nst :emit em})
            {:state nst :emit []}))))))

(def init-st {:leader {:sum 0 :seen #{}}
              :f1     {:sum 0 :seen #{}}
              :f2     {:sum 0 :seen #{}}})

(def init-evs (vec (map (fn [i] {:at (+ i 1) :to :leader :msg {:id i}}) (range 0 10))))

(defn inv-converged? [w]
  (let [ss (:states w)]
    (and (= (get-in ss [:leader :sum]) 55)
         (= (get-in ss [:f1 :sum]) 55)
         (= (get-in ss [:f2 :sum]) 55))))

;; 1. 100/100 adversarial seeds converge across live v1 -> v2 reload!
(let [res (sim/fuzz-seeds
            100
            (fn [s] (sim/run-world s init-st init-evs (make-handler false) {:max-jitter 6 :reload-at 5}))
            inv-converged?)]
  (assert (= (:ok res) true))
  (assert (= (:passed res) 100)))

;; 2. Injected bug shrinks to 1 reproducible seed and replays 100% bit-exact!
(let [bad (sim/fuzz-seeds
            100
            (fn [s] (sim/run-world s init-st init-evs (make-handler true) {:max-jitter 6 :reload-at 5}))
            inv-converged?)
      s (:failing-seed bad)
      w1 (sim/run-world s init-st init-evs (make-handler true) {:max-jitter 6 :reload-at 5})
      w2 (sim/run-world s init-st init-evs (make-handler true) {:max-jitter 6 :reload-at 5})]
  (assert (= (:ok bad) false))
  (assert (= (:states w1) (:states w2))))

:ok
