(ns ^:native ec.io.api.disclosure
  "A trusted host creates one serialized subscription per authorized client.
   Keep the handle, graph, receipts and private projection code on that host."
  (:require [datom :as d] [ec.io.api.relationship :as rel] [connector.connected :as cc]))

(defn- require! [x]
  (when-not x (throw (ex-info "Unavailable" {}))))

(defn- pin-authority [resolve expected]
  ;; A missing decision can recover. A different grant ends this channel
  ;; even if a lagging resolver later presents the old token again.
  (let [retired (atom false)]
    (fn []
      (when-not @retired
        (let [current (resolve)]
          (when (and (some? current) (not= expected current))
            (reset! retired true))
          current)))))

(defn- release [ledger host q tick authority expected project cap]
  (try
    (require! (and (= q (:graph tick)) (= (set (:roots q)) (set (keys (:rows tick))))
                   (= expected (authority))))
    ;; Run the host projection before rechecking its entire dependency graph.
    (let [visible (project (:rows tick))
          limits (zipmap (map :provider (vals (:catalog host))) (repeat (count (:catalog host)) 0))
          fresh (rel/run-graph! ledger host q tick (:reads tick) limits)
          policy (authority)
          now (cc/now)]
      (require! (and (= policy expected) (= (:proof tick) (:proof fresh))
                     (= (:rows tick) (:rows fresh)) (= q (:graph fresh))
                     (= (:basis fresh) (d/basis-t (d/db ledger)))
                     (<= (:at tick) (:at fresh) now) (< now (:valid-until fresh))))
      {:rows visible :until (min (+ now cap) (:valid-until fresh))})
    (catch _ {:rows #{} :until 0})))

(defn subscribe
  "authority must read the current principal, policy revision and complete
   coverage from a trusted resolver. Return nil on gaps or uncertainty.
   Use a new channel after a policy revision. Invoke from one owner process."
  [ledger host query authority select? cap]
  (let [expected (authority)
        authority (pin-authority authority expected)
        q (rel/graph host (:roots query) (:stages query))
        state (atom {:rows #{} :position 0})]
    (require! (and (string? expected) (seq expected) (= q query)
                   (int? cap) (<= 1 cap 60000)))
    (fn [budget limits]
      (let [s @state
            tick (try (when (= expected (authority))
                        (rel/run-graph! ledger host q (:tick s) budget limits))
                      (catch _ nil))
            result (release ledger host q tick authority expected
                            (fn [rows] (set (filter #(select? (get rows %)) (:roots q)))) cap)
            before (:rows s) after (:rows result)
            pos (inc (:position s))]
        (reset! state {:tick tick :rows after :position pos})
        (assoc result :position pos
               :added (set (remove before after)) :removed (set (remove after before)))))))

(defn display
  "Each response is a full replacement on a dedicated ordered channel.
   Keep the high watermark even when clearing an expired projection."
  [prior frame now]
  (let [current (if (> (:position frame) (get prior :position 0)) frame prior)]
    {:position (:position current) :until (:until current)
     :rows (if (< now (:until current)) (:rows current) #{})}))

(defn browser-frame
  "Replace all authorized slots on one read-only projection channel.
   Bind aliases once per channel. A complete snapshot can cross a gap."
  [frame aliases]
  (let [{:keys [position until rows]} frame]
    (require! (and (map? aliases) (<= 1 (count aliases) 64)
                   (every? string? (keys aliases))
                   (= (count aliases) (count (set (vals aliases))))
                   (every? #(and (int? %) (<= 0 % 2147483647)) (vals aliases))
                   (int? position) (pos? position) (int? until) (<= 0 until)
                   (set? rows) (every? #(contains? aliases %) rows)))
    ;; A queued result may already have expired. Do not put its old
    ;; selections on the wire even if the recipient also checks expiry.
    (let [live? (< (cc/now) until)]
      {:op "selection" :kind "snapshot" :position position :until (if live? until 0)
       :edits (mapv (fn [root] [(get aliases root) (when (and live? (contains? rows root)) "ready")])
                    (sort (keys aliases)))})))

(defn count-channel
  "Host-owned channel for a reviewed aggregate. Classify each graph path
   into one approved label. Materialize must return a verified private
   count state. Send only the independently recomputed totals or deltas.
   Pass the last applied public position, or nil for a fresh snapshot."
  [ledger host query authority classify materialize aliases cap]
  (let [expected (authority)
        authority (pin-authority authority expected)
        q (rel/graph host (:roots query) (:stages query))
        _ (require! (and (string? expected) (seq expected) (= q query)
                         (int? cap) (<= 1 cap 60000)))
        _ (browser-frame {:position 1 :until 0 :rows #{}} aliases)
        labels (vec (sort (keys aliases)))
        state (atom {:position 0 :until 0})
        project (fn [paths]
                  (let [counts (reduce (fn [m root]
                                        (let [k (classify (get paths root))]
                                          (require! (contains? aliases k))
                                          (update m k inc)))
                                 (zipmap labels (repeat (count labels) 0)) (:roots q))
                        chosen (materialize paths)]
                    (require! (= counts (:counts chosen)))
                    counts))]
    (fn [budget limits applied]
      (let [s @state
            pos (inc (:position s))
            tick (try (when (= expected (authority))
                        (rel/run-graph! ledger host q (:tick s) budget limits))
                      (catch _ nil))
            {:keys [rows until]} (release ledger host q tick authority expected project cap)
            now (cc/now)
            valid (and (map? rows) (< now until))
            delta (and valid (= applied (:position s)) (< now (:until s)))
            edits (if valid
                    (mapv (fn [k] [(get aliases k)
                                   (- (get rows k) (if delta (get (:rows s) k) 0))]) labels)
                    [])]
        (reset! state {:tick tick :position pos :rows rows :until (if valid until 0)})
        {:op "counts" :position pos :until (if valid until 0)
         :kind (cond (not valid) "clear" delta "delta" :else "snapshot")
         :edits edits}))))
