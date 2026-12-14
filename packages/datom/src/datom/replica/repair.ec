(ns datom.replica.repair
  "Bounded pull rounds. A trusted membership resolver supplies authenticated
   peers for one policy scope and epoch. Never accept caller-supplied endpoints."
  (:require [datom :as d] [datom.replica.attributes :as a] [datom.conn :as conn]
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
  (let [row (d/entity db [:sync/source key])
        i (get row :sync/through 0)]
    [[i (get row :sync/chain (:version p))] (get row :sync/observed-high i)]))

(defn- checkpoint! [target p key start high next]
  ;; Recheck under the writer even for an empty reply. Another pull may
  ;; have observed a longer source or advanced this cursor during IO.
  (conn/serialized! target
    (fn []
      (let [[i chain] next
            [current minimum] (position (d/db target) p key)]
        (a/check (= start current) :cursor-changed)
        (a/check (<= minimum high) :source-regressed)
        (when (or (< minimum high) (not= current next))
          (d/transact! target [{:db/id -1 :sync/source key :sync/observed-high high
                                :sync/through i :sync/chain chain}])
          (store/sync! (:store target)))))))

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
            at (fn [n] (if (zero? n) (:version p) (:sync/prefix (a/entry db p n))))]
        (a/check (and (<= i high) (= hash (at i))) :diverged)
        (loop [n i edits [] last-frame nil]
          (let [frame (wire/encode-wire [key i hash high edits (at n)])]
            (cond
              (> (size frame) budget) (do (a/check (and last-frame (> n (inc i))) :budget-too-small) last-frame)
              (or (= n high) (= limit (count edits))) frame
              :else (recur (inc n) (conj edits (:sync/edit (a/entry db p (inc n)))) frame))))))))

(defn round!
  "Fetch at most one bounded page. A failure before advancing the cursor
   leaves any applied prefix safely replayable. Resolver returns a stable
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
        ;; Record the new floor before a partial application can survive
        ;; failure. Check membership again after the checkpoint sync.
        (when (> high minimum)
          (a/check (= fetch (resolve name epoch)) :revoked)
          (checkpoint! target p key start high start))
        (let [next (+ i (count edits))
              deltas (mapv (fn [e]
                             (a/check (= fetch (resolve name epoch)) :revoked)
                             (:delta (a/accept! target p e))) edits)]
          (a/check (= fetch (resolve name epoch)) :revoked)
          (checkpoint! target p key start high [next through])
          {:through next :pending (- high next) :bytes (size frame) :changes deltas})))))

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
