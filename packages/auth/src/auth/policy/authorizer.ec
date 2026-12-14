; auth/policy/authorizer.bl — the one authorization function.
;
; ── What this is ──────────────────────────────────────────────────────
;
; Everything below this file produced VALUES: a verified signature chain,
; decoded blocks, an origin-tagged fact set, a datalog evaluator. This
; file is where they compose into the single question the whole package
; exists to answer:
;
;     (authorize root-pub token authorizer) → {:verdict :allow|:deny :why …}
;
; It is a PURE function: same token, same authorizer, same root key ⇒ same
; decision, forever, with no I/O. That referential transparency is the
; beam-lisp inversion of Ash's stateful pipeline — a decision you can
; reproduce, diff, and test against a literal fact set.
;
; ── The Biscuit decision procedure (from the spec) ───────────────────
;
;   1. verify the signature chain from the root public key. A bad chain is
;      a hard reject before any logic runs.
;   2. load facts/rules from every block, each tagged with its ORIGIN
;      block id, plus the authorizer's own facts/rules (origin AUTHORIZER).
;   3. run rules to a fixpoint (saturation), respecting block scope.
;   4. run every CHECK — the token's (per block) and the authorizer's. A
;      check fails if its query produces no binding. If ANY check fails,
;      the token is unauthorized.
;   5. run the authorizer's POLICIES in order. The first that matches
;      decides: an allow policy authorizes (given all checks passed), a
;      deny policy rejects. If none matches, reject.
;
; ── Transparent token preparation cache ─────────────────────────────
;
; Steps 1 and 2 (Ed25519 signature verification + protobuf block decoding +
; predicate-indexed fact table) are a pure function of `[root-pub token]`.
; Authorizing the same session token across 50 resources in one screen
; render used to re-verify Ed25519 and re-decode protobuf 50 times.
;
; `prepare` caches ONLY cryptographically valid verified+decoded token
; structures in a bounded ETS table (invalid tokens are never cached).
; Revocation, authorizer facts (including current time / TTL checks),
; rules, checks, and policies ALWAYS run fresh on every `authorize` call.

(ns auth.policy.authorizer
  (:require [auth.biscuit.crypto :as crypto]
            [auth.biscuit.datalog :as dl]
            [auth.biscuit.codec :as codec]
            [auth.engine.origin :as o]
            [auth.engine.expr :as ex]
            [auth.policy.revocation :as revocation]))

;; ── bounded verified-token cache ────────────────────────────────────

(def ^:private CACHE-TABLE :auth_verified_tokens)
(def ^:private CACHE-MAX 512)

(defn- t2 [a b] (ec.core.collections.tuple/from-list (to-list [a b])))

(defn- cache-table []
  (when (= :undefined (ets/info CACHE-TABLE))
    (try
      (ets/new CACHE-TABLE (to-list [:set :public :named_table
                                     (t2 :read_concurrency true)
                                     (t2 :write_concurrency true)]))
      (catch _ :ok)))
  CACHE-TABLE)

(defn clear-cache!
  "Drop all cached prepared tokens. Intended for tests and benchmarks."
  []
  (when (not= :undefined (ets/info CACHE-TABLE))
    (ets/delete_all_objects CACHE-TABLE))
  :ok)

;; ── the expression hook ─────────────────────────────────────────────
;;
;; The origin engine takes an `expr-eval` callback `(rule binding) → bool`
;; so it stays independent of the expression VM. Here we close that gap:
;; a rule's `:exprs` (raw op bytes) are run against a binding through the
;; stack machine, resolving terms via the rule's own block symbols.

(defn- var->val [bindings n] (get bindings (o/var->sym n)))

(defn- term-decoder
  "The term decoder the expression VM needs: raw term bytes → value,
   resolved through `symbols`. Bytes are parsed here so the VM never
   touches protobuf."
  [term-bytes symbols]
  (dl/decode-term (codec/parse-message term-bytes) symbols))

(defn- expr-eval
  "Whether every expression on `rule` holds under `binding`.

   A rule with no expressions trivially holds — the common case for a
   plain predicate check. Expressions resolve their variables through the
   binding the rule body produced, using the rule's block symbols."
  [rule binding]
  (let [exprs (:exprs rule)]
    (if (empty? exprs)
      true
      (ex/all-hold? exprs
                    (:symbols rule)
                    binding
                    term-decoder
                    var->val))))

;; ── fact assembly ───────────────────────────────────────────────────

(defn- block-facts
  "The facts a decoded block asserts, tagged with `origin`."
  [block origin]
  (mapv (fn [p] (o/fact (dl/predicate->tuple p) origin)) (:facts block)))

(defn- block-rules
  "The rules a decoded block carries, each paired with its `origin` block
   id (its scope). The rule keeps its `:symbols` so its expressions can
   resolve later."
  [block origin]
  (mapv (fn [r] {:rule r :block origin}) (:rules block)))

(defn- decode-token
  "Decode every block of a verified `token` into pre-indexed facts, rules,
   checks, and raw authority-block tuples."
  [token]
  (let [auth-block (dl/decode-block (:data (:authority token)))
        extra (mapv (fn [b] (dl/decode-block (:data b))) (:blocks token))
        ;; authority is block 0; extra blocks are 1..N
        indexed (map-indexed (fn [i b] [(+ i 1) b]) extra)
        all-blocks (cons [o/AUTHORITY auth-block] indexed)
        auth-tuples (mapv dl/predicate->tuple (:facts auth-block))
        facts (into [] (mapcat (fn [pair] (block-facts (second pair) (first pair)))
                               all-blocks))
        rules (into [] (mapcat (fn [pair] (block-rules (second pair) (first pair)))
                               all-blocks))
        checks (into [] (mapcat
                          (fn [pair]
                            (mapv (fn [c] {:check c :block (first pair)})
                                  (:checks (second pair))))
                          all-blocks))]
    {:token token
     :authority-tuples auth-tuples
     :facts facts
     :indexed (o/index-facts facts)
     :rules rules
     :checks checks}))

(defn- cache-key
  "The cache identity of `token` under `root-pub`: the root key and every
   block signature, as bytes. Signatures bind block contents, so two tokens
   share a key only if they carry the same signed blocks; a token that
   reuses a cached chain over altered blocks gets the cached, verified
   facts, never its own. Keying by the decoded token instead made lookups
   depend on how the runtime orders large maps, which once conflated every
   token of one shape. nil when the token has no readable chain."
  [root-pub token]
  (try
    (let [sigs (codec/revocation-ids token)]
      (when (and (seq sigs) (every? some? sigs)) [root-pub sigs]))
    (catch _ nil)))

(defn prepare
  "Verify `token` under `root-pub` and return a reusable prepared token
   carrying its pre-decoded, predicate-indexed facts, rules, and checks —
   or nil if the signature chain is invalid.

   Cached transparently in a bounded ETS table keyed by the root key and the
   token's signature chain (its revocation ids). Forged or malformed tokens
   are never cached. Pair with `authorize-prepared` for zero-overhead
   repeated authorization, or just call `authorize` (which automatically
   uses this cache)."
  [root-pub token]
  (when (and (some? root-pub) (some? token))
    (let [tbl (cache-table)
          k (cache-key root-pub token)
          hit (if (some? k) (ets/lookup tbl k) '())]
      (if (not (empty? hit))
        (ec.core.collections.tuple/element-at-1 2 (first (to-list hit)))
        (when (crypto/verify root-pub token)
          (let [prepared (decode-token token)]
            (when (some? k)
              (when (>= (ets/info tbl :size) CACHE-MAX)
                (ets/delete_all_objects tbl))
              (ets/insert tbl (t2 k prepared)))
            prepared))))))

;; ── saturation over all rules ───────────────────────────────────────

(defn- block-of
  "The block id a rule belongs to, looked up in the `rules` pairing.

   Identity comparison on the rule map recovers its scope; a rule appears
   once, so the first match is it."
  [rule rules]
  (:block (first (filterv (fn [p] (= (:rule p) rule)) rules))))

(defn- saturate-all
  "Close `facts` under every rule, respecting each rule's block scope.

   Wraps the origin engine's `saturate`, supplying the block-of-rule and
   expression-eval callbacks. Short-circuits immediately when `rules` is
   empty."
  [facts rules]
  (if (empty? rules)
    facts
    (let [rule-list (mapv :rule rules)
          rule-block (fn [r] (block-of r rules))]
      (o/saturate facts rule-list rule-block expr-eval))))

;; ── checks ──────────────────────────────────────────────────────────

(defn- check-passes?
  "Whether one check passes over the saturated `facts`.

   A check is a set of queries with a Kind. Kind One (0): the check passes
   if ANY query matches. Kind All (1): every query must match. Kind Reject
   (2): the check passes if NO query matches (an inverted check). Each
   query runs in the check's block scope."
  [facts checkpair]
  (let [check (:check checkpair)
        block (:block checkpair)
        kind (:kind check)
        queries (:queries check)
        n (count queries)]
    (cond
      ;; Reject: fails as soon as ANY query matches
      (= kind 2)
        (loop [i 0]
          (if (>= i n)
            true
            (if (o/query-matches? facts (nth queries i) block expr-eval)
              false
              (recur (+ i 1)))))
      ;; All: fails as soon as ANY query misses
      (= kind 1)
        (loop [i 0]
          (if (>= i n)
            true
            (if (o/query-matches? facts (nth queries i) block expr-eval)
              (recur (+ i 1))
              false)))
      ;; One (default): passes as soon as ANY query matches
      :else
        (loop [i 0]
          (if (>= i n)
            false
            (if (o/query-matches? facts (nth queries i) block expr-eval)
              true
              (recur (+ i 1))))))))

(defn- failing-check
  "The first check that does NOT pass, or nil if all pass.

   Returned rather than a bare boolean so `:why` can name the exact check
   that sank the authorization — the audit trail the spec's error type
   also carries (block id + check id)."
  [facts checks]
  (let [n (count checks)]
    (loop [i 0]
      (if (>= i n)
        nil
        (if (check-passes? facts (nth checks i))
          (recur (+ i 1))
          {:index i :check (nth checks i)})))))

;; ── policies ────────────────────────────────────────────────────────

(defn- policy-decision
  "Evaluate `policies` in order over `facts`, returning the first match as
   `{:kind :allow|:deny :index i}`, or nil if none match.

   A policy is `{:kind :allow|:deny :query <rule>}`. The authorizer's
   policies run in the authorizer's own scope. First match wins — the
   spec's ordered evaluation — so a deny placed before an allow takes
   precedence, which is how deny-overrides is expressed."
  [facts policies]
  (let [n (count policies)]
    (loop [i 0]
      (if (>= i n)
        nil
        (let [p (nth policies i)]
          (if (o/query-matches? facts (:query p) o/AUTHORIZER expr-eval)
            {:kind (:kind p) :index i}
            (recur (+ i 1))))))))

;; ── the entry points ────────────────────────────────────────────────

(defn authorize-prepared
  "Authorize a `prepared` token (from `prepare`) against `authorizer`.

   Revocation, authorizer facts (including current time / TTL checks),
   rules, checks, and policies ALWAYS run fresh on every call."
  [prepared authorizer]
  (cond
    (nil? prepared)
      {:verdict :deny :reason :invalid-signature}
    ;; optional revocation: nil oracle => pure offline (no check). A
    ;; revoked block turns an otherwise-valid token into a denial, BEFORE
    ;; any logic runs — a revoked capability grants nothing.
    (revocation/revoked? (:revocation authorizer) (:token prepared))
      {:verdict :deny :reason :revoked}
    :else
    (let [az-facts (mapv (fn [t] (o/fact t o/AUTHORIZER)) (:facts authorizer))
          az-rules (mapv (fn [r] {:rule r :block o/AUTHORIZER}) (:rules authorizer))
          az-checks (mapv (fn [c] {:check c :block o/AUTHORIZER}) (:checks authorizer))
          indexed-facts (o/add-facts (:indexed prepared) az-facts)
          rules (if (empty? az-rules)
                  (:rules prepared)
                  (into (:rules prepared) az-rules))
          facts (saturate-all indexed-facts rules)
          checks (if (empty? az-checks)
                   (:checks prepared)
                   (into (:checks prepared) az-checks))
          bad-check (failing-check facts checks)]
      (if (some? bad-check)
        {:verdict :deny :reason :failed-check :check-index (:index bad-check)}
        (let [decision (policy-decision facts (:policies authorizer))]
          (cond
            (nil? decision) {:verdict :deny :reason :no-matching-policy}
            (= (:kind decision) :deny) {:verdict :deny :reason :deny-policy
                                        :policy (:index decision)}
            :else {:verdict :allow :policy (:index decision)}))))))

(defn authorize
  "Authorize `token` against `authorizer`, verifying under `root-pub`.

   `authorizer` is `{:facts [tuple…] :rules [rule…] :checks [check…]
   :policies [{:kind :query}…]}` — the context the verifier supplies
   (what resource, what operation, what time, plus the allow/deny rules).

   Returns:
     {:verdict :allow  :policy i :why …}     when a check-clean allow fires
     {:verdict :deny   :reason …}            otherwise, with the cause

   The order is the spec's: signature first (a forged token never reaches
   the logic), then revocation, then checks (all must pass), then policies
   (first match decides). `:why` distinguishes the causes so a denial is
   explainable, never a bare false."
  [root-pub token authorizer]
  (let [prepared (prepare root-pub token)]
    (if (nil? prepared)
      {:verdict :deny :reason :invalid-signature}
      (authorize-prepared prepared authorizer))))
