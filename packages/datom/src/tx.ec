; datom/tx.bl — turning transaction data into datoms.
;
; ── What a transaction is ─────────────────────────────────────────────
;
; A request to record facts. The caller writes DATA — maps and vectors —
; and this layer resolves it into datoms, which are then written to every
; index in one atomic commit.
;
;   [{:db/id -1 :person/name "Ada" :person/age 36}]   a map form
;   [[:db/add 1 :person/age 37]]                       an explicit assert
;   [[:db/retract 1 :person/age 36]]                   an explicit retract
;
; Map form is sugar: it expands to one `:db/add` per attribute-value pair,
; all sharing the entity id. `:db/id` names the entity; a NEGATIVE id is a
; tempid, resolved here to a real one.
;
; ── The three jobs, in order ──────────────────────────────────────────
;
; 1. EXPAND    map forms into individual assertions
; 2. RESOLVE   tempids to real entity ids (and upsert onto existing
;              entities when a `:db.unique/identity` value already exists)
; 3. REALIZE   assertions into datoms, adding retractions where
;              cardinality-one demands them
;
; Step 3 is the one that surprises people. Asserting `:person/age 37` on
; an entity that already has `:person/age 36` produces TWO datoms: a
; retraction of 36 and an assertion of 37. The old value is not deleted —
; nothing is ever deleted — it is superseded, with both facts remaining in
; the log at different transaction ids. That is precisely why `as-of` can
; show the database as it was: the past is still there.
;
; ── Tempids ───────────────────────────────────────────────────────────
;
; A tempid is a negative integer, meaningful only WITHIN one transaction.
; The same tempid used twice refers to the same new entity, which is how
; a transaction builds a graph:
;
;   [{:db/id -1 :person/name "Ada"}
;    {:db/id -2 :person/name "Grace" :person/friend -1}]
;
; Both entities are created and -2's `:person/friend` points at whatever
; real id -1 became.

(ns datom.tx
  (:require [compiler.image.audit :as img-audit]
            [datom.change.current] [datom.store.file] [datom.index] [datom.schema] [datom.store]
            [ec.core.conditions :as conditions]
            [reload.declaration :as declaration]))

;; ── expansion ───────────────────────────────────────────────────────

(defn- prepend-map-ops
  "Expand `{:db/id e :attr v …}` into `[:db/add e :attr v]` operations.

   A cardinality-many attribute may carry a VECTOR of values, each
   becoming its own assertion — `{:person/friend [-1 -2]}` asserts two
   facts rather than one fact whose value is a vector."
  [schema out m]
  (let [e (get m :db/id)]
    (if (nil? e)
      (throw (ex-info "a transaction map needs a :db/id" {:map m}))
      (reduce (fn [acc entry]
                (let [a (key entry)
                      v (val entry)]
                  (if (= a :db/id)
                    acc
                    (if (and (vector? v) (datom.schema/many? schema a))
                      (into acc (mapv (fn [each] [:db/add e a each]) v))
                      (conj acc [:db/add e a v])))))
              out
              (seq m)))))

(def TX-SELF
  "The tempid a transaction uses to refer to ITSELF.

   `{:db/id :db/current-tx :audit/by \"ada\"}` annotates the transaction
   rather than any entity in it \u2014 who made this change, from which
   request, under what authorization. That is the metadata an audit log
   is made of, and it belongs ON the transaction because it describes the
   change rather than the data.

   A keyword rather than a negative integer, because it is not a tempid
   to be allocated: it resolves to the transaction's own id, which the
   transaction already knows."
  :db/current-tx)

(defn expand
  "Normalize transaction data into a flat vector of `[:db/add e a v]` and
   `[:db/retract e a v]` operations."
  [schema tx-data]
  ;; Prepend into one list across forms. Restore the original assertion
  ;; order once, including the vector members of many-valued attributes.
  (let [ops (reduce (fn [acc form]
                      (cond
                        (map? form) (prepend-map-ops schema acc form)
                        (vector? form) (conj acc form)
                        :else (throw (ex-info "unrecognised transaction form" {:form form}))))
                    '() tx-data)]
    (vec (reverse ops))))

;; ── transaction functions (:db/fn) ──────────────────────────────────
;;
;; A transaction function is a function of the current database that
;; returns MORE transaction data, named inside the transaction itself:
;;
;;   [[:db/fn f :person/email]]
;;   [['app.tx/bump eid 10]]          ; normal defn by quoted symbol (no registry)
;;   [[`app/bump eid 10]]             ; syntax-quoted (expands namespace aliases)
;;   [[:app/bump eid 10]]             ; registered keyword (no :db/fn wrapper)
;;
;; At transact time it RUNS — against the database value as of the
;; transaction — and its output is SPLICED into the same transaction,
;; which then goes through the identical resolve / validate / realize /
;; commit path as hand-written ops. That last part is the whole point: a
;; tx-fn is a MACRO over transaction data, not a second write path. Its
;; datoms are validated like any others, and they commit ATOMICALLY with
;; the rest of the transaction — which is what lets a migration remediate
;; data and record that it did so in one indivisible step, closing the
;; "data fixed, schema not" window a multi-transaction migration leaves.
;;
;; `f` is a function value (in `[:db/fn f & args]`), a local capability entry
;; in `:tx-fns`, a registered keyword or symbol in the process atom registry
;; (or managed declaration catalogue), or a namespace-qualified symbol
;; (`'app/bump`, `` `a/bump ``, `` `bump ``) resolved directly to a public
;; Enchant function (preferably declared with `deftx` / `^:datom/tx-fn` so
;; `.ecimg` shaking and tooling discover it automatically). Datomic stores
;; tx-fns as `:db/fn` entities in the database; `deftx` and direct symbol
;; resolution keep a tx-fn an ordinary Enchant function — pure data in
;; tx-data, testable in isolation, with no install step.

(def TX-FN-REGISTRY
  "Logical registry name (retained for API compatibility; storage is an
   Enchant-native ephemeral atom rather than a legacy BEAM Agent)."
  :datom-tx-fn-registry)

(def ^:private tx-fn-registry-atom
  (with-meta (atom {}) {:ec.image/ephemeral true}))

(defn- registry-map []
  (or @tx-fn-registry-atom {}))

(defn registered-fns
  "Snapshot of the development transaction-function registry `{name fn}`.
   Returns `{}` in managed reload mode."
  []
  (if (declaration/managed?)
    {}
    (registry-map)))

(defn register-fn!
  "Register a transaction function under `name` (any value; a keyword or
   symbol reads best). Idempotent in development: re-registering replaces.
   Managed literal named registrations are automatically compiler-owned;
   dynamic runtime registration is refused before it can change a catalogue."
  [name f]
  (declaration/require-development!)
  (when-not (fn? f)
    (throw (ex-info "transaction function is not callable"
                    {:name name :value f})))
  (swap! tx-fn-registry-atom (fn [m] (assoc (or m {}) name f)))
  name)

(defn unregister-fn!
  "Remove `name` from the development transaction-function registry.
   Refused in managed reload mode."
  [name]
  (declaration/require-development!)
  (swap! tx-fn-registry-atom (fn [m] (dissoc (or m {}) name)))
  name)

(defn registered-fn
  "The function registered under `name`, or nil. Managed execution resolves
   its immutable exact-generation declaration, never the development registry."
  [name]
  (if (declaration/managed?)
    (:provider (declaration/lookup :tx name))
    (get (registry-map) name)))

(defn declared-tx-fns
  "Discover all public functions annotated with `:datom/tx-fn` (e.g. via
   `deftx`) across loaded namespaces, returning `{qualified-sym fn}`."
  []
  (reduce
    (fn [acc ns-s]
      (reduce
        (fn [m var-s]
          (let [meta (ec.env/var-meta ns-s var-s)]
            (if (and (map? meta)
                     (:datom/tx-fn meta)
                     (not (:macro meta))
                     (not (:private meta)))
              (let [res (ec.ns/peek ns-s var-s)]
                (if (and (tuple? res) (= :ok (elem res 0)) (fn? (elem res 1)))
                  (assoc m (symbol ns-s var-s) (elem res 1))
                  m))
              m)))
        acc
        (or (ec.env/ns-vars ns-s) [])))
    {}
    (or (ec.env/namespaces) [])))

(def ^:private tx-fn-audit-cache
  (with-meta (atom {}) {:ec.image/ephemeral true}))

(def ^:private trusted-datom-read-prefixes
  ["datom.db/" "datom.index/" "datom.store." "datom.time/"
   "ec.data.durable/" "ec.data.store/" "ec.data.history/"])

(defn- trusted-db-read-witness?
  "True when a `:fs-read` witness chain originates from internal Datom
   database-reading namespaces (e.g. `datom.db` -> `datom.store.durable` ->
   `ec.io.fd/pread`) rather than direct user filesystem I/O."
  [chain]
  (let [n (count chain)]
    (and (>= n 2)
         (let [caller (nth chain (- n 2))]
           (and (string? caller)
                (boolean (some #(ec.str/starts-with? caller %)
                               trusted-datom-read-prefixes)))))))

(defn- normalize-caps [raw]
  (cond
    (= raw :any) :any
    (set? raw) raw
    (sequential? raw) (set raw)
    (keyword? raw) #{raw}
    :else #{}))

(defn tx-fn-digest
  "Compute a deterministic SHA-256 content digest for qualified tx-fn symbol
   `sym` from its canonical definition/source and declared capability contract."
  [sym]
  (when (and (symbol? sym) (some? (namespace sym)))
    (let [ns-s (namespace sym)
          var-s (name sym)
          meta (ec.env/var-meta ns-s var-s)
          caps (if (map? meta) (normalize-caps (get meta :caps #{})) #{})
          src (or (try (ec.fn/source sym) (catch _ nil))
                  (try (ec.fn/definition sym) (catch _ nil))
                  (str sym))]
      (ec.io.crypto/hex-encode
        (ec.io.crypto/sha256 (pr-str {:symbol (str sym) :caps caps :body src}))
        :lower))))

(defn audit-tx-fn
  "Statically audit host capabilities reachable from qualified tx-fn symbol
   `sym` over the live world graph (`compiler.image.audit`), caching the result
   per `(ec.env/generation)` so live REPL redefinitions invalidate immediately.

   Database page reads internal to `datom.store.*`/`ec.data.durable` are
   distinguished from direct user `:fs-read` calls; `:fs-write`, `:exec`,
   `:net`, `:env`, `:ffi`, and `:eval` are always flagged with exact BFS
   call-chain witnesses."
  [sym]
  (when-not (and (symbol? sym) (some? (namespace sym)))
    (throw (ex-info "audit-tx-fn requires a namespace-qualified symbol" {:symbol sym})))
  (let [ns-s (namespace sym)
        var-s (name sym)
        gen (ec.env/generation)
        ckey [ns-s var-s gen]]
    (if-let [cached (get (or @tx-fn-audit-cache {}) ckey)]
      cached
      (let [meta (ec.env/var-meta ns-s var-s)
            declared? (and (map? meta) (boolean (:datom/tx-fn meta)))
            allowed (if (and (map? meta) (contains? meta :caps))
                      (normalize-caps (:caps meta))
                      #{})
            graph (ec.compiler.world/graph)
            rep (img-audit/audit graph [(str ns-s "/" var-s)]
                                 {:shake-opts {:runtime-roots [] :tx-fn-roots? false}})
            raw-wits (:witnesses rep)
            filtered-wits
            (reduce
              (fn [acc [cap chains]]
                (let [kept (if (= cap :fs-read)
                             (vec (remove trusted-db-read-witness? chains))
                             chains)]
                  (if (seq kept) (assoc acc cap kept) acc)))
              {}
              (seq raw-wits))
            detected (set (keys filtered-wits))
            disallowed (if (= allowed :any)
                         #{}
                         (reduce (fn [s c] (if (contains? allowed c) s (conj s c)))
                                 #{}
                                 detected))
            res {:ok (empty? disallowed)
                 :symbol sym
                 :declared? declared?
                 :pure? (empty? detected)
                 :allowed allowed
                 :detected detected
                 :disallowed disallowed
                 :witnesses filtered-wits
                 :digest (tx-fn-digest sym)}]
        (swap! tx-fn-audit-cache
               (fn [m]
                 (let [base (or m {})]
                   (if (>= (count base) 512)
                     {ckey res}
                     (assoc base ckey res)))))
        res))))

(def ^:private tx-fn-proof-registry (atom {}))

(defn- normalize-proof-cert
  [sym digest cert]
  (let [raw-status (cond
                     (= :checked (:status cert)) :verified
                     (and (= :conditional (:status cert))
                          (= :checked (get-in cert [:model :status]))) :verified
                     (= :verified (:status cert)) :verified
                     (= :audited-pure (:status cert)) :audited-pure
                     :else (or (:status cert) :unverified))
        checked (or (:checked cert) (get-in cert [:model :checked]) 0)
        axioms (or (:axioms cert) (get-in cert [:model :axioms]) [])
        policy (or (:policy cert) "none")
        proof-digest (or (:proof-digest cert)
                         (ec.io.crypto/hex-encode
                           (ec.io.crypto/sha256
                             (pr-str {:symbol (str sym)
                                      :digest digest
                                      :status raw-status
                                      :policy policy
                                      :checked checked
                                      :axioms axioms
                                      :claim (:claim cert)}))
                           :lower))]
    (assoc cert
           :symbol sym
           :digest digest
           :status raw-status
           :policy policy
           :checked checked
           :axioms axioms
           :proof-digest proof-digest
           :attached-at (ec.core.time/system-time :millisecond))))

(defn attach-proof!
  "Bind a K10 proof certificate `cert` to qualified `deftx` symbol `sym` at its
   exact current `tx-fn-digest`. If the function is later redefined, `tx-fn-proof`
   automatically detects digest drift and reports `:stale`."
  [sym cert]
  (when-not (and (symbol? sym) (some? (namespace sym)))
    (throw (ex-info "attach-proof! requires a qualified symbol" {:symbol sym})))
  (let [digest (or (:digest cert) (tx-fn-digest sym))
        rec (normalize-proof-cert sym digest cert)]
    (swap! tx-fn-proof-registry assoc sym rec)
    rec))

(defn clear-proof!
  "Remove any attached K10 proof receipt for qualified symbol `sym`."
  [sym]
  (swap! tx-fn-proof-registry dissoc sym)
  :ok)

(defn tx-fn-proof
  "Return the live K10 proof status for qualified `deftx` symbol `sym`,
   checking whether the attached (or var-metadata `:proof`) certificate's
   content digest still matches the current `(tx-fn-digest sym)`."
  [sym]
  (if-not (and (symbol? sym) (some? (namespace sym)))
    {:status :none :fresh? false :symbol sym}
    (let [cur-digest (tx-fn-digest sym)
          meta (or (ec.env/var-meta (namespace sym) (name sym)) {})
          reg (get @tx-fn-proof-registry sym)
          cert (or reg
                   (when (map? (:proof meta))
                     (normalize-proof-cert sym (or (get-in meta [:proof :digest]) cur-digest) (:proof meta))))]
      (if-not cert
        {:status :none
         :fresh? false
         :symbol sym
         :current-digest cur-digest}
        (let [fresh? (and (some? cur-digest) (= cur-digest (:digest cert)))
              eff-status (if fresh? (:status cert) :stale)]
          {:status eff-status
           :fresh? fresh?
           :symbol sym
           :current-digest cur-digest
           :certified-digest (:digest cert)
           :proof-digest (:proof-digest cert)
           :policy (:policy cert)
           :checked (:checked cert)
           :axioms (:axioms cert)
           :certificate cert})))))

(defn prove-tx-fn!
  "Verify a `deftx` symbol `sym` and attach a digest-pinned K10 proof receipt.

   First audits static capability purity via `audit-tx-fn` (refusing impure
   functions unless `:allow-impure? true`). Then verifies via:
   - `:graph` (a `logic.lean` proof graph or NDJSON string replayed with
     `logic.kernel/replay` under `:policy`, default `\"none\"`),
   - `:prover` (`(fn [sym info] -> cert-map)`),
   - `:certificate` (pre-checked kernel verdict map), or
   - static purity + contract audit when no proof graph is supplied."
  ([sym] (prove-tx-fn! sym {}))
  ([sym opts]
   (let [aud (audit-tx-fn sym)
         meta (or (ec.env/var-meta (namespace sym) (name sym)) {})
         digest (:digest aud)]
     (if (and (not (:pure? aud)) (not (:allow-impure? opts)))
       {:ok false
        :status :impure
        :symbol sym
        :digest digest
        :audit aud}
       (let [policy-name (or (:policy opts) "none")
             raw-cert
             (cond
               (some? (:graph opts))
               (do
                 (when-not (ec.sys/loaded-ns? "logic.kernel")
                   (require 'logic.kernel))
                 (let [replay (ec.ns/fetch "logic.kernel" "replay")
                       mk-pol (ec.ns/fetch "logic.kernel" "policy")
                       pol (if (string? policy-name) (mk-pol policy-name) policy-name)
                       g (:graph opts)
                       verdict (replay g pol)]
                   (assoc verdict :policy (if (string? policy-name) policy-name "custom")
                                  :claim (:claim opts))))

               (fn? (:prover opts))
               ((:prover opts) sym {:symbol sym :digest digest :meta meta :audit aud})

               (map? (:certificate opts))
               (:certificate opts)

               :else
               {:status :audited-pure
                :policy "static-audit"
                :checked 0
                :axioms []
                :claim (:claim opts)
                :writes (:writes meta)
                :reads (:reads meta)})
             attached (attach-proof! sym (assoc raw-cert :digest digest))
             ok? (contains? #{:verified :audited-pure} (:status attached))]
         {:ok ok?
          :status (:status attached)
          :symbol sym
          :digest digest
          :proof-digest (:proof-digest attached)
          :certificate attached
          :audit aud})))))

(defn inspect-tx-fn
  "Return a live inspection map for qualified tx-fn symbol `sym`, combining
   var metadata, declared contracts (`:caps`, `:reads`, `:writes`, `:pre`,
   `:post`), content digest, capability audit verdict, and K10 proof receipt."
  [sym]
  (let [ns-s (namespace sym)
        var-s (name sym)
        meta (or (ec.env/var-meta ns-s var-s) {})
        aud (audit-tx-fn sym)
        prf (tx-fn-proof sym)]
    {:symbol sym
     :doc (:doc meta)
     :arglists (:arglists meta)
     :declared? (:declared? aud)
     :pure? (:pure? aud)
     :caps (:allowed aud)
     :reads (:reads meta)
     :writes (:writes meta)
     :provenance? (boolean (:provenance? meta))
     :has-pre? (fn? (:pre meta))
     :has-post? (fn? (:post meta))
     :digest (:digest aud)
     :proof prf
     :audit aud}))

(defmacro deftx
  "Define a first-class Datom transaction function `fn-name` with `:datom/tx-fn`
   var metadata.

   Optional attribute map supports Enchant-native contracts:
   - `:caps`        allowed host capabilities (default `#{}` — statically audited
                    pure via `compiler.image.audit`; pass `:any` to opt out)
   - `:reads`       documented attributes read from `db`
   - `:writes`      allowed attributes written by returned ops (enforced atomically)
   - `:pre`         `(fn [db & args] -> truthy)` precondition checked before execution
   - `:post`        `(fn [ops] -> truthy)` postcondition checked on returned tx-data
   - `:provenance?` when true, annotates `:db/current-tx` with `:db.tx/fn` and
                    `:db.tx/fnDigest`

   Functions defined with `deftx` are discoverable via `declared-tx-fns`,
   automatically retained by `.ecimg` tree-shaking whenever `datom.tx` is
   reachable, and callable directly in tx-data as `['my.ns/name & args]`,
   `` [`name & args] ``, or `[:db/fn 'my.ns/name & args]`."
  [fn-name & body]
  (let [[doc rest1] (if (string? (first body))
                      [(first body) (rest body)]
                      [nil body])
        [attr-map tail] (if (map? (first rest1))
                          [(first rest1) (rest rest1)]
                          [{} rest1])
        base-meta (merge (or (meta fn-name) {}) attr-map)
        merged-meta (cond-> (assoc base-meta :datom/tx-fn true)
                      (not (contains? base-meta :caps)) (assoc :caps #{}))
        clean-name (symbol (name fn-name))]
    (if (some? doc)
      `(defn ~clean-name ~doc ~merged-meta ~@tail)
      `(defn ~clean-name ~merged-meta ~@tail))))

(defn- ensure-callable-tx-fn
  [name v]
  (if (fn? v)
    v
    (throw (ex-info "transaction function is not callable"
                    {:name name :value v}))))

(defn- tx-fn-var-meta [sym]
  (when (and (symbol? sym) (some? (namespace sym)))
    (let [m (ec.env/var-meta (namespace sym) (name sym))]
      (when (map? m) m))))

(defn- enforce-tx-fn-caps! [sym meta]
  (when (and (map? meta) (:datom/tx-fn meta) (not= :any (:caps meta)))
    (let [aud (audit-tx-fn sym)]
      (when-not (:ok aud)
        (throw (ex-info (str "transaction function violates capability contract: " sym)
                        {:kind :tx-fn-capability-violation
                         :name sym
                         :allowed (:allowed aud)
                         :disallowed (:disallowed aud)
                         :witnesses (:witnesses aud)}))))))

(defn- check-written-attrs! [sym allowed-writes produced]
  (let [allowed (if (set? allowed-writes) allowed-writes (set allowed-writes))]
    (doseq [op produced]
      (cond
        (map? op)
        (doseq [k (keys op)]
          (when (and (not= k :db/id) (not (contains? allowed k)))
            (throw (ex-info (str "transaction function wrote disallowed attribute: " k)
                            {:kind :tx-fn-contract-violation
                             :reason :disallowed-write
                             :name sym
                             :attr k
                             :allowed allowed}))))

        (and (vector? op) (>= (count op) 3)
             (contains? #{:db/add :db/retract :db/cas} (get op 0)))
        (let [a (get op 2)]
          (when-not (contains? allowed a)
            (throw (ex-info (str "transaction function wrote disallowed attribute: " a)
                            {:kind :tx-fn-contract-violation
                             :reason :disallowed-write
                             :name sym
                             :attr a
                             :allowed allowed}))))

        :else nil))))

(defn- invoke-checked-tx-fn [target f meta db args provenance?]
  (when (and (symbol? target) (some? (namespace target)) (map? meta) (:datom/tx-fn meta))
    (enforce-tx-fn-caps! target meta)
    (when-let [pre (:pre meta)]
      (when (and (fn? pre) (not (apply pre db args)))
        (throw (ex-info (str "transaction function precondition failed: " target)
                        {:kind :tx-fn-contract-violation
                         :reason :precondition-failed
                         :name target})))))
  (let [produced (apply f db args)]
    (when-not (or (nil? produced) (sequential? produced))
      (throw (ex-info "Transaction function must return transaction data"
                      {:kind :invalid-tx-function-result})))
    (when (and (map? meta) (:datom/tx-fn meta))
      (when-let [post (:post meta)]
        (when (and (fn? post) (not (post produced)))
          (throw (ex-info (str "transaction function postcondition failed: " target)
                          {:kind :tx-fn-contract-violation
                           :reason :postcondition-failed
                           :name target}))))
      (when-let [writes (:writes meta)]
        (check-written-attrs! target writes (or produced []))))
    (if (and (symbol? target)
             (some? (namespace target))
             (or provenance? (and (map? meta) (:provenance? meta))))
      (let [prf (tx-fn-proof target)
            tx-stamp (cond-> {:db/id TX-SELF
                              :db.tx/fn (str target)
                              :db.tx/fnDigest (tx-fn-digest target)}
                       (and (:fresh? prf) (contains? #{:verified :audited-pure} (:status prf)))
                       (assoc :db.tx/proofStatus (:status prf)
                              :db.tx/proofDigest (:proof-digest prf)))]
        (conj (vec (or produced [])) tx-stamp))
      produced)))

(defn- lookup-registered-or-local
  [name local-tx-fns]
  (if (declaration/managed?)
    (registered-fn name)
    (if (and (map? local-tx-fns) (contains? local-tx-fns name))
      (get local-tx-fns name)
      (registered-fn name))))

(defn- tx-fn-call
  "Extract `[target args resolved]` when `form` invokes a transaction function,
   or nil. `resolved` carries the already-looked-up registry/local entry for
   direct keyword calls so callers never perform a second lookup.

   Recognizes:
     [:db/fn f & args]   explicit form (inline fn, registered name, or qualified symbol)
     ['ns/f & args]      direct symbol call (public qualified var or registered symbol)
     [:app/f & args]     direct registered/local keyword call (never shadows :db/* ops)"
  ([form] (tx-fn-call form nil))
  ([form local-tx-fns]
   (when (and (vector? form) (pos? (count form)))
     (let [head (get form 0)]
       (cond
         (= head :db/fn)
           (do (when (< (count form) 2)
                 (throw (ex-info "Missing transaction function" {:kind :invalid-tx-function-result})))
               [(get form 1) (into [] (rest (rest form))) nil])

         (symbol? head)
           [head (into [] (rest form)) nil]

         (and (keyword? head)
              (not= "db" (namespace head)))
           (let [reg (lookup-registered-or-local head local-tx-fns)]
             (when (some? reg)
               [head (into [] (rest form)) reg]))

         :else nil)))))

(defn- resolve-symbol-tx-fn
  "Resolve a namespace-qualified symbol (`'ns/fn`, `` `alias/fn ``, `` `fn ``)
   directly to its bound public function so `deftx` and ordinary `defn`s work
   as transaction functions without `register-tx-fn!` boilerplate.

   Rejects macros (`:macro true`) and private vars (`:private true`).
   Disabled in managed reload mode (`declaration/managed?`) and closed-policy
   stores (`closed?`), where only explicitly registered / declared bindings
   may execute."
  [sym closed?]
  (when (and (not closed?)
             (not (declaration/managed?))
             (symbol? sym)
             (some? (namespace sym)))
    (let [ns-s (namespace sym)
          var-s (name sym)
          res (ec.ns/peek ns-s var-s)]
      (when (and (tuple? res) (= :ok (elem res 0)))
        (let [v (elem res 1)
              meta (ec.env/var-meta ns-s var-s)]
          (cond
            (and (map? meta) (:macro meta))
              (throw (ex-info "transaction function is not callable"
                              {:name sym :reason :macro}))

            (and (map? meta) (:private meta))
              (throw (ex-info "transaction function is private"
                              {:name sym :reason :private}))

            :else
              (ensure-callable-tx-fn sym v)))))))

(defn- resolve-tx-fn
  "The callable for a transaction function invocation: `f` itself when it is
   already a function, otherwise its local `:tx-fns` / registry entry, otherwise
   — for a public namespace-qualified symbol outside managed/closed mode — the
   function bound to that var. Raises naming the missing, private, or
   non-callable fn rather than failing obscurely deep in `apply`."
  ([f closed?] (resolve-tx-fn f closed? nil))
  ([f closed? local-tx-fns]
   (if (fn? f)
     f
     (let [local-hit? (and (not (declaration/managed?))
                           (map? local-tx-fns)
                           (contains? local-tx-fns f))
           reg (if local-hit?
                 (get local-tx-fns f)
                 (registered-fn f))]
       (if (or local-hit? (some? reg))
         (ensure-callable-tx-fn f reg)
         (or (resolve-symbol-tx-fn f closed?)
             (throw (ex-info "unknown transaction function"
                             {:kind :unknown-tx-fn :name f}))))))))

(defn- scalar-first-order-bytes [v]
  (cond
    (or (nil? v) (boolean? v) (number? v)) 8
    (string? v) (+ 8 (ec.str/byte-size v))
    (keyword? v) (+ 8 (ec.str/byte-size (str v)))
    (symbol? v) (+ 8 (ec.str/byte-size (str v)))
    (bytes? v) (+ 8 (ec.data.bytes/size v))
    :else nil))

(defn- check-first-order-tree! [root max-nodes max-depth max-bytes]
  (loop [stack (list [root 0]) nodes 0 bytes 0]
    (if (empty? stack)
      :validated
      (let [[v depth] (first stack)
            rest-stack (rest stack)
            n1 (+ nodes 1)]
        (when (> depth max-depth)
          (throw (ex-info "Closed transaction nesting depth limit"
                          {:kind :native-command-transaction-capacity :limit :max-depth})))
        (when (> n1 max-nodes)
          (throw (ex-info "Closed transaction node limit"
                          {:kind :native-command-transaction-capacity :limit :max-nodes})))
        (if-let [sb (scalar-first-order-bytes v)]
          (let [b1 (+ bytes sb)]
            (when (> b1 max-bytes)
              (throw (ex-info "Closed transaction byte limit"
                              {:kind :native-command-transaction-capacity :limit :max-bytes})))
            (recur rest-stack n1 b1))
          (cond
            (or (vector? v) (list? v) (set? v))
            (let [d1 (+ depth 1)
                  next-stack (reduce (fn [st item] (cons [item d1] st)) rest-stack v)]
              (recur next-stack n1 (+ bytes 16)))

            (map? v)
            (let [d1 (+ depth 1)
                  next-stack (reduce (fn [st entry]
                                       (cons [(key entry) d1]
                                             (cons [(val entry) d1] st)))
                                     rest-stack
                                     (seq v))]
              (recur next-stack n1 (+ bytes 24)))

            (tuple? v)
            (let [d1 (+ depth 1)
                  next-stack (reduce (fn [st item] (cons [item d1] st)) rest-stack (into [] v))]
              (recur next-stack n1 (+ bytes 16)))

            :else
            (throw (ex-info "Closed policy requires first-order transaction data"
                            {:kind :native-command-first-order-required :value (type v)}))))))))

(defn assert-eager-closed-input!
  "Pure-Enchant denial-only finite input check for a closed-policy Store.
   Functions remain permitted only in explicit `:db/fn` target position; no
   lazy/custom collection is realized, and no higher-order value or host handle
   may smuggle authority through transaction data."
  [forms]
  (let [items (cond
                (nil? forms) []
                (vector? forms) forms
                (list? forms) (vec forms)
                :else (throw (ex-info "Closed policy requires eager transaction data"
                                      {:kind :native-command-eager-transaction-required})))
        _ (when (> (count items) 1000000)
            (throw (ex-info "Closed transaction input limit"
                            {:kind :native-command-transaction-capacity})))
        sanitized (mapv (fn [form]
                          (if (and (vector? form) (pos? (count form)) (= :db/fn (get form 0)))
                            (do
                              (when (< (count form) 2)
                                (throw (ex-info "Missing transaction function"
                                                {:kind :invalid-tx-function-result})))
                              (into [:db/fn nil] (rest (rest form))))
                            form))
                        items)]
    (check-first-order-tree! sanitized 131072 32 16777216)))

(defn- expand-one-tx-fn [target args resolved db closed? local-tx-fns provenance?]
  (let [run-once (fn [override-fn]
                   (let [f (cond
                             (some? override-fn) (ensure-callable-tx-fn target override-fn)
                             (some? resolved) (ensure-callable-tx-fn target resolved)
                             :else (resolve-tx-fn target closed? local-tx-fns))
                         meta (when (and (nil? override-fn)
                                         (nil? resolved)
                                         (not (and (map? local-tx-fns) (contains? local-tx-fns target)))
                                         (nil? (registered-fn target)))
                                (tx-fn-var-meta target))
                         produced (invoke-checked-tx-fn target f meta db args provenance?)]
                     (when closed? (assert-eager-closed-input! produced))
                     produced))
        restarts? (and (not closed?)
                       (not (declaration/managed?))
                       (boolean (seq (conditions/current-handlers))))]
    (if-not restarts?
      (run-once nil)
      (try
        (run-once nil)
        (catch e
          (let [d (ex-data e)
                k (:kind d)]
            (cond
              (= k :unknown-tx-fn)
              (conditions/with-restarts
                {:use-fn  (fn [replacement-fn] (run-once replacement-fn))
                 :use-ops (fn [ops] ops)
                 :skip    (fn [] [])
                 :retry   (fn [] (run-once nil))}
                (fn []
                  (conditions/signal-condition
                    {:type :datom/unknown-tx-fn
                     :name target
                     :args args
                     :db db
                     :error e})))

              (or (= k :tx-fn-capability-violation) (= k :tx-fn-contract-violation))
              (conditions/with-restarts
                {:use-ops (fn [ops] ops)
                 :skip    (fn [] [])
                 :abort   (fn [] (throw e))}
                (fn []
                  (conditions/signal-condition
                    (assoc d
                           :type (if (= k :tx-fn-capability-violation)
                                   :datom/tx-fn-capability-violation
                                   :datom/tx-fn-contract-violation)
                           :args args
                           :db db
                           :error e))))

              :else (throw e))))))))

(defn expand-tx-fns
 "Expand against one before-snapshot, with bounded nested function composition.
  Ordinary nonfunction input forms retain their existing size semantics. Each
  transaction may invoke 4096 functions, nest 64 levels and produce 1000000
  forms; exhaustion refuses before any of its sibling datoms can commit. These
  are composition bounds, not a timeout or proof about arbitrary callback bodies.

  Optional third argument may be a boolean `closed?` or an options map
  `{:closed? bool :tx-fns {name fn} :provenance? bool}` for explicit, non-global
  tx-fn capabilities and optional `:db.tx/fn` / `:db.tx/fnDigest` provenance."
 ([db tx-data] (expand-tx-fns db tx-data false nil false))
 ([db tx-data closed-or-opts]
  (if (map? closed-or-opts)
    (expand-tx-fns db tx-data
                   (boolean (:closed? closed-or-opts))
                   (:tx-fns closed-or-opts)
                   (boolean (:provenance? closed-or-opts)))
    (expand-tx-fns db tx-data closed-or-opts nil false)))
 ([db tx-data closed? local-tx-fns]
  (expand-tx-fns db tx-data closed? local-tx-fns false))
 ([db tx-data closed? local-tx-fns provenance?]
  (when closed? (assert-eager-closed-input! tx-data))
  (loop [todo (list [tx-data 0 false]) result [] calls-left 4096 produced-left 1000000]
   (if (empty? todo) result
    (let [[forms depth produced?] (first todo) forms (seq forms)]
     (if (nil? forms) (recur (rest todo) result calls-left produced-left)
      (let [form (first forms)
            remaining (cons [(rest forms) depth produced?] (rest todo))
            next-produced (if produced? (dec produced-left) produced-left)]
       (when (neg? next-produced)
        (throw (ex-info "Transaction function expansion budget exhausted"
                        {:kind :tx-function-expansion-limit :limit :produced-forms})))
       (if-let [[target args resolved] (tx-fn-call form local-tx-fns)]
        (do
         (when (or (zero? calls-left) (>= depth 64))
          (throw (ex-info "Transaction function expansion budget exhausted"
                          {:kind :tx-function-expansion-limit
                           :limit (if (zero? calls-left) :calls :depth)})))
         (let [produced (expand-one-tx-fn target args resolved db closed? local-tx-fns provenance?)]
          (when-not (or (nil? produced) (sequential? produced))
           (throw (ex-info "Transaction function must return transaction data"
                           {:kind :invalid-tx-function-result})))
          (recur (cons [produced (inc depth) true] remaining) result (dec calls-left) next-produced)))
        (recur remaining (conj result form) calls-left next-produced)))))))))

(defn- entity-retraction-ops
  "`[:db/retractEntity e]` as the retractions it stands for.

   Every datom the entity currently holds, PLUS every reference TO it.
   The incoming refs are the half that is easy to forget and impossible
   to repair later: retracting a person but leaving `:person/friend`
   pointing at them leaves dangling references that every reader has to
   defend against, and `pull` would happily follow one into an entity
   with no datoms.

   Values are read from the CURRENT database, so retracting an entity
   twice is a no-op the second time rather than a pile of retractions of
   facts that already stopped being true."
  [store schema e pending]
  (let [own (mapv (fn [d] [:db/retract (datom.index/-e d) (datom.index/-a d) (datom.index/-v d)])
                  (filterv datom.index/assertion? (datom.index/scan store :eavt e)))
        incoming (mapv (fn [d] [:db/retract (datom.index/-e d) (datom.index/-a d) (datom.index/-v d)])
                       (filterv datom.index/assertion? (datom.index/scan store :vaet e)))
        ; References created EARLIER IN THIS TRANSACTION are not in the
        ; store yet, so scanning VAET alone missed them: a transaction
        ; that created a reference and then retracted its target left the
        ; reference dangling \u2014 pointing at an entity that, by the time
        ; the transaction committed, had never existed. The one case
        ; where a dangling ref is guaranteed rather than merely possible.
        same-tx (filterv some?
                         (mapv (fn [op]
                                 (if (and (= (get op 0) :db/add)
                                          (datom.schema/ref? schema (get op 2))
                                          (= (get op 3) e))
                                   [:db/retract (get op 1) (get op 2) (get op 3)]
                                   nil))
                               pending))]
    (into (into own incoming) same-tx)))

(defn- cas-ops
  "`[:db/cas e a old new]` as the assertion it authorizes, or a failure.

   Compare-and-swap is the primitive that makes a read-modify-write SAFE
   without holding a lock: the caller states the value they read, and the
   transaction refuses if the world moved underneath them. Without it,
   `(transact! conn [[:db/add e :count (inc current)]])` silently loses
   the other writer's increment.

   `old` of nil asserts the attribute is currently EMPTY, which is how
   you say `create this exactly once`. When both values are nil, it is
   an absence guard: compare atomically without asserting a nil value."
  [store schema e a old new]
  (let [held (current-values store e a [])
        matches? (if (nil? old) (empty? held)
                   (contains? (set (mapv datom.index/value-key held)) (datom.index/value-key old)))]
    (if matches?
      (if (and (nil? old) (nil? new))
        (do (when-not (datom.schema/known? schema a)
              (throw (ex-info "absence guard needs a declared attribute"
                              {:entity e :attr a :error :unknown-attribute})))
            [])
        [[:db/add e a new]])
      (throw (ex-info "compare-and-swap failed: the value changed"
                      {:entity e :attr a :expected old :actual held})))))

(defn- fence-ops
  "`[:db/fence resource owner epoch]` (or with explicit `now` ms) checks
   atomically inside the writer turn that the lease for `resource` is `:active`,
   held by `owner` at exact monotonic `epoch`, and strictly unexpired (`expires-at > now`).
   Throws fail-closed on any mismatch or expiry; emits transaction audit facts
   on `:db/current-tx` when `:lease/fenced-by` / `:lease/fenced-epoch` are in schema."
  [store schema op]
  (let [n (count op)
        resource (when (>= n 2) (get op 1))
        owner (when (>= n 3) (get op 2))
        epoch (when (>= n 4) (get op 3))
        now (if (>= n 5) (get op 4) (ec.core.time/system-time :millisecond))]
    (when-not (and (<= 4 n 5)
                   (string? resource) (pos? (count resource))
                   (string? owner) (pos? (count owner))
                   (int? epoch) (pos? epoch)
                   (int? now))
      (throw (ex-info "invalid :db/fence operation"
                      {:kind :invalid-fence :op op})))
    (when-not (datom.schema/known? schema :lease/resource)
      (throw (ex-info "lease schema is not installed on this connection"
                      {:kind :missing-lease-schema :resource resource})))
    (let [lease-eid (current-holder store :lease/resource resource)]
      (when (nil? lease-eid)
        (throw (ex-info "fenced write refused: lease does not exist"
                        {:kind :lease-missing :resource resource :owner owner :epoch epoch})))
      (let [cur-state (first (current-values store lease-eid :lease/state []))
            cur-owner (first (current-values store lease-eid :lease/owner []))
            cur-epoch (first (current-values store lease-eid :lease/epoch []))
            cur-exp (first (current-values store lease-eid :lease/expires-at []))]
        (cond
          (not= :active cur-state)
          (throw (ex-info "fenced write refused: lease is not active"
                          {:kind :lease-inactive :resource resource :state cur-state
                           :expected-epoch epoch :actual-epoch cur-epoch}))

          (or (not= owner cur-owner) (not= epoch cur-epoch))
          (throw (ex-info "fenced write refused: stale owner or monotonic epoch"
                          {:kind :lease-fenced :resource resource
                           :expected-owner owner :actual-owner cur-owner
                           :expected-epoch epoch :actual-epoch cur-epoch}))

          (not (and (int? cur-exp) (> cur-exp now)))
          (throw (ex-info "fenced write refused: lease expired"
                          {:kind :lease-expired :resource resource :owner owner
                           :epoch epoch :expires-at cur-exp :now now}))

          :else
          (cond-> []
            (datom.schema/known? schema :lease/fenced-by)
            (conj [:db/add TX-SELF :lease/fenced-by resource])
            (datom.schema/known? schema :lease/fenced-epoch)
            (conj [:db/add TX-SELF :lease/fenced-epoch epoch])))))))

(defn expand-store-ops
  "Expand operations that need to READ the database to know what they
   mean: `:db/retractEntity`, `:db/cas`, and `:db/fence`.

   Kept separate from `expand` because `expand` is a pure syntactic
   normalization over transaction data, while these are questions
   about current state. Running them here — after tempid resolution, so
   `e` is a real id — means they compose with everything else: a
   retracted entity's datoms go through the same validation, uniqueness
   and net-effect passes as any other retraction."
  [store schema ops]
  (reduce (fn [acc op]
            (let [kind (get op 0)]
              (cond
                (= kind :db/retractEntity)
                  ; `acc` is what this transaction has produced so far,
                  ; which is where a same-transaction reference lives.
                  (into acc (entity-retraction-ops store schema (get op 1) acc))

                (= kind :db/cas)
                  (into acc (cas-ops store schema (get op 1) (get op 2) (get op 3) (get op 4)))

                (= kind :db/fence)
                  (into acc (fence-ops store schema op))

                :else (conj acc op))))
          []
          ops))

;; ── tempid resolution ───────────────────────────────────────────────

(defn tempid?
  "Whether `e` is a tempid: a negative integer, scoped to one transaction."
  [e]
  (and (int? e) (< e 0)))

(defn current-holder
  "The entity that currently holds `[a v]`, or nil.

   Goes through `current-values` rather than a raw AVET scan, so a
   RETRACTED value is not treated as still held. The raw scan version
   silently upserted new data onto an entity whose identity had been
   retracted long ago.

   The final check is `=`, NOT hashed set membership. `(= 0 0.0)` is
   true in this language and the codec gives them one encoding, so the
   AVET scan finds the existing datom — but `(contains? #{0} 0.0)` is
   false, because a hash set asks a different question. The upsert
   therefore missed the holder it had just found and created a SECOND
   entity for one identity, which is precisely what a unique attribute
   exists to prevent.
 
   Only reachable through `:db.type/term`, where a value can be any BEAM
   term and two `=` values need not hash alike. `=` is the language's
   own answer, and it is the one a caller reasons with."
  [store a v]
  (let [hits (datom.index/scan store :avet a v)]
    (when (seq hits)
      ;; An old store can contain multiple owners. Inspect each candidate
      ;; once, even when it has a long assertion/retraction history.
      (datom.index/sole-owner a
        (filterv (fn [e] (some (fn [cur] (= cur v)) (current-values store e a [])))
                 (distinct (mapv datom.index/-e hits)))))))

(defn- identity-claims
  "The `[attr value]` pairs by which `tempid` claims an identity."
  [schema ops tempid]
  (filterv some?
           (mapv (fn [op]
                   (let [e (get op 1) a (get op 2) v (get op 3)]
                     (if (and (= e tempid)
                              (= (get op 0) :db/add)
                              (datom.schema/identity-attr? schema a))
                       [a v]
                       nil)))
                 ops)))

(defn- claims-index
  "Every tempid's identity claims, built in ONE pass over `ops`.

   `identity-claims` walks all of `ops` for ONE tempid, so calling it per
   tempid is O(ops x tempids) \u2014 and `resolve-tempids` called it inside a
   nested loop, making it worse still. A bulk transaction is exactly the
   case where that bites: 400 entities took over two minutes, and the
   cost is quadratic in the size of the transaction rather than in the
   database.

   This is a map from tempid to its `[attr value]` claims, so the callers
   below index instead of scanning."
  [schema ops]
  (reduce (fn [acc op]
            (let [e (get op 1) a (get op 2) v (get op 3)]
              (if (and (tempid? e)
                       (= (get op 0) :db/add)
                       (datom.schema/identity-attr? schema a))
                (assoc acc e (conj (or (get acc e) []) [a v]))
                acc)))
          {}
          ops))

(defn- upsert-target
  "The existing entity a tempid's `:db.unique/identity` values resolve to,
   or nil.

   This is what makes a transaction IDEMPOTENT: asserting a person's
   unique email twice updates one entity rather than creating a second.

   Raises when one tempid claims identities belonging to DIFFERENT
   existing entities — that transaction has no correct outcome, and
   silently picking the first would merge two people."
  [store claims]
  (let [targets (into [] (distinct (filterv some?
                                            (mapv (fn [claim]
                                                    (current-holder store (get claim 0) (get claim 1)))
                                                  claims))))]
    (cond
      (empty? targets) nil
      (= 1 (count targets)) (first targets)
      :else (throw (ex-info "one tempid claims identities held by different entities"
                            {:claims claims :entities targets})))))

(defn- claim-key [claim]
 [(get claim 0) (datom.index/value-key (get claim 1))])

;; ── realization ─────────────────────────────────────────────────────

(defn- assign-fresh [tempids mapping allocate]
  (let [fresh (filterv (fn [t] (= t (get mapping t))) tempids)]
    (if (empty? fresh)
      mapping
      (let [ids (zipmap fresh (allocate (count fresh)))]
        (reduce (fn [m t]
                  (let [target (get mapping t)]
                    (if (tempid? target) (assoc m t (get ids target)) m)))
                mapping tempids)))))

(defn resolve-tempids-batched
  "Map tempids to entity ids. Call allocate once with the exact number of
   fresh identities and consume the returned ids in encounter order.

   Returns `[resolved-ops tempid->id]`. The mapping is returned because
   the CALLER needs it: after transacting, `{-1 4711}` is how you learn
   which entity your tempid became — the `:tempids` a Datomic transaction
   report carries.

   Two tempids claiming the SAME identity resolve to the SAME id, even
   when neither exists yet. Without that, transacting

     [{:db/id -1 :person/email \"a@b.c\"}
      {:db/id -2 :person/email \"a@b.c\" :person/age 5}]

   created two entities sharing a value declared unique — a database that
   violates its own schema, with no error."
  [store schema ops allocate]
  (let [; Tempids come from the entity slot AND from the value slot of a
        ; ref attribute. A tempid appearing ONLY as a ref value is how you
        ; say `link to the entity this transaction is about to create`
        ; without giving it a map of its own. Collecting from the entity
        ; slot alone left such a tempid unmapped, so the resolver passed
        ; it through and the raw NEGATIVE id was persisted as the ref
        ; value: a transaction-scoped placeholder leaked into durable
        ; data, pointing at an entity that never existed.
        tempids (into [] (distinct
                           (filterv tempid?
                                    (into (mapv (fn [op] (get op 1)) ops)
                                          (mapv (fn [op]
                                                  (if (datom.schema/ref? schema (get op 2))
                                                    (get op 3)
                                                    nil))
                                                ops)))))]
    ; FAST PATH: no tempids to resolve (a bulk load of entities that already
    ; carry real :db/ids) — return the ops untouched. The full path below
    ; rebuilds EVERY op (a nested per-op loop) even when the mapping is empty,
    ; so short-circuiting here removes that whole allocation pass for the common
    ; already-resolved case.
    (if (empty? tempids)
      [(into [] ops) {}]
      (let [
        ; Every tempid's identity claims, in one pass rather than one
        ; pass PER TEMPID.
        claims-by-tempid (claims-index schema ops)
        ; First pass: existing entities an identity claim points at.
        existing (reduce (fn [acc t]
                           (let [target (upsert-target store (or (get claims-by-tempid t) []))]
                             (if (some? target) (assoc acc t target) acc)))
                         {}
                         tempids)
        ; Second pass: tempids with no existing target get a fresh id —
        ; but tempids sharing an identity claim share that id. Indexing
        ; claim -> tempid makes finding a twin a LOOKUP; scanning every
        ; other tempid (and recomputing its claims) was the third nested
        ; walk over the transaction.
        mapping (reduce (fn [acc t]
                          (if (contains? acc t)
                            acc
                            (let [claims (or (get claims-by-tempid t) [])
                                  twin (reduce (fn [found c]
                                                 (if (some? found)
                                                   found
                                                   (get (get acc :by-claim) (claim-key c))))
                                               nil
                                               claims)
                                  ; A negative representative denotes one pending allocation.
                                  id (or twin t)]
                              (assoc (reduce (fn [a c]
                                               (assoc a :by-claim
                                                      (assoc (or (get a :by-claim) {}) (claim-key c) id)))
                                             acc
                                             claims)
                                     t id))))
                        (assoc existing :by-claim
                               (reduce (fn [a t]
                                         (reduce (fn [b c] (assoc b (claim-key c) (get existing t)))
                                                 a
                                                 (or (get claims-by-tempid t) [])))
                                       {}
                                       (filterv (fn [t] (contains? existing t)) tempids)))
                        tempids)
        ; the claim index is scaffolding, not part of the answer
        mapping (assign-fresh tempids (dissoc mapping :by-claim) allocate)
        resolve (fn [x] (if (and (tempid? x) (contains? mapping x)) (get mapping x) x))]
    [(mapv (fn [op]
             ; Resolve the entity position AND the value position: a ref
             ; attribute's value may itself be a tempid, which is what
             ; lets one transaction build a graph of new entities.
             ;
             ; Rebuilds the op IN PLACE rather than to a fixed shape.
             ; Emitting exactly four elements silently truncated the
             ; five-element `[:db/cas e a old new]`, so the new value
             ; vanished and the op then failed validation complaining
             ; about a nil it had itself created \u2014 an error message
             ; pointing at the wrong thing entirely.
             (let [a (get op 2)
                   resolved-e (resolve (get op 1))
                   resolve-value (fn [x] (if (datom.schema/ref? schema a) (resolve x) x))]
               (into [(get op 0) resolved-e]
                     (mapv (fn [i] (resolve-value (get op i)))
                           (loop [i 2 acc []]
                             (if (>= i (count op)) acc (recur (+ i 1) (conj acc i))))))))
           ops)
       mapping]))))

(defn resolve-tempids
  "Compatibility entry point for callers supplying one entity id at a time."
  [store schema ops next-id-fn]
  (resolve-tempids-batched store schema ops
    (fn [n] (mapv (fn [_] (next-id-fn)) (range n)))))

(defn current-values
  "The values `[e a]` currently holds — values, not datoms.

   CURRENT means asserted and NOT retracted since, which is exactly what
   `datom.db` computes for reads. An earlier version filtered a raw index
   scan by `assertion?` alone, which answers a different question: it
   treats every historical assertion as if it still held. Two silent bugs
   followed — a superseded value could not be restored (re-asserting it
   looked like a no-op), and identity upsert matched values retracted
   long ago.

   `pending` is the transaction's own datoms so far. Realization must see
   them, or two assertions of one cardinality-one attribute in a SINGLE
   transaction both read the pre-transaction store and both assert,
   leaving the entity with two current values for an attribute declared
   to hold one."
  [store e a pending]
  (let [pend (if (map? pending)
               (or (get pending [e a]) [])
               (filterv (fn [d] (and (= (get d 0) e) (= (get d 1) a))) pending))]
    (datom.change.current/apply-pending (datom.change.current/values store e a) pend)))

(defn- realize-op
  "One operation as the datoms it implies, given the transaction's datoms
   so far.

   An assertion on a cardinality-ONE attribute first RETRACTS whatever
   that attribute currently holds. Without that retraction the entity
   ends up with two values for an attribute declared to have one, and
   every read has to guess which is current."
  [before schema tx op pending]
  (let [kind (get op 0)
        e (get op 1)
        a (get op 2)
        v (get op 3)
        held (datom.change.current/apply-pending (before e a) (get pending [e a] []))
        ; `(set held)` allocates; skip it when `held` is empty (the fresh-load
        ; case current-values fast-paths to `[]`), where holds-v? is trivially
        ; false. Only build the set when there is something to check.
        holds-v? (if (empty? held) false
                   (contains? (set (mapv datom.index/value-key held)) (datom.index/value-key v)))]
    (cond
      ; Retracting a value the entity does not hold is a NO-OP, as in
      ; Datomic. Recording it anyway wrote a datom for a fact that never
      ; existed, polluting history and the transaction report.
      (= kind :db/retract)
        (if holds-v? [(datom.index/datom e a v tx false)] [])

      (= kind :db/add)
        (cond
          ; A datom is a FACT: asserting one that already HOLDS is a
          ; no-op at every cardinality. `holds-v?` asks about the CURRENT
          ; value, not about history — re-asserting a value that was
          ; superseded must genuinely restore it.
          holds-v?
            []

          ; Cardinality-many accumulates: no supersession.
          (datom.schema/many? schema a)
            [(datom.index/datom e a v tx true)]

          ; Cardinality-one holds ONE value, so asserting a new one
          ; retracts what is currently there. Both datoms carry the same
          ; tx, which makes the change atomic and keeps the superseded
          ; value readable through `history`.
          :else
            (conj (mapv (fn [old] (datom.index/datom e a old tx false)) held)
                  (datom.index/datom e a v tx true)))

      :else (throw (ex-info (str "unknown operation: " kind) {:op op})))))

(defn- fact-key
  "The identity of the FACT a datom is about: `[e a v]`.

   Assertion and retraction of one fact share this key; `op` is what
   distinguishes them."
  [d]
  [(datom.index/-e d) (datom.index/-a d) (datom.index/value-key (datom.index/-v d))])

(defn- net-datoms
  "Reduce a transaction's datoms to its NET effect.

   A transaction is ATOMIC, so its intermediate states never existed to
   any observer. Recording them is not merely wasteful, it is false: it
   writes history describing moments that never happened, and it leaves
   contradictory datoms that a reader then has to adjudicate.

   Two operations on one fact within a transaction collapse to whichever
   came LAST, and that survivor is dropped when it agrees with the state
   before the transaction. So:

     [[:db/add e :age 37] [:db/add e :age 38]]
       naively: assert 37, retract 36, retract 37, assert 38
       net:     retract 36, assert 38        (37 never existed)

     [[:db/retract e :n 7] [:db/add e :n 7]]
       naively: retract 7, assert 7
       net:     nothing                      (nothing changed)

   ONE PASS, indexed. The first version walked the datoms three times
   with `map-indexed` over lazy seqs and consulted the store per fact;
   at 400 entities that was 1.6 seconds \u2014 more than the rest of the
   transaction combined, and superlinear at ~4x per doubling. The work
   is the same; doing it once with a plain `reduce` over an indexed
   vector is what makes it linear."
  [before datoms]
  (let [n (count datoms)
        ; Pass 1: the LAST position each fact appears at, and the set of
        ; `[e a]` pairs whose pre-transaction state we will need.
        scan (loop [i 0 last-at {} eas {}]
               (if (>= i n)
                 [last-at eas]
                 (let [d (get datoms i)
                       e (datom.index/-e d)
                       a (datom.index/-a d)]
                   (recur (+ i 1)
                          (assoc last-at (fact-key d) i)
                          (assoc eas [e a] true)))))
        last-at (get scan 0)
        ; Pass 2: the pre-transaction values, ONE store scan per touched
        ; `[e a]` rather than one per datom.
        held (reduce (fn [acc k]
                       (assoc acc k (set (mapv datom.index/value-key
                                               (before (get k 0) (get k 1))))))
                     {}
                     (into [] (keys (get scan 1))))]
    ; Pass 3: keep a datom only if it is the last word on its fact AND
    ; it disagrees with the state before the transaction.
    (loop [i 0 out []]
      (if (>= i n)
        out
        (let [d (get datoms i)
              e (datom.index/-e d)
              a (datom.index/-a d)
              v (datom.index/-v d)]
          (recur (+ i 1)
                 (if (and (= i (get last-at (fact-key d)))
                          (not (= (datom.index/assertion? d)
                                  (contains? (get held [e a]) (datom.index/value-key v)))))
                   (conj out d)
                   out)))))))

(defn realize-with-reader
  "Every datom implied by `ops`, in order.

   Threads the datoms produced so far into each step, so an operation
   sees the transaction's own earlier effects, then reduces the result to
   the transaction's NET effect (see `net-datoms`)."
  [before schema tx ops]
  (let [result (reduce
                 (fn [acc op]
                   (let [produced (realize-op before schema tx op (get acc :index))]
                     ; `conj` each datom rather than `into`-ing the batch.
                     ; `into` COPIES the accumulator, so calling it once
                     ; per operation is quadratic in the transaction's
                     ; size — the same defect BUG-008 fixed inside core's
                     ; `into`, surviving here as a CALLER of it.
                     ;
                     ; Measured on a 400-entity transaction: realization
                     ; was 860ms of a 1.5s write, and this was almost all
                     ; of it.
                     {:datoms (reduce conj (get acc :datoms) produced)
                      ; Pending datoms indexed by [e a] as we go, so each
                      ; operation looks up only the facts it is about
                      ; rather than re-scanning everything produced so
                      ; far.
                      :index (reduce (fn [idx d]
                                       (let [k [(datom.index/-e d) (datom.index/-a d)]]
                                         (assoc idx k (conj (or (get idx k) []) d))))
                                     (get acc :index)
                                     produced)}))
                 {:datoms [] :index {}}
                 ops)]
    (net-datoms before (get result :datoms))))

(defn realize [store schema tx ops]
  (realize-with-reader (datom.change.current/transaction-reader store) schema tx ops))

(defn fresh-groups
  "Return [datoms grouped] for the writer. One assertion per [e a] proves
   uniqueness without hashing any values. Repeated pairs still require
   full Datom value identity and last-occurrence order."
  [tx ops]
  (let [datoms (mapv (fn [op]
                       (let [[kind e a v] op]
                         (cond
                           (not= kind :db/add)
                           (throw (ex-info "load-facts!: only assertions can be bulk-loaded; :db/retract, :db/retractEntity and :db/cas need the general pipeline"
                                           {:op op}))
                           (tempid? e)
                           (throw (ex-info "load-facts!: tempid in a bulk load — ids must be real and already allocated (transact! allocates them)"
                                           {:op op :tempid e}))
                           (not (or (int? e) (= e TX-SELF)))
                           (throw (ex-info "load-facts!: entity id must be an integer"
                                           {:op op :entity e}))
                           (datom.store.file/file? v)
                           (throw (ex-info "load-facts!: a file value needs its bytes staged, which only transact! does"
                                           {:op op}))
                           :else
                           (datom.index/datom (if (= e TX-SELF) tx e) a v tx true))))
                     ops)
        grouped (datom.change.current/by-pair datoms)]
    (if (= (count datoms) (count (first grouped)))
      [datoms grouped]
      (let [[_ kept] (reduce (fn [[seen out] d]
                               (let [k (fact-key d)]
                                 (if (contains? seen k) [seen out]
                                   [(conj seen k) (conj out d)])))
                             [#{} '()] (reverse datoms))]
        (if (= (count kept) (count datoms)) [datoms grouped]
          (let [unique (vec kept)]
            [unique (datom.change.current/by-pair unique)]))))))

(defn realize-fresh
  "The datoms of a BULK FACT LOAD — `ops` whose entities are NEW in this
   conn, realized without reading the store.

   `realize` above answers a question about the database: what does this
   `[e a]` already hold, and therefore what must be SUPERSEDED? Asking it
   once per operation — an EAVT scan each — is what makes loading an
   already-analyzed corpus cost milliseconds per fact. Under the warrant
   `datom/load-facts!` documents there is nothing to ask: an `[e a]` with no
   existing datom holds nothing, so every `:db/add` is exactly ONE assertion
   datom and no index is read.

   No SCHEMA, because the warrant removes the only reason realization
   consults one — cardinality-one supersession. Many and one realize
   identically when the entity is new.

   Duplicate `[e a v]` in one batch collapse to a single datom, at its LAST
   position — the same answer `net-datoms` gives the general pipeline, where
   two assertions of one fact ARE one fact. Dropping them matters for more
   than tidiness: the keys are equal, so the store would keep the second put
   while `:tx-datoms` disagreed about how many datoms the transaction
   recorded.

   The warrant's violations that are CHEAP to see RAISE rather than commit a
   wrong datom: a tempid, a non-integer entity id, an operation that is not
   an assertion, a staged file value (whose bytes only `stage-files!`
   uploads). The rest — an id that already holds datoms, a fact that is
   already true — is the caller's warrant and is not checked, because
   checking it IS the per-operation store scan this path exists to avoid."
  [tx ops]
  (first (fresh-groups tx ops)))

;; ── validation ──────────────────────────────────────────────────────

(defn check-identity-owners!
  "A resolved id can bypass tempid upsert. Check the net assertions against
   each other and against the prior holder, including same-turn releases."
  [store schema datoms]
  (let [claims (reduce
                 (fn [m [e a v _ added?]]
                   (if (and (datom.schema/identity-attr? schema a)
                            (not= a :db/ident) (nil? (datom.schema/tuple-attrs schema a)))
                     (let [k (claim-key [a v]) prior (get m k)
                           owner (:owner prior)]
                       (when (and added? owner (not= owner e))
                         (throw (ex-info "transaction rejected by schema"
                                  {:problems [{:error :unique-value-conflict-within-transaction
                                               :attr a :value v :claimed-by [owner e]}]})))
                       (assoc m k (if added?
                                    (assoc (or prior {}) :owner e :value v)
                                    (assoc (or prior {}) :released e))))
                     m))
                 {} datoms)]
    (doseq [[[a _] claim] claims]
      (when-let [owner (:owner claim)]
        (let [v (:value claim) held (current-holder store a v)]
          (when (and held (not= owner held) (not= held (:released claim)))
            (throw (ex-info "transaction rejected by schema"
                     {:problems [{:error :unique-value-conflict :attr a :value v :held-by held}]}))))))))

(defn- unique-claims
  "Index claimants once. Plain identities are checked against net datoms."
  [schema ops]
  (reduce (fn [m [op e a v]]
            (if (and (= op :db/add) (some? e)
                     (or (= :db.unique/value (datom.schema/unique schema a))
                         (= :db/ident a)
                         (and (datom.schema/identity-attr? schema a)
                              (some? (datom.schema/tuple-attrs schema a)))))
              (update-in m [a (datom.index/value-key v)] (fn [ids] (conj (or ids []) e)))
              m))
          {} ops))

(defn- uniqueness-violation [store claims [op e a v]]
  (when-let [by-value (and (= op :db/add) (get claims a))]
    (when-let [ids (get by-value (datom.index/value-key v))]
      (let [holder (current-holder store a v)]
        (cond
          (and (some? holder) (not= holder e))
          {:error :unique-value-conflict :attr a :value v :held-by holder}

          (some (fn [id] (not= id e)) ids)
          {:error :unique-value-conflict-within-transaction
           :attr a :value v :claimed-by (into [e] (distinct (filterv (fn [id] (not= id e)) ids)))})))))

(defn- entity-id-problem
  "An unusable entity id in `op`, or nil.

   An entity id is an INTEGER \u2014 that is what `:db.type/ref` values are,
   and it is what the codec encodes. Nothing checked the entity slot, so
   `{:db/id \u0022abc\u0022 ...}` and `{:db/id :named ...}` were accepted and became
   readable entities that no ref could ever point at: the database
   happily stored a graph node unreachable by its own reference type.

   Tempids (negative integers) are legal here; they are resolved to real
   ids before this runs. A lookup ref is not accepted in the entity slot
   yet, so it is named explicitly rather than falling into the generic
   message."
  [op]
  (let [e (get op 1)]
    (cond
      (int? e) nil
      ; `:db/current-tx` is resolved to the transaction's own id before
      ; the datoms are written, so it is a legal entity position here.
      (= e TX-SELF) nil
      (vector? e) {:error :lookup-ref-in-entity-position :entity e}
      :else {:error :invalid-entity-id :entity e})))

(defn derive-tuple-ops
  "The derived-value ops for every `:db.type/tuple` attribute a transaction
   touches. A tuple attribute's value is a VECTOR of its `:db/tupleAttrs`
   component values (Datomic's semantics: nil for a missing component), and it
   is DERIVED — the caller never asserts it directly. When a transaction changes
   any component of an entity, the tuple is recomputed from that entity's full
   post-op state (this tx's ops win over what the store holds) and asserted, so
   composite `:db.unique/identity` is enforced on the tuple like any other
   unique value.

   Returns extra `[:db/add e tuple-attr [v …]]` ops to APPEND to `ops` before
   validation and realization. Empty when the schema declares no tuple
   attributes or the transaction touches none of their components."
  [store schema ops]
  (let [comp->tuples (datom.schema/tuple-attrs-index schema)]
    (if (empty? comp->tuples)
      []
      (let [affected
            (reduce (fn [m op]
                      (let [kind (get op 0) e (get op 1) a (get op 2)
                            tuples (or (get comp->tuples a)
                                       (when (seq (datom.schema/tuple-attrs schema a)) [a]))]
                        (if (and tuples (contains? #{:db/add :db/retract} kind))
                          (assoc m e (into (or (get m e) #{}) tuples)) m))) {} ops)
            ;; One current-state read per distinct component, never raw historical
            ;; assertions. The pure overlay follows the transaction's op order.
            before
            (reduce (fn [m kv]
                      (let [e (key kv)
                            components (distinct (mapcat (fn [a] (datom.schema/tuple-attrs schema a))
                                                         (val kv)))]
                        (reduce (fn [m a] (assoc m [e a] (first (current-values store e a []))))
                                m components))) {} affected)
            after
            (reduce (fn [m op]
                      (let [ea [(get op 1) (get op 2)] kind (get op 0) value (get op 3)]
                        (if (contains? m ea)
                          (cond
                            (= kind :db/add) (assoc m ea value)
                            (and (= kind :db/retract) (= value (get m ea))) (assoc m ea nil)
                            :else m) m))) before ops)]
        (reduce
          (fn [acc kv]
            (let [e (key kv)]
              (reduce
                (fn [acc tuple-attr]
                  (let [components (datom.schema/tuple-attrs schema tuple-attr)
                        value (mapv (fn [a] (get after [e a])) components)]
                    ;; No components means no composite fact. In particular,
                    ;; retractEntity cannot create an all-nil unique identity.
                    (if (every? nil? value)
                      (into acc (mapv (fn [held] [:db/retract e tuple-attr held])
                                      (current-values store e tuple-attr [])))
                      (conj acc [:db/add e tuple-attr value]))))
                acc (val kv)))) [] affected)))))

(defn validate
  "Every schema violation in `ops`, as data.

   Collected rather than thrown one at a time so a caller learns about
   all four bad fields at once instead of fixing them one round trip
   apiece.

   Takes the store because uniqueness is not a property of a value in
   isolation — it is a question about the rest of the database."
  [store schema ops]
  (let [claims (unique-claims schema ops)]
    (reduce
      (fn [problems op]
        (let [vp (datom.schema/validate-value schema (get op 2) (get op 3))
              ip (entity-id-problem op)
              up (uniqueness-violation store claims op)]
          (cond-> problems
            (some? vp) (conj vp)
            (some? ip) (conj ip)
            (some? up) (conj up))))
      [] ops)))
