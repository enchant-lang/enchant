;; rig.native.explore — Try every schedule, not a sample of them.
;;
;; For a small blueprint this walks every reachable state of the real
;; `rig.native.core/step` joined to a fake machine: every order in which in-flight
;; messages can be delivered, a crash of any running component at any moment,
;; a start that fails, time passing, and one change of the desired state.
;; In every state it checks the safety rules, and from every state it checks
;; that the system comes to rest correctly once faults stop.

(ns ^:native rig.native.explore
  "Exhaustive bounded exploration of the reconciler against a fake machine."
  (:require [rig.native.core :as c]))

(def ^:private LIVE #{:up :starting :stopping})

(defn- order-violations [world actions]
  (let [is (:is world)]
    (vec (mapcat
          (fn [a]
            (let [k (:key a)]
              (cond
                (= :start (:do a))
                (keep (fn [n] (when (or (not= :up (:status (get is n)))
                                        (not= (:gen (get is n)) (get (:deps (get is k)) n)))
                                {:violation :start-on-need-not-up :key k :need n}))
                      (:needs a))
                (and (= :stop (:do a)) (not (:force a)))
                (keep (fn [d] (when (and (not= d k) (contains? LIVE (:status (get is d)))
                                         (some (fn [n] (= n k)) (:needs (get is d))))
                                {:violation :stop-under-live-dependent :key k :dependent d}))
                      (keys is))
                :else [])))
          actions))))

(defn- feed
  "Give the reconciler one event; queue the orders it issues."
  [s event]
  (let [r (c/step (:w s) (assoc event :now (:now s)))
        orders (filterv (fn [a] (not= :wake (:do a))) (:do r))
        wake (first (keep (fn [a] (when (= :wake (:do a)) (:at a))) (:do r)))]
    (-> s
        (assoc :w (:world r) :wake wake)
        (update :orders into orders)
        (update :bad into (order-violations (:world r) orders)))))

(defn- drop-nth [v i] (into (subvec v 0 i) (subvec v (inc i))))

(defn- obey
  "The fake machine carries out order `i`; `fail?` makes a start fail."
  [s i fail?]
  (let [a (nth (:orders s) i)
        k (:key a)
        run (:run s)
        s1 (assoc s :orders (drop-nth (:orders s) i))]
    (cond
      ;; told to stop this generation before its start arrived: never start it
      (and (= :start (:do a)) (<= (:gen a) (get (:dead s) k 0)))
      (update s1 :msgs conj {:ev :stopped :key k :gen (:gen a)})

      (= :start (:do a))
      ;; a new generation must not start while anything started against the
      ;; previous one is still running
      (let [old-deps (filterv (fn [d] (some (fn [n] (= n k)) (:needs (get run d)))) (keys run))
            s2 (cond
                 (contains? run k) (update s1 :bad conj {:violation :started-twice :key k})
                 (seq old-deps) (update s1 :bad conj {:violation :started-under-old-dependents :key k :dependents old-deps})
                 :else s1)]
        (if fail?
          (-> s2 (update :fails dec)
              (update :msgs conj {:ev :start-failed :key k :gen (:gen a) :error :injected}))
          (-> s2 (assoc-in [:run k] {:gen (:gen a) :needs (:needs a)})
              (update :msgs conj {:ev :started :key k :gen (:gen a)}))))
      :else
      ;; An order names a generation and applies to that generation only: a
      ;; late stop for an old one must not touch its replacement.
      (let [mine? (= (:gen a) (:gen (get run k)))
            standing (filterv (fn [d] (some (fn [n] (= n k)) (:needs (get run d)))) (keys run))
            s2 (if (and mine? (seq standing) (not (:force a)))
                 (update s1 :bad conj {:violation :stopped-under-dependents :key k :dependents standing})
                 s1)]
        (-> (if mine? (update s2 :run dissoc k) s2)
            (assoc-in [:dead k] (max (:gen a) (get (:dead s) k 0)))
            (update :msgs conj {:ev :stopped :key k :gen (:gen a)}))))))

(defn- hear [s i]
  (feed (assoc s :msgs (drop-nth (:msgs s) i)) (nth (:msgs s) i)))

(defn- wait [s]
  (feed (assoc s :now (max (:now s) (:wake s))) {:ev :tick}))

(defn- census-of [s]
  {:ev :census :running (reduce (fn [m k] (assoc m k (:gen (get (:run s) k)))) {} (keys (:run s)))})

(defn- moves
  "Every state one move away from `s`."
  [s want2]
  (concat
   (map (fn [i] (obey s i false)) (range (count (:orders s))))
   (when (> (:fails s) 0)
     (keep (fn [i] (when (= :start (:do (nth (:orders s) i))) (obey s i true)))
           (range (count (:orders s)))))
   (map (fn [i] (hear s i)) (range (count (:msgs s))))
   (when (> (:crashes s) 0)
     (map (fn [k] (-> s (update :crashes dec) (update :run dissoc k)
                      (update :msgs conj {:ev :exited :key k :gen (:gen (get (:run s) k)) :error :crashed})))
          (keys (:run s))))
   ;; time passes to the next deadline or retry: freely when nothing is in
   ;; flight, and a bounded number of times while answers are still on the way
   ;; (a machine slower than the deadline)
   (when (:wake s)
     (cond
       (and (empty? (:orders s)) (empty? (:msgs s))) [(wait s)]
       (> (:hurries s) 0) [(wait (update s :hurries dec))]
       :else nil))
   ;; one in-flight message may be lost
   (when (> (:losses s) 0)
     (concat (map (fn [i] (-> s (update :losses dec) (assoc :orders (drop-nth (:orders s) i))))
                  (range (count (:orders s))))
             (map (fn [i] (-> s (update :losses dec) (assoc :msgs (drop-nth (:msgs s) i))))
                  (range (count (:msgs s))))))
   ;; the machine may report what is running; the report can then arrive late
   (when (> (:censuses s) 0)
     [(-> s (update :censuses dec) (update :msgs conj (census-of s)))])
   (when (and want2 (not (:changed? s)))
     [(feed (assoc s :changed? true) {:ev :want :want want2})])))

(defn- at-rest
  "Let `s` run with no further faults until nothing is in motion and a fresh
   report of what is running changes nothing."
  [s]
  (loop [s s n 0 reported? false]
    (cond
      (> n 3000) (assoc s :stuck? true)
      (seq (:orders s)) (recur (obey s 0 false) (inc n) false)
      (seq (:msgs s)) (recur (hear s 0) (inc n) false)
      (:wake s) (recur (wait s) (inc n) false)
      (not reported?) (recur (feed s (census-of s)) (inc n) true)
      :else s)))

(defn- rest-problem [s]
  (let [r (at-rest s)
        w (:w r)
        up (set (filter (fn [k] (= :up (get-in w [:is k :status]))) (keys (:is w))))]
    (cond
      (:stuck? r) {:violation :never-rests}
      (seq (:bad r)) (first (:bad r))
      (not (c/settled? w)) {:violation :rests-unsettled :is (:is w)}
      (not= up (set (keys (:run r)))) {:violation :belief-differs-from-machine :believed up :running (set (keys (:run r)))}
      :else nil)))

(defn- state-key [s]
  (c/canon [(:is (:w s)) (:now s) (:run s) (:dead s) (:crashes s) (:fails s) (:losses s) (:censuses s) (:hurries s) (:changed? s)
            (vec (sort (map c/canon (:orders s)))) (vec (sort (map c/canon (:msgs s))))]))

(defn explore
  "Walk every reachable state from booting `want1`. opts: {:want2 m :crashes n
   :fails n :max-states n}. Returns {:ok true :states n} or the first failure."
  [want1 opts]
  (let [s0 (feed {:w {:want {} :is {} :now 0} :now 0 :run {} :dead {} :orders [] :msgs [] :bad []
                  :crashes (or (:crashes opts) 1) :fails (or (:fails opts) 0)
                  :losses (or (:losses opts) 0) :censuses (or (:censuses opts) 0)
                  :hurries (or (:hurries opts) 0) :changed? false}
                 {:ev :want :want want1})
        limit (or (:max-states opts) 200000)]
    (loop [todo [s0] seen #{(state-key s0)} n 0]
      (cond
        (empty? todo) {:ok true :states n}
        (>= n limit) {:ok true :states n :truncated? true}
        :else
        (let [s (peek todo)
              rest-todo (pop todo)
              problem (or (first (:bad s)) (rest-problem s))]
          (if problem
            {:ok false :states n :problem problem :is (:is (:w s)) :run (:run s)
             :orders (:orders s) :msgs (:msgs s)}
            (let [fresh (reduce (fn [acc m]
                                  (let [k (state-key m)]
                                    (if (contains? (:seen acc) k)
                                      acc
                                      {:seen (conj (:seen acc) k) :todo (conj (:todo acc) m)})))
                                {:seen seen :todo rest-todo}
                                (moves s (:want2 opts)))]
              (recur (:todo fresh) (:seen fresh) (inc n)))))))))
