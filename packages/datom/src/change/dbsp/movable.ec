(ns datom.change.dbsp.movable
  "A bounded integer equijoin. Each committed batch seals both inputs.
   Only the active host may publish. Checkpoint pins belong to that host."
  (:require [datom.replica.attributes :as a] [ec.system.cluster :as wire]
            [datom.change.dbsp.totals :as t]))

(defn start [stream workers]
  (a/check (and (a/label? stream) (int? workers) (<= 1 workers 32)) :invalid-plan)
  {:stream stream :workers workers :position 0 :receipt (a/digest ["join.v1" stream])
   :shards {} :generation 1 :delta {}})

(defn batch [s left right]
  [(:stream s) (inc (:position s)) (:receipt s) left right])

(defn- add [m k w]
  (let [v (+ w (get m k 0))]
    (if (zero? v) (dissoc m k) (assoc m k v))))

(defn valid-row?
  "Check one signed [join-key value weight] triple before dispatch."
  [row]
  (and (vector? row) (= 3 (count row)) (every? int? row)
       (<= 0 (first row) 2147483647) (<= -1000000 (second row) 1000000)
       (<= -1000000 (nth row 2) 1000000)))

(defn- index [rows]
  (a/check (and (vector? rows) (<= (count rows) 4096)) :batch-limit)
  (reduce (fn [m r]
            (a/check (valid-row? r) :bad-row)
            (let [[k v w] r]
              (assoc m k (add (get m k {}) v w)))) {} rows))

(defn- integrate [m ds]
  (let [r (reduce (fn [out [v w]] (add out v w)) m ds)]
    (a/check (and (<= (count r) 256) (every? #(<= 1 % 10000) (vals r))) :support)
    r))

(defn- product [k changes l r]
  (reduce (fn [out [v n]]
            (reduce (fn [o [w m]] (add o [k v w] (* n m))) out r)) changes l))

(defn- cell [s k]
  (get-in s [:shards (mod k (:workers s)) k] [{} {}]))

(defn- multiplicity [[l r]]
  (* (reduce + 0 (vals l)) (reduce + 0 (vals r))))

(defn- step [s dl dr k counts?]
  (let [[l r] (cell s k) x (get dl k {}) y (get dr k {})
        nl (integrate l x) nr (integrate r y)]
    ;; dL*R + (L+dL)*dR includes simultaneous insertion and removal.
    [k [nl nr] (if counts?
                 {k (- (multiplicity [nl nr]) (multiplicity [l r]))}
                 (product k (product k {} x r) nl y))]))

(defn- install [s [k pair changes]]
  (let [slot (mod k (:workers s)) part (get (:shards s) slot {})]
    (-> s (assoc-in [:shards slot] (if (= [{} {}] pair) (dissoc part k) (assoc part k pair)))
        (update :delta into changes))))

(defn- apply-batch [s b counts?]
  (let [[stream pos prev left right] b]
    (a/check (and (vector? b) (= 5 (count b)) (= stream (:stream s)) (int? pos)) :bad-batch)
    (if (and (= pos (:position s)) (= (a/digest b) (:receipt s)))
      (assoc s :delta {} :touched 0 :prior :duplicate)
      (do
        (a/check (and (= pos (inc (:position s))) (= prev (:receipt s))) :gap)
        (let [x (index left) y (index right)
              ;; Each index has unique keys. Check both sizes before
              ;; collecting the right keys that are absent from the left.
              _ (a/check (<= (max (count x) (count y)) 32) :fanout)
              ks (into (vec (keys x)) (remove #(contains? x %)) (keys y))
              _ (a/check (<= (count ks) 32) :fanout)
              jobs (vals (group-by #(mod % (:workers s)) ks))
              run (fn [part] (mapv #(step s x y % counts?) part))
              results (if (< (count jobs) 2) (mapv run jobs)
                        (mapv #(Task/await % 30000) (mapv (fn [part] (Task/async (fn [] (run part)))) jobs)))]
          (transduce (mapcat identity) (completing install)
                     (assoc s :position pos :prior (when (pos? (:position s)) prev)
                              :receipt (a/digest b) :delta {} :touched (count ks))
                     results))))))

(defn advance [s b]
  (apply-batch s b false))

(defn cells [s] (into {} (mapcat seq (vals (:shards s)))))

(defn replacement-batch
  "Diff a complete pair of private input bags against a sealed join.
   Positive triples are absolute multiplicities. Omitted rows retract.
   Returns nil for no change. Only use after validating completeness."
  [join left right]
  (let [prior (cells join)
        difference
        (fn [side rows]
          (let [desired (index rows)
                _ (a/check (every? #(pos? (nth % 2)) rows) :bad-row)
                edits (reduce (fn [out [k bags]]
                                (reduce (fn [acc [v n]] (update acc k #(add (or % {}) v (- n))))
                                        out (nth bags side)))
                              desired prior)]
            (into [] (mapcat (fn [[k changes]]
                               (map (fn [[v n]] [k v n]) changes))) edits)))
        l (difference 0 left) r (difference 1 right)]
    (when (or (seq l) (seq r)) (batch join l r))))

(defn rows [s]
  (reduce (fn [out [k [l r]]] (product k out l r)) {} (cells s)))

(defn checkpoint [s]
  (let [frame (wire/encode-wire ["join.v1" (dissoc s :delta :touched)])]
    {:frame frame :pin (a/digest frame) :bytes (ec.data.bytes/size frame)}))

(defn restore [frame pin workers]
  (a/check (= pin (a/digest frame)) :bad-checkpoint)
  (let [[version s] (wire/decode-wire frame)]
    (a/check (= version "join.v1") :wrong-version)
    (start (:stream s) workers)
    (reduce (fn [out [k pair]] (install out [k pair {}]))
            (assoc s :shards {} :workers workers :delta {} :prior :duplicate) (cells s))))

(defn promote [active shadow]
  (a/check (and (= (select-keys active [:stream :position :receipt :generation])
                   (select-keys shadow [:stream :position :receipt :generation]))
                (= (cells active) (cells shadow))) :divergent)
  (assoc shadow :delta {} :prior :duplicate :generation (inc (:generation active))))

(defn- checked-totals [plan target]
  ;; Automatic placement runs the CPU reference once. Explicit device
  ;; placement has to agree with that reference before publication.
  (let [out (try (t/execute plan (if (= target :auto) :cpu target))
                 (catch _ (assoc (t/execute plan :cpu) :fallback true)))]
    (if (= :gpu (:target out))
      (let [cpu (t/execute plan :cpu)]
        (if (= (:totals cpu) (:totals out)) out (assoc cpu :fallback true)))
      out)))

(defn- aggregate-edits [totals s target edits wide?]
  (let [view {:view [(:stream s) :join] :query :multiplicity :added edits :removed []
              :basis (:position s) :previous (:basis totals)}]
    (a/check (and (#{:cpu :gpu :auto} target)
                  (= (:position s) (inc (or (:basis totals) 0)))
                  (= (:prior s) (:receipt totals))) :aggregate-gap)
    (let [out (if wide?
                (cond-> (t/wide-cpu totals view (:workers s))
                  (= :gpu target) (assoc :fallback true))
                (checked-totals (t/split totals view (:workers s)) target))]
      (assoc out :receipt (:receipt s)))))

(defn aggregate
  "Maintain joined multiplicity per key from a full pair delta."
  [totals s target]
  (aggregate-edits totals s target (mapv (fn [[[k l r] w]] [l k w]) (:delta s)) false))

(defn- check-cut! [s totals]
  (a/check (if (zero? (:position s))
             (and (nil? (:basis totals)) (nil? (:receipt totals)) (every? zero? (:totals totals)))
             (and (= (:receipt s) (:receipt totals))
                  (= (:position s) (:basis totals))
                  (= [(:stream s) :join] (:origin totals))
                  (= :multiplicity (:query totals))))
           :unsealed))

(defn- verify-totals! [s totals]
  ;; At a transfer boundary check the two bags directly. The count at
  ;; one join key is the product of their weights, without expanding pairs.
  (check-cut! s totals)
  (a/check (and (int? (:workers s)) (<= 1 (:workers s) 32)) :invalid-plan)
  (let [counts (t/values totals) groups (:groups totals) amounts (:totals totals)]
    (a/check (and (vector? groups) (vector? amounts)
                  (<= 1 (count groups) 65536)
                  (= (count groups) (count amounts) (count counts))
                  (every? #(and (int? %) (<= 0 %)) amounts)) :wrong-totals)
    ;; Correct shard placement makes each key unique. Count matches
    ;; instead of allocating a smaller copy of the totals map per key.
    (let [positive (transduce (filter pos?) (completing (fn [n _] (inc n))) 0 amounts)
          matched
          (reduce (fn [n [slot part]]
                    (reduce (fn [seen [k [left right]]]
                              (a/check (= slot (mod k (:workers s))) :wrong-shard)
                              (let [weight (multiplicity [left right])]
                                (a/check (= weight (get counts k 0)) :wrong-totals)
                                (if (pos? weight) (inc seen) seen)))
                            n part))
                  0 (:shards s))]
      (a/check (= positive matched) :wrong-totals))
    counts))

(defn advance-view [{:keys [join totals]} b target]
  (check-cut! join totals)
  (let [next (advance join b)]
    (if (= (:position next) (:position join))
      {:join next :totals totals}
      {:join next :totals (aggregate totals next target)})))

(defn advance-counts
  "Count matches without producing pair deltas. Declare every touched
   key in totals. Retain both bags so later batches can request pairs
   with advance-view. Checkpoints and ownership checks are unchanged."
  [{:keys [join totals]} b target]
  (check-cut! join totals)
  (let [next (apply-batch join b true)]
    (if (= (:position next) (:position join))
      {:join next :totals totals}
      (let [edits (mapv (fn [[k n]] [k k n]) (:delta next))
            wide? (some #(not (<= -2147483647 % 2147483647)) (vals (:delta next)))]
        {:join (assoc next :delta {} :prior :duplicate)
         :totals (aggregate-edits totals next target edits wide?)}))))

(defn freeze [{:keys [join totals]}]
  (verify-totals! join totals)
  (let [frame (wire/encode-wire [(:frame (checkpoint join)) totals])]
    {:pin (a/digest frame) :frame frame :bytes (ec.data.bytes/size frame)}))

(defn thaw [frame pin workers]
  (a/check (= pin (a/digest frame)) :bad-checkpoint)
  (let [[raw totals] (wire/decode-wire frame)
        s (restore raw (a/digest raw) workers)]
    (verify-totals! s totals)
    {:join s :totals totals}))

(defn switch! [slot active shadow]
  (let [next (promote (:join active) (:join shadow))]
    (a/check (= (verify-totals! (:join active) (:totals active))
                (verify-totals! next (:totals shadow))) :wrong-totals)
    (swap! slot (fn [current]
                  (a/check (= current active) :stale-publisher)
                  (assoc shadow :join next)))
    next))

;; Browser exchange is only for joins whose complete numeric inputs are
;; approved for disclosure. Native checkpoints and provider identities stay
;; on the trusted host. No browser result is authoritative on its own.
(defn- pair-rows [bag]
  (a/check (every? (fn [[v n]] (and (int? v) (<= -1000000 v 1000000) (int? n))) bag)
           :bad-row)
  (mapv (fn [v] [v (get bag v)]) (sort (keys bag))))

(defn- browser-plan [{:keys [join totals]} b]
  (let [[stream pos prev left right] b
        groups (:groups totals)]
    (a/check (and (vector? b) (= 5 (count b)) (int? pos) (= stream (:stream join))
                  (= pos (inc (:position join))) (= prev (:receipt join))) :gap)
    (a/check (and (<= 1 (count groups) 256)
                  (every? #(and (int? %) (<= 0 % 2147483647)) groups)
                  (<= (reduce + 0 (map count (vals (:shards join)))) (count groups))) :browser-limit)
    (verify-totals! join totals)
    (let [dl (index left) dr (index right)
          changed (into (set (keys dl)) (keys dr))
          known (set groups)
          parts (cells join)]
      (a/check (<= (count changed) 32) :fanout)
      (a/check (and (every? known changed) (every? known (keys parts))) :unknown-group)
      (a/check (<= (transduce (map (fn [[l r]] (+ (count l) (count r)))) + 0 (vals parts))
                   4096) :browser-limit)
      (let [rows (mapv (fn [k]
                         (let [[l r] (get parts k [{} {}])]
                           [k (pair-rows l) (pair-rows r)
                            (pair-rows (get dl k {})) (pair-rows (get dr k {}))])) groups)
            token (a/digest ["browser.join.v1" (:generation join) b rows])]
        {:request [token rows] :dl dl :dr dr :parts parts}))))

(defn browser-request
  "Export only a completely authorized numeric join and the next signed
   batch. The receiver sees both input bags, including unmatched values.
   Keep view and batch on the host for install-browser!."
  [view b]
  (:request (browser-plan view b)))

(defn- returned-side [rows expected]
  (a/check (and (vector? rows) (= (count expected) (count rows))
                (every? #(and (vector? %) (= 2 (count %)) (every? int? %)) rows))
           :bad-checkpoint)
  (let [bag (into {} rows)]
    (a/check (= expected bag) :divergent)
    bag))

(defn install-browser!
  "Verify an untrusted move-counts reply against the host's current view
   and exact batch. Resume as a sealed checkpoint with a new generation.
   The host must still authorize this operation at installation time."
  [slot active b reply workers]
  (let [{:keys [request parts dl dr]} (browser-plan active b)
        s (:join active) groups (get-in active [:totals :groups])
        receipt (a/digest b) pos (second b)
        seed (assoc (start (:stream s) workers) :generation (inc (:generation s))
                    :position pos :receipt receipt :prior :duplicate)]
    (a/check (and (vector? reply) (= 2 (count reply)) (= (first request) (first reply))
                  (vector? (second reply)) (= (count groups) (count (second reply)))) :bad-checkpoint)
    (let [[next amounts]
          (reduce (fn [[state counts] row]
                    (let [k (nth groups (count counts))
                          [l r] (get parts k [{} {}])]
                      (a/check (and (vector? row) (= 4 (count row)) (int? (first row))
                                    (= k (first row)) (int? (nth row 3))) :bad-checkpoint)
                      (let [pair [(returned-side (nth row 1) (integrate l (get dl k {})))
                                  (returned-side (nth row 2) (integrate r (get dr k {})))]]
                        [(install state [k pair {}]) (conj counts (nth row 3))])))
                  [seed []] (second reply))
          totals {:groups groups :totals amounts :origin [(:stream s) :join]
                  :query :multiplicity :basis pos :receipt receipt :target :browser}]
      (verify-totals! next totals)
      (swap! slot (fn [current]
                    (a/check (= current active) :stale-publisher)
                    {:join next :totals totals})))))
