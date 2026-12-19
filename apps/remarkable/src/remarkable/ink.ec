(ns remarkable.ink
  "First-Class Durable Datom Ink Engine for Enchant Paper.

   Backed directly by `remarkable.store` (`datom.store.durable`):
     - Zero 12-second `ink.edn` replay on boot!
     - ~1ms pen-up async commit into the O(1) hot cache, batched cleanly into
       durable Datom once the stylus pauses.
     - Native Marker Plus eraser (`erase-near!`) marks hit strokes inactive
       without destroying history, so undo/redo and `datom.time/as-of`
       time-travel work over both drawing AND erasing."
  (:require [datom.db :as ddb]
            [datom.time :as dtime]
            [remarkable.store :as store]))

(defn pen-style
  "Return {:width :color :pressure-gain :tilt?} for a named pen tool."
  [pen color?]
  (case pen
    :fountain    {:width 3.4 :color (if color? 0xFF1A1918 0xFF000000) :pressure-gain 1.35 :tilt? true}
    :indigo      {:width 2.6 :color (if color? 0xFF283A6B 0xFF1A1A1A) :pressure-gain 1.0  :tilt? false}
    :highlighter {:width 18.0 :color (if color? 0x48E8C252 0x38909090) :pressure-gain 0.3 :tilt? false}
    :eraser      {:width 22.0 :color 0x00000000 :eraser? true}
    ;; :fineliner default
    {:width 2.2 :color (if color? 0xFF1A1918 0xFF000000) :pressure-gain 0.85 :tilt? false}))

(defn stroke-bbox
  "Compute tight [x y w h] bounding box around a vector of [x y p] points."
  [points width]
  (if (empty? points)
    [0 0 0 0]
    (let [pad (+ (int (or width 3.0)) 6)
          xs (map first points)
          ys (map second points)
          x0 (max 0 (- (int (apply min xs)) pad))
          y0 (max 0 (- (int (apply min ys)) pad))
          x1 (+ (int (apply max xs)) pad)
          y1 (+ (int (apply max ys)) pad)]
      [x0 y0 (max 1 (- x1 x0)) (max 1 (- y1 y0))])))

(defn simplify-points
  "Drop redundant near-duplicate samples (< 2.5px apart) while preserving ends."
  [points]
  (let [n (count points)]
    (if (<= n 2)
      (vec points)
      (loop [i 1 out [(first points)]]
        (if (>= i (dec n))
          (conj out (last points))
          (let [[lx ly _] (last out)
                [x y _ :as pt] (nth points i)
                dx (- x lx)
                dy (- y ly)]
            (if (>= (+ (* dx dx) (* dy dy)) 6.25)
              (recur (inc i) (conj out pt))
              (recur (inc i) out))))))))

(defn- decode-stroke [db eid]
  (let [attrs (store/entity-map db eid)]
    (when (:stroke/uid attrs)
      {:db/id   eid
       :uid     (:stroke/uid attrs)
       :doc     (:stroke/doc attrs)
       :page    (or (:stroke/page attrs) 0)
       :anchor  (or (:stroke/anchor attrs) "page")
       :pen     (or (:stroke/pen attrs) :fineliner)
       :color   (or (:stroke/color attrs) 0xFF1A1918)
       :width   (or (:stroke/width attrs) 2.2)
       :points  (try (ec.edn/read-string (:stroke/points attrs)) (catch _ []))
       :bbox    (try (ec.edn/read-string (:stroke/bbox attrs)) (catch _ [0 0 0 0]))
       :active? (boolean (:stroke/active? attrs))
       :seq     (or (:stroke/seq attrs) 0)})))

(defn- all-stroke-eids [db]
  (mapv (fn [d] (nth d 0)) (ddb/datoms db :aevt :stroke/uid)))

(defn- rebuild-cache [st]
  (let [d (store/db st)
        all (->> (all-stroke-eids d)
                 (keep #(decode-stroke d %))
                 (sort-by :seq)
                 vec)
        active (filterv :active? all)
        by-page (reduce (fn [m s] (update m [(:doc s) (:page s)] (fnil conj []) s)) {} active)
        by-doc  (reduce (fn [m s] (update m (:doc s) (fnil conj []) s)) {} active)]
    {:all all :active active :by-page by-page :by-doc by-doc}))

(defn open-ink
  "Attach a hot ink cache & async batch queue onto a `remarkable.store` instance."
  [st]
  {:store st
   :tx-log (atom [])
   :pending-tx (atom [])
   :cache (atom (rebuild-cache st))})

(defn- stroke->tx-map [rec tempid]
  {:db/id          tempid
   :stroke/uid     (:uid rec)
   :stroke/doc     (:doc rec)
   :stroke/page    (:page rec)
   :stroke/anchor  (:anchor rec)
   :stroke/pen     (:pen rec)
   :stroke/color   (:color rec)
   :stroke/width   (:width rec)
   :stroke/points  (pr-str (:points rec))
   :stroke/bbox    (pr-str (:bbox rec))
   :stroke/active? true
   :stroke/seq     (:seq rec)})

(defn flush-datom!
  "Transact all queued async strokes into durable Datom in one batched commit."
  [ink]
  (let [pa (:pending-tx ink)
        pending (let [v @pa] (when (seq v) (reset! pa []) v))]
    (if (seq pending)
      (let [tx-maps (vec (map-indexed (fn [i rec] (stroke->tx-map rec (- -1 i))) pending))
            rep (store/transact! (:store ink) tx-maps)]
        (swap! (:tx-log ink) conj (:tx rep))
        (reset! (:cache ink) (rebuild-cache (:store ink)))
        (count pending))
      0)))

(defn commit-stroke-async!
  "~1ms pen-up commit: updates O(1) page cache immediately and queues durable
   Datom transaction for idle flush."
  [ink {:keys [doc page anchor pen color width points]}]
  (let [pts (simplify-points points)]
    (when (seq pts)
      (let [n (swap! (get-in (:store ink) [:seqs :stroke]) inc)
            uid (str doc ":" page ":" n)
            w (double (or width 2.2))
            bb (stroke-bbox pts w)
            rec {:uid uid :doc (str doc) :page (int (or page 0))
                 :anchor (str (or anchor "page"))
                 :pen (or pen :fineliner)
                 :color (int (or color 0xFF1A1918))
                 :width w :points pts :bbox bb :seq n}
            full-rec (assoc rec :active? true)]
        (swap! (:cache ink)
               (fn [c]
                 (-> c
                     (update :all conj full-rec)
                     (update :active conj full-rec)
                     (update-in [:by-page [(:doc rec) (:page rec)]] (fnil conj []) full-rec)
                     (update-in [:by-doc (:doc rec)] (fnil conj []) full-rec))))
        (swap! (:pending-tx ink) conj rec)
        full-rec))))

(defn commit-stroke!
  "Immediately transact a stroke into durable Datom."
  [ink stroke]
  (when-let [rec (commit-stroke-async! ink stroke)]
    (flush-datom! ink)
    rec))

(defn strokes-in-db
  "Return active strokes for `(doc, page)` from any Datom db value (live or `as-of`)."
  [d doc page]
  (->> (all-stroke-eids d)
       (keep #(decode-stroke d %))
       (filter #(and (:active? %) (= (:doc %) doc) (= (:page %) page)))
       (sort-by :seq)
       vec))

(defn strokes-for [ink doc page]
  (get-in @(:cache ink) [:by-page [doc page]] []))

(defn strokes-as-of
  "Time-travel query over durable Datom ink history."
  [ink tx-t doc page]
  (flush-datom! ink)
  (strokes-in-db (dtime/as-of (store/db (:store ink)) tx-t) doc page))

(defn- point-near-stroke? [x y r st]
  (let [[bx by bw bh] (:bbox st)]
    (when (and (>= x (- bx r)) (<= x (+ bx bw r))
               (>= y (- by r)) (<= y (+ by bh r)))
      (let [r2 (* r r)]
        (boolean
          (some (fn [[px py _]]
                  (let [dx (- px x) dy (- py y)]
                    (<= (+ (* dx dx) (* dy dy)) r2)))
                (:points st)))))))

(defn erase-near!
  "Marker Plus tail / Eraser tool: deactivate any active stroke within `radius`
   of `(x, y)` on `(doc, page)`. History stays intact for undo & `as-of`!"
  [ink doc page x y radius]
  (flush-datom! ink)
  (let [active (strokes-for ink doc page)
        hits (filterv #(point-near-stroke? x y (or radius 22) %) active)]
    (when (seq hits)
      (let [txs (mapv (fn [s]
                        [:db/add (or (:db/id s) [:stroke/uid (:uid s)]) :stroke/active? false])
                      hits)
            rep (store/transact! (:store ink) txs)]
        (swap! (:tx-log ink) conj (:tx rep))
        (reset! (:cache ink) (rebuild-cache (:store ink)))
        hits))))

(defn undo!
  "Undo the latest active stroke on `(doc, page)` (preserving Datom history)."
  [ink doc page]
  (flush-datom! ink)
  (when-let [last-st (last (strokes-for ink doc page))]
    (let [eid (or (:db/id last-st) [:stroke/uid (:uid last-st)])
          rep (store/transact! (:store ink) [[:db/add eid :stroke/active? false]])]
      (swap! (:tx-log ink) conj (:tx rep))
      (reset! (:cache ink) (rebuild-cache (:store ink)))
      last-st)))

(defn redo!
  "Re-activate the most recently undone stroke on `(doc, page)`."
  [ink doc page]
  (flush-datom! ink)
  (let [d (store/db (:store ink))
        inactive (->> (all-stroke-eids d)
                      (keep #(decode-stroke d %))
                      (filter #(and (not (:active? %)) (= (:doc %) doc) (= (:page %) page)))
                      (sort-by :seq))]
    (when-let [st (last inactive)]
      (let [rep (store/transact! (:store ink) [[:db/add (:db/id st) :stroke/active? true]])]
        (swap! (:tx-log ink) conj (:tx rep))
        (reset! (:cache ink) (rebuild-cache (:store ink)))
        st))))

(defn clear-page!
  "Mark all active strokes on `(doc, page)` inactive (preserving Datom history)."
  [ink doc page]
  (flush-datom! ink)
  (let [active (strokes-for ink doc page)]
    (when (seq active)
      (let [txs (mapv (fn [s] [:db/add (or (:db/id s) [:stroke/uid (:uid s)]) :stroke/active? false]) active)
            rep (store/transact! (:store ink) txs)]
        (swap! (:tx-log ink) conj (:tx rep))
        (reset! (:cache ink) (rebuild-cache (:store ink)))
        (count active)))))

(defn doc-stats
  ([ink]
   (flush-datom! ink)
   (let [c @(:cache ink)
         active (:active c)]
     {:total-active (count active)
      :total-recorded (count (:all c))
      :tx-count (count @(:tx-log ink))
      :by-doc (reduce (fn [m s] (update m (:doc s) (fnil inc 0))) {} active)
      :by-anchor (reduce (fn [m s] (update m (:anchor s) (fnil inc 0))) {} active)}))
  ([ink doc]
   (let [active (get-in @(:cache ink) [:by-doc doc] [])]
     {:doc doc
      :strokes (count active)
      :anchors (reduce (fn [m s] (update m (:anchor s) (fnil inc 0))) {} active)})))
