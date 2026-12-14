;; Optional finite-value cache. Computation belongs to callers; one owner only
;; publishes entries after charging their complete retained data footprint.
(ns data.bounded-cache (:require [data.cache-budget :as budget] [data.cache-pool :as pool]
                                [proc.framework :as framework] [runtime.activity :as activity]))

(def OWNER-TIMEOUT-MS 25)

(declare binary-extra)
(declare legacy-key-data)
(declare ensure-owner)
(declare publish-entry!)

(defn- key-list [xs depth]
  (loop [xs xs out []]
    (cond
      (ec.core.compare/equivalent? xs ()) out
      (not (ec.core.types/list? xs)) nil
      :else (when-let [x (legacy-key-data (ec.core.collections.seq/first xs) depth)]
              (recur (ec.core.collections.seq/rest xs) (conj out x))))))

(defn- key-map [x depth]
  (loop [it (maps/iterator x) out {}]
    (let [entry (maps/next it)]
      (if (= :none entry) out
        (let [k (legacy-key-data (ec.core.collections.tuple/element-at-1 1 entry) depth)
              v (legacy-key-data (ec.core.collections.tuple/element-at-1 2 entry) depth)]
          (when (and k v) (recur (ec.core.collections.tuple/element-at-1 3 entry) (assoc out k v))))))))

(defn- legacy-key-data
  "Typed identity without retaining local reference resources. Unsupported
   identities decline caching; container tags prevent forged scalar collisions."
  [x depth]
  (when (<= depth 128)
    (cond
      (ec.core.types/atom? x) (tuple :atom x)
      (ec.core.types/integer? x) (tuple :integer x)
      (ec.core.types/float? x) (tuple :float x)
      (ec.core.types/binary? x) (tuple :binary x)
      (ec.system.process/ref? x)
        (when (= (ec.system/node x) (ec.system/node))
          (tuple :reference (ec.system/node x) (ec.system.process/id-chars x)))
      (ec.core.types/tuple? x)
        (when-let [v (key-list (ec.core.collections.tuple/to-list x) (inc depth))] (tuple :tuple v))
      (ec.core.types/map? x)
        (when-let [v (key-map x (inc depth))] (tuple :map v))
      (ec.core.types/list? x)
        (when-let [v (key-list x (inc depth))] (tuple :list v))
      :else nil)))

(defn- walk-code
  "Finite native-code receipt, or nil when the runtime cannot establish it.
   The fallback remains usable on a floor without CacheWalk. SDK ownership
   and source leases remain the runtime's authority; this receipt only makes
   optional retention more conservative across kernel/Vector changes."
  []
  (try
    (let [vector (BeamLisp.Vector/module_info :md5)
          loaded (code/ensure_loaded :Elixir.BeamLisp.CacheWalk)]
      ;; An installed SDK beam may still be lazy at the first cache call.
      ;; function_exported alone would silently select the legacy path forever.
      (cond
        (= loaded (tuple :module :Elixir.BeamLisp.CacheWalk))
          (when (and (ec.core.functions/exported? :Elixir.BeamLisp.CacheWalk :key-data 2)
                     (ec.core.functions/exported? :Elixir.BeamLisp.CacheWalk :footprint 1))
            [:native (BeamLisp.CacheWalk/module_info :md5) vector])
        (= loaded (tuple :error :nofile)) [:legacy vector]
        :else nil))
    (catch _ nil)))

(defn key-data
  "Typed finite identity. Numeric depth uses the SDK's pure host walk when
   present; the old BL comparison/domain remains authoritative otherwise."
  [x depth]
  (when-let [receipt (walk-code)]
    (let [value (if (and (= :native (first receipt)) (ec.core.types/number? depth))
                  (BeamLisp.CacheWalk/key-data x depth)
                  (legacy-key-data x depth))]
      (when (= receipt (walk-code)) value))))

(defn- list-extra [xs depth]
  (loop [xs xs acc 0]
    (cond
      (ec.core.compare/equivalent? xs ()) acc
      (not (ec.core.types/list? xs)) nil
      :else (let [n (binary-extra (ec.core.collections.seq/first xs) depth)]
              (when (some? n) (recur (ec.core.collections.seq/rest xs) (+ acc n)))))))

(defn- tuple-extra [x depth]
  (loop [i 1 acc 0]
    (if (> i (ec.core.collections.tuple/size x)) acc
      (let [n (binary-extra (ec.core.collections.tuple/element-at-1 i x) depth)]
        (when (some? n) (recur (inc i) (+ acc n)))))))

(defn- map-extra [x depth]
  (loop [it (maps/iterator x) acc 0]
    (let [entry (maps/next it)]
      (if (= :none entry) acc
        (let [k (binary-extra (ec.core.collections.tuple/element-at-1 1 entry) depth)
              v (binary-extra (ec.core.collections.tuple/element-at-1 2 entry) depth)]
          (when (and (some? k) (some? v))
            (recur (ec.core.collections.tuple/element-at-1 3 entry) (+ acc k v))))))))

(defn- binary-extra [x depth]
  ;; References, processes, ports, functions and deep/opaque values cannot
  ;; hide native resource ownership inside a supposedly small cache entry.
  (when (<= depth 128)
    (cond
      (ec.core.types/binary? x) (- (binary/referenced_byte_size x) (ec.str/byte-size x))
      (or (ec.core.types/atom? x) (ec.core.types/number? x)) 0
      (ec.core.types/tuple? x) (tuple-extra x (inc depth))
      (ec.core.types/map? x) (map-extra x (inc depth))
      (ec.core.types/list? x) (list-extra x (inc depth))
      :else nil)))

(defn- legacy-footprint
  "Conservative charge for an entry, including sub-binaries' retained parents.
   nil declines opaque/resource-bearing values. No serialization copy is made."
  [entry]
  (let [extra (binary-extra entry 0)]
    (when (some? extra)
      ;; Charge twice for owner metadata and ETS terms, plus per-entry overhead.
      (+ 256 (* 2 (+ (* (ec.system/info :wordsize) (erts_debug/flat_size entry))
                       (ec.data.bytes/encoded-size entry) extra))))))

(defn footprint
  "Conservative retained charge, including binary parents. Unknown or changed
   kernel/Vector code declines optional admission; no resource is retained."
  [entry]
  (when-let [receipt (walk-code)]
    (let [weight (if (= :native (first receipt))
                   (BeamLisp.CacheWalk/footprint entry)
                   (legacy-footprint entry))]
      (when (= receipt (walk-code)) weight))))

(defn- digest-data [data]
  (when-let [weight (footprint data)]
    (when (<= weight 1048576)
      {:digest (crypto/hash :sha256 (ec.data.bytes/term-encode data)) :weight weight})))

(defn- fingerprint-code []
  (try
    (when-let [receipt (walk-code)]
      (when-let [definitions (BeamLisp.Env/namespace_generations
                              (list "core" "sugar" "rt" "data.bounded-cache" "data.cache-budget"))]
        [definitions receipt]))
    (catch _ nil)))

(defn fingerprint
  "Compact finite provenance; large repeated immutable inputs reuse their digest
   and proven charge under this implementation's current generation. Typed
   normalization still validates each input; small inputs avoid cache machinery."
  [value]
  (when-let [data (key-data value 0)]
    (if (< (erts_debug/flat_size data) 256)
      (:digest (digest-data data))
      (let [name :data.cache.fingerprints
            pid (try (ensure-owner name) (catch _ nil))
            code (fingerprint-code)
            revision (when code (key-data code 0))
            key (when revision (tuple :fingerprint data revision))
            retained (try (when (and pid key) (ets/lookup_element name key 3)) (catch _ nil))
            hit (and retained
                     (= code (fingerprint-code)))
            result (if hit retained (digest-data data))]
        (when (and result (not hit) revision
                   (= code (fingerprint-code)))
          (when-let [weight (footprint (tuple key :fingerprint result))]
            (when (budget/admissible? weight)
              (try (publish-entry! name key :fingerprint result weight) (catch _ false)))))
        (:digest result)))))

(defn- publish-control! [name gate state]
  (ets/insert name (tuple :cache-control
    {:gate gate :stats {:size (count (:entries state)) :bytes (:bytes state)}})))

(defn- lease-row [gate] (first (ets/lookup gate :lease)))
(defn- drop-claim! [gate ticket]
  (ets/select_delete gate (list (tuple (tuple :lease ticket :_ :_ :_) (list) (list true)))))
(defn- release-pending! [st]
  (when-let [pending (:pending st)]
    (ec.system.process/unwatch (:monitor pending) (list :flush))
    (drop-claim! (:gate st) (:ticket pending))
    (pool/release! (ec.system.process/self) (:ticket pending)))
  (assoc st :pending nil))

(defserver owner
  (init [name]
    (framework/adopt-runtime!)
    (when-not (pool/register! (ec.system.process/self)) (throw "optional cache aggregate budget exhausted"))
    (ets/new name (list :set :protected :named_table (tuple :read_concurrency true)))
    ;; One small claim row gates METADATA before any full value is copied.
    ;; Owner grants the claim and monitors its sender before acknowledging.
    (let [gate (ets/new :cache_admission (list :set :public)) state (budget/empty-state)]
      (publish-control! name gate state)
      ;; The owner rearms exactly one timer AFTER consuming it. A suspended
      ;; owner therefore holds at most one maintenance message, regardless
      ;; of elapsed time or collector restarts.
      (ec.system.timer/send-after 100 (ec.system.process/self) :cache-reap)
      (ok {:name name :gate gate :budget state :pending nil})))
  (handle-call [:reserve caller ticket weight] [from st]
    (let [row (lease-row (:gate st))
          match (and (= caller (ec.core.collections.tuple/element-at-1 1 from)) (nil? (:pending st))
                     (= row (tuple :lease ticket :claimed caller weight))
                     (Process/alive? caller) (budget/admissible? weight))]
      (if match
        (let [monitor (ec.system.process/watch :process caller)]
          (ets/insert (:gate st) (tuple :lease ticket :granted caller weight))
          (reply true (assoc st :pending {:caller caller :ticket ticket :weight weight :monitor monitor})))
        (do (drop-claim! (:gate st) ticket) (pool/release! (ec.system.process/self) ticket) (reply false st)))))
  (handle-call [:put ticket key revision value weight] [from st]
    (let [pending (:pending st)]
      (if (and pending (= ticket (:ticket pending)) (= weight (:weight pending))
               (= (:caller pending) (ec.core.collections.tuple/element-at-1 1 from)))
        (let [entry (get-in st [:budget :entries key])
              forget? (nil? revision)
              decision (if forget?
                         {:accepted? true :state (budget/discard (:budget st) key)
                          :evict (if entry [key] [])}
                         (budget/offer (:budget st) key revision weight))]
          (if (:accepted? decision)
            (do
              (doseq [victim (:evict decision)]
                (ets/delete (:name st) victim)
                (pool/release! (ec.system.process/self) (get-in st [:budget :entries victim :lease])))
              (if forget?
                (pool/release! (ec.system.process/self) ticket)
                (do
                  (ets/insert (:name st) (tuple key revision value))
                  (pool/retain! (ec.system.process/self) ticket)
                  (when-let [old (:lease entry)] (pool/release! (ec.system.process/self) old)))))
            (pool/release! (ec.system.process/self) ticket))
          (let [state (if (and (:accepted? decision) (not forget?))
                        (assoc-in (:state decision) [:entries key :lease] ticket)
                        (:state decision))]
            (ec.system.process/unwatch (:monitor pending) (list :flush))
            (drop-claim! (:gate st) ticket)
            (publish-control! (:name st) (:gate st) state)
            (reply (when (:accepted? decision) {:bytes (if forget? 0 weight) :evictions (count (:evict decision))})
                   (assoc st :budget state :pending nil))))
        (reply false st))))
  (handle-cast [:cancel ticket] [st]
    ;; Sent only after reserve failure, NEVER after a queued put times out.
    (if (= ticket (get-in st [:pending :ticket]))
      (noreply (release-pending! st))
      (do (drop-claim! (:gate st) ticket) (pool/release! (ec.system.process/self) ticket) (noreply st))))
  (handle-info [:DOWN ref :process caller why] [st]
    (if (= ref (get-in st [:pending :monitor]))
      ;; Signals from this sender to this owner preserve order: an already
      ;; sent put is consumed before its monitor DOWN. Unsent credits release.
      (noreply (release-pending! st)) (noreply st)))
  (handle-info :cache-reap [st]
    (let [row (lease-row (:gate st))
          claimed (when row (ec.core.collections.tuple/element-at-1 2 row))
          caller (when row (ec.core.collections.tuple/element-at-1 4 row))
          credit (pool/pending (ec.system.process/self))]
      (when (and row (= :claimed (ec.core.collections.tuple/element-at-1 3 row)) (not (Process/alive? caller)))
        (drop-claim! (:gate st) claimed)
        (pool/release! (ec.system.process/self) claimed))
      ;; A killed sender may have reserved after its claim was reaped. The
      ;; ledger survives that race; an orphan with no grant cannot queue data.
      (when (and credit (not= credit claimed) (not= credit (get-in st [:pending :ticket])))
        (pool/release! (ec.system.process/self) credit))
      (ec.system.timer/send-after (if (pool/pending (ec.system.process/self)) 100 1000)
                         (ec.system.process/self) :cache-reap)
      (noreply st)))
  (handle-call [:clear] [_from st]
    (ets/select_delete (:name st) (list (tuple (tuple :_ :_ :_) (list) (list true))))
    (doseq [entry (vals (get-in st [:budget :entries]))]
      (pool/release! (ec.system.process/self) (:lease entry)))
    (let [state (budget/empty-state)]
      (publish-control! (:name st) (:gate st) state)
      (reply :ok (assoc st :budget state))))
  (handle-call [:stats] [_from st]
    (reply {:size (count (get-in st [:budget :entries])) :bytes (get-in st [:budget :bytes])} st)))

(defn- ensure-owner [name]
  (or (Process/whereis name)
      (try (pool/ready!)
           (start owner name {:name name :timeout OWNER-TIMEOUT-MS})
           ;; Racing first touches converge on the registered owner.
           (catch _ (Process/whereis name)))))

(defn ready!
  "Initialize optional retention before a caller captures code-validity evidence.
   Failure remains a cache miss; authoritative computation does not depend on it."
  [name]
  (try (some? (ensure-owner name)) (catch _ false)))

(defn- generation-revision [revision]
  ;; A shared SDK factory can produce the same callback fingerprint for two
  ;; different application graphs/configurations. Context is native authority,
  ;; not another key every application developer must remember to supply.
  ;; key-data converts the local Env reference without retaining that resource.
  (if-let [g (Process/get :bl_generation)]
    (if (and (map? g) (string? (:digest g)) (= 64 (ec.str/byte-size (:digest g))) (:scope g))
      (tuple :sealed-generation (:scope g) (:application-id g) (:digest g) revision)
      (throw (ex-info "Unknown generation cache authority" {:kind :invalid-cache-generation})))
    revision))

(defn- scoped-revision [revision]
  (let [generation (generation-revision revision)]
    (when-let [receipt (walk-code)] (tuple :cache-walk receipt generation))))

(defn lookup [name key revision]
  (try
    (let [key (key-data key 0) scoped (scoped-revision revision)
          revision (when scoped (key-data scoped 0))]
      (if (and key revision)
        (do (ensure-owner name)
            (let [entry (first (ets/lookup name key))]
              (if (and entry (ec.core.compare/= revision (ec.core.collections.tuple/element-at-1 2 entry)))
                {:hit? true :value (ec.core.collections.tuple/element-at-1 3 entry)}
                {:hit? false})))
        {:hit? false}))
    (catch _ {:hit? false})))

(defn- publish-entry! [name key revision value weight]
  (if-let [pid (ensure-owner name)]
    (let [control (first (ets/lookup name :cache-control)) gate (when control (:gate (ec.core.collections.tuple/element-at-1 2 control)))
          ticket (ec.system.process/make-ref) caller (ec.system.process/self)]
      (if (and gate (= pid (ets/info name :owner))
               (ets/insert_new gate (tuple :lease ticket :claimed caller weight)))
        (if (pool/reserve! pid ticket weight)
          (let [reserved (try (call pid [:reserve caller ticket weight] OWNER-TIMEOUT-MS)
                              (catch _ false))]
            (if reserved
              ;; Timeout here keeps the credit: the value may still be queued.
              (call pid [:put ticket key revision value weight] OWNER-TIMEOUT-MS)
              (do (cast pid [:cancel ticket]) false)))
          (do (drop-claim! gate ticket) false))
        false)) false))

(defn put!
  "Validate finite admission before copying into the bounded publication queue.
   A busy optional cache never imposes OTP's default five-second write timeout."
  [name key revision value]
  (try
    (let [key (key-data key 0) scoped (scoped-revision revision)
          revision (when scoped (key-data scoped 0))]
      (if (and key revision)
        (let [weight (footprint (tuple key revision value))]
          (if (budget/admissible? weight)
            (if-let [admission (publish-entry! name key revision value weight)]
              (do (when (map? admission)
                    (activity/cache! (:bytes admission) (:evictions admission)))
                  true)
              false)
            false)) false))
    (catch _ false)))

(defn forget!
  "Release a logical key through the ordinary bounded owner admission. The
   caller must serialize this operation with any computation for that key."
  [name key]
  (try
    (when (Process/whereis name)
      (when-let [key (key-data key 0)]
        (let [weight (footprint (tuple key nil nil))]
          (when (budget/admissible? weight)
            ;; A nil wire revision is reserved for removal. Normal values,
            ;; including a nil logical revision, use normalized revision data.
            ;; An older owner can retain the nil row until FIFO eviction.
            ;; Charge the complete row through the same admission.
            (boolean (publish-entry! name key nil nil weight))))))
    (catch _ false)))

(defn computation-revision
  "Exact existing local-function identity, shared by lookup and compute paths."
  [revision f]
  (when (and (ec.core.types/fn? f) (= :local (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :type))))
    (tuple :computation revision (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :module))
           (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :new_uniq))
           (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :index)))))

(defn value
  "Compute on a miss; optional cache failure never changes the answer or
   suppresses computation errors. One revision occupies each logical key."
  [name key revision f]
  (if-let [revision (computation-revision revision f)]
    (let [hit (lookup name key revision)]
      (if (:hit? hit) (:value hit)
        (let [v (f)] (put! name key revision v) v)))
    (f)))

(defn clear! [name]
  (try (when-let [pid (Process/whereis name)] (call pid [:clear]))
       (catch _ nil))
  :ok)

(defn key-identities
  "Read-only retention diagnostics: normalized logical keys, without copying
   cached values or retaining the original keys' native reference resources."
  [name]
  (try (ets/select name (list (tuple (tuple :"$1" :_ :_) (list) (list :"$1"))))
       (catch _ (list))))

(defn stats [name]
  (or (try
        (when-let [control (first (ets/lookup name :cache-control))]
          (:stats (ec.core.collections.tuple/element-at-1 2 control)))
        (catch _ nil)) {:size 0 :bytes 0}))
