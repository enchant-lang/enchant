(ns datom.change.dbsp.generation
  "Trusted host routing for private count feeds. One durable directory
   owns the switch. Source replicas continue to accept independent edits."
  (:require [datom :as d] [datom.store :as store] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.counts :as counts]
            [datom.replica.ballot :as ballot] [datom.replica.attributes :as a] [datom.replica.apply :as log]))

(def schema log/schema)

(defn- location [out]
  (let [path (:path (store/identity-of (:store out)))]
    (a/check (string? path) :unknown-store)
    (a/digest path)))

(defn- endpoint [directory name out token]
  (let [key (location out)]
    (a/check (a/label? name) :invalid-member)
    (a/check (and (map? token) (int? (:epoch token)) (< (:epoch token) 9223372036854775807)) :invalid-fence)
    (a/check (if (:ballot/group directory)
               (not (some #(= key (:key %)) (:peers directory)))
               (not= key (location directory))) :duplicate-store)
    {:name name :key key :token token}))

(defn- resolve! [stores member]
  (let [out (get stores (:name member))]
    (a/check (and out (= (location out) (:key member))) :wrong-store)
    out))

(defn- state-at [db plan i]
  (let [stream (:stream plan)]
    (when (pos? i)
      (let [op (d/entity db [:replica/operation (str stream "/" i)])
            entry (:replica/entry op)
            state (:input entry)]
        (a/check (and (= "generation.v1" (:command entry)) (= i (:revision state))
                      (= (:id plan) (:subscription state))) :wrong-subscription)
        state))))

(defn- read-state [db plan]
  (state-at db plan (log/position db (:stream plan))))

(defn status!
  "Inspect the synced decision. A pending switch must be resolved before
   issuing another route. Never use a pending candidate as a writer."
  ([directory plan] (status! directory plan nil))
  ([directory plan previous]
   (a/check (nil? (:ballot/window directory)) :invalid-membership)
   (if (:ballot/group directory)
     (let [state (ballot/latest! directory (:stream plan) previous)]
       (when state (a/check (= (:subscription state) (:id plan)) :wrong-subscription))
       state)
     (let [db (log/committed-db! directory (:stream plan) 0)]
       (when (some? previous)
         (let [i (:revision previous)]
           (a/check (and (int? i) (<= 1 i (log/position db (:stream plan)))
                         (= previous (state-at db plan i))) :directory-regressed)))
       (read-state db plan)))))

(defn- decide! [directory plan expected fields]
  (let [i (inc (get expected :revision 0))
        group (:ballot/group directory)
        state (cond-> (assoc fields :revision i :subscription (:id plan))
                group (assoc :group group))]
    (if group
      (ballot/decide! directory (:stream plan) expected state)
      (log/apply! directory
        {:stream (:stream plan) :id (str i) :position i :command "generation.v1" :input state}
        (fn [db _ _]
          (a/check (= expected (read-state db plan)) :route-changed)
          {:tx [] :result {}})))
    (a/check (= state (status! directory plan)) :route-changed)
    state))

(defn- current-pin! [out token plan]
  (if (= :movable-counts (:kind plan))
    (counts/current-pin! out token plan)
    (sub/mirror-cursor! out token plan)))

(defn- ready! [out token plan source view floor via]
  (if (= :movable-counts (:kind plan))
    (counts/ready! out token plan)
    (sub/ready! out token plan source view floor via)))

(defn start!
  "Enroll once, before serving the feed. On restart use recover!."
  [directory plan name out token]
  (let [active (endpoint directory name out token)
        floor (current-pin! out token plan)]
    (decide! directory plan nil {:active active :floor floor})))

(defn- covers! [out plan cursor]
  (if (= :movable-counts (:kind plan))
    (counts/page! out (:stream plan) (:groups plan) cursor 1)
    (let [page (sub/page! out plan (:position cursor) 1)]
      (a/check (= (:prefix cursor) (:parent page)) :diverged))))

(defn prepare!
  "Persist a proposal only after the candidate matches the active tip
   and its worker covers the cut. The host must authorize both stores."
  ([directory plan expected stores name token]
   (a/check (= :movable-counts (:kind plan)) :invalid-plan)
   (prepare! directory plan expected stores name token nil nil nil nil))
  ([directory plan expected stores name token source view floor via]
   (a/check (and expected (nil? (:pending expected))
                 (= expected (status! directory plan))) :route-changed)
   (let [active (:active expected)
         old (resolve! stores active)
         fresh (get stores name)
         _ (a/check fresh :wrong-store)
         next (endpoint directory name fresh token)
         _ (a/check (< (:epoch (:token active)) 9223372036854775807) :epoch-exhausted)
         _ (a/check (not= (:key active) (:key next)) :duplicate-store)
         _ (covers! old plan (:floor expected))
         cut (current-pin! old (:token active) plan)]
     (a/check (= cut (current-pin! fresh token plan)) :diverged)
     (a/check (= (:position cut) (ready! fresh token plan source view floor via)) :position-changed)
     (decide! directory plan expected
       {:active active :floor (:floor expected) :pending {:next next :cut cut}}))))

(defn- pinned! [directory plan decision]
  (a/check (and decision (= decision (status! directory plan))) :route-changed))

(defn offer!
  "Source host. Publish the exact prefix the destination must reserve.
   Keep serving while the destination catches up."
  [directory plan decision out destination]
  (pinned! directory plan decision)
  (let [active (:active decision)]
    (a/check (nil? (:pending decision)) :route-changed)
    (a/check (and (a/label? destination) (not= destination (:name active))) :invalid-member)
    (a/check (= (location out) (:key active)) :wrong-store)
    (a/check (< (:epoch (:token active)) 9223372036854775807) :epoch-exhausted)
    (covers! out plan (:floor decision))
    (let [cut (current-pin! out (:token active) plan)]
      (decide! directory plan decision
        {:active active :floor (:floor decision)
         :pending {:destination destination :cut cut}}))))

(defn- offered! [directory plan decision]
  (pinned! directory plan decision)
  (let [pending (:pending decision)]
    (a/check (and (:destination pending) (nil? (:reserved pending))) :route-changed)
    pending))

(defn withdraw!
  "Cancel only an open offer. Discard its candidate even if its importer
   still appears live. A local reservation may already be in flight."
  [directory plan offer]
  (offered! directory plan offer)
  (decide! directory plan offer {:active (:active offer) :floor (:floor offer)}))

(defn reserve!
  "Destination host. Verify the exact history and worker, then swap the
   import fence for a reservation. Retain the original token for retries.
   A reservation is never permission to publish."
  ([directory plan offer name out importer]
   (a/check (= :movable-counts (:kind plan)) :invalid-plan)
   (reserve! directory plan offer name out importer nil nil nil nil))
  ([directory plan offer name out importer source view floor via]
   (let [{:keys [destination cut]} (offered! directory plan offer)
         _ (a/check (= destination name) :wrong-store)
         candidate (endpoint directory name out importer)
         _ (a/check (not= (:key candidate) (get-in offer [:active :key])) :duplicate-store)
         n (:position cut)
         owner (a/digest ["reservation.v1" (:id plan) (:group offer) (:revision offer) name (:key candidate)])
         reserve (fn [] (log/handoff! out (:stream plan) n importer owner))
         ;; After a lost reply only the exact same handoff can replay.
         token (try (current-pin! out importer plan) importer
                    (catch e (if (= :writer-fenced (:kind (ex-data e))) (reserve) (throw e))))]
     (a/check (= cut (current-pin! out token plan)) :diverged)
     (a/check (= n (ready! out token plan source view floor via)) :position-changed)
     (let [reserved (assoc candidate :token (reserve))]
       (decide! directory plan offer
         {:active (:active offer) :floor (:floor offer)
          :pending (assoc (:pending offer) :reserved reserved)})))))

(defn- read-reservation! [directory plan decision out read!]
  (pinned! directory plan decision)
  (let [{:keys [reserved cut]} (:pending decision)]
    (a/check reserved :unconfirmed)
    (a/check (= (:key reserved) (location out)) :wrong-store)
    (let [answer (read! (:token reserved) cut)]
      (pinned! directory plan decision)
      answer)))

(defn reserved-counts!
  "Read the exact private totals confirmed by both hosts while the
   destination waits for retirement. The result carries its pin and
   group order. The caller must check disclosure separately."
  [directory plan decision out]
  (a/check (= :movable-counts (:kind plan)) :invalid-plan)
  (read-reservation! directory plan decision out
    (fn [token cut]
      (counts/confirmed-totals! out token plan cut))))

(defn reserved-changes!
  "Private reads on the destination while retirement is pending. The
   source offer and destination reservation both witness this prefix.
   Only use with independent trusted stores. Recheck disclosure separately."
  [directory plan decision out after limit]
  (a/check (not= :movable-counts (:kind plan)) :invalid-plan)
  (read-reservation! directory plan decision out
    (fn [token cut]
      (a/check (= cut (current-pin! out token plan)) :diverged)
      (sub/confirmed-changes! out plan after cut limit))))

(defn retire!
  "Source host. Retire at the reserved cut or keep the source if a
   publication won the race. Retry this step after an unknown outcome."
  [directory plan decision out]
  (pinned! directory plan decision)
  (let [{:keys [active pending]} decision
        {:keys [reserved cut]} pending
        owner (a/digest ["retirement.v1" (:id plan) (:group decision) (:revision decision) (:key reserved)])]
    (a/check reserved :route-changed)
    (a/check (= (location out) (:key active)) :wrong-store)
    (covers! out plan cut)
    (let [retired (try (log/handoff! out (:stream plan) (:position cut) (:token active)
                                     (str "retired." owner))
                       (catch e (when-not (= :position-changed (:kind (ex-data e))) (throw e))))]
      (decide! directory plan decision {:active (if retired reserved active) :floor cut}))))

(defn- rotate! [directory plan stores decision]
  (let [{:keys [active pending revision]} decision
        {:keys [next cut]} pending
        old (resolve! stores active) fresh (resolve! stores next)
        stream (:stream plan) n (:position cut)
        owner (a/digest ["generation.v1" (:id plan) revision (:key next)])]
    (covers! old plan cut)
    (covers! fresh plan cut)
    ;; Reserve the replacement before retiring the old token. If either
    ;; position moved, retirement cannot have succeeded at the chosen cut.
    ;; Only this specific refusal permits keeping the old authority.
    (let [promoted
          (try
            (let [reserved (log/handoff! fresh stream n (:token next) owner)]
              (log/handoff! old stream n (:token active) (str "retired." owner))
              reserved)
            (catch e (when-not (= :position-changed (:kind (ex-data e))) (throw e))))]
      (decide! directory plan decision
        (if promoted
          {:active (assoc next :token promoted) :floor cut}
          {:active active :floor cut})))))

(defn recover!
  "Finish any recorded switch, then return the verified active decision.
   Repeat after interruption. If publication raced preparation, the
   old route remains active and the staged candidate may be discarded."
  ([directory plan stores] (recover! directory plan stores nil))
  ([directory plan stores previous]
   (let [initial (status! directory plan previous)
         _ (a/check initial :not-enrolled)
         _ (a/check (nil? (get-in initial [:pending :destination])) :handoff-pending)
         state (if (:pending initial) (rotate! directory plan stores initial) initial)
         active (:active state) out (resolve! stores active)]
     (covers! out plan (:floor state))
     (current-pin! out (:token active) plan)
     (a/check (= state (status! directory plan)) :route-changed)
     state)))

(defn read!
  "Run a private, effect-free projection against a pinned route. Pending
   switches can serve retained history from the old store. The caller
   still checks confirmation and disclosure. Retry on :route-changed."
  [directory plan stores expected project]
  (a/check (and expected (= expected (status! directory plan))) :route-changed)
  (let [out (resolve! stores (:active expected))
        required (or (get-in expected [:pending :cut]) (:floor expected))]
    (covers! out plan required)
    (when-not (:pending expected)
      (current-pin! out (get-in expected [:active :token]) plan))
    (let [answer (project out)]
      (a/check (= expected (status! directory plan)) :route-changed)
      answer)))
