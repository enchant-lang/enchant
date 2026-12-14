(ns ^:native integrations.sync.ownership
  "One reviewed disclosure stream on a trusted three-voter directory.
   This additional fence cannot grant provider access. Keep the stream
   dedicated to one principal, policy revision and set of covered tasks."
  (:require [datom :as d] [integrations.preview :as access]
            [ec.system.concurrent.actor :as actor]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.replica.repair :as repair] [datom.replica.routing :as route]))

(defn- placement? [{:keys [copies epoch directory]}]
  (and (int? copies) (<= 2 copies 64) (int? epoch) (pos? epoch)
       (string? directory) (re-matches #"[a-f0-9]{64}" directory)))

(defn- check-state [dir stream policy scope state]
  (let [{:keys [floor through epoch tenure revision]} state]
    (a/check (and (= (:ballot/group dir) (:group state))
                  (= stream (:stream state)) (= scope (:scope state)) (a/label? scope)
                  (= (:version policy) (:policy state)) (a/valid-plan? policy)
                  (int? (:revision state)) (pos? (:revision state))
                  (or (not (contains? state :approval))
                      (and (string? (:approval state)) (re-matches #"[a-f0-9]{64}" (:approval state))))
                  (contains? state :owner)
                  (or (nil? (:owner state)) (a/label? (:owner state)))
                  (if (= :gateway.v1 (:kind state))
                    (and (vector? floor) (<= (count floor) 32)
                         (every? #(and (string? %) (re-matches #"[a-f0-9]{64}" %)) floor)
                         (= floor (vec (sort (distinct floor)))))
                    (and (case (:kind state)
                           :gateway.v2 (not (contains? state :placement))
                           :gateway.v3 (placement? (:placement state))
                           false)
                         (int? epoch) (pos? epoch) (int? tenure) (<= 1 tenure revision)
                         (map? through) (int? (:high through)) (<= 0 (:high through) 100000000)
                         (string? (:prefix through)) (re-matches #"[a-f0-9]{64}" (:prefix through))
                         (or (pos? (:high through)) (= (:version policy) (:prefix through)))))) :wrong-gateway)
    state))

(defn current!
  "Recover the current assignment. Propagate quorum failure to the caller."
  [dir stream policy scope]
  (when-let [state (ballot/latest! dir stream nil)]
    (check-state dir stream policy scope state)))

(defn- commit! [dir stream policy scope prior owner evidence]
  (let [state (check-state dir stream policy scope
                (cond-> (assoc evidence :group (:ballot/group dir) :stream stream
                               :policy (:version policy) :scope scope :owner owner
                               :revision (inc (get prior :revision 0)))
                  (:approval prior) (assoc :approval (:approval prior))))]
    (ballot/decide! dir stream prior state)
    state))

(defn assign!
  "Trusted coordinator only. Check the target's durable source before
   changing owners. Carry every prior requirement across this bounded
   handoff chain. A withdrawn stream requires fresh provisioning."
  [dir stream policy scope prior owner target required]
  (a/check (and (a/label? owner) (vector? required) (<= (count required) 32)
                (every? string? required)) :invalid-assignment)
  (when prior
    (check-state dir stream policy scope prior)
    (a/check (:owner prior) :withdrawn)
    (a/check (= :gateway.v1 (:kind prior)) :cut-required))
  (let [floor (vec (sort (distinct (into required (:floor prior)))))]
    (a/check (<= (count floor) 32) :floor-limit)
    (a/snapshot! target policy floor)
    (commit! dir stream policy scope prior owner {:kind :gateway.v1 :floor floor})))

(defn- placement! [client policy owner epoch db prior]
  (when (= :gateway.v3 (:kind prior))
    (a/check client :copies-required))
  (when (some? client)
    (a/check (= policy (:plan client)) :schema-mismatch)
    (let [now (route/confirm-through! client owner epoch db)
          old (:placement prior)]
      (when old
        (a/check (>= (:copies now) (:copies old)) :copies-required)
        (a/check (or (> (:epoch now) (:epoch old))
                     (= (select-keys now [:epoch :directory]) (select-keys old [:epoch :directory])))
                 :membership-regression))
      now)))

(defn assign-through!
  "Install a trusted repair source [owner epoch]. Check coverage of the
   previous owner. With a routing client require two or more independent
   copies before each new decision. A protected stream cannot downgrade."
  ([dir stream policy scope prior owner target epoch]
   (assign-through! dir stream policy scope prior owner target epoch nil))
  ([dir stream policy scope prior owner target epoch client]
   (a/check (and (a/label? owner) (int? epoch) (pos? epoch)) :invalid-assignment)
   (when prior
     (check-state dir stream policy scope prior)
     (a/check (:owner prior) :withdrawn))
   (let [db (a/snapshot! target policy (get prior :floor []))
         through (a/head db policy)]
     (when (:through prior)
       (repair/check-coverage! db policy (:through prior) through [(:owner prior) (:epoch prior)]))
     (let [placement (placement! client policy owner epoch db prior)]
       (commit! dir stream policy scope prior owner
         (cond-> {:kind :gateway.v2 :epoch epoch :through through :tenure (inc (get prior :revision 0))}
           placement (assoc :kind :gateway.v3 :placement placement)))))))

(defn standby
  "Trusted coordinator for one observed tenure. Call the returned step
   serially on a supervised cadence. A bounded probe returns :alive or
   :unreachable. The final round uses confirm (defaults to probe).
   Give it a full repair budget when earlier rounds are short. A healthy
   reply resets all misses. Only a failed final round triggers a proposal.
   Quorum, coverage and placement checks remain authoritative. Stop on
   promotion or error. Recover current! before rearming."
  ([dir stream policy scope observed owner target epoch client probe threshold]
   (standby dir stream policy scope observed owner target epoch client probe threshold probe))
  ([dir stream policy scope observed owner target epoch client probe threshold confirm]
   (check-state dir stream policy scope observed)
   (a/check (and (:through observed) (:owner observed) (not= owner (:owner observed))
                 (a/label? owner) (int? epoch) (pos? epoch) (fn? probe) (fn? confirm)
                 (int? threshold) (<= 1 threshold 1000000)) :invalid-standby)
   (let [misses (atom 0)
         identity-keys [:owner :epoch :tenure]]
     (fn []
       (let [prior @misses
             _ (reset! misses 0)
             status (if (= (inc prior) threshold) (confirm) (probe))]
         (a/check (contains? #{:alive :unreachable} status) :invalid-probe)
         (when (= :unreachable status)
           (if (< (inc prior) threshold)
             (do (reset! misses (inc prior)) nil)
             (let [current (current! dir stream policy scope)]
               (a/check (and (= (select-keys observed identity-keys)
                                (select-keys current identity-keys))
                             (<= (:revision observed) (:revision current))) :route-changed)
               (assign-through! dir stream policy scope current owner target epoch client)))))))))

(defn- protect! [dir stream policy scope state source client]
  ;; A competing transfer or withdrawal races for the same majority slot.
  (let [db (a/snapshot! source policy)
        through (a/head db policy)]
    (a/check-cut! db policy (:through state) [])
    (when (not= through (:through state))
      (let [placement (placement! client policy (:owner state) (:epoch state) db state)]
        (commit! dir stream policy scope state (:owner state)
          (cond-> (assoc state :through through) placement (assoc :placement placement)))))
    ;; Advancing the input never extends the lifetime of an old owner.
    (a/digest [(:kind state) (:group state) stream (:version policy) scope
               (:owner state) (:epoch state) (:tenure state)])))

(defn withdraw!
  "Close a dedicated stream on the trusted host. Pass prior to withdraw
   only that observed assignment. Omit it for permanent withdrawal across
   owners, e.g. after grant revocation. The latter form recovers a lost
   reply and returns an existing closure unchanged. An absent stream is
   not a closure. On error do not acknowledge. Retire grants separately."
  ([dir stream policy scope]
   (let [state (current! dir stream policy scope)]
     (a/check (some? state) :unassigned)
     (if (:owner state) (withdraw! dir stream policy scope state) state)))
  ([dir stream policy scope prior]
   (check-state dir stream policy scope prior)
   (a/check (:owner prior) :withdrawn)
   (commit! dir stream policy scope prior nil prior)))

(defn bind-grants!
  "Provision once before serving. The trusted host enumerates every read
   this dedicated stream may use. No grant or query goes to the voters."
  [dir stream policy scope ledger host requests]
  (a/check (:owner (current! dir stream policy scope)) :unassigned)
  (access/pin-reads! ledger [(:ballot/group dir) stream] [(:version policy) scope] host requests))

(defn approved-directory
  "Use on every host of a dedicated quorum-approved stream. Resolvers
   require the approval on the same majority read as the current owner."
  [dir]
  (assoc dir :require-approval true))

(defn approve-stream!
  "Trusted owner enrollment on an assigned stream. Record the local
   dependencies before voting. Retry on a lost reply with the same ledger."
  [dir stream policy scope ledger host requests]
  (let [state (current! dir stream policy scope)]
    (a/check (and (:require-approval dir) (:owner state)) :unassigned)
    (let [id (access/pin-shared! ledger [(:ballot/group dir) stream] [(:version policy) scope]
                                 host requests (:approval state))]
      (if (:approval state) state
        (commit! dir stream policy scope state (:owner state) (assoc state :approval id))))))

(defn revoke!
  "Owner revocation. Resolve each private [group stream] and [version scope]
   to [directory policy]. Close all dependent streams before acknowledging
   locally. Retry an ambiguous failure, including after process restart."
  [ledger plan expected route]
  (access/revoke-through! ledger plan expected
    (fn [key context]
      (let [[group stream] key [version scope] context
            [dir policy] (route key context)]
        (a/check (and (= group (:ballot/group dir)) (= version (:version policy))) :wrong-gateway)
        (nil? (:owner (withdraw! dir stream policy scope)))))))

(defn resume-revocations!
  "One recovery pass on startup or retry. Continue past a temporarily
   unreachable stream and report each unfinished request to the host."
  [ledger route]
  (mapv (fn [expected]
          (try (revoke! ledger {:scope (first expected)} expected route)
               (catch e
                 (let [kind (:kind (ex-data e))]
                   (if (contains? #{:no-quorum :route-changed} kind)
                     {:error kind}
                     (throw e))))))
        (access/pending-revocations (d/db ledger))))

(defn revocation-worker
  "One supervisor child per trusted ledger. Retry unfinished withdrawals
   even when no new transactions arrive. Observe nonempty passes locally.
   The route must bound its own IO. A restart reads durable intent again."
  [id ledger route interval-ms observe]
  (a/check (and (fn? route) (fn? observe)) :invalid-worker)
  (actor/periodic id interval-ms
    (fn []
      (let [checked (atom nil)]
        (fn [_]
          ;; Capture the basis before the pass. A concurrent request that
          ;; lands while voting must wake the next turn.
          (let [basis (d/basis-t (d/db ledger))]
            (when (not= basis @checked)
              (let [results (resume-revocations! ledger route)]
                (when (seq results) (observe results))
                (when-not (some :error results) (reset! checked basis))))))))))

(defn- grant-endpoint [dir stream policy scope]
  (a/check (and (a/label? (:ballot/group dir)) (a/label? stream)
                (a/valid-plan? policy) (a/label? scope)) :invalid-binding)
  (a/digest ["grant.v1" (:ballot/group dir) stream (:version policy) scope]))

(defn grant-source
  "Serve the original durable binding on a dedicated trusted route.
   The one-record page carries a fresh challenge and no provider data."
  [dir stream policy scope ledger]
  (let [endpoint (grant-endpoint dir stream policy scope)
        key [(:ballot/group dir) stream] context [(:version policy) scope]]
    (fn [request]
      (let [challenge (nth request 2)]
        (a/check (and (= [endpoint 0 challenge 1 512] request)
                      (string? challenge) (re-matches #"[a-f0-9]{64}" challenge)) :invalid-binding)
        (if (access/reads-current? (d/db ledger) key context)
          (str (a/digest [endpoint challenge]) "\n")
          "denied\n")))))

(defn require-grants
  "Wrap a gateway resolver for strict disclosure. Pin the trusted source
   to the original ledger. Each delivery needs its own timely response.
   Use a private local handler or authenticated, timeout-bounded transport."
  [dir stream policy scope resolve ask timeout-ms]
  (let [endpoint (grant-endpoint dir stream policy scope)]
    (a/check (and (fn? resolve) (fn? ask) (int? timeout-ms) (<= 1 timeout-ms 15000))
             :invalid-binding)
    {:resolve resolve
     :release? (fn []
                 (let [start (ec.core.time/monotonic-time :millisecond)
                       challenge (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 32) :lower)
                       reply (ask [endpoint 0 challenge 1 512])]
                   (and (= reply (str (a/digest [endpoint challenge]) "\n"))
                        (< (- (ec.core.time/monotonic-time :millisecond) start) timeout-ms))))}))

(defn watch-grants!
  "Run in a dedicated supervised process, including on former owners.
   Subscribe before checking the ledger. If any approval changes, retry
   permanent withdrawal until confirmed. Send :stop to stop without
   acknowledging. Restart with the same directory and durable ledger."
  [dir stream policy scope ledger wait-ms]
  (a/check (and (int? wait-ms) (<= 10 wait-ms 60000)) :invalid-interval)
  (let [key [(:ballot/group dir) stream] context [(:version policy) scope]
        _ (d/listen! ledger {:payload :basis :attrs #{:access/decision}})
        outcome (try
                  (loop [checked nil]
                    (let [db (d/db ledger) basis (d/basis-t db)]
                      ;; Repeated notifications for the same snapshot and
                      ;; idle timeouts require no approval lookups.
                      (cond
                        (and (not= checked basis) (not (access/reads-current? db key context))) :retire
                        (= :stop (receive :stop :stop [:datom/changed _ _] :wake
                                          (after wait-ms :wake))) :stopped
                        :else (recur basis))))
                  (finally (d/unlisten! ledger)))]
    ;; A lost notification only delays a check. Once a grant changes,
    ;; no later approval can cancel this work, even across a restart.
    (if (= :stopped outcome) :stopped
      (loop [delay wait-ms]
        (let [closed (try (withdraw! dir stream policy scope)
                          (catch e
                            (when-not (contains? #{:no-quorum :route-changed} (:kind (ex-data e)))
                              (throw e))))]
          (cond closed closed
                (= :stop (receive :stop :stop (after delay :retry))) :stopped
                :else (recur (min 60000 (* 2 delay)))))))))

(defn- authority [dir stream policy scope owner source client tenure]
  (a/check (a/label? owner) :invalid-assignment)
  (fn []
    (let [state (current! dir stream policy scope)]
      (when (and (= owner (:owner state))
                 (= (true? (:require-approval dir)) (some? (:approval state)))
                 (or (nil? tenure) (= tenure (:tenure state))))
        (if (= :gateway.v3 (:kind state))
          (a/check (and (= policy (:plan client)) (int? (:copies client))
                        (<= (get-in state [:placement :copies]) (:copies client) 64)) :copies-required)
          (a/check (nil? client) :copies-required))
        (if (= :gateway.v1 (:kind state))
          (do
            (a/snapshot! source policy (:floor state))
            (a/digest [(:group state) stream (:version policy) scope owner (:revision state) (:floor state)]))
          (protect! dir stream policy scope state source client))))))

(defn resolver
  "Pass this callback to disclosure on the trusted gateway. Pin the
   source used by the local sample and the host's principal/policy scope.
   A new owner tenure requires a fresh channel. In cut mode protect the
   local head by majority before returning. Read current! again before a
   handoff or withdrawal, as new inputs can advance the decision revision."
  ([dir stream policy scope owner source]
   (resolver dir stream policy scope owner source nil))
  ([dir stream policy scope owner source client]
   (authority dir stream policy scope owner source client nil)))

(defn successor-resolver
  "Like resolver for a dedicated replacement endpoint. Supply the trusted
   preceding current! decision. Admit only the next ownership tenure after
   that exact revision. Later input advances within the tenure remain valid.
   An intervening decision requires a fresh observation and endpoint."
  [dir stream policy scope owner source client preceding]
  (check-state dir stream policy scope preceding)
  (a/check (and (:tenure preceding) (:owner preceding)
                (not= owner (:owner preceding))) :invalid-predecessor)
  (authority dir stream policy scope owner source client (inc (:revision preceding))))
