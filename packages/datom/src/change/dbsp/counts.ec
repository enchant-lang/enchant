(ns datom.change.dbsp.counts
  "Recoverable private count projections. One ordered batch stream per
   plan. Each replica keeps its own fenced receipt log and checkpoints."
  (:require [datom :as d] [datom.replica.apply :as log] [datom.replica.attributes :as a]
            [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]))

(def ^:private interval 8)
(def ^:private command "movable-counts.v1")

;; Only immutable inputs and the group order identify the computation.
;; Worker count, device and the local log fence may differ on each replica.
(defn- plan-id [stream groups]
  (a/check (and (a/label? stream) (vector? groups) (<= 1 (count groups) 65536)
                (every? #(and (int? %) (<= 0 % 2147483647)) groups)
                (= (count groups) (count (set groups)))) :invalid-plan)
  (a/digest [command stream groups]))

(defn- row [db stream plan n]
  (let [r (d/entity db [:replica/operation (str stream "/" n)])
        e (:replica/entry r) input (:input e) result (:result (:replica/result r))]
    (a/check (and (= command (:command e)) (= stream (:stream e))
                  (= n (:position e)) (= plan (:plan input))
                  (= stream (first (:batch input))) (= n (second (:batch input)))
                  (= (:receipt result) (a/digest (:batch input)))) :wrong-history)
    [(:batch input) result]))

(defn- cursor [plan view]
  (assoc (select-keys (:join view) [:stream :position :receipt]) :plan plan))

(defn- verify-pin [db stream plan pin]
  (let [n (:position pin)
        hash (if (zero? n) (:receipt (m/start stream 1))
               (:receipt (second (row db stream plan n))))]
    (a/check (= pin {:stream stream :plan plan :position n :receipt hash}) :wrong-history)))

(defn- restore [db stream plan groups workers]
  (let [n (log/position db stream) base (- n (mod n interval))
        start (if (zero? base)
                {:join (m/start stream workers) :totals (t/start groups)}
                (let [[_ result] (row db stream plan base)
                      {:keys [frame pin]} (:snapshot result)
                      v (m/thaw frame pin workers)]
                  (a/check (and (= groups (get-in v [:totals :groups]))
                                (= stream (get-in v [:join :stream]))
                                (= base (get-in v [:join :position]))
                                (= (:receipt result) (get-in v [:join :receipt]))) :wrong-history)
                  v))]
    (loop [view start i (inc base)]
      (if (> i n) view
        (recur (m/advance-counts view (first (row db stream plan i)) :cpu) (inc i))))))

(defn- persist! [conn token plan before batch target]
  (let [view (m/advance-counts before batch target)
        {:keys [stream position receipt]} (:join view)
        entry {:stream stream :position position :id (str position) :command command
               :input {:plan plan :batch batch}}
        result (cond-> {:receipt receipt}
                 (zero? (mod position interval)) (assoc :snapshot (m/freeze view)))
        ;; Compute, verify and encode before entering the writer turn.
        ;; A lost sync reply leaves the cache unchanged. log/apply! checks
        ;; the local fence on both fresh applications and exact retries.
        answer (log/apply! conn entry
                 (fn [db _ _]
                   (verify-pin db stream plan (cursor plan before))
                   {:tx [] :result result}) token)]
    (a/check (= receipt (get-in answer [:result :receipt])) :wrong-history)
    view))

(defn resume!
  "Resume one host-approved private projection on a local fenced log.
   Pass a trusted prefix pin, or nil at bootstrap. Call view and pin with
   no arguments. commit! takes a batch and target, returning a synced pin.
   Only the last batch can be retried. Readers must still check authority."
  [conn token groups workers floor]
  (let [stream (:stream token) plan (plan-id stream groups)
        db (log/committed-db! conn stream (if (nil? floor) 0 (:position floor)))
        _ (a/check (= token (:replica/fence (d/entity db [:replica/stream stream]))) :writer-fenced)
        _ (when-not (nil? floor) (verify-pin db stream plan floor))
        state (atom (restore db stream plan groups workers))
        lock (ec.system.process/lock)]
    {:view (fn [] @state)
     :pin (fn [] (cursor plan @state))
     :commit! (fn [batch target]
                (ec.system.process/with-lock lock
                  (fn []
                    (let [next (persist! conn token plan @state batch target)]
                      (reset! state next)
                      (cursor plan next)))))}))

(defn page!
  "Trusted peers only. Read at most eight private batches from one synced
   basis. The caller authenticates the source and checks the final pin."
  [conn stream groups after limit]
  (a/check (and (int? limit) (<= 1 limit interval)) :invalid-page)
  (let [plan (plan-id stream groups) offset (:position after)
        db (log/committed-db! conn stream offset)
        _ (verify-pin db stream plan after)
        end (min (log/position db stream) (+ offset limit))]
    (mapv (fn [n] (first (row db stream plan n))) (range (inc offset) (inc end)))))
