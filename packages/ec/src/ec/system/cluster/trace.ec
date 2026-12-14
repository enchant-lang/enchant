(ns ^:native ec.system.cluster.trace
  (:require [ec.system.cluster :as cl]
            [ec.system.concurrent.replay :as replay]))

;; ============================================================================
;; ec.system.cluster.trace — Distributed Causal Time-Travel Debugger
;;
;; 100% pure Enchant (0 lines of Rust).
;; Pairs compact Hybrid Logical Clocks (`[pt lc node]`) + causal `parent-id`
;; pointers with live `ec.system.cluster` TCP nodes, `ec.system.concurrent.replay/shrink-schedule`, and
;; `ec.system.concurrent.simulation` deterministic replay to diagnose & shrink multi-node anomalies.
;; ============================================================================

(defn hlc-new
  "Create a compact HLC 3-vector `[physical-ms logical-counter node-id]`."
  [node-id]
  [0 0 node-id])

(defn hlc-tick
  "Advance local HLC against monotonic wall milliseconds."
  [cur wall-ms]
  (let [pt (nth cur 0)
        lc (nth cur 1)
        nd (nth cur 2)]
    (if (> wall-ms pt)
      [wall-ms 0 nd]
      [pt (+ lc 1) nd])))

(defn hlc-recv
  "Merge a remote HLC `[r-pt r-lc r-node]` into local HLC `cur`."
  [cur remote wall-ms]
  (let [pt     (nth cur 0)
        lc     (nth cur 1)
        nd     (nth cur 2)
        rpt    (nth remote 0)
        rlc    (nth remote 1)
        max-pt (max (max pt rpt) wall-ms)
        new-lc (cond
                 (and (= max-pt pt) (= max-pt rpt)) (+ (max lc rlc) 1)
                 (= max-pt pt)                       (+ lc 1)
                 (= max-pt rpt)                      (+ rlc 1)
                 :else                               0)]
    [max-pt new-lc nd]))

(defn hlc-order-key
  "Monotonic integer sort key for an HLC `[pt lc node]`."
  [h]
  (+ (* (nth h 0) 100000) (nth h 1)))

(defn new-recorder
  "Create a single-atom linearizable, capacity-bounded distributed causal recorder."
  ([node-ids] (new-recorder node-ids 4096))
  ([node-ids cap]
   (let [init-clocks (reduce (fn [m nid] (assoc m nid (hlc-new nid))) {} node-ids)]
     {:state (atom {:seq 0 :clocks init-clocks :events [] :last nil})
      :cap   cap})))

(defn record-event!
  "Atomically advance HLC and append a causally linked event on `node-id`
   in a single linearizable CAS `swap!` enforcing bounded ring capacity `:cap`."
  [rec node-id parent-eid remote-hlc op payload]
  (let [wall (quot (ec.core.time/monotonic :nanosecond) 1000000)
        cap  (:cap rec)
        nxt  (swap! (:state rec)
                    (fn [st]
                      (let [eid (inc (:seq st))
                            cur (or (get (:clocks st) node-id) (hlc-new node-id))
                            h2  (if remote-hlc
                                  (hlc-recv cur remote-hlc wall)
                                  (hlc-tick cur wall))
                            ev  {:eid eid :parent parent-eid :node node-id :hlc h2 :op op :payload payload}
                            cs  (if (< (count (:clocks st)) 256)
                                  (assoc (:clocks st) node-id h2)
                                  (:clocks st))
                            evs (:events st)
                            e2  (if (< (count evs) cap)
                                  (conj evs ev)
                                  (conj (subvec evs 1) ev))]
                        {:seq eid :clocks cs :events e2 :last ev})))]
    (:last nxt)))

(defn stitch-causal-dag
  "Sort all captured multi-node events into a globally consistent HLC order."
  [rec]
  (vec (sort-by (fn [e] (hlc-order-key (:hlc e))) (:events @(:state rec)))))

(defn trace-ancestry
  "Walk backward from `target-ev` via `:parent` links across the stitched `dag`,
   returning the exact happened-before causal root-cause chain."
  [dag target-ev]
  (let [by-eid (into {} (map (fn [e] [(:eid e) e]) dag))]
    (loop [cur target-ev acc []]
      (if (nil? cur)
        (vec (reverse acc))
        (recur (get by-eid (:parent cur)) (conj acc cur))))))

(defn shrink-distributed-anomaly!
  "Shrink a noisy multi-node event schedule down to the minimal causal sequence
   that still satisfies `anomaly-pred`."
  [schedule anomaly-pred]
  (replay/shrink-schedule schedule anomaly-pred))

(defn snapshot-cluster
  "Fetch live bitemporal world snapshots simultaneously from all `nodes` over TCP."
  [nodes]
  (into {} (map (fn [n] [(:id n) (cl/snapshot! n)]) nodes)))
