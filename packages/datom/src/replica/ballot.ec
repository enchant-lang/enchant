(ns datom.replica.ballot
  "One Paxos decision per directory revision. Fixed three-member group,
   crash faults, trusted coordinators and authenticated synchronous calls.
   Enroll each voter once on independent, non-rollback storage."
  (:require [datom :as d] [datom.store :as store] [datom.conn :as conn]
            [ec.system.cluster :as wire] [clojure.string :as str]
            [datom.change.current :as current] [datom.replica.attributes :as a]))

(def schema
  [{:db/ident :ballot/key :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :ballot/state :db/valueType :db.type/term}])

(defn group [name members]
  (a/check (and (a/label? name) (vector? members) (= 3 (count members))
                (every? a/label? members) (= 3 (count (distinct members)))) :invalid-membership)
  (let [ids (vec (sort members))]
    {:name name :members ids :id (a/digest ["directory.v1" name ids])}))

(defn window-group
  "For state subscriptions only. Pin the replay window at provisioning.
   Reserve an extra slot for a proposal beyond the last chosen revision."
  [name members limit]
  (a/check (and (int? limit) (<= 1 limit 100000000)) :invalid-limit)
  (let [base (group name members)]
    (assoc base :window limit :id (a/digest ["publication.window.v1" (:id base) limit]))))

(defn count-group
  "Dedicated private join voters. Keep a bounded batch history and
   alternating checkpoints for state recovery."
  [name members limit]
  (let [base (window-group name members limit)]
    (assoc base :movable true :id (a/digest ["movable.window.v1" (:id base)]))))

(defn cut-group
  "Retain the latest complete private count result and one proposal."
  [name members]
  (let [base (group name members)]
    (assoc base :window 1 :cut true :id (a/digest ["cut.window.v1" (:id base)]))))

(defn gateway-group
  "Provision a dedicated gateway directory. Each revision carries the
   entire fence. Keep the latest decision and room for one proposal."
  [name members]
  (let [base (group name members)]
    (assoc base :window 1 :gateway true :id (a/digest ["gateway.window.v1" (:id base)]))))

(defn- check-group [g]
  (let [{:keys [name members window]} g]
    (a/check (= g (cond (:gateway g) (gateway-group name members)
                        (:cut g) (cut-group name members)
                        (:movable g) (count-group name members window)
                        window (window-group name members window)
                        :else (group name members)))
             :invalid-membership)))

(defn- get-state [db key]
  (:ballot/state (current/lookup-fields db [:ballot/key key] [:ballot/state])))

(defn- save [id key value]
  {:db/id id :ballot/key key :ballot/state value})

(defn- synced! [c f]
  (a/check (store/durable? (:store c)) :durability-unavailable)
  (conn/serialized! c
    (fn []
      (let [answer (f (d/db c))]
        (store/sync! (:store c))
        answer))))

;; Voter state is authoritative store metadata. Rewriting facts would
;; retain every old promise and value in the temporal indexes.
(defn- meta-key [key]
  (ec.data.bytes/from-iolist [0 "ballot.v1/" key]))

(defn enroll!
  "Provisioning only. Never re-enroll lost or rolled-back voter storage."
  [c group name]
  (check-group group)
  (a/check (contains? (set (:members group)) name) :invalid-member)
  (let [pin (cond-> [(:id group) name]
              (:window group) (conj (:window group))
              (:gateway group) (conj :gateway)
              (:cut group) (conj :cut)
              (:movable group) (conj :movable))]
    (synced! c
      (fn [db]
        (let [old (get-state db "identity")
              marker (meta-key "identity")
              saved (store/-get (:store c) marker)]
          (a/check (and (or (nil? old) (= old pin))
                        (or (nil? saved) (= saved pin))) :wrong-voter)
          (when (:window group)
            (if old
              (a/check (= saved pin) :missing-voter-state)
              (store/put-all (:store c) [[marker pin]])))
          (when-not old (d/transact! c [(save -1 "identity" pin)])))
        pin))))

(defn- positive? [n] (and (int? n) (<= 1 n 9223372036854775807)))

(defn- inspect-more [reply through lookup stream limit]
  ;; Preserve the single-slot reply. Older voters ignore :through and
  ;; still authenticate the whole request. Stop before any reused slot.
  (loop [i (:revision reply) tail []]
    (if (= i through)
      (assoc reply :tail tail)
      (let [j (inc i)
            slot (if limit (inc (mod j (inc limit))) j)
            saved (lookup (str stream "/" slot))
            tag (when limit (:revision saved))
            state (if (and saved (or (nil? limit) (= tag j))) saved
                      {:promise 0 :accepted 0})
            more (conj tail state)]
        (if (or (and tag (> tag j))
                (> (ec.data.bytes/size (wire/encode-wire (assoc reply :tail more))) 16384))
          (assoc reply :tail tail)
          (recur j more))))))

;; Position n is copied before proposing n+1. A newer checkpoint can
;; reuse this bank only after the intervening bank has become current.
(def ^:private piece-size 8192)

(defn- piece! [c {:keys [group voter op stream revision digest part data] :as request}]
  (a/check (and (a/label? stream) (positive? revision) (int? part) (<= 0 part)
                (string? digest) (re-matches #"[a-f0-9]{64}" digest)
                (or (= op :fetch-count)
                    (and (string? data) (<= 1 (ec.data.bytes/size data) piece-size)))) :invalid-checkpoint)
  (synced! c
    (fn [db]
      (let [pin (get-state db "identity") storage (:store c) width (get pin 2)
            _ (a/check (and (= :movable (get pin 3)) (= group (first pin)) (= voter (second pin))
                            (= pin (store/-get storage (meta-key "identity")))) :wrong-voter)
            _ (a/check (zero? (mod revision width)) :invalid-checkpoint)
            bank (mod (quot revision width) 2)
            key (meta-key (str "counts/" stream "/" bank "/" part))
            old (store/-get storage key)
            same (and (= revision (:revision old)) (= digest (:digest old)))
            reply {:request (a/digest request)}]
        (if (= op :fetch-count)
          ;; An empty response still participates in the read quorum.
          (assoc reply :state {:data (when same (:data old))})
          (do
            (a/check (or (< (get old :revision 0) revision) (and same (= data (:data old))))
                     :checkpoint-conflict)
            (when-not same
              (store/put-all storage [[key {:revision revision :digest digest :data data}]]))
            (assoc reply :state true)))))))

(defn- count-value? [stream revision width value]
  (let [base (* width (quot (dec revision) width))
        image (:checkpoint value) head (:head image)]
    (and (= :movable.v1 (:publication value))
         (= stream (first (:batch value))) (= revision (second (:batch value)))
         (if (zero? base) (nil? image)
           (and (= base (:position head)) (= stream (:stream head))
                (= (:plan value) (:plan head)) (positive? (:bytes image))
                (string? (:digest image)) (re-matches #"[a-f0-9]{64}" (:digest image)))))))

(defn- vote!
  "Trusted peer handler. The authenticated host must authorize this
   coordinator for the directory before invoking the handler."
  [c {:keys [group voter op stream revision number value through] :as request}]
  (a/check (and (a/label? stream) (a/label? voter) (a/label? group)
                (contains? #{:head :inspect :prepare :accept} op)
                (if (= op :head) (nil? revision) (positive? revision))
                (or (nil? through) (and (= op :inspect) (positive? through)
                                        (<= 0 (- through revision) 7)))
                (or (contains? #{:head :inspect} op) (positive? number))
                (or (not= op :accept)
                    (and (map? value) (= revision (:revision value)) (= group (:group value))
                         (<= (ec.data.bytes/size (ec.data.bytes/term-encode value)) 8192))))
           :invalid-ballot)
  (synced! c
    (fn [db]
      (let [pin (get-state db "identity")
            _ (a/check (and (= group (first pin)) (= voter (second pin))) :wrong-voter)
            limit (get pin 2)
            _ (when (and limit (= op :accept))
                (case (get pin 3)
                  :movable (a/check (count-value? stream revision limit value) :wrong-subscription)
                  :cut (a/check (and (= :cut.v1 (:publication value)) (= stream (:stream value))
                                     (vector? (:values value)) (<= 1 (count (:values value)) 512)
                                     (every? #(and (int? %) (>= % 0)) (:values value))
                                     (string? (:basis value)) (re-matches #"[a-f0-9]{64}" (:basis value)))
                                :wrong-subscription)
                  :gateway
                  (a/check (and (contains? #{:gateway.v1 :gateway.v2 :gateway.v3} (:kind value))
                                (= stream (:stream value)) (contains? value :owner)
                                (not (contains? value :publication))) :wrong-gateway)
                  (a/check (= :counts.v1 (:publication value)) :wrong-subscription)))
            storage (:store c)
            _ (when limit
                (a/check (= pin (store/-get storage (meta-key "identity"))) :missing-voter-state))
            lookup (fn [k] (if limit (store/-get storage (meta-key k)) (get-state db k)))
            tip (str stream "/0")
            head (lookup tip)
            high (if limit (get head :revision 0) (or head 0))
            i (if (= op :head) high revision)
            slot (if limit (inc (mod i (inc limit))) i)
            key (str stream "/" slot)
            ;; A lagging voter may prepare far ahead and overwrite its
            ;; own last acceptance. Keep that head separately until sync.
            saved (if (and limit (= op :head)) (:state head)
                      (when (pos? i) (lookup key)))
            tag (when limit (:revision saved))
            expired (and tag (> tag i))
            old (if (and saved (or (nil? limit) (= tag i))) saved
                    (cond-> {:promise 0 :accepted 0} limit (assoc :revision i)))
            next (when-not expired
                   (case op
                     :prepare (when (> number (:promise old)) (assoc old :promise number))
                     :accept (when (and (= number (:promise old))
                                        (or (< (:accepted old) number) (= value (:value old))))
                               (assoc old :accepted number :value value))
                     old))]
        (when (and next (not= old next))
          (let [move (and (= op :accept) (if limit (>= i high) (> i high)))
                pointer (if limit {:revision i :state next} i)]
            (if limit
              (store/put-all storage (cond-> [[(meta-key key) next]]
                                       move (conj [(meta-key tip) pointer])))
              (d/transact! c (cond-> [(save -1 key next)] move (conj (save -2 tip pointer)))))))
        (cond-> {:request (a/digest request) :revision i :state next}
          expired (assoc :expired true)
          (and through next) (inspect-more through lookup stream limit))))))

(defn respond!
  "Handle a request from a coordinator authorized for this voter and stream."
  [c request]
  (if (contains? #{:stage-count :fetch-count} (:op request))
    (piece! c request)
    (vote! c request)))

(defn local [c name]
  (let [path (:path (store/identity-of (:store c)))]
    (a/check (string? path) :unknown-store)
    {:name name :key (a/digest path) :call (fn [message] (respond! c message))}))

(defn directory
  "Supply the full fixed membership even when only some endpoints are
   reachable. Missing peers never reduce the required two replies."
  [group peers]
  (check-group group)
  (let [names (mapv :name peers) keys (keep :key peers)]
    (a/check (and (vector? peers)
                  (every? #(contains? (set (:members group)) %) names)
                  (every? #(fn? (:call %)) peers)
                  (= (count names) (count (distinct names)))
                  (= (count keys) (count (distinct keys)))) :invalid-membership)
    (cond-> {:ballot/group (:id group) :peers peers}
      (:window group) (assoc :ballot/window (:window group))
      (:cut group) (assoc :ballot/cut true)
      (:movable group) (assoc :ballot/movable true))))

(defn- ask! [directory message peer]
  (let [request (assoc message :group (:ballot/group directory) :voter (:name peer))
        reply (try ((:call peer) request) (catch e nil))]
    (when reply
      (a/check (= (:request reply) (a/digest request)) :wrong-reply)
      (a/check (not (:expired reply)) :resnapshot-required)
      (when (:state reply) [(:name peer) reply]))))

(defn- round! [directory message]
  ;; Count identities, and do not wait on a third endpoint after quorum.
  (loop [remaining (:peers directory) answers {}]
    (if (= 2 (count answers))
      (vals answers)
      (do
        (a/check (seq remaining) :no-quorum)
        (let [pair (ask! directory message (first remaining))]
          (recur (rest remaining) (if pair (conj answers pair) answers)))))))

(defn observed!
  "Read a majority-accepted head without preparing or accepting a vote.
   A split pair can require the third voter. Refuse ambiguous samples
   and retry later. A confirmed state may lag concurrent decisions."
  [directory stream]
  (a/check (a/label? stream) :invalid-ballot)
  (loop [peers (:peers directory) seen {}]
    (if-let [peer (first peers)]
      (if-let [[name reply] (ask! directory {:op :head :stream stream} peer)]
        (let [i (:revision reply)
              {:keys [accepted value]} (:state reply)
              _ (a/check (or (and (= 0 i) (= 0 accepted) (nil? value))
                             (and (positive? i) (positive? accepted) (= i (:revision value))))
                         :wrong-reply)
              vote [i accepted value]]
          (if (some #(= vote %) (vals (dissoc seen name)))
            value
            (recur (rest peers) (assoc seen name vote))))
        (recur (rest peers) seen))
      (do
        (a/check (>= (count seen) 2) :no-quorum)
        (a/check false :unconfirmed)))))

(defn- piece-request [directory {:keys [head bytes digest]}]
  (let [width (:ballot/window directory) n (:position head)]
    (a/check (and (:ballot/movable directory) (positive? n) (zero? (mod n width))
                  (positive? bytes) (a/label? (:stream head))) :invalid-checkpoint)
    {:stream (:stream head) :revision n :digest digest}))

(defn stage-count!
  "Sync every piece of an already chosen count prefix on two voters.
   Only a later ballot carrying the descriptor makes this image current."
  [directory {:keys [expected payload]}]
  (let [request (assoc (piece-request directory expected) :op :stage-count)
        size (:bytes expected)]
    (a/check (and (string? payload) (= size (count payload) (ec.data.bytes/size payload))
                  (= (:digest expected) (a/digest payload))) :bad-checkpoint)
    (loop [offset 0]
      (when (< offset size)
        (let [end (min size (+ offset piece-size))]
          (round! directory (assoc request :part (quot offset piece-size) :data (subs payload offset end)))
          (recur end))))
    expected))

(defn fetch-count!
  "Reassemble a private checkpoint using its quorum-confirmed descriptor."
  [directory expected]
  (let [request (assoc (piece-request directory expected) :op :fetch-count)
        size (:bytes expected)]
    (loop [offset 0 pieces []]
      (if (= offset size)
        (let [payload (str/join "" pieces)]
          (a/check (= (:digest expected) (a/digest payload)) :bad-checkpoint)
          payload)
        (let [answers (round! directory (assoc request :part (quot offset piece-size)))
              data (some #(get-in % [:state :data]) answers)
              n (min piece-size (- size offset))]
          (a/check (and (string? data) (= n (ec.data.bytes/size data))) :resnapshot-required)
          (recur (+ offset n) (conj pieces data)))))))

(defn- highest [states]
  (reduce (fn [best state] (if (> (:accepted state) (:accepted best)) state best))
          {:accepted 0} states))

(defn- resolve-slot! [directory stream i proposed]
  (let [request {:op :inspect :stream stream :revision i}
        states (mapv :state (round! directory request))
        best (highest states)
        copies (count (filter #(and (= (:accepted best) (:accepted %))
                                    (= (:value best) (:value %))) states))]
    (cond
      (and (pos? (:accepted best)) (>= copies 2)) (:value best)
      (and (nil? proposed) (zero? (:accepted best))) nil
      :else
      (let [number (inc (reduce max 0 (map :promise states)))
            _ (a/check (positive? number) :ballot-exhausted)
            prepare (assoc request :op :prepare :number number)
            promises (mapv :state (round! directory prepare))
            ;; Strictly increasing promises make two successful prepare
            ;; majorities at the same number impossible. Always adopt
            ;; the highest accepted value from this prepare quorum.
            chosen (or (:value (highest promises)) proposed (:value best))]
        (round! directory (assoc prepare :op :accept :value chosen))
        chosen))))

(defn chosen!
  "Recover a single decision by revision. May finish a partial proposal.
   An empty result is not proof that a concurrent proposal failed."
  [directory stream i]
  (a/check (and (positive? i) (a/label? stream)) :invalid-ballot)
  (resolve-slot! directory stream i nil))

(defn latest!
  "Read the highest observed revision. Complete a partial vote before
   exposing it. A failed proposal can still be chosen during recovery."
  [directory stream previous]
  (let [heads (round! directory {:op :head :stream stream})
        high (reduce max 0 (map :revision heads))]
    (when (some? previous)
      (let [i (:revision previous)]
        (a/check (and (positive? i) (<= i high)
                      (or (= i high) (= previous (resolve-slot! directory stream i nil))))
                 :directory-regressed)))
    (when (pos? high)
      ;; A matching pair of accepted heads already witnesses a choice.
      ;; A lone high head may be tentative, so use normal slot recovery.
      (let [best (:state (first (filter #(= high (:revision %)) heads)))
            seen (:value best)
            _ (a/check seen :invalid-ballot)
            decided (if (every? #(and (= high (:revision %))
                                      (= (:accepted best) (get-in % [:state :accepted]))
                                      (= seen (get-in % [:state :value]))) heads)
                      seen
                      (resolve-slot! directory stream high seen))]
        (when (= high (:revision previous))
          (a/check (= previous decided) :directory-regressed))
        decided))))

(defn- predecessors! [directory stream after end]
  ;; Every revision strictly below the chosen head was already chosen.
  ;; For each one use the highest acceptance in the common reply prefix.
  (loop [done after rows [] batch? true]
    (if (= done end)
      rows
      (let [i (inc done)
            through (if batch? (+ i (min 7 (- end i))) i)
            answers (round! directory (cond-> {:op :inspect :stream stream :revision i}
                                        (< i through) (assoc :through through)))
            pages (mapv #(into [(:state %)] (:tail %)) answers)
            n (min (count (first pages)) (count (second pages)))
            _ (a/check (<= 1 n (inc (- through i))) :wrong-reply)
            values (mapv (fn [offset]
                           (let [best (highest (map #(nth % offset) pages))
                                 value (:value best)]
                             (a/check (and (pos? (:accepted best))
                                           (= (+ i offset) (:revision value))
                                           (= (:ballot/group directory) (:group value)))
                                      :directory-regressed)
                             value))
                         (range n))]
        (recur (+ done n) (into rows values) (and batch? (every? :tail answers)))))))

(defn history!
  "Sample a chosen head and read a bounded range of decisions through
   it. Requires the contiguous successor rule enforced by advance! and decide!."
  [directory stream after limit]
  (a/check (and (int? after) (<= 0 after) (int? limit) (<= 1 limit 64)) :invalid-request)
  (let [head (latest! directory stream nil)
        high (get head :revision 0)
        _ (a/check (<= after high) :directory-regressed)
        _ (when-let [limit (:ballot/window directory)]
            (a/check (<= (- high after) limit) :resnapshot-required))
        last-i (+ after (min limit (- high after)))
        entries (if (= after high) []
                    (predecessors! directory stream after (min last-i (dec high))))]
    {:head head :entries (cond-> entries (and (< after high) (= last-i high)) (conj head))}))

(defn- propose! [directory stream prior state]
  (let [i (:revision state)]
    (a/check (and (= (:group state) (:ballot/group directory))
                  (positive? i) (= i (inc (get prior :revision 0)))) :route-changed)
    ;; A strict promise at the lowest ballot proves the voter has never
    ;; accepted this revision. A prior promise or a lost prepare reply
    ;; goes through normal recovery. Never retry an ambiguous accept here.
    (let [prepare {:op :prepare :stream stream :revision i :number 1}
          fresh (try (round! directory prepare)
                     (catch e (when-not (= :no-quorum (:kind (ex-data e))) (throw e))))]
      (if fresh
        (do
          (a/check (every? #(zero? (get-in % [:state :accepted])) fresh) :invalid-ballot)
          (round! directory (assoc prepare :op :accept :value state)))
        (a/check (= state (resolve-slot! directory stream i state)) :route-changed))
      state)))

(defn advance!
  "Build one proposal against a chosen head. Return [prior decision],
   with a nil decision for a no-op. The builder may lose a race."
  [directory stream build]
  (let [prior (latest! directory stream nil)
        state (build prior)]
    [prior (when (some? state) (propose! directory stream prior state))]))

(defn decide!
  "Propose the single successor of a previously chosen decision."
  [directory stream expected state]
  (a/check (= expected (latest! directory stream nil)) :route-changed)
  (propose! directory stream expected state))

(defn endpoint [group name stream]
  (check-group group)
  (a/check (and (contains? (set (:members group)) name) (a/label? stream)) :invalid-member)
  (a/digest ["ballot.v1" (:id group) name stream]))

(defn- unwrap [result]
  (a/check (and (tuple? result) (= :ok (elem result 0))) :relay-unavailable)
  (elem result 1))

(defn- line [socket]
  (let [raw (unwrap (ec.io.net/recv socket 0 15000))
        s (if (string? raw) raw (ec.str/from-unicode raw))]
    (a/check (and (<= 2 (ec.data.bytes/size s) 16384) (str/ends-with? s "\n")) :invalid-frame)
    s))

(defn- send! [socket frame]
  (a/check (<= (ec.data.bytes/size frame) 16384) :invalid-frame)
  (a/check (= :ok (ec.io.net/send socket frame)) :relay-unavailable))

(defn serve!
  "Serve one authorized coordinator request behind a private pinned relay."
  [c group name stream listener]
  (let [prefix (str (endpoint group name stream) "/")
        socket (unwrap (ec.io.net/accept listener))]
    (try
      (let [frame (line socket)]
        (a/check (str/starts-with? frame prefix) :wrong-channel)
        (let [request (wire/decode-wire (subs frame (count prefix)))]
          (a/check (and (= (:id group) (:group request)) (= name (:voter request))
                        (= stream (:stream request))) :wrong-channel)
          (send! socket (wire/encode-wire (respond! c request)))
          :sent))
      (catch e :refused)
      (finally (ec.io.net/close socket)))))

(defn remote
  "A fresh socket per call. The host pins both TLS identities and the
   endpoint. A relay may not replay, cache or multiplex vote replies."
  [group name stream path]
  (let [prefix (str (endpoint group name stream) "/")]
    {:name name
     :call (fn [request]
             (let [socket (unwrap (ec.io.net/connect-unix path :line))]
               (try
                 (send! socket (str prefix (wire/encode-wire request)))
                 (wire/decode-wire (line socket))
                 (finally (ec.io.net/close socket)))))}))
