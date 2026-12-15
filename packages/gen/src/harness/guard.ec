;; gen.harness.guard — Mechanical Behavioral Controls for Autonomous Agents
;;
;; Prompts are advisory; boundaries must be mechanical. Provides:
;;   - Ed25519 Biscuit task capability tokens (`mint-token`, `attenuate-token`,
;;     `verify-token`) with strictly monotonic attenuation and epoch binding.
;;   - Contracted write-scope & anti-test-tampering diff inspection
;;     (`path-allowed?`, `parse-numstat`, `check-diff-scope`).
;;   - Doom-loop & loop-wide aggregate budget circuit breakers
;;     (`detect-doom-loop`, `loop-budget-status`).
;;   - Trust-tier enforcement & egress DLP scrubbing (`trust-allows?`, `scrub-egress`).
;;   - Non-LLM deterministic verification gate (`run-deterministic-gate!`)
;;     producing signed `:evidence` bound to a blackboard patch SHA-256 digest.

(ns ^:native gen.harness.guard
  "Biscuit task tokens, diff-scope contracts, doom-loop breakers, and deterministic gates."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [auth.biscuit.crypto :as bc]
            [gateway.dlp :as dlp]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]
            [gen.harness.cap :as cap]))

(def TRUST-TIERS
  "Canonical provenance trust tiers for messages, artifacts, and approvals."
  #{:operator :deterministic-gate :agent :untrusted-external})

(def ^:private TRUST-OPS
  {:operator           #{:steer :approve :gate-evidence :publish :plan :artifact :evidence :objection :verdict}
   :deterministic-gate #{:gate-evidence :evidence :objection :artifact}
   :agent              #{:plan :artifact :evidence :objection :verdict}
   :untrusted-external #{}})

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn trust-allows?
  "True if `trust` tier is permitted to perform `op`."
  [trust op]
  (boolean (contains? (get TRUST-OPS trust #{}) op)))

;; ── Ed25519 Biscuit Capability Tokens (Monotonic Attenuation) ────────────────

(defn keygen
  "Generate an Ed25519 root keypair `{:public bytes :private bytes}` for signing
   mesh task Biscuit tokens."
  []
  (bc/keypair))

(defn- decode-block [blk]
  (let [raw (:data blk)
        s (if (string? raw) raw (ec.data.bytes/utf8 raw))]
    (when (string? s)
      (try (edn/read-string s) (catch _ nil)))))

(defn- intersect-sets [a b]
  (cond
    (and (nil? a) (nil? b)) nil
    (nil? a) (set b)
    (nil? b) (set a)
    :else (set (filter #(contains? (set b) %) a))))

(defn- narrow-paths [parent-paths child-paths]
  (cond
    (or (nil? parent-paths) (empty? parent-paths)) (vec (or child-paths []))
    (or (nil? child-paths) (empty? child-paths)) (vec parent-paths)
    :else
    ;; Keep only child patterns that are subsumed by at least one parent pattern
    (vec (filter (fn [cp]
                   (some (fn [pp]
                           (let [base-p (if (str/ends-with? pp "/**") (subs pp 0 (- (count pp) 2)) pp)]
                             (or (= cp pp) (str/starts-with? cp base-p))))
                         parent-paths))
                 child-paths))))

(defn mint-token
  "Mint a root Ed25519 Biscuit token for a task bound to `(loop, task, epoch, profile)`.

   `claims`:
     :loop        — loop id (required)
     :task        — task id (optional; nil binds to whole loop)
     :epoch       — loop fencing epoch (required integer)
     :profile     — capability profile keyword (default :read-facts)
     :actions     — optional explicit action set (defaults to profile's :actions)
     :allow-paths — optional vector of allowed path globs
     :deny-paths  — optional vector of denied path globs
     :expires-ms  — expiration timestamp in ms (default now + 600000)
     :trust       — provenance trust tier (default :agent)"
  [root-priv claims]
  (let [prof (or (:profile claims) :read-facts)
        pdef (cap/profile prof)
        base-actions (or (:actions claims) (:actions pdef) #{})
        authority {:loop (:loop claims)
                   :task (:task claims)
                   :epoch (or (:epoch claims) 1)
                   :profile prof
                   :actions (set base-actions)
                   :allow-paths (vec (or (:allow-paths claims) []))
                   :deny-paths (vec (or (:deny-paths claims) []))
                   :expires-ms (or (:expires-ms claims) (+ (now-ms) 600000))
                   :trust (or (:trust claims) :agent)}]
    (bc/authority root-priv (pr-str authority))))

(defn attenuate-token
  "Append a signed attenuation block to `token`. Attenuation is strictly monotonic:
   it can only intersect `:actions`, narrow `:allow-paths`, add `:deny-paths`,
   bind `:task`, or shorten `:expires-ms`. Never escalates privilege."
  [token restrictions]
  (bc/append token (pr-str (or restrictions {}))))

(defn- fold-claims [authority blocks]
  (reduce (fn [acc blk]
            (let [r-actions (when (:actions blk) (set (:actions blk)))
                  r-prof (:profile blk)
                  p-actions (when r-prof (:actions (cap/profile r-prof)))
                  merged-actions (cond-> (:actions acc)
                                   r-actions (intersect-sets r-actions)
                                   p-actions (intersect-sets p-actions))
                  next-exp (if (:expires-ms blk)
                             (min (:expires-ms acc) (:expires-ms blk))
                             (:expires-ms acc))
                  next-allow (if (contains? blk :allow-paths)
                               (narrow-paths (:allow-paths acc) (:allow-paths blk))
                               (:allow-paths acc))
                  next-deny (vec (distinct (concat (:deny-paths acc) (or (:deny-paths blk) []))))
                  next-task (or (:task acc) (:task blk))
                  ;; Escalation check: cannot switch loop or epoch in an attenuation block
                  loop-mismatch? (and (:loop blk) (not= (:loop blk) (:loop acc)))
                  epoch-mismatch? (and (:epoch blk) (not= (:epoch blk) (:epoch acc)))
                  task-mismatch? (and (:task acc) (:task blk) (not= (:task acc) (:task blk)))
                  trust-escalation? (and (:trust blk) (not= (:trust blk) (:trust acc)))]
              (if (or loop-mismatch? epoch-mismatch? task-mismatch? trust-escalation?)
                (reduced {:error :invalid-attenuation})
                (assoc acc
                       :actions merged-actions
                       :allow-paths next-allow
                       :deny-paths next-deny
                       :expires-ms next-exp
                       :task next-task))))
          authority
          blocks))

(defn verify-token
  "Verify a Biscuit token's Ed25519 signature chain, monotonic attenuation, expiry,
   loop fencing epoch, and live kill-switch.

   `context`:
     :conn    — optional Datom conn to verify live `:loop/epoch` and kill-switch
     :loop    — optional expected loop id
     :task    — optional expected task id
     :epoch   — optional expected epoch
     :action  — optional action keyword to check against effective `:actions`
     :now-ms  — optional deterministic timestamp override

   Returns `{:ok true :claims effective-claims}` or `{:ok false :reason keyword}`."
  ([root-pub token] (verify-token root-pub token {}))
  ([root-pub token context]
   (let [now (or (:now-ms context) (now-ms))]
     (cond
       (not (map? token))
       {:ok false :reason :missing-token}

       (not (try (bc/verify root-pub token) (catch _ false)))
       {:ok false :reason :invalid-signature}

       :else
       (let [auth-data (decode-block (:authority token))
             blk-data (mapv decode-block (or (:blocks token) []))]
         (if (or (not (map? auth-data)) (some #(not (map? %)) blk-data))
           {:ok false :reason :corrupt-block}
           (let [eff (fold-claims auth-data blk-data)]
             (if (:error eff)
               {:ok false :reason (:error eff)}
               (let [conn (:conn context)
                     live-loop (when (and conn (:loop eff))
                                 (mesh/loop-info conn (:loop eff)))]
                 (cond
                   (> now (or (:expires-ms eff) 0))
                   {:ok false :reason :token-expired}

                   (and (:loop context) (not= (:loop context) (:loop eff)))
                   {:ok false :reason :loop-mismatch}

                   (and (:task context) (:task eff) (not= (:task context) (:task eff)))
                   {:ok false :reason :task-mismatch}

                   (and (:epoch context) (not= (:epoch context) (:epoch eff)))
                   {:ok false :reason :stale-epoch}

                   (and conn (mesh/killed? conn (:loop eff)))
                   {:ok false :reason :killed}

                   (and live-loop (not= (:loop/epoch live-loop) (:epoch eff)))
                   {:ok false :reason :stale-epoch
                    :token-epoch (:epoch eff)
                    :loop-epoch (:loop/epoch live-loop)}

                   (and live-loop (not= :active (:loop/state live-loop)))
                   {:ok false :reason :loop-not-active :state (:loop/state live-loop)}

                   (and (:action context) (not (contains? (:actions eff) (:action context))))
                   {:ok false :reason :action-attenuated :action (:action context)}

                   :else
                   {:ok true :claims eff}))))))))))

;; ── Write-Scope & Diff Contract Enforcement ──────────────────────────────────

(defn- normalize-path [p]
  (let [s (str/trim (str (or p "")))]
    (if (str/starts-with? s "./") (subs s 2) s)))

(defn path-matches?
  "Match a repo-relative `path` against a glob `pattern` (`**`, `*`, or exact)."
  [pattern path]
  (let [pat (normalize-path pattern)
        p (normalize-path path)]
    (cond
      (= pat "**") true
      (= pat p) true

      (str/ends-with? pat "/**")
      (let [prefix (subs pat 0 (- (count pat) 3))]
        (or (= p prefix) (str/starts-with? p (str prefix "/"))))

      (str/ends-with? pat "/*")
      (let [prefix (subs pat 0 (- (count pat) 1))]
        (and (str/starts-with? p prefix)
             (not (str/includes? (subs p (count prefix)) "/"))))

      (str/includes? pat "*")
      (let [idx (str/index-of pat "*")
            pre (subs pat 0 idx)
            suf (subs pat (inc idx))]
        (and (str/starts-with? p pre)
             (str/ends-with? p suf)
             (>= (count p) (+ (count pre) (count suf)))))

      :else false)))

(defn path-allowed?
  "Check whether `path` is permitted for writing under `contract`
   (`{:allow-paths [...] :deny-paths [...] :protected-paths [...]}`).
   Returns `{:allowed? true}` or `{:allowed? false :reason keyword :pattern str}`."
  [contract path]
  (let [p (normalize-path path)
        denied (some #(when (path-matches? % p) %) (or (:deny-paths contract) []))
        protected (some #(when (path-matches? % p) %) (or (:protected-paths contract) []))
        allow-list (or (:allow-paths contract) [])]
    (cond
      (= p "") {:allowed? false :reason :empty-path}
      (str/includes? p "..") {:allowed? false :reason :path-traversal :path p}
      (str/starts-with? p "/") {:allowed? false :reason :absolute-path-forbidden :path p}
      denied {:allowed? false :reason :deny-path :pattern denied :path p}
      protected {:allowed? false :reason :protected-path :pattern protected :path p}
      (and (seq allow-list) (not (some #(path-matches? % p) allow-list)))
      {:allowed? false :reason :outside-allow-paths :path p}
      :else {:allowed? true :path p})))

(defn- parse-int-or-zero [s]
  (let [t (str/trim (str (or s "")))]
    (if (or (= t "") (= t "-"))
      0
      (try
        (let [p (Integer/parse t 10)]
          (cond
            (int? p) p
            (and (tuple? p) (int? (elem p 0))) (elem p 0)
            :else 0))
        (catch _ 0)))))

(defn parse-numstat
  "Parse `git diff --numstat` text into `[{:path str :added int :deleted int :binary? bool}]`."
  [numstat-text]
  (vec
   (keep (fn [line]
           (let [ln (str/trim line)]
             (when (> (count ln) 0)
               (let [parts (str/split ln #"\t")]
                 (when (>= (count parts) 3)
                   (let [a (nth parts 0)
                         d (nth parts 1)
                         p (normalize-path (nth parts 2))
                         bin? (or (= a "-") (= d "-"))]
                     {:path p
                      :added (if bin? 0 (parse-int-or-zero a))
                      :deleted (if bin? 0 (parse-int-or-zero d))
                      :binary? bin?}))))))
         (str/split (str (or numstat-text "")) #"\n"))))

(defn check-diff-scope
  "Validate a set of diff entries (`[{:path :added :deleted}]` or numstat string)
   against `contract` (`{:allow-paths :deny-paths :protected-paths :max-files :max-diff}`).
   Returns `{:ok bool :violations [...] :stats {:files :added :deleted :total-lines}}`."
  [contract diff-entries]
  (let [entries (if (string? diff-entries) (parse-numstat diff-entries) (vec (or diff-entries [])))
        path-vs (vec (keep (fn [e]
                             (let [chk (path-allowed? contract (:path e))]
                               (when-not (:allowed? chk)
                                 (assoc chk :path (:path e)))))
                           entries))
        n-files (count entries)
        added (reduce + 0 (map #(or (:added %) 0) entries))
        deleted (reduce + 0 (map #(or (:deleted %) 0) entries))
        total-lines (+ added deleted)
        max-files (:max-files contract)
        max-diff (:max-diff contract)
        limit-vs (cond-> []
                   (and max-files (> n-files max-files))
                   (conj {:reason :max-files-exceeded :files n-files :max max-files})
                   (and max-diff (> total-lines max-diff))
                   (conj {:reason :max-diff-exceeded :lines total-lines :max max-diff}))
        violations (into path-vs limit-vs)]
    {:ok (empty? violations)
     :violations violations
     :stats {:files n-files :added added :deleted deleted :total-lines total-lines}}))

;; ── Doom-Loop & Aggregate Budget Circuit Breakers ────────────────────────────

(defn detect-doom-loop
  "Inspect a sequence of recent step/tool telemetry maps
   `[{:action kw :target str :error str :diff-bytes int :tests-passed? bool}]`
   and trip a circuit breaker on thrashing or zero progress.

   `opts`:
     :max-repeat-errors — identical trailing errors before trip (default 3)
     :max-file-churn    — edits to same target without a test pass (default 5)
     :max-no-progress   — consecutive steps with 0 diff & no pass (default 4)"
  ([history] (detect-doom-loop history {}))
  ([history opts]
   (let [evts (vec (or history []))
         max-err (or (:max-repeat-errors opts) 3)
         max-churn (or (:max-file-churn opts) 5)
         max-idle (or (:max-no-progress opts) 4)
         ;; 1. Trailing identical error streak
         rev (vec (reverse evts))
         first-err (:error (first rev))
         err-streak (if (and (string? first-err) (> (count first-err) 0))
                      (count (take-while #(= first-err (:error %)) rev))
                      0)
         ;; 2. File edit churn since last :tests-passed?
         since-pass (vec (take-while #(not (:tests-passed? %)) rev))
         edit-counts (reduce (fn [acc e]
                               (if (and (= :edit (:action e)) (:target e))
                                 (assoc acc (:target e) (inc (or (get acc (:target e)) 0)))
                                 acc))
                             {}
                             since-pass)
         churn-hit (first (filter (fn [[_ cnt]] (>= cnt max-churn)) (seq edit-counts)))
         ;; 3. Trailing zero-progress streak
         idle-streak (count (take-while (fn [e]
                                          (and (not (:tests-passed? e))
                                               (= 0 (or (:diff-bytes e) 0))))
                                        rev))]
     (cond
       (>= err-streak max-err)
       {:tripped? true :reason :repeated-error :signature first-err :count err-streak}

       (some? churn-hit)
       {:tripped? true :reason :file-churn :target (first churn-hit) :count (second churn-hit)}

       (>= idle-streak max-idle)
       {:tripped? true :reason :no-progress :count idle-streak}

       :else
       {:tripped? false :error-streak err-streak :idle-streak idle-streak}))))

(defn loop-budget-status
  "Roll up total steps and tokens consumed across ALL tasks in `loop-id`
   against `limits` (`{:max-total-steps n :max-total-tokens n}`)."
  [db-or-conn loop-id limits]
  (let [tasks (mesh/loop-tasks db-or-conn loop-id)
        total-steps (reduce + 0 (map #(or (get-in % [:task/budget :steps-used]) 0) tasks))
        total-tokens (reduce + 0 (map #(or (get-in % [:task/budget :tokens-used]) 0) tasks))
        max-steps (:max-total-steps limits)
        max-tokens (:max-total-tokens limits)
        exceeded (cond
                   (and max-steps (> total-steps max-steps)) :max-total-steps
                   (and max-tokens (> total-tokens max-tokens)) :max-total-tokens
                   :else nil)]
    {:ok (nil? exceeded)
     :exceeded exceeded
     :loop loop-id
     :task-count (count tasks)
     :total-steps total-steps
     :total-tokens total-tokens
     :limits limits}))

;; ── Egress DLP Scrubbing ─────────────────────────────────────────────────────

(defn scrub-egress
  "Scan outgoing text/EDN payload through `gateway.dlp/scan` so secrets never
   cross sandbox, bus, or external boundaries. Returns `{:text :hits :kinds :blocked?}`."
  ([payload] (scrub-egress payload [] :redact))
  ([payload secrets] (scrub-egress payload secrets :redact))
  ([payload secrets mode]
   (let [raw (if (string? payload) payload (pr-str payload))
         res (dlp/scan raw (or secrets []))
         hits (or (:hits res) 0)]
     {:text (:body res)
      :hits hits
      :kinds (or (:kinds res) #{})
      :blocked? (and (= mode :block) (> hits 0))})))

;; ── Deterministic Non-LLM Verification Gate ──────────────────────────────────

(defn run-deterministic-gate!
  "Execute deterministic, non-LLM verification checks against a blackboard patch
   artifact (`:digest`) and post `:deterministic-gate` evidence onto `gen.harness.bus`.

   `spec`:
     :loop         — loop id (required)
     :digest       — SHA-256 digest of the candidate patch artifact (required)
     :artifact-ref — optional blackboard ref
     :contract     — write-scope contract map
     :diff-entries — numstat string or `[{:path :added :deleted}]`
     :checks       — vector of check keywords (default [:smell :gate :test])
     :check-fn     — `(fn [check-kw spec] {:ok bool :summary str :details ...})`
     :secrets      — optional secret strings to DLP-scan in check outputs

   Returns `{:ok bool :digest str :scope ... :checks [...] :evidence-msg ... :report-artifact ...}`."
  [conn spec]
  (let [loop-id (:loop spec)
        digest (:digest spec)
        contract (or (:contract spec) {})
        scope-res (check-diff-scope contract (or (:diff-entries spec) []))
        checks (vec (or (:checks spec) [:smell :gate :test]))
        check-fn (:check-fn spec)
        check-results
        (mapv (fn [ck]
                (let [r (if (fn? check-fn)
                          (try (check-fn ck spec)
                               (catch e {:ok false :summary (str "check error: " e)}))
                          {:ok true :summary "skipped (no check-fn)"})
                      scrubbed (scrub-egress (or (:summary r) "") (or (:secrets spec) []))]
                  {:check ck
                   :ok (boolean (:ok r))
                   :summary (:text scrubbed)
                   :dlp-hits (:hits scrubbed)
                   :details (:details r)}))
              checks)
        all-ok? (and (:ok scope-res) (every? :ok check-results))
        report {:trust :deterministic-gate
                :digest digest
                :artifact-ref (:artifact-ref spec)
                :ok all-ok?
                :scope scope-res
                :checks check-results}
        report-art (bus/put-artifact! conn {:loop loop-id
                                            :key "gate-report"
                                            :author "deterministic-gate"
                                            :content report
                                            :meta {:trust :deterministic-gate :digest digest}
                                            :announce? false})
        ev-msg (bus/post! conn {:loop loop-id
                                :from "deterministic-gate"
                                :to (if all-ok? :verifier :builder)
                                :kind (if all-ok? :evidence :objection)
                                :topic :gate-evidence
                                :source :deterministic-gate
                                :artifact-ref (:artifact/ref report-art)
                                :body report})]
    {:ok all-ok?
     :digest digest
     :scope scope-res
     :checks check-results
     :report-artifact report-art
     :evidence-msg ev-msg}))
