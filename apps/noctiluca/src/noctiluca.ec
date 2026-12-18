(ns noctiluca
  "A tide garden. Runs are deterministic folds over small, undoable action logs."
  (:require [gaming.hd2d.reef :as reef]
            [gaming.music :as music]
            [gaming.dbsp :as dbsp]
            [gaming.gpu :as gpu]
            [gaming.proof :as gproof]))

(def garden
  (reef/scene [[0 0] [1 0] [0 1] [-1 1] [-1 0] [0 -1] [1 -1]
               [2 0] [1 1] [0 2] [-1 2] [-2 2] [-2 1]
               [-2 0] [-1 -1] [0 -2] [1 -2] [2 -2] [2 -1]]))

(defn- harmony [root minor]
  [root [0 (if minor 3 4) 7 (if minor 10 11) 12 14 (if minor 15 16) 19]])

(defn- score [title bpm steps swing chords melody bass drums]
  {:title title :bpm bpm :steps steps :swing swing
   :chords (mapv (fn [n] (harmony (abs n) (neg? n))) chords)
   :patterns [melody bass drums
              [[0 2 3 0.7] [6 4 2 0.45] [10 5 4 0.6]]
              [[0 1 14 0.65] [0 2 15 0.6] [0 5 13 0.45]]]})

(def scores
  [(score "Afterglow" 118 16 0.02 [-42 38 45 -40 -42 38 45 40]
          [[0 0 2 1] [2 2 2 0.6] [4 5 2 0.8] [7 4 3 1] [10 1 2 0.55] [12 2 3 0.8]]
          [[2 0 5 1] [8 0 3 0.75] [14 4 1 0.55]]
          [[0 0 1 1] [4 1 1 0.65] [8 0 1 0.9] [12 1 1 0.7]])
   (score "Copper night" 101 16 0.11 [-36 -36 44 43 -36 39 -41 43]
          [[1 1 1 0.75] [3 4 3 1] [8 3 1 0.8] [11 2 4 1]]
          [[0 0 2 1] [3 4 1 0.6] [6 0 3 1] [10 2 1 0.8] [12 0 2 1]]
          [[0 0 1 1] [3 2 1 0.5] [4 1 1 0.8] [7 0 1 1] [10 0 1 0.7] [12 1 1 1]])
   (score "Papaya moon" 96 16 0.18 [41 -38 -43 36 41 -45 -43 36]
          [[0 4 2 1] [3 2 2 0.75] [6 1 2 1] [10 5 1 0.65] [11 6 2 0.85] [14 2 1 0.6]]
          [[0 0 3 1] [6 2 2 0.8] [9 4 2 0.85] [14 2 2 1]]
          [[0 0 1 1] [3 2 1 0.7] [6 1 1 0.9] [8 0 1 1] [11 2 1 0.7] [14 1 1 0.75]])
   (score "Migratory" 84 16 0.06 [-38 41 -45 -43 -38 41 36 -43]
          [[0 5 1 0.9] [1 4 1 0.5] [5 2 3 1] [8 1 1 0.85] [9 2 1 0.6] [13 5 2 0.8]]
          [[0 0 6 1] [7 0 2 0.8] [11 2 4 1]]
          [[0 0 1 1] [4 1 1 0.7] [6 2 1 0.65] [9 0 1 1] [12 1 1 0.8] [15 2 1 0.6]])
   (score "Glass nautilus" 109 14 0 [-40 36 -45 38 43 -42 36 35]
          [[0 2 3 1] [3 5 3 0.85] [6 4 2 1] [8 1 2 0.6] [10 3 2 0.8] [12 0 2 0.65]]
          [[0 0 5 1] [6 4 3 0.8] [10 2 3 0.85]]
          [[0 0 1 1] [3 2 1 0.8] [6 1 1 1] [10 0 1 0.9] [12 2 1 0.55]])])

(defn- tide [state]
  (let [{:keys [seed stage]} state
        n (mod (+ seed (* stage (+ 7 (quot seed 12))) (* stage stage)) 12)]
    (assoc state :moves 4 :status "grow"
           :gold [(+ 7 n) (+ 7 (mod (+ n 5) 12))]
           :storm [(inc (mod (+ seed stage (quot seed 144)) 6)) (+ 7 (mod (+ n 3) 12))]
           :target (nth [12 22 33] stage))))

(defn- start [seed]
  (tide {:board (assoc (vec (repeat 19 -1)) 0 4 4 0 1 3)
         :seed seed :stage 0 :blessings []}))

(defn- measure [{:keys [board blessings gold] :as state}]
  (let [{:keys [lit links] :as net} (reef/network garden board)
        mixed (filterv (fn [[a b]] (not= (nth board a) (nth board b))) links)
        bonus (reduce + 0 (map (fn [id]
                                (+ (if (some #{id} gold) 3 0)
                                   (count (filter #{(nth board id)} blessings)))) lit))]
    (merge state net {:mixed mixed :power (+ (dec (count lit)) (count mixed) bonus)})))

(defn- play [state [id kind]]
  (let [{:keys [status board stage moves power target open storm]} (measure state)]
    (cond
      (and (= status "gift") (= id -1) (contains? #{0 1 2 3} kind))
      (tide (-> state (update :stage inc) (update :blessings conj kind)
                (assoc :board (reduce #(assoc %1 %2 -1) board storm))))

      (and (= status "grow") (some #{id} open) (contains? #{0 1 2 3} kind))
      (-> state (assoc-in [:board id] kind) (update :moves dec))

      (and (= status "grow") (= id -2) (zero? moves))
      (assoc state :status (cond (< power target) "lost" (= stage 2) "won" :else "gift"))

      :else state)))

(defn- instrument [state song id]
  (let [v (nth (:board state) id)
        [_ y] (nth (:points garden) id)
        layer (count (filter #(and (< % id) (= v (nth (:board state) %))) (:lit state)))
        pattern (nth (:patterns song) v)]
    {:id id :voice v :pitches (when (= v 2) [36 38 42])
     :phase (case v 4 0 2 (if (zero? layer) 0 (mod id 4)) (mod (* 2 id) (:steps song)))
     :shift (+ (nth [24 0 0 12 12] v) (if (and (neg? y) (or (= v 0) (= v 3))) 12 0))
     :pattern (if (zero? layer) pattern
                (mapv #(nth pattern %) (range (mod id (min 3 (count pattern))) (count pattern) 3)))}))

(defn- arrange [song voices]
  ;; Four passes share a progression. Thin the low end for the opening,
  ;; answer the theme an octave up, then leave space before the reprise.
  (let [theme (music/phrase song voices)
        span (* (:steps song) (count (:chords song)))]
    (vec
      (for [part (range 4)
            [step id v pitch duration velocity] theme
            :let [bar (quot step (:steps song))
                  low? (or (= v 1) (= v 2))
                  lift? (and (= part 2) (= v 3) (odd? bar))]
            :when (not (and (= part 3) low? (<= 2 bar 5)))]
        [(+ step (* part span)) id v (if lift? (+ pitch 12) pitch)
         duration (* velocity (cond
                                (and (= part 0) low?) (+ 0.22 (* 0.11 bar))
                                (and (= part 3) (= bar 7)) 0.48
                                :else 1.0))]))))

(defn- forecast [state]
  ;; Include islands that reconnect through this planting.
  (mapv (fn [id]
          (when (and (pos? (:moves state)) (some #{id} (:open state)))
            (mapv (fn [voice]
                    (- (:power (measure (assoc-in state [:board id] voice)))
                       (:power state)))
                  (range 4))))
        (range (count (:board state)))))

(defn frame
  "Materialize a replay and its looping arrangement. Switching scores preserves the run."
  [seed track actions]
  (let [state (measure (reduce play (start seed) actions))
        song (nth scores track)
        voices (mapv #(instrument state song %) (:lit state))]
    (merge state garden (select-keys song [:title :bpm :steps :swing])
           {:gains (forecast state) :titles (mapv :title scores)
            :length (* 4 (:steps song) (count (:chords song)))
            :notes (arrange song voices)})))

(defn frame-dbsp
  "Materialize a Noctiluca replay using Enchant v0.98's incremental O(Δ) DBSP
   hex-reef reachability (`gaming.dbsp`), returning exact frame + DBSP visited telemetry."
  [seed track actions]
  (let [s0 (start seed)
        d0 (dbsp/reef-dbsp-init garden (:board s0))
        [final-state final-dbsp]
        (reduce (fn [[st ds] act]
                  (let [st' (play st act)]
                    [st' (if (= (:board st') (:board st))
                           ds
                           (dbsp/reef-dbsp-step ds (:board st')))]))
                [s0 d0]
                actions)
        net (dbsp/reef-dbsp-network final-dbsp)
        fr  (frame seed track actions)]
    (assoc fr :dbsp {:visited (:visited net)
                     :basis (:basis final-dbsp)
                     :exact-parity? (= (select-keys net [:lit :open :links])
                                       (select-keys fr [:lit :open :links]))})))

(defn gpu-view
  "Compile a Noctiluca frame into Enchant v0.98's native GPU Display List IR."
  [seed track actions & [opts]]
  (gpu/noctiluca-gpu-view (frame seed track actions) opts))

(defn verify-frame
  "Verify all hex-reef structural invariants on a Noctiluca frame via `logic/run`."
  [seed track actions]
  (gproof/prove-noctiluca-frame-logic (frame seed track actions)))
