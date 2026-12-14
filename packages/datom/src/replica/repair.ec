(ns datom.replica.repair
  "Bounded pull rounds. A trusted membership resolver supplies authenticated
   peers for one policy scope and epoch. Never accept caller-supplied endpoints."
  (:require [datom :as d] [datom.change.current :as current] [datom.replica.attributes :as a] [datom.conn :as conn]
            [datom.store :as store] [ec.system.cluster :as wire]))

(def schema
  (into a/schema
    [{:db/ident :sync/source :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :sync/observed-high :db/valueType :db.type/long}
     {:db/ident :sync/through :db/valueType :db.type/long}
     {:db/ident :sync/chain :db/valueType :db.type/string}]))

(defn- size [frame] (ec.data.bytes/size frame))
(defn endpoint
  "The --stream digest for an attributes relay pinned to this source."
  [p name epoch]
  (a/check (and (a/label? name) (int? epoch) (pos? epoch)) :invalid-member)
  (a/digest [(:version p) name epoch]))
(defn- position [db p key]
  (let [row (current/lookup-fields db [:sync/source key] [:sync/through :sync/chain :sync/observed-high])
        i (get row :sync/through 0)]
    [[i (get row :sync/chain (:version p))] (get row :sync/observed-high i)]))

(defn- assertion-tx [db e attr value]
  (some (fn [row] (when (d/datom-added? row) (d/datom-tx row)))
        (d/datoms (d/history db) :eavt e attr value)))

;; Endpoints are hex digests. Reserve a disjoint namespace in the same
;; unique index for cuts inside a run of already accepted edits. Each
;; immutable marker binds source, ordinal and chain in a single datom.
(defn- cut-key [key i chain]
  (str "cut/" (a/digest [key i chain])))

(defn- receipt-tx [db e key cut]
  (if-let [tx (assertion-tx db e :sync/through (:high cut))]
    (when (= tx (assertion-tx db e :sync/chain (:prefix cut))) tx)
    (let [marker (cut-key key (:high cut) (:prefix cut))]
      (when-let [row (first (d/datoms db :avet :sync/source marker))]
        (d/datom-tx row)))))

(defn check-receipt!
  "Verify that this receiver had accepted a specific source cut by
   local slot n. Requires a synced snapshot and an intact local log."
  [db p name epoch cut n]
  (let [key (endpoint p name epoch)
        row (current/lookup-fields db [:sync/source key] [:sync/through])
        e (:db/id row)]
    (a/check (and e (int? (:high cut)) (<= 1 (:high cut) (:sync/through row))
                  (string? (:prefix cut)) (re-matches #"[a-f0-9]{64}" (:prefix cut))) :unverified-cut)
    ;; The same transaction must assert both the ordinal and chain.
    ;; The current cursor can already have moved on.
    (let [tx (receipt-tx db e key cut)
          top (:high (a/head db p))]
      (a/check tx :unverified-cut)
      (a/check (and (int? n) (<= 0 n top)) :invalid-position)
      ;; Slot n+1 is the first event omitted by the worker. A receipt
      ;; at or after that transaction may depend on an omitted event.
      (when (< n top)
        (let [slot (str (:scope p) "/" (inc n))
              next (first (d/datoms db :avet :sync/slot slot))]
          (a/check (and next (< tx (d/datom-tx next))) :behind)))
      true)))

;; A compact copy has different local transaction IDs. Keep evidence for
;; an observed remote cut separately from the live replication cursor.
(defn- coverage-key [p via prior]
  (a/check (and (vector? via) (= 2 (count via))) :invalid-member)
  (str "coverage/" (a/digest [(endpoint p (first via) (second via))
                              (:high prior) (:prefix prior)])))

(defn- covers? [db p key prior through]
  (when-let [row (current/lookup-fields db [:sync/source key] [:sync/through :sync/chain])]
    (let [i (:sync/through row)]
      (and (int? i) (<= 1 (:high prior) i (:high through))
           (string? (:sync/chain row))
           (= (:sync/chain row) (a/prefix-at db p i))))))

(defn check-coverage!
  "Given a validated local cut through, require coverage of a previously
   observed cut. For different orders via names the previous repair
   source [name epoch]. The epoch belongs to the source, not the directory."
  [db p prior through via]
  (a/check (and (map? prior) (int? (:high prior)) (<= 0 (:high prior))
                (string? (:prefix prior)) (re-matches #"[a-f0-9]{64}" (:prefix prior))) :bad-floor)
  (a/check (<= (:high prior) (:high through)) :behind)
  (when (and (not= prior through)
             (not= (:prefix prior) (a/prefix-at db p (:high prior))))
    (a/check via :diverged)
    (when-not (covers? db p (coverage-key p via prior) prior through)
      (check-receipt! db p (first via) (second via) prior (:high through))))
  true)

(defn coverage-endpoint
  "Dedicated private --attributes channel. Pin both source incarnations."
  [p via receiver]
  (doseq [pair [via receiver]]
    (a/check (and (vector? pair) (= 2 (count pair))) :invalid-member))
  (a/check (not= (first via) (first receiver)) :invalid-member)
  (a/digest [:coverage.v1 (endpoint p (first via) (second via))
             (endpoint p (first receiver) (second receiver))]))

(defn- proof-frame [key through]
  (wire/encode-wire [:coverage.v1 key (:high through) (:prefix through)]))

(defn- coverage-handler [c p via receiver restore]
  (let [key (coverage-endpoint p via receiver)]
    (fn [[peer n hash limit budget]]
      (a/check (and (= key peer) (= 1 limit) (= 512 budget)
                    (int? n) (<= 0 n 100000000)
                    (string? hash) (re-matches #"[a-f0-9]{64}" hash)) :bad-request)
      (let [db (a/snapshot! c p) cut {:high n :prefix hash}
            verify (fn [snapshot] (check-coverage! snapshot p cut (a/head snapshot p) via))
            covered (try (verify db)
                         (catch e
                           (if (and restore (contains? #{:behind :unverified-cut} (:kind (ex-data e))))
                             (when (restore db cut) (verify (a/snapshot! c p)))
                             (throw e))))]
        (if covered (proof-frame key cut) (wire/encode-wire [:pending.v1 key]))))))

(defn serve-coverage
  "Serve with exchange/serve-page! on a separate authenticated endpoint.
   Reply only after syncing a replica that covers the requested cut."
  [c p via receiver]
  (coverage-handler c p via receiver nil))

(defn coverage-status
  "Ask once about this exact cut. Only :confirmed is evidence.
   :pending identifies a repairing endpoint for retry ordering only."
  [p via receiver through fetch]
  (let [key (coverage-endpoint p via receiver)
        reply (fetch [key (:high through) (:prefix through) 1 512])]
    (cond
      (= (proof-frame key through) reply) :confirmed
      (= (wire/encode-wire [:pending.v1 key]) reply) :pending
      :else :invalid)))

(defn confirmed?
  "Use a fresh authenticated call to a trusted, non-rollback replica.
   This reply is scoped to an exchange. It is not a portable certificate."
  [p via receiver through fetch]
  (= :confirmed (coverage-status p via receiver through fetch)))

(defn carry-coverage!
  "Carry one reader's prior observation across a same-order replacement.
   Source is a trusted synced snapshot of the receiver with the receipt.
   Through is a cut on that receiver, shared with the destination.
   Require both histories to cover it. Never advances a peer cursor."
  [source p through {:keys [via] prior :through} destination]
  (a/check (store/durable? (:store destination)) :invalid-snapshot)
  (a/check-cut! source p through [])
  (check-coverage! source p prior through via)
  (let [shared? (= (:prefix prior) (a/prefix-at source p (:high prior)))
        key (when-not shared? (coverage-key p via prior))]
    (conn/serialized! destination
      (fn []
        (let [db (d/db destination)]
          (a/check-cut! db p through [])
          (when (and key (not (covers? db p key prior through)))
            (d/transact! destination
              [{:db/id -1 :sync/source key :sync/through (:high through)
                :sync/chain (:prefix through)}]))
          (store/sync! (:store destination))
          true)))))

(defn- check-position! [db p key start high]
  (let [[current minimum] (position db p key)]
    (a/check (= start current) :cursor-changed)
    (a/check (<= minimum high) :source-regressed)))

(defn- known-end [db edits start]
  ;; Receipts in this synced snapshot are immutable. Compare full
  ;; envelopes, since different replicas can use different slot orders.
  (loop [j start]
    (if (>= j (count edits)) j
      (let [e (nth edits j)]
        (if (= e (a/event db (:id e))) (recur (inc j)) j)))))

(defn- receive! [target p key high start end edit interior]
  ;; A nil edit moves only the source cursor over a run of exact
  ;; receipts. New work still commits one edit with its cursor.
  (conn/serialized! target
    (fn []
      (let [db (d/db target)
            _ (check-position! db p key start high)
            {:keys [tx result]} (if edit (a/acceptance db p edit) {:tx []})
            cursor {:db/id -3 :sync/source key :sync/observed-high high
                    :sync/through (first end) :sync/chain (second end)}]
        ;; At most 63 markers. Commit them with the final cursor so a
        ;; crash cannot leave evidence for an uncommitted repair.
        (d/transact! target
          (if (empty? interior) (conj tx cursor)
            (into (conj tx cursor)
                  (mapv (fn [j]
                        {:db/id (- -4 j)
                         :sync/source (cut-key key (+ (first start) j 1) (nth interior j))})
                      (range (count interior))))))
        (store/sync! (:store target))
        (:delta result)))))

(defn- page [db p key i hash high limit budget]
  ;; encode-wire is padded base64 plus one newline. An ETF vector of at
  ;; most 64 edits keeps the same tuple header as the empty vector. Each
  ;; edit contributes its encoded size minus the standalone version byte.
  ;; All prefix digests occupy the same 64 bytes. Check the final frame too.
  (let [capacity (* 3 (quot (dec budget) 4))
        base (size (ec.data.bytes/term-encode [key i hash high [] hash]))
        load (fn [n]
               (current/lookup-fields db [:sync/slot (str (:scope p) "/" n)]
                                      [:sync/edit :sync/prefix]))
        add (fn [[edits prefix left] row]
              (let [edit (a/unpack-edit (:sync/edit row)) next (:sync/prefix row)]
                (a/check (and edit (string? next) (= 64 (size next))) :history-mismatch)
                (let [remaining (- left (dec (size (ec.data.bytes/term-encode edit))))]
                  (if (neg? remaining)
                    (reduced [edits prefix left])
                    [(conj edits edit) next remaining]))))
        [edits prefix _] (transduce (map load) (completing add) [[] hash (- capacity base)]
                                    (range (inc i) (inc (min high (+ i limit)))))]
    (a/check (or (= i high) (seq edits)) :budget-too-small)
    (let [frame (wire/encode-wire [key i hash high edits prefix])]
      (a/check (<= (size frame) budget) :budget-too-small)
      frame)))

(defn serve
  "Return a private request handler. The host checks identity and epoch
   on each exchange. Snapshot and wire encoding happen outside network IO."
  [c p name epoch]
  (let [key (endpoint p name epoch)]
    (fn [[peer i hash limit budget]]
      (a/check (and (= key peer) (int? i) (<= 0 i 100000000)
                    (int? limit) (<= 1 limit 64)
                    (int? budget) (<= 512 budget 1048576)) :bad-request)
      (let [db (a/snapshot! c p) high (:high (a/head db p))
            prefix (when (<= i high) (a/prefix-at db p i))]
        (a/check (and (string? prefix) (= 64 (size prefix)) (= hash prefix)) :diverged)
        (page db p key i hash high limit budget)))))

(defn- fetch-page [p fetch key start minimum limit budget]
  (a/check (and (fn? fetch) (int? limit) (<= 1 limit 64)
                (int? budget) (<= 512 budget 1048576)) :unavailable)
  (let [[i hash] start
        frame (fetch [key i hash limit budget])]
    (a/check (and (string? frame) (<= (size frame) budget)) :oversize)
    (let [page (wire/decode-wire frame)
          _ (a/check (and (vector? page) (= 6 (count page))) :bad-page)
          [remote after from high edits through] page]
      (a/check (and (int? high) (<= minimum high)) :source-regressed)
      (a/check (and (= key remote) (= start [after from]) (vector? edits)
                    (<= i high 100000000)
                    (<= (count edits) limit) (<= (+ i (count edits)) high)
                    (or (= high i) (seq edits))) :bad-page)
      (let [prefixes (reduce (fn [xs e] (conj xs (a/digest [(peek xs) (:id e)]))) [hash] edits)]
        (a/check (= through (peek prefixes)) :bad-page)
        (doseq [e edits] (a/validate! p e))
        {:prefixes prefixes :high high :edits edits :bytes (size frame)}))))

(defn- finish! [target p key end high resolve name epoch fetch]
  (a/check (= fetch (resolve name epoch)) :revoked)
  ;; Even an empty response can race another worker.
  (conn/serialized! target
    (fn [] (check-position! (d/db target) p key end high))))

(defn align!
  "For a trusted replacement with a shared ordered prefix, check local
   slot n against a one-edit source page and persist its source cursor.
   No new edits are applied. For independent orders use round! instead."
  [target p resolve name epoch n budget]
  (let [key (endpoint p name epoch)
        db (a/snapshot! target p)
        [start minimum] (position db p key)
        [i hash] start]
    (a/check (and (int? n) (< i n) (<= n (:high (a/head db p)))) :invalid-prefix)
    ;; A previous cursor pins this source's order even if our own log
    ;; contains the same events in a different order.
    (a/check-cut! db p {:high i :prefix hash} [])
    (let [last-row (a/entry db p n)
          previous (if (= n 1) (:version p) (:sync/prefix (a/entry db p (dec n))))
          fetch (resolve name epoch)
          {:keys [high edits bytes prefixes]} (fetch-page p fetch key [(dec n) previous] minimum 1 budget)
          chain (peek prefixes)]
      (a/check (and (= 1 (count edits)) (= chain (:sync/prefix last-row))
                    (= (first edits) (:sync/edit last-row))) :diverged)
      (a/check (= fetch (resolve name epoch)) :revoked)
      (receive! target p key high start [n chain] nil [])
      (finish! target p key [n chain] high resolve name epoch fetch)
      {:through n :pending (- high n) :bytes bytes :skipped (- n i)})))

(defn- page-limit [limit pending]
  (if (vector? limit)
    (let [[base ceiling] limit]
      (a/check (and (= 2 (count limit)) (int? base) (int? ceiling)
                    (<= 1 base ceiling 64)) :invalid-page-limit)
      (min ceiling (+ base pending)))
    limit))

(defn- round-from! [target db p resolve name epoch limit budget cut]
  (let [key (endpoint p name epoch)
        [start minimum] (position db p key)
        i (first start)
        ;; Compute the cap and the request from one immutable cursor.
        ;; If a background pull wins, receive! refuses the stale page.
        n (:high cut)
        _ (when cut (a/check (< i n) :unverified-cut))
        width (if cut (min limit (- n i)) (page-limit limit (- minimum i)))
        fetch (resolve name epoch)
        {:keys [high edits bytes prefixes]} (fetch-page p fetch key start
                                                        (if cut (max minimum n) minimum) width budget)
        _ (when (and cut (= n (+ i (count edits))))
            (a/check (= (:prefix cut) (peek prefixes)) :unverified-cut))
        ;; If the two prefixes agree at the local tip, ordinary
        ;; admission already handles the expected all-new tail.
        scan? (when (> (count edits) 1)
                (let [tip (a/head db p)]
                  (and (pos? (:high tip))
                       (not= start [(:high tip) (:prefix tip)]))))
        [end deltas]
        (loop [j 0 cursor start acc []]
          (if (= j (count edits)) [cursor acc]
            (let [known (if scan? (known-end db edits j) j)
                  fresh? (= j known)
                  k (if fresh? (inc j) known)
                  next [(+ i k) (nth prefixes k)]
                  _ (doseq [_ (range j k)]
                      (a/check (= fetch (resolve name epoch)) :revoked))
                  delta (receive! target p key high cursor next (when fresh? (nth edits j))
                                  (subvec prefixes (inc j) k))]
              (recur k next (if fresh? (conj acc delta) (into acc (repeat (- k j) [])))))))]
    (finish! target p key end high resolve name epoch fetch)
    {:through (first end) :pending (- high (first end)) :bytes bytes :changes deltas}))

(defn round!
  "Fetch at most one bounded page. Each new edit commits with its
   cursor. Consecutive exact receipts may share a cursor commit.
   Resolver returns a stable endpoint until authorization changes.
   An integer limit is fixed. With [base ceiling], also request the
   backlog seen at the last committed cursor, up to ceiling (max 64).
   The byte budget still bounds the entire response."
  [target p resolve name epoch limit budget]
  (round-from! target (a/snapshot! target p) p resolve name epoch limit budget nil))

(defn serve-restoring
  "A coverage endpoint that can pull one missing page per request.
   Resolve the origin on a separate authenticated channel. A pending
   reply makes confirmed? false. Retry with backoff or use service for
   background repair. The source must serve pages while awaiting proof."
  [c p via receiver resolve page-size budget]
  (a/check (and (fn? resolve) (int? page-size) (<= 1 page-size 64)
                (int? budget) (<= 512 budget 1048576)) :bad-request)
  (coverage-handler c p via receiver
    (fn [db cut]
      (let [[name epoch] via
            row (round-from! c db p resolve name epoch page-size budget cut)]
        (= (:through row) (:high cut))))))

(defn progress
  "Maintain one signed progress row per discovered peer. Unknown lag is
   distinct from a sampled zero. Forget peers when discovery removes them."
  [previous results]
  (let [prior (:rows previous)
        rows (into {} (map (fn [r]
                             [(:peer r) (select-keys r [:status :through :pending :reason])])) results)
        peers (concat (keys prior) (remove #(contains? prior %) (keys rows)))]
    (a/check (= (count rows) (count results)) :duplicate-peer)
    {:rows rows
     :delta (into []
              (mapcat (fn [k]
                        (let [before (get prior k) after (get rows k)]
                          (when-not (= before after)
                            (cond-> []
                              before (conj [-1 k before])
                              after (conj [1 k after]))))))
              peers)
     :caught-up (and (pos? (count rows))
                     (every? #(and (= :ok (:status %)) (= 0 (:pending %))) (vals rows)))}))

(defn- parallel-turn [members width visit]
  ;; No batch barrier. A free worker can take the next peer while an
  ;; earlier fetch is still waiting. Publish results before worker exit.
  (let [owner (ec.system.process/self) cursor (atom -1) rows (atom {})
        worker (fn []
                 (loop []
                   (let [i (swap! cursor inc)]
                     (when (and (< i (count members)) (ec.system.process/alive? owner))
                       (let [row (visit (nth members i))]
                         (when (ec.system.process/alive? (ec.system.process/self))
                           (swap! rows assoc i (dissoc row :changes))
                           (recur)))))))
        refs (mapv (fn [_] (ec.system.process/monitor (ec.system.process/spawn worker)))
                   (range (min width (count members))))]
    ;; An exited worker always produces DOWN, even if it died before
    ;; monitor installation. Missing results cannot imply zero lag.
    (doseq [ref refs]
      (receive [:DOWN r :process _ _] :when (= r ref) nil))
    (mapv (fn [i] (get @rows i {:peer (nth members i) :status :retry :reason :worker-lost}))
          (range (count members)))))

(defn- directory [discover]
  (let [members (vec (take 65 (discover)))]
    (a/check (and (<= (count members) 64)
                  (every? (fn [peer]
                            (and (vector? peer) (= 2 (count peer))
                                 (a/label? (first peer))
                                 (int? (second peer)) (pos? (second peer)))) members)
                  (= (count members) (count (distinct members)))) :invalid-membership)
    members))

(defn- backoff [now retry row]
  (let [peer (:peer row) prior (get retry peer)
        delay (min 30000 (* 2 (get prior :delay 25)))
        at (+ now delay (mod (reduce + 0 (map int (first peer))) 17))]
    {:delay delay :at at}))

(defn- scheduler [target p discover resolve limit budget width]
  (let [retry (atom {}) active (atom 0)]
    (fn [now]
      (let [ticket (swap! active inc)]
        (try
          (a/check (= 1 ticket) :repair-in-progress)
          (a/check (and (int? now) (<= 0 now)) :invalid-membership)
          (let [members (directory discover)
                prior (select-keys @retry members)
                visit (fn [peer]
                        (if (< now (get-in prior [peer :at] 0)) {:peer peer :status :waiting}
                          (try
                            (let [r (round! target p resolve (first peer) (second peer) limit budget)]
                              (assoc r :peer peer :status :ok))
                            (catch e {:peer peer :status :retry :reason (:kind (ex-data e))}))))
                rows (if width (parallel-turn members width visit) (mapv visit members))
                next (reduce (fn [m row]
                               (case (:status row)
                                 :ok (dissoc m (:peer row))
                                 :retry (assoc m (:peer row) (backoff now prior row))
                                 m)) prior rows)]
            (reset! retry next)
            (mapv (fn [row] (if (= :retry (:status row))
                              (assoc row :at (get-in next [(:peer row) :at])) row)) rows))
          (finally (swap! active dec)))))))

(defn service
  "A supervised turn per active peer. Caller owns the timer. A failed
   endpoint backs off independently. Recreating this closure resumes
   from durable cursors. Pass [base ceiling] as limit for independent
   per-peer catch-up. A stable peer offset staggers retries across peers."
  [target p discover resolve limit budget]
  (scheduler target p discover resolve limit budget nil))

(defn parallel-service
  "Visit peers with up to eight concurrent rounds. Each turn joins all
   workers and returns progress in discovery order. The transport must
   bound IO time and the resolver must support concurrent calls. Consume
   ordered deltas via attributes/changes! on the target. Parallel replies
   omit :changes because admission order can differ from peer order."
  [target p discover resolve limit budget width]
  (a/check (and (int? width) (<= 1 width 8)) :invalid-concurrency)
  (scheduler target p discover resolve limit budget width))

(defn run!
  "Run in a dedicated supervised process. One turn in flight. stop? and
   observe are trusted local callbacks. The transport owns IO deadlines."
  [tick interval-ms stop? observe]
  (a/check (and (int? interval-ms) (<= 1 interval-ms 60000)) :bad-period)
  (loop []
    (when-not (stop?)
      (observe (tick (ec.core.time/monotonic-time :millisecond)))
      (ec.system.process/sleep interval-ms)
      (recur))))
