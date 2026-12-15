;; gen.harness.bus — Typed Append-Only Datom Message Bus & Per-Loop Blackboard
;;
;; Inter-task communication and shared structured artifacts:
;;   - Append-only typed messages (:msg/from, :msg/to, :msg/loop, :msg/kind)
;;     with strict kind validation (:evidence | :plan | :artifact | :objection |
;;     :verdict | :steer).
;;   - Role/topic/task subscriptions powered directly by `datom/watch` (zero polling).
;;   - Operator mid-flight `:steer` injection (from mobile, web, TUI, or MCP).
;;   - Shared per-loop content-addressed Blackboard (:artifact/digest, :artifact/ref)
;;     with SHA-256 digests and monotonic per-key versioning.

(ns ^:native gen.harness.bus
  "Typed Datom message bus, role/topic subscriptions, and per-loop blackboard."
  (:require [datom]))

(def KINDS
  "Allowed typed message kinds on the harness bus."
  #{:evidence :plan :artifact :objection :verdict :steer})

(def schema
  "Datom schema for bus sequence state, append-only messages, and blackboard artifacts."
  [;; Monotonic sequence counter
   {:db/ident :bus/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :bus/seq         :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   ;; Append-only typed messages
   {:db/ident :msg/id           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :msg/seq          :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/loop         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/from         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/to           :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :msg/to-key       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/kind         :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/topic        :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/body         :db/valueType :db.type/term    :db/cardinality :db.cardinality/one}
   {:db/ident :msg/artifact-ref :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :msg/reply-to     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :msg/source       :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :msg/created-ms   :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   ;; Per-loop Blackboard content-addressed artifacts
   {:db/ident :artifact/ref        :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :artifact/digest     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :artifact/loop       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :artifact/key        :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :artifact/version    :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :artifact/author     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :artifact/media-type :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :artifact/content    :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :artifact/size       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :artifact/meta       :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :artifact/created-ms :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- as-db [db-or-conn]
  (if (and (map? db-or-conn) (contains? db-or-conn :basis-t))
    db-or-conn
    (datom/db db-or-conn)))

(defn- to-key
  "Canonical index key for a recipient (keyword role, task-id string, or :broadcast)."
  [target]
  (cond
    (nil? target) ":broadcast"
    (keyword? target) (str target)
    :else (str target)))

(defn- canonical-content-str [content]
  (if (string? content) content (pr-str content)))

(defn digest-of
  "Compute the lowercase hex SHA-256 digest of `content` (string or EDN value)."
  [content]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (canonical-content-str content))))

(defn install!
  "Install `gen.harness.bus` schema on Datom connection `conn` and initialize
   the monotonic sequence counter. Idempotent."
  [conn]
  (datom/install-schema! conn schema)
  (let [db (datom/db conn)]
    (when-not (datom/entity db [:bus/id "global"])
      (datom/transact! conn [{:db/id -1 :bus/id "global" :bus/seq 0}])))
  conn)

(defn- ensure-seq-entity! [conn]
  (let [db (datom/db conn)
        cur (datom/entity db [:bus/id "global"])]
    (if cur
      cur
      (do
        (datom/transact! conn [{:db/id -1 :bus/id "global" :bus/seq 0}])
        (datom/entity (datom/db conn) [:bus/id "global"])))))

(defn- next-seq-tx!
  "Atomically allocate the next monotonic `:msg/seq` and commit `build-tx`
   (fn [seq-num] tx-data) in one CAS-protected Datom transaction."
  [conn build-tx]
  (loop [attempt 0]
    (let [ent (ensure-seq-entity! conn)
          cur (or (:bus/seq ent) 0)
          nxt (inc cur)
          tx (into [[:db/cas (:db/id ent) :bus/seq cur nxt]]
                   (build-tx nxt))
          res (try {:ok (datom/transact! conn tx)}
                   (catch e {:err e}))]
      (if (:ok res)
        nxt
        (if (< attempt 8)
          (recur (inc attempt))
          (throw (:err res)))))))

;; ── Typed Append-Only Messages ───────────────────────────────────────────────

(defn post!
  "Append a typed message to the Datom bus. Messages are immutable once written.

   Accepts namespaced or short keys:
     :loop / :msg/loop           — loop id (required)
     :from / :msg/from           — sender task id or \"operator\" (required)
     :to / :msg/to               — target task id, role keyword, or :broadcast (default :broadcast)
     :kind / :msg/kind           — keyword in `KINDS` (required)
     :topic / :msg/topic         — keyword topic (defaults to :msg/kind)
     :body / :msg/body           — structured payload (map, vector, string, etc.)
     :artifact-ref / :msg/artifact-ref — optional blackboard `:artifact/ref`
     :reply-to / :msg/reply-to   — optional parent `:msg/id`
     :source / :msg/source       — optional origin keyword (:task :operator :mobile :web :tui :mcp)
     :id / :msg/id               — optional explicit unique message id

   Returns the persisted message entity map, or `{:error keyword :message str}`."
  [conn msg]
  (let [loop-id (or (:msg/loop msg) (:loop msg))
        from-id (or (:msg/from msg) (:from msg))
        to-val (if (contains? msg :msg/to)
                 (:msg/to msg)
                 (if (contains? msg :to) (:to msg) :broadcast))
        kind (or (:msg/kind msg) (:kind msg))
        topic (or (:msg/topic msg) (:topic msg) kind)
        body (if (contains? msg :msg/body) (:msg/body msg) (:body msg))
        art-ref (or (:msg/artifact-ref msg) (:artifact-ref msg))
        reply-to (or (:msg/reply-to msg) (:reply-to msg))
        source (or (:msg/source msg) (:source msg) :task)
        mid (or (:msg/id msg) (:id msg) (gen-id "msg"))
        now (or (:now-ms msg) (now-ms))]
    (cond
      (not (and (string? loop-id) (> (count loop-id) 0)))
      {:error :missing-loop :message "bus/post! requires :loop / :msg/loop"}

      (not (and (string? from-id) (> (count from-id) 0)))
      {:error :missing-from :message "bus/post! requires :from / :msg/from"}

      (not (contains? KINDS kind))
      {:error :invalid-kind :kind kind :allowed KINDS
       :message (str "msg kind must be one of " (pr-str KINDS))}

      (not (keyword? topic))
      {:error :invalid-topic :message "msg :topic must be a keyword"}

      (datom/entity (datom/db conn) [:msg/id mid])
      {:error :immutable-message :msg-id mid :message (str "message already exists (append-only): " mid)}

      :else
      (do
        (next-seq-tx!
         conn
         (fn [seq-num]
           [(cond-> {:db/id -1
                     :msg/id mid
                     :msg/seq seq-num
                     :msg/loop loop-id
                     :msg/from (str from-id)
                     :msg/to to-val
                     :msg/to-key (to-key to-val)
                     :msg/kind kind
                     :msg/topic topic
                     :msg/body (if (nil? body) {} body)
                     :msg/source source
                     :msg/created-ms now}
              art-ref (assoc :msg/artifact-ref art-ref)
              reply-to (assoc :msg/reply-to reply-to))]))
        (datom/entity (datom/db conn) [:msg/id mid])))))

(defn steer!
  "Inject a mid-flight operator `:steer` message into `loop-id` (e.g. from mobile,
   web, TUI, or MCP). `opts` may specify `:to` (default `:broadcast`), `:from`
   (default \"operator\"), `:source` (default `:operator`), `:topic`, `:meta`."
  ([conn loop-id instruction] (steer! conn loop-id instruction {}))
  ([conn loop-id instruction opts]
   (post! conn {:loop loop-id
                :from (or (:from opts) "operator")
                :to (if (contains? opts :to) (:to opts) :broadcast)
                :kind :steer
                :topic (or (:topic opts) :steer)
                :source (or (:source opts) :operator)
                :reply-to (:reply-to opts)
                :body (if (map? instruction)
                        instruction
                        {:instruction (str instruction)
                         :meta (or (:meta opts) {})})})))

(defn message
  "Fetch a single message by `:msg/id`, or `nil`."
  [db-or-conn msg-id]
  (when (and (string? msg-id) (> (count msg-id) 0))
    (datom/entity (as-db db-or-conn) [:msg/id msg-id])))

(defn matches-filter?
  "True if message map `m` matches subscription/inbox `filter-opts`."
  [m filter-opts]
  (let [loop-id (:loop filter-opts)
        to-target (:to filter-opts)
        role (:role filter-opts)
        topic (:topic filter-opts)
        kind (:kind filter-opts)
        kinds (:kinds filter-opts)
        from-id (:from filter-opts)
        after-seq (:after-seq filter-opts)
        include-broadcast? (if (contains? filter-opts :include-broadcast?)
                             (boolean (:include-broadcast? filter-opts))
                             true)
        m-to (:msg/to m)
        to-ok? (cond
                 (and (nil? to-target) (nil? role)) true
                 (and include-broadcast? (= m-to :broadcast)) true
                 (and (some? to-target) (= m-to to-target)) true
                 (and (some? role) (= m-to role)) true
                 :else false)
        kind-ok? (cond
                   (some? kinds) (contains? (set kinds) (:msg/kind m))
                   (some? kind) (= kind (:msg/kind m))
                   :else true)]
    (and (or (nil? loop-id) (= loop-id (:msg/loop m)))
         to-ok?
         kind-ok?
         (or (nil? topic) (= topic (:msg/topic m)))
         (or (nil? from-id) (= from-id (:msg/from m)))
         (or (nil? after-seq) (> (or (:msg/seq m) 0) after-seq)))))

(defn inbox
  "Query messages matching `filter-opts` ordered ascending by `:msg/seq`.

   `filter-opts`:
     :loop       — restrict to loop id
     :to         — task-id string or role keyword (matches :broadcast unless :include-broadcast? false)
     :role       — role keyword (matches :broadcast unless :include-broadcast? false)
     :topic      — topic keyword
     :kind       — single kind keyword
     :kinds      — set/seq of kind keywords
     :from       — sender string
     :after-seq  — return only messages with `:msg/seq` > `after-seq`
     :limit      — max messages to return"
  ([db-or-conn] (inbox db-or-conn {}))
  ([db-or-conn filter-opts]
   (let [db (as-db db-or-conn)
         eids (cond
                (:loop filter-opts) (datom/eids-by db :msg/loop (:loop filter-opts))
                (:kind filter-opts) (datom/eids-by db :msg/kind (:kind filter-opts))
                (:topic filter-opts) (datom/eids-by db :msg/topic (:topic filter-opts))
                :else (map first (datom/q '[:find ?e :where [?e :msg/id _]] db)))
         msgs (->> eids
                   (keep #(datom/entity db %))
                   (filter #(matches-filter? % filter-opts))
                   (sort-by #(or (:msg/seq %) 0)))]
     (if-let [lim (:limit filter-opts)]
       (vec (take lim msgs))
       (vec msgs)))))

(defn steers
  "Return all `:steer` messages for `loop-id`, optionally filtered by `:after-seq` and `:to`."
  ([db-or-conn loop-id] (steers db-or-conn loop-id {}))
  ([db-or-conn loop-id opts]
   (inbox db-or-conn (merge opts {:loop loop-id :kind :steer}))))

(defn subscribe!
  "Subscribe to live typed messages matching `filter-opts` via `datom/watch`
   (zero polling). Invokes `(callback msg-map)` for each newly committed match.
   Returns `{:watch pid :unsubscribe! (fn [] ...)}`."
  [conn filter-opts callback]
  (let [w (datom/watch conn '[?e :msg/id ?id]
                       (fn [events]
                         (let [db (datom/db conn)
                               eids (vec (keep #(when (:added %) (:e %)) events))
                               msgs (if (seq eids) (datom/pull-many db '[*] eids) [])]
                           (doseq [m msgs]
                             (when (and (map? m) (matches-filter? m filter-opts))
                               (try (callback m) (catch _ nil)))))))]
    {:watch w
     :unsubscribe! (fn [] (datom/unwatch w))}))

;; ── Per-Loop Content-Addressed Blackboard ────────────────────────────────────

(defn- artifacts-for-key [db loop-id slot-key]
  (->> (datom/eids-by db :artifact/loop loop-id)
       (keep #(datom/entity db %))
       (filter #(= slot-key (:artifact/key %)))
       (sort-by #(or (:artifact/version %) 0))))

(defn put-artifact!
  "Store a content-addressed artifact on `loop`'s shared Blackboard with a
   SHA-256 `:artifact/digest` and monotonic `:artifact/version`.

   `spec`:
     :loop       — loop id (required)
     :key        — logical blackboard slot name (required, e.g. \"plan\", \"patch\")
     :author     — task id or \"operator\" (default \"operator\")
     :content    — EDN data or string (required)
     :media-type — MIME type (default \"application/edn\" or \"text/plain\")
     :meta       — optional metadata map
     :ref        — optional explicit `:artifact/ref`
     :announce?  — if not false, also post an `:artifact` message to the bus (default true)
     :to         — recipient for the announcement message (default :broadcast)

   Returns the persisted artifact map, or `{:error keyword :message str}`."
  [conn spec]
  (let [loop-id (or (:artifact/loop spec) (:loop spec))
        slot-key (or (:artifact/key spec) (:key spec))
        author (str (or (:artifact/author spec) (:author spec) "operator"))
        content (if (contains? spec :artifact/content) (:artifact/content spec) (:content spec))
        media-type (or (:artifact/media-type spec)
                       (:media-type spec)
                       (if (string? content) "text/plain" "application/edn"))
        meta-val (or (:artifact/meta spec) (:meta spec) {})
        announce? (if (contains? spec :announce?) (boolean (:announce? spec)) true)
        now (or (:now-ms spec) (now-ms))]
    (cond
      (not (and (string? loop-id) (> (count loop-id) 0)))
      {:error :missing-loop :message "put-artifact! requires :loop"}

      (not (and (string? slot-key) (> (count slot-key) 0)))
      {:error :missing-key :message "put-artifact! requires :key"}

      (nil? content)
      {:error :missing-content :message "put-artifact! requires :content"}

      :else
      (let [db (datom/db conn)
            prev (last (artifacts-for-key db loop-id slot-key))
            ver (inc (or (:artifact/version prev) 0))
            raw (canonical-content-str content)
            digest (digest-of raw)
            short-sha (subs digest 0 (min 12 (count digest)))
            art-ref (or (:artifact/ref spec)
                        (:ref spec)
                        (str "bb://" loop-id "/" slot-key "/v" ver "-" short-sha))]
        (datom/transact! conn [{:db/id -1
                                :artifact/ref art-ref
                                :artifact/digest digest
                                :artifact/loop loop-id
                                :artifact/key slot-key
                                :artifact/version ver
                                :artifact/author author
                                :artifact/media-type media-type
                                :artifact/content content
                                :artifact/size (ec.str/byte-size raw)
                                :artifact/meta meta-val
                                :artifact/created-ms now}])
        (let [art (datom/entity (datom/db conn) [:artifact/ref art-ref])]
          (when announce?
            (post! conn {:loop loop-id
                         :from author
                         :to (if (contains? spec :to) (:to spec) :broadcast)
                         :kind :artifact
                         :topic (or (:topic spec) :artifact)
                         :artifact-ref art-ref
                         :body {:key slot-key
                                :version ver
                                :ref art-ref
                                :digest digest
                                :media-type media-type
                                :size (:artifact/size art)}}))
          art)))))

(defn get-artifact
  "Fetch a blackboard artifact by `:artifact/ref`, or `nil`."
  [db-or-conn art-ref]
  (when (and (string? art-ref) (> (count art-ref) 0))
    (datom/entity (as-db db-or-conn) [:artifact/ref art-ref])))

(defn latest-artifact
  "Fetch the highest-version blackboard artifact for `(loop-id, slot-key)`, or `nil`."
  [db-or-conn loop-id slot-key]
  (last (artifacts-for-key (as-db db-or-conn) loop-id slot-key)))

(defn artifacts-by-digest
  "Find all blackboard artifacts matching SHA-256 `digest`."
  [db-or-conn digest]
  (let [db (as-db db-or-conn)]
    (vec (keep #(datom/entity db %) (datom/eids-by db :artifact/digest digest)))))

(defn blackboard
  "Return the current per-loop Blackboard snapshot `{slot-key latest-artifact-map}`."
  [db-or-conn loop-id]
  (let [db (as-db db-or-conn)
        arts (keep #(datom/entity db %) (datom/eids-by db :artifact/loop loop-id))]
    (reduce (fn [acc art]
              (let [k (:artifact/key art)
                    prev (get acc k)]
                (if (or (nil? prev)
                        (> (or (:artifact/version art) 0)
                           (or (:artifact/version prev) 0)))
                  (assoc acc k art)
                  acc)))
            {}
            arts)))
