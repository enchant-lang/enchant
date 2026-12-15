;; rig.trace — Unified Local & Cross-Node HLC Causal Tracing for Rig
;;
;; 100% pure native Enchant built on `ec.system.cluster.trace` + `rig.state`:
;;   - Hybrid Logical Clocks (`[physical-ms logical-counter node-id]`) guarantee
;;     a globally consistent happened-before order across fibers and TCP nodes.
;;   - Automatic causal `:parent` linking tracks component lifecycles (`:start`,
;;     `:reload`, `:freeze`, `:thaw`, `:crash`, `:recovered`, `:stop`), custom
;;     application events (`trace-event!`), 2PC rollouts, and multi-hop RPCs.
;;   - `explain` walks backward from any event (or error) to its causal root cause.
;;   - `trace-diff` pairs Datom `as-of` bitemporal snapshots with the causal trace.
;;   - `shrink!` minimizes a failing distributed schedule to its smallest trigger.

(ns ^:native rig.trace
  "Unified local and distributed Hybrid Logical Clock (HLC) causal tracing."
  (:require [ec.system.cluster.trace :as ctrace]
            [rig.state :as state]))

(def DEFAULT-CAP 4096)

(defn new-tracer
  "Create a linearizable, capacity-bounded HLC causal tracer for `node-ids`.
   `opts`:
     :cap          — ring buffer capacity (default 4096)
     :default-node — default node keyword when omitted (default `(first node-ids)` or `:local`)"
  ([] (new-tracer [:local] {}))
  ([node-ids] (new-tracer node-ids {}))
  ([node-ids opts]
   (let [nids (if (seq node-ids) (vec node-ids) [:local])
         cap (or (:cap opts) DEFAULT-CAP)
         dnode (or (:default-node opts) (first nids) :local)]
     {:rig/tracer? true
      :recorder (ctrace/new-recorder nids cap)
      :default-node dnode
      :last-by-node (atom {})
      :last-by-key (atom {})
      :active-span (atom {})})))

(defn- normalize-event [ev]
  (when ev
    (let [pl (or (:payload ev) {})
          k (when (map? pl) (:key pl))
          err (when (map? pl) (:error pl))
          data (if (and (map? pl) (contains? pl :data)) (:data pl) pl)]
      {:eid (:eid ev)
       :parent (:parent ev)
       :node (:node ev)
       :hlc (:hlc ev)
       :op (:op ev)
       :key k
       :payload data
       :error err})))

(defn active-span
  "Return the currently active request span eid for `[node k]`, if any."
  [tracer node k]
  (when tracer
    (get @(:active-span tracer) [(or node (:default-node tracer) :local) k])))

(defn set-active-span!
  "Set or clear the active request span eid for `[node k]`."
  [tracer node k eid]
  (when tracer
    (let [nd (or node (:default-node tracer) :local)]
      (if (some? eid)
        (swap! (:active-span tracer) assoc [nd k] eid)
        (swap! (:active-span tracer) dissoc [nd k]))))
  eid)

(defn last-eid
  "Return the most recently recorded event id for `node` (or `[node k]`)."
  ([tracer node]
   (get @(:last-by-node tracer) (or node (:default-node tracer) :local)))
  ([tracer node k]
   (let [nd (or node (:default-node tracer) :local)]
     (or (get @(:last-by-key tracer) [nd k])
         (get @(:last-by-node tracer) nd)))))

(defn record!
  "Record a causally linked HLC event into `tracer`.

   `ev-map`:
     :node        — node keyword (defaults to tracer's `:default-node`)
     :key         — component key (e.g. `:db`, `:api`)
     :op          — operation keyword (e.g. `:start`, `:freeze`, `:rpc-send`, `:order/failed`)
     :parent      — explicit causal parent eid (nil for root); if key `:parent` is
                    absent, automatically links to the previous event for `[node key]`
     :remote-hlc  — remote HLC `[pt lc node]` to merge via `hlc-recv`
     :payload     — arbitrary EDN event data
     :error       — optional error value/map"
  [tracer ev-map]
  (when tracer
    (let [node (or (:node ev-map) (:default-node tracer) :local)
          k (:key ev-map)
          op (or (:op ev-map) :event)
          parent (if (contains? ev-map :parent)
                   (:parent ev-map)
                   (when (some? k)
                     (get @(:last-by-key tracer) [node k])))
          remote-hlc (:remote-hlc ev-map)
          wrapped {:key k
                   :data (or (:payload ev-map) {})
                   :error (:error ev-map)}
          raw (ctrace/record-event! (:recorder tracer) node parent remote-hlc op wrapped)
          eid (:eid raw)]
      (swap! (:last-by-node tracer) assoc node eid)
      (when (some? k)
        (swap! (:last-by-key tracer) assoc [node k] eid))
      (normalize-event raw))))

(defn- matches-filter? [ev f]
  (let [n-ok (if-let [nf (:node f)]
               (if (set? nf) (contains? nf (:node ev)) (= nf (:node ev)))
               true)
        k-ok (if (contains? f :key)
               (let [kf (:key f)]
                 (if (set? kf) (contains? kf (:key ev)) (= kf (:key ev))))
               true)
        o-ok (if-let [of (:op f)]
               (if (set? of) (contains? of (:op ev)) (= of (:op ev)))
               true)
        e-ok (if (:error? f) (some? (:error ev)) true)
        s-ok (if-let [se (:since-eid f)] (> (:eid ev) se) true)]
    (and n-ok k-ok o-ok e-ok s-ok)))

(defn events
  "Return the globally HLC-ordered causal event timeline from `tracer`.

   Optional `filter-opts`:
     :node       — filter by node keyword (or set of nodes)
     :key        — filter by component key (or set of keys)
     :op         — filter by op keyword (or set of ops)
     :error?     — when true, return only events with non-nil `:error`
     :since-eid  — only events with `:eid` strictly greater than `since-eid`
     :limit      — keep only the last `limit` matching events"
  ([tracer] (events tracer {}))
  ([tracer filter-opts]
   (if-not tracer
     []
     (let [stitched (mapv normalize-event (ctrace/stitch-causal-dag (:recorder tracer)))
           filtered (if (seq filter-opts)
                      (vec (filter #(matches-filter? % filter-opts) stitched))
                      stitched)
           lim (:limit filter-opts)]
       (if (and (int? lim) (> lim 0) (> (count filtered) lim))
         (subvec filtered (- (count filtered) lim))
         filtered)))))

(defn find-event
  "Look up a single normalized event by integer `eid`."
  [tracer eid]
  (first (filter #(= eid (:eid %)) (events tracer))))

(defn last-event
  "Return the most recent matching event from `tracer` (or nil)."
  ([tracer] (last (events tracer)))
  ([tracer filter-opts] (last (events tracer filter-opts))))

(defn explain
  "Walk backward via `:parent` pointers across the HLC-stitched DAG from `target`
   (an integer `:eid` or an event map) to its causal root cause.
   Returns the ordered root-cause chain `[root-ev ... target-ev]`."
  [tracer target]
  (if-not tracer
    []
    (let [raw-dag (ctrace/stitch-causal-dag (:recorder tracer))
          target-eid (if (map? target) (:eid target) target)
          target-raw (first (filter #(= target-eid (:eid %)) raw-dag))]
      (if-not target-raw
        []
        (mapv normalize-event (ctrace/trace-ancestry raw-dag target-raw))))))

(defn trace-diff
  "Compare system topology between two Datom `basis-t` timestamps `t1` and `t2`,
   returning component state diffs alongside the causal trace timeline."
  [tracker tracer t1 t2]
  (let [before (state/as-of tracker t1)
        after (state/as-of tracker t2)
        b-by-k (reduce (fn [m c] (assoc m (:key c) c)) {} (:components before))
        a-by-k (reduce (fn [m c] (assoc m (:key c) c)) {} (:components after))
        all-ks (vec (sort-by pr-str (set (concat (keys b-by-k) (keys a-by-k)))))
        changes (vec
                 (keep (fn [k]
                         (let [bc (get b-by-k k)
                               ac (get a-by-k k)]
                           (when (or (not= (:state bc) (:state ac))
                                     (not= (:hash bc) (:hash ac))
                                     (not= (:restarts bc) (:restarts ac)))
                             {:key k
                              :before-state (:state bc)
                              :after-state (:state ac)
                              :before-hash (:hash bc)
                              :after-hash (:hash ac)
                              :before-restarts (:restarts bc)
                              :after-restarts (:restarts ac)})))
                       all-ks))]
    {:t1 t1
     :t2 t2
     :before before
     :after after
     :state-changes changes
     :events (events tracer)}))

(defn shrink!
  "Shrink a noisy multi-node event `schedule` to the minimal causal sequence
   that still triggers `anomaly-pred`."
  [schedule anomaly-pred]
  (ctrace/shrink-distributed-anomaly! schedule anomaly-pred))

(defn trace-plugin
  "Build a `:rig/plugins` middleware that automatically records every component
   lifecycle signal (`:start`, `:stop`, `:freeze`, `:thaw`, `:suspend`, `:resume`,
   `:health`, custom signals) into `tracer`."
  ([tracer] (trace-plugin tracer nil))
  ([tracer node-id]
   {:name :rig.trace/plugin
    :post-signal
    (fn [ctx]
      (when tracer
        (record! tracer
                 {:node (or node-id (:default-node tracer) :local)
                  :key (:key ctx)
                  :op (:signal ctx)
                  :payload (cond-> {:ok (boolean (:ok ctx))
                                    :ms (or (:ms ctx) 0)}
                             (:attempt ctx) (assoc :attempt (:attempt ctx))
                             (:snapshot-id ctx) (assoc :snapshot-id (:snapshot-id ctx))
                             (:digest ctx) (assoc :digest (:digest ctx))
                             (:realm-id ctx) (assoc :realm-id (:realm-id ctx)))
                  :error (:error ctx)}))
      ctx)}))
