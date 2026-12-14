(ns datom.replica.repair
  "Bounded pull rounds. A trusted membership resolver supplies authenticated
   peers for one policy scope and epoch. Never accept caller-supplied endpoints."
  (:require [datom :as d] [datom.current :as current] [datom.replica.attributes :as a] [datom.conn :as conn]
            [datom.store :as store] [ec.runtime.cluster :as wire]))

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

(defn- check-position! [db p key start high]
  (let [[current minimum] (position db p key)]
    (a/check (= start current) :cursor-changed)
    (a/check (<= minimum high) :source-regressed)))

(defn- receive! [target p key high start e]
  ;; A mid-page interruption must never leave an unpinned edit. If
  ;; another peer already delivered it, only this source cursor moves.
  (conn/serialized! target
    (fn []
      (let [db (d/db target)
            _ (check-position! db p key start high)
            {:keys [tx result]} (a/acceptance db p e)
            i (inc (first start)) chain (a/digest [(second start) (:id e)])
            cursor {:db/id -3 :sync/source key :sync/observed-high high
                    :sync/through i :sync/chain chain}]
        (d/transact! target (conj tx cursor))
        (store/sync! (:store target))
        [[i chain] (:delta result)]))))

(defn- page [db p key i hash high limit budget]
  ;; Fetch each row once. Probe prefixes 1, 2, 4, ... then bisect the
  ;; first overshoot. The wire length grows monotonically with edits
  ;; because every prefix digest is the same size.
  (let [end (min limit (- high i))
        encode (fn [rows n]
                 (wire/encode-wire
                   [key i hash high (mapv :sync/edit (subvec rows 0 n))
                    (if (zero? n) hash (:sync/prefix (nth rows (dec n))))]))]
    (loop [rows [] lo 0 hi (inc end) n (min 1 end) best nil]
      (let [loaded (loop [acc rows]
                     (if (>= (count acc) n) acc
                       (recur (conj acc (a/entry db p (+ i 1 (count acc)))))))
            frame (encode loaded n)
            fits (<= (size frame) budget)
            left (if fits n lo)
            right (if fits hi n)
            winner (if fits frame best)]
        (cond
          (<= (- right left) 1) (do (a/check winner :budget-too-small) winner)
          (> right end) (recur loaded left right (min end (* 2 n)) winner)
          :else (recur loaded left right (quot (+ left right) 2) winner))))))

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
            prefix (if (zero? i) (:version p) (when (<= i high) (:sync/prefix (a/entry db p i))))]
        (a/check (and (<= i high) (= hash prefix)) :diverged)
        (page db p key i hash high limit budget)))))

(defn round!
  "Fetch at most one bounded page. Each accepted edit commits its
   source cursor in the same transaction. Resolver returns a stable
   endpoint for this identity until its authorization changes."
  [target p resolve name epoch limit budget]
  (let [key (endpoint p name epoch)
        db (a/snapshot! target p)
        [start minimum] (position db p key)
        [i hash] start
        fetch (resolve name epoch)]
    (a/check (and (fn? fetch) (int? limit) (<= 1 limit 64)
                  (int? budget) (<= 512 budget 1048576)) :unavailable)
    (let [frame (fetch [key i hash limit budget])]
      (a/check (and (string? frame) (<= (size frame) budget)) :oversize)
      (let [page (wire/decode-wire frame)
            _ (a/check (and (vector? page) (= 6 (count page))) :bad-page)
            [remote after from high edits through] page]
        (a/check (and (int? high) (<= minimum high)) :source-regressed)
        (a/check (and (= key remote) (= start [after from]) (vector? edits)
                      (int? high) (<= i high 100000000)
                      (<= (count edits) limit) (<= (+ i (count edits)) high)
                      (or (= high i) (seq edits))
                      (= through (reduce (fn [h e] (a/digest [h (:id e)])) hash edits))) :bad-page)
        (doseq [e edits] (a/validate! p e))
        (let [[end deltas]
              (reduce (fn [[cursor acc] e]
                        (a/check (= fetch (resolve name epoch)) :revoked)
                        (let [[next delta] (receive! target p key high cursor e)]
                          [next (conj acc delta)]))
                      [start []] edits)]
          (a/check (= fetch (resolve name epoch)) :revoked)
          ;; Even an empty response can race another worker.
          (conn/serialized! target
            (fn [] (check-position! (d/db target) p key end high)))
          {:through (first end) :pending (- high (first end)) :bytes (size frame) :changes deltas})))))

(defn progress
  "Maintain one signed progress row per discovered peer. Unknown lag is
   distinct from a sampled zero. Forget peers when discovery removes them."
  [previous results]
  (let [prior (:rows previous)
        rows (into {} (map (fn [r]
                             [(:peer r) (select-keys r [:status :through :pending :reason])]) results))
        peers (distinct (concat (keys prior) (keys rows)))]
    (a/check (= (count rows) (count results)) :duplicate-peer)
    {:rows rows
     :delta (vec (mapcat (fn [k]
                           (let [before (get prior k) after (get rows k)]
                             (when-not (= before after)
                               (cond-> []
                                 before (conj [-1 k before])
                                 after (conj [1 k after]))))) peers))
     :caught-up (and (pos? (count rows))
                     (every? #(and (= :ok (:status %)) (= 0 (:pending %))) (vals rows)))}))

(defn service
  "A supervised turn per active peer. Caller owns the timer. A failed
   endpoint backs off independently. Recreating this closure resumes
   from durable cursors. A stable peer offset staggers retries across peers."
  [target p discover resolve limit budget]
  (let [retry (atom {})]
    (fn [now]
      (let [members (vec (take 65 (discover)))]
        (a/check (and (int? now) (<= 0 now) (<= (count members) 64)
                      (= (count members) (count (distinct members)))) :invalid-membership)
        (swap! retry select-keys members)
        (mapv (fn [[name epoch]]
                (let [peer [name epoch] prior (get @retry peer)]
                  (if (< now (get prior :at 0)) {:peer peer :status :waiting}
                    (try
                      (let [r (round! target p resolve name epoch limit budget)]
                        (swap! retry dissoc peer)
                        (assoc r :peer peer :status :ok))
                      (catch e
                        (let [delay (min 30000 (* 2 (get prior :delay 25)))
                              at (+ now delay (mod (reduce + 0 (map int name)) 17))]
                          (swap! retry assoc peer {:delay delay :at at})
                          {:peer peer :status :retry :at at :reason (:kind (ex-data e))})))))) members)))))

(defn run!
  "Run in a dedicated supervised process. One turn in flight. stop? and
   observe are trusted local callbacks. The transport owns IO deadlines."
  [tick interval-ms stop? observe]
  (a/check (and (int? interval-ms) (<= 1 interval-ms 60000)) :bad-period)
  (loop []
    (when-not (stop?)
      (observe (tick (ec.lang.time/monotonic-time :millisecond)))
      (ec.runtime.process/sleep interval-ms)
      (recur))))
