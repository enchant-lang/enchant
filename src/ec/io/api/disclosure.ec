(ns ^:native ec.io.api.disclosure
  "A trusted host creates one serialized subscription per authorized client.
   Keep the handle, graph, receipts and private projection code on that host."
  (:require [datom :as d] [ec.io.api.relationship :as rel] [connector.connected :as cc]))

(defn- require! [x]
  (when-not x (throw (ex-info "Unavailable" {}))))

(defn- release [ledger host q tick authority expected select? cap]
  (try
    (require! (and (= q (:graph tick)) (= (set (:roots q)) (set (keys (:rows tick))))
                   (= expected (authority))))
    ;; Only existing public root identifiers can cross the boundary.
    (let [visible (set (filter #(select? (get (:rows tick) %)) (:roots q)))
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
        q (rel/graph host (:roots query) (:stages query))
        state (atom {:rows #{} :position 0})]
    (require! (and (string? expected) (seq expected) (= q query)
                   (int? cap) (<= 1 cap 60000)))
    (fn [budget limits]
      (let [s @state
            tick (try (when (= expected (authority))
                        (rel/run-graph! ledger host q (:tick s) budget limits))
                      (catch _ nil))
            result (release ledger host q tick authority expected select? cap)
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
   Bind aliases once per channel. The worker requires consecutive frames."
  [frame aliases]
  (let [{:keys [position until rows]} frame]
    (require! (and (map? aliases) (<= 1 (count aliases) 64)
                   (every? string? (keys aliases))
                   (= (count aliases) (count (set (vals aliases))))
                   (every? #(and (int? %) (<= 0 % 2147483647)) (vals aliases))
                   (int? position) (pos? position) (int? until) (<= 0 until)
                   (set? rows) (every? #(contains? aliases %) rows)))
    {:position position :until until
     :edits (mapv (fn [root] [(get aliases root) (when (contains? rows root) "ready")])
                  (sort (keys aliases)))}))
