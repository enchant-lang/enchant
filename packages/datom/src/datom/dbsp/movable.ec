(ns datom.dbsp.movable
  "A bounded integer equijoin. Each committed batch seals both inputs.
   Only the active host may publish. Checkpoint pins belong to that host."
  (:require [datom.replica.attributes :as a] [ec.runtime.cluster :as wire]
            [datom.dbsp.totals :as t]))

(defn start [stream workers]
  (a/check (and (a/label? stream) (int? workers) (<= 1 workers 32)) :invalid-plan)
  {:stream stream :workers workers :position 0 :receipt (a/digest ["join.v1" stream])
   :shards {} :generation 1 :delta {}})

(defn batch [s left right]
  [(:stream s) (inc (:position s)) (:receipt s) left right])

(defn- add [m k w]
  (let [v (+ w (get m k 0))]
    (if (zero? v) (dissoc m k) (assoc m k v))))

(defn- index [rows]
  (a/check (and (vector? rows) (<= (count rows) 4096)) :batch-limit)
  (reduce (fn [m r]
            (let [[k v w] r]
            (a/check (and (vector? r) (= 3 (count r)) (every? int? r)
                          (<= 0 k 2147483647) (<= -1000000 v 1000000)
                          (<= -1000000 w 1000000)) :bad-row)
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

(defn- step [s dl dr k]
  (let [[l r] (cell s k) x (get dl k {}) y (get dr k {})
        nl (integrate l x) nr (integrate r y)]
    ;; dL*R + (L+dL)*dR includes simultaneous insertion and removal.
    [k [nl nr] (product k (product k {} x r) nl y)]))

(defn- install [s [k pair changes]]
  (let [slot (mod k (:workers s)) part (get (:shards s) slot {})]
    (-> s (assoc-in [:shards slot] (if (= [{} {}] pair) (dissoc part k) (assoc part k pair)))
        (update :delta into changes))))

(defn- apply-batch [s b stream pos prev left right]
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
            run (fn [part] (mapv #(step s x y %) part))
            results (if (< (count jobs) 2) (mapv run jobs)
                      (mapv #(Task/await % 30000) (mapv (fn [part] (Task/async (fn [] (run part)))) jobs)))]
        (reduce install (assoc s :position pos :prior (when (pos? (:position s)) prev) :receipt (a/digest b) :delta {} :touched (count ks))
                (mapcat identity results))))))

(defn advance [s b]
  (let [[stream pos prev left right] b]
    (apply-batch s b stream pos prev left right)))

(defn cells [s] (into {} (mapcat seq (vals (:shards s)))))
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

(defn aggregate
  "Maintain joined multiplicity per key. An unavailable device can retry
   the same immutable plan on the CPU before any result is exposed."
  [totals s target]
  (let [edits (mapv (fn [[[k l r] w]] [l k w]) (:delta s))
        view {:view [(:stream s) :join] :query :multiplicity :added edits :removed []
              :basis (:position s) :previous (:basis totals)}]
    (a/check (and (#{:cpu :gpu :auto} target)
                  (= (:position s) (inc (or (:basis totals) 0)))
                  (= (:prior s) (:receipt totals))) :aggregate-gap)
    (let [p (t/split totals view (:workers s))]
      (let [out (try (t/execute p target)
                     (catch _ (assoc (t/execute p :cpu) :fallback true)))
            checked (if (= :gpu (:target out))
                      (let [cpu (t/execute p :cpu)]
                        (if (= (:totals cpu) (:totals out)) out (assoc cpu :fallback true))) out)]
        (assoc checked :receipt (:receipt s))))))

(defn advance-view [{:keys [join totals]} b target]
  (let [next (advance join b)]
    (if (= (:position next) (:position join))
      {:join next :totals totals}
      {:join next :totals (aggregate totals next target)})))

(defn freeze [{:keys [join totals]}]
  (a/check (= (:receipt join) (:receipt totals)) :unsealed)
  (let [frame (wire/encode-wire [(:frame (checkpoint join)) totals])]
    {:pin (a/digest frame) :frame frame :bytes (ec.data.bytes/size frame)}))

(defn thaw [frame pin workers]
  (a/check (= pin (a/digest frame)) :bad-checkpoint)
  (let [[raw totals] (wire/decode-wire frame)
        s (restore raw (a/digest raw) workers)]
    (a/check (= (:receipt s) (:receipt totals)) :unsealed)
    {:join s :totals totals}))

(defn switch! [slot active shadow]
  (let [next (promote (:join active) (:join shadow))]
    (a/check (= (t/values (:totals active)) (t/values (:totals shadow))) :wrong-totals)
    (swap! slot (fn [current]
                  (a/check (= current active) :stale-publisher)
                  (assoc shadow :join next)))
    next))
