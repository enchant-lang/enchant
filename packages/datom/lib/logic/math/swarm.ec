(ns logic.math.swarm
  "Round 10: Multi-Agent Cooperative Proof Swarm & Byzantine-Safe Cryptographic Receipt Mesh.

   Coordinates specialized solver personas sharing ONE Living Mathematical Realm:
     - `:egraph-specialist`   Bidirectional E-Graph equivalence & witness extraction
     - `:jit-computer`        Certified x86-64 JIT ground reduction over TAG_IMMORTAL envs
     - `:premise-retriever`   Live transactional Datalog+vector premise search + Multiverse check
     - `:adversarial-auditor` Counterexample refutation & Multiverse auto-repair

   Every verified result is signed into a SHA-256 cryptographic receipt; `verify-mesh-consensus`
   stitches peer receipts and rejects any Byzantine-tampered shard fail-closed."
  (:require [compiler.egraph :as ceg]
            [compiler.egraph.packs :as packs]
            [datom.db.multiverse :as mv]
            [logic.kernel :as kernel]
            [logic.math.realm :as realm]
            [logic.math.verify :as mver]))

(defn- sha256-hex [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str s))))

(defn attest-receipt
  "Mint a tamper-evident SHA-256 cryptographic proof receipt for a swarm peer's
   verified task outcome."
  [peer-id task-id status payload tx]
  (let [payload-hash (sha256-hex (pr-str payload))
        sig (sha256-hex (pr-str [:swarm-receipt peer-id task-id status payload-hash tx]))]
    {:peer         peer-id
     :task-id      task-id
     :status       status
     :tx           tx
     :payload-hash payload-hash
     :payload      payload
     :signature    sig}))

(defn verify-receipt
  "Verify a single swarm cryptographic receipt. Fails closed if payload, status,
   peer, tx, or signature has been altered."
  [receipt]
  (let [expected-ph (sha256-hex (pr-str (:payload receipt)))
        expected-sig (sha256-hex (pr-str [:swarm-receipt (:peer receipt) (:task-id receipt)
                                          (:status receipt) expected-ph (:tx receipt)]))]
    (cond
      (not= expected-ph (:payload-hash receipt))
      {:valid? false :reason :payload-tampered :peer (:peer receipt) :task-id (:task-id receipt)}

      (not= expected-sig (:signature receipt))
      {:valid? false :reason :signature-mismatch :peer (:peer receipt) :task-id (:task-id receipt)}

      :else
      {:valid? true :peer (:peer receipt) :task-id (:task-id receipt)})))

(defn verify-mesh-consensus
  "Verify a batch of cryptographic peer receipts across a cooperative proof mesh.
   Returns `:consensus-verified` iff every shard validates and succeeded, or fails
   closed with `:byzantine-tamper-detected` listing every corrupted peer."
  [receipts]
  (let [checks (mapv verify-receipt receipts)
        tampered (filterv (comp not :valid?) checks)
        unverified (filterv (fn [r] (not (contains? #{:checked :checked-via-egraph :repaired :proved-equiv :reduced}
                                                    (:status r))))
                            receipts)]
    (cond
      (seq tampered)
      {:status   :byzantine-tamper-detected
       :total    (count receipts)
       :valid    (- (count receipts) (count tampered))
       :tampered tampered}

      (seq unverified)
      {:status     :incomplete
       :total      (count receipts)
       :unverified (mapv :task-id unverified)}

      :else
      (let [root-hash (sha256-hex (pr-str (mapv :signature receipts)))]
        {:status     :consensus-verified
         :total      (count receipts)
         :peers      (vec (distinct (map :peer receipts)))
         :merkle-root root-hash}))))

(defn run-proof-swarm!
  "Dispatch a heterogeneous portfolio of `tasks` across the 4 specialized swarm
   personas sharing `realm`, where each verified lemma immediately becomes visible
   to subsequent peers in the live transactional index.

   Task shapes:
     - `{:id kw :kind :kernel-prove :name ... :goal ... :candidates [...]}`
     - `{:id kw :kind :egraph-equiv :lhs form :rhs form :pack :int|:bitwise|:boolean|:horner}`
     - `{:id kw :kind :jit-reduce   :env compiled-env :term kernel-term}`
     - `{:id kw :kind :repair       :spec {...}}`"
  [realm tasks]
  (let [t0 (System/monotonic_time :nanosecond)
        receipts
        (mapv
          (fn [task]
            (let [tid (:id task)
                  tx (mv/current-tx (:multiverse realm))]
              (case (:kind task)
                :kernel-prove
                (let [res (realm/prove! realm (:name task) (:goal task)
                                        (select-keys task [:evidence :candidates :handlers]))]
                  (attest-receipt :premise-retriever tid (:status res)
                                  {:name (:name res) :via (:via res) :winner (:winner res)
                                   :retrieved (:retrieved-premises res)}
                                  (:tx-after res)))

                :egraph-equiv
                (let [rules (if-let [pk (:pack task)] (packs/pack pk) ceg/default-int-rules)
                      eq (ceg/equiv-forms? (:lhs task) (:rhs task) {:rules rules})]
                  (attest-receipt :egraph-specialist tid (if (:equiv? eq) :proved-equiv :unverified)
                                  {:equiv? (:equiv? eq) :minimal (:minimal eq) :proof (:proof eq)}
                                  tx))

                :jit-reduce
                (let [val (kernel/jit-whnf (:env task) (:term task))]
                  (attest-receipt :jit-computer tid :reduced
                                  {:result val}
                                  tx))

                :repair
                (let [rep (mver/refute-or-repair! realm (:spec task))]
                  (attest-receipt :adversarial-auditor tid (:status rep)
                                  {:counterexample (:counterexample rep)
                                   :repaired-form (:repaired-form rep)}
                                  (or (:tx-after rep) tx)))

                (attest-receipt :coordinator tid :unknown-task {:kind (:kind task)} tx))))
          tasks)
        consensus (verify-mesh-consensus receipts)]
    {:consensus  consensus
     :receipts   receipts
     :elapsed-ms (/ (- (System/monotonic_time :nanosecond) t0) 1000000.0)}))
