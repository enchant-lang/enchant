(ns ^:native integrations.sync.disclosure
  "A trusted host creates one serialized subscription per authorized client.
   Keep the handle, graph, receipts and private projection code on that host."
  (:require [datom :as d] [integrations.sync.planner :as rel] [integrations.sync.connected :as cc]))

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

(defn- project-tick [q tick project cap]
  (require! (and (= q (:graph tick)) (= (set (:roots q)) (set (keys (:rows tick))))))
  (let [[rows current?] (project (:rows tick))
        at (cc/now)]
    (require! (and (<= (:at tick) at) (< at (:valid-until tick))))
    {:tick tick :rows rows :current? current? :at at :until (min (+ at cap) (:valid-until tick))}))

(defn- stage [ledger host q prior budget limits authority expected project cap]
  (let [tick (try (when (= expected (authority))
                    (rel/run-graph! ledger host q prior budget limits))
                  (catch _ nil))]
    (try
      (require! (= expected (authority)))
      (let [result (project-tick q tick project cap)]
        (require! (= expected (authority)))
        result)
      (catch _ {:tick tick}))))

(defn- release [ledger host q authority expected release? {:keys [tick rows current? at until]}]
  (try
    (require! (and until (= expected (authority)) (< (cc/now) until)))
    ;; Recheck every dependency without dispatching a provider call.
    ;; Waiting for transport never extends the original display deadline.
    (let [limits (zipmap (map :provider (vals (:catalog host))) (repeat (count (:catalog host)) 0))
          fresh (rel/run-graph! ledger host q tick (:reads tick) limits)
          ;; A shared tick never shares clearance. Check the original
          ;; ledger before the final local and ownership observations.
          _ (when release? (require! (true? (release?))))
          local-ok (or (nil? current?) (current?))
          policy (authority)
          basis (d/basis-t (d/db ledger))
          now (cc/now)]
      (require! (and local-ok (= policy expected) (= (:proof tick) (:proof fresh))
                     (= (:rows tick) (:rows fresh)) (= q (:graph fresh))
                     (= (:basis fresh) basis)
                     (<= (:at tick) (:at fresh) now) (<= at now) (< now until) (< now (:valid-until fresh))))
      {:rows rows :until (min until (:valid-until fresh))})
    (catch _ {:rows #{} :until 0})))

(defn- channel [ledger host query resolver project cap emit initial]
  (let [resolve (if (map? resolver) (:resolve resolver) resolver)
        release? (when (map? resolver) (:release? resolver))
        _ (when (map? resolver) (require! (and (fn? resolve) (fn? release?))))
        expected (resolve)
        authority (pin-authority resolve expected)
        q (rel/graph host (:roots query) (:stages query))
        ticket (when initial (ec.system.process/make-ref))
        pending (atom (when initial [#{ticket} initial nil]))
        prior (atom (:tick initial))
        lock (ec.system.process/lock)
        prepare! (fn [budget limits readers]
                   (require! (or (nil? readers) (and (int? readers) (<= 1 readers 64))))
                   (ec.system.process/with-lock lock
                     (fn []
                       (reset! pending nil)
                       (let [tickets (mapv (fn [_] (ec.system.process/make-ref)) (range (or readers 1)))
                             result (stage ledger host q @prior budget limits authority expected project cap)]
                         (reset! prior (:tick result))
                         (reset! pending [(set tickets) result readers])
                         tickets))))]
    (require! (and (string? expected) (seq expected) (= q query)
                   (int? cap) (<= 1 cap 60000)))
    (cond-> {:stage! (fn [budget limits] (first (prepare! budget limits nil)))
     :stage-readers! (fn [budget limits readers]
                       (require! (some? readers))
                       (prepare! budget limits readers))
     :deliver!
     (fn [ticket applied]
       (ec.system.process/with-lock lock
         (fn []
           (when-let [[tickets result readers] @pending]
             (when (contains? tickets ticket)
               (let [left (disj tickets ticket)]
                 (reset! pending (when (seq left) [left result readers]))
                 ;; Sharing a computation never shares a delivery decision
                 ;; or a delta base. Transport happens outside this lock.
                 (emit (release ledger host q authority expected release? result)
                       (when-not readers applied))))))))}
      initial (assoc :ticket ticket))))

(defn queued-selection
  "Keep one private result at the host. Call :stage! with budget and limits.
   Call :deliver! with its local ticket immediately before sending. A reused
   or superseded ticket returns nil. A failed recheck withdraws the selection.
   Use a fresh authenticated stream for each worker or grant lifetime."
  [ledger host query authority select? cap]
  (let [state (atom {:rows #{} :position 0})
        project (fn [rows] [(set (filter #(select? (get rows %)) (:roots query))) nil])
        emit (fn [result _]
               (let [s @state before (:rows s) after (:rows result)
                     pos (inc (:position s))]
                 (reset! state {:rows after :position pos})
                 (assoc result :position pos
                        :added (set (remove before after)) :removed (set (remove after before)))))
        box (channel ledger host query authority project cap emit nil)]
    (assoc (dissoc box :stage-readers!) :deliver! (fn [ticket] ((:deliver! box) ticket nil)))))

(defn subscribe
  "authority must read the current principal, policy revision and complete
   coverage from a trusted resolver. Return nil on gaps or uncertainty.
   Use a new channel after a policy revision. Invoke from one owner process."
  [ledger host query authority select? cap]
  (let [box (queued-selection ledger host query authority select? cap)]
    (fn [budget limits] ((:deliver! box) ((:stage! box) budget limits)))))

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

(defn- standby [ledger host query resolve project cap emit budget limits]
  ;; This trusted host is approved for private work before it owns
  ;; disclosure. No authority token or transport ticket exists yet.
  (require! (and (= query (rel/graph host (:roots query) (:stages query)))
                 (int? cap) (<= 1 cap 60000)))
  (let [tick (rel/run-graph! ledger host query nil budget limits)
        initial (project-tick query tick project cap)
        lock (ec.system.process/lock)
        used (atom false)]
    (fn []
      (ec.system.process/with-lock lock
        (fn []
          (require! (not @used))
          (reset! used true)
          (channel ledger host query resolve project cap emit initial))))))

(defn- count-stream [ledger host query authority classify materialize aliases cap sample warm]
  (let [_ (browser-frame {:position 1 :until 0 :rows #{}} aliases)
        labels (vec (sort (keys aliases)))
        state (atom {:position 0 :until 0})
        project (fn [paths]
                  (let [local (when sample (sample))
                        links (:links local)
                        roots (if sample (vals links) (:roots query))
                        _ (when sample
                            (require! (and (some? (:cut local)) (map? links) (<= (count links) 64)
                                           (every? #(contains? paths %) roots))))
                        counts (transduce
                                 (map (fn [root] (classify (get paths root))))
                                 (completing (fn [m k]
                                               (require! (contains? aliases k))
                                               (update m k inc)))
                                 (zipmap labels (repeat (count labels) 0)) roots)
                        chosen (if sample (materialize paths local) (materialize paths))]
                    (require! (= counts (:counts chosen)))
                    [counts (when sample (fn [] (= local (sample))))]))
        emit (fn [{:keys [rows until]} applied]
               (let [s @state pos (inc (:position s))
                     now (cc/now)
                     valid (and (map? rows) (< now until))
                     delta (and valid (= applied (:position s)) (< now (:until s)))
                     edits (if valid
                             (mapv (fn [k] [(get aliases k)
                                            (- (get rows k) (if delta (get (:rows s) k) 0))]) labels)
                             [])]
                 (reset! state {:position pos :rows rows :until (if valid until 0)})
                 {:op "counts" :position pos :until (if valid until 0)
                  :kind (cond (not valid) "clear" delta "delta" :else "snapshot")
                  :edits edits}))]
    (if warm
      (standby ledger host query authority project cap emit (first warm) (second warm))
      (channel ledger host query authority project cap emit nil))))

(defn queued-counts
  "Stage with budget and limits. Deliver once with the local ticket and
   last applied position, or nil for a replacement snapshot. Superseded
   tickets return nil. Keep the handle and tickets inside the trusted host.
   :stage-readers! takes budget, limits and 1..64 readers sharing this
   exact grant. It returns single-use snapshot tickets. Recheck each
   at send time and use a separate count-reader per client sequence."
  [ledger host query authority classify materialize aliases cap]
  (count-stream ledger host query authority classify materialize aliases cap nil nil))

(defn queued-workload
  "Join up to 64 private assignments to authorized provider roots. The
   trusted sample returns {:cut immutable-version :links {task root}} from
   one basis. Refuse unresolved assignments in sample. Materialize receives
   paths and that sample. Recheck the entire sample at delivery. Keep
   authority specific to this principal, grant and authorized task scope.
   :stage-readers! has the same contract as queued-counts."
  [ledger host query authority classify materialize aliases cap sample]
  (require! (fn? sample))
  (count-stream ledger host query authority classify materialize aliases cap sample nil))

(defn warm-workload!
  "Trusted standby only. Resolve the private graph under the host's own
   provider grants and materialize the first counts before taking ownership.
   Returns a single-use function. Call it after winning the vote to open
   a queued-workload channel with :ticket for its first snapshot. Delivery
   rechecks ownership, provider proofs, local sample and the original expiry.
   A stale candidate clears the display. Stage again for fresh results."
  [ledger host query authority classify materialize aliases cap sample budget limits]
  (require! (fn? sample))
  (count-stream ledger host query authority classify materialize aliases cap sample [budget limits]))

(defn count-channel
  "Host-owned channel for a reviewed aggregate. Classify each graph path
   into one approved label. Materialize must return a verified private
   count state. Send only the independently recomputed totals or deltas.
   Pass the last applied public position, or nil for a fresh snapshot."
  [ledger host query authority classify materialize aliases cap]
  (let [box (queued-counts ledger host query authority classify materialize aliases cap)]
    (fn [budget limits applied] ((:deliver! box) ((:stage! box) budget limits) applied))))

(defn- replacement? [slots {:keys [op kind position until edits]}]
  (and (= "counts" op) (= "snapshot" kind)
       (int? position) (pos? position) (int? until) (< (cc/now) until) (<= until 9007199254740991)
       (vector? edits) (= (count slots) (count edits))
       (every? (fn [pair]
                 (and (vector? pair) (= 2 (count pair))
                      (int? (first pair)) (int? (second pair)) (<= 0 (second pair) 64))) edits)
       (= slots (set (map first edits)))
       (<= (transduce (map second) + 0 edits) 64)))

(defn count-reader
  "One serialized polling client per grant lifetime. Pin identical slot
   meanings and authorized scope on all endpoints. Each read! requests
   a fresh snapshot over an authenticated, ordered, uncached transport.
   Only :offline permits trying a second endpoint. All other failures
   clear this poll. Allocate a fresh browser stream on reader restart."
  [slots endpoints]
  (require! (and (set? slots) (<= 1 (count slots) 64)
                 (every? #(and (int? %) (<= 0 % 2147483647)) slots)
                 (vector? endpoints) (<= 1 (count endpoints) 64) (every? fn? endpoints)))
  (let [lock (ec.system.process/lock) position (atom 0) preferred (atom 0)
        n (count endpoints)]
    (fn []
      (ec.system.process/with-lock lock
        (fn []
          (let [pos (swap! position inc)
                hidden {:op "counts" :position pos :until 0 :kind "clear" :edits []}]
            (try
              (loop [offset 0]
                (if (= offset n)
                  hidden
                  (let [i (mod (+ @preferred offset) n)
                        frame ((nth endpoints i))]
                    (cond
                      (= :offline frame) (recur (inc offset))
                      (replacement? slots frame)
                      (do (reset! preferred i)
                          {:op "counts" :position pos :until (:until frame)
                           :kind "snapshot" :edits (:edits frame)})
                      :else hidden))))
              (catch e hidden))))))))

(defn- clock-ms [] (ec.core.time/monotonic-time :millisecond))

(defn- launch-read! [address side busy read!]
  ;; count-reader serializes launches. A slow callback can outlive this
  ;; poll, but cannot queue another request on its endpoint.
  (when-not @busy
    (reset! busy true)
    (try
      (ec.system.process/spawn
        (fn []
          (let [answer (try (read!) (catch _ nil) (finally (reset! busy false)))]
            (ec.system.process/send address [address side answer]))))
      (catch e (reset! busy false) (throw e)))))

(defn- next-answer [address deadline]
  (let [left (max 0 (- deadline (clock-ms)))]
    (receive
      [ticket side value] :when (= ticket address) [side value]
      (after left nil))))

(defn- follow! [current successor switched delay budget]
  (let [address (ec.system.process/create-alias)
        start (clock-ms) deadline (+ start budget)
        launch (fn [side]
                 (let [[busy read!] (if (= side :next) successor current)]
                   (launch-read! address side busy read!)))]
    (try
      (let [[side value]
            ;; A previous poll exhausted its deadline while the primary
            ;; was still silent. Its reply belongs to the old alias. Let
            ;; the authorized successor answer without queuing a second
            ;; primary read or waiting for that callback to finish.
            (if (or @switched @(first current))
              (when (launch :next) (next-answer address deadline))
              (when (launch :current)
                (let [early (next-answer address (+ start delay))]
                  (cond
                    (>= (clock-ms) deadline) nil
                    ;; Silence permits overlap. A transport miss on one
                    ;; side leaves the other request its remaining budget.
                    (nil? early)
                    (let [both? (launch :next)
                          reply (next-answer address deadline)]
                      (if (and both? (= :offline (second reply)))
                        (next-answer address deadline) reply))
                    (= :offline (second early))
                    (when (launch :next) (next-answer address deadline))
                    :else early))))]
        (when (and side (< (clock-ms) deadline) (not= :offline value))
          (when (= side :next) (reset! switched true))
          value))
      (finally
        (ec.system.process/unalias address)
        ;; A second reply may have arrived just before unalias.
        (receive [ticket _ _] :when (= ticket address) nil (after 0 nil))))))

(defn successor-reader
  "One count reader for a single pre-authorized transition. Pin the next
   endpoint to the exact successor tenure. It must independently check
   ownership and grants and serve only fresh full replacements. After
   delay-ms of silence start that request in parallel. While the old
   read outlives its deadline, poll the successor alone. Keep one total
   deadline. Each callback must bound its own IO and tolerate a late reply."
  [slots current! successor! delay-ms timeout-ms]
  (require! (and (fn? current!) (fn? successor!) (int? delay-ms) (int? timeout-ms)
                 (< 0 delay-ms timeout-ms) (<= timeout-ms 60000)))
  (let [current [(atom false) current!] successor [(atom false) successor!] switched (atom false)]
    (count-reader slots [#(follow! current successor switched delay-ms timeout-ms)])))
