(ns ^:native ec.dev.check.verify.solver)

;; ============================================================================
;; ec.dev.check.verify.solver — Self-Hosted Homoiconic SMT-LIB2 Emitter, SHA-256 Proof Cache &
;;          Optional Fair `z3` Subprocess Bridge
;;
;; SMT-LIB2 *is* S-expressions! Writing SMT emission & model parsing in Enchant
;; requires zero serialization glue, caches proofs by SHA-256 digest in
;; `ec.table/*`, and falls back cleanly to built-in linear interval arithmetic
;; when `z3` is not installed on PATH.
;; ============================================================================

(def *cache-tab* :ec.smt/proof-cache)

(defn ensure-cache! []
  (when (= (ec.table/whereis *cache-tab*) :undefined)
    (ec.table/new *cache-tab*))
  *cache-tab*)

(defn smt-expr
  "Format an Enchant expression tree into an SMT-LIB2 S-expression string."
  [e]
  (cond
    (int? e)    (if (< e 0) (str "(- " (- 0 e) ")") (str e))
    (string? e) e
    (keyword? e) (name e)
    (symbol? e) (str e)
    (vector? e) (str "(" (ec.str/trim (reduce (fn [acc x] (str acc " " (smt-expr x))) "" e)) ")")
    :else       (str e)))

(defn emit-smt2
  "Emit a complete SMT-LIB2 script for `vars` (map of sym -> :Int|:Bool) and
   `assertions` (vector of SMT expression trees)."
  [vars assertions]
  (let [decls (reduce (fn [acc pair]
                        (str acc "(declare-const " (first pair) " " (name (second pair)) ")\n"))
                      "(set-logic QF_LIA)\n"
                      (vec vars))
        asserts (reduce (fn [acc a]
                          (str acc "(assert " (smt-expr a) ")\n"))
                        ""
                        assertions)]
    (str decls asserts "(check-sat)\n(get-model)\n")))

(defn z3-available? []
  (some? (ec.sys/find-exec "z3")))

(defn parse-z3-status [stdout]
  (let [trimmed (ec.str/trim (or stdout ""))]
    (cond
      (ec.str/starts-with? trimmed "unsat") :unsat
      (ec.str/starts-with? trimmed "sat")   :sat
      :else                                 :unknown)))

(defn run-smt2-cached
  "Run an SMT-LIB2 query through optional `z3` (with timeout) behind a SHA-256
   content-keyed proof cache. Returns `{:status :sat|:unsat|:unknown :cached? bool :backend :z3|:offline}`."
  [smt-script]
  (ensure-cache!)
  (let [digest (ec.io.crypto/hex-encode (ec.io.crypto/sha256 smt-script))
        hit    (ec.table/get *cache-tab* digest)]
    (if (some? hit)
      (assoc hit :cached? true)
      (let [res (if (z3-available?)
                  (try
                    (let [tmp (str (ec.sys/tmp-dir) "/ec_smt_" (ec.sys/unique-id) ".smt2")]
                      (ec.io.fs/write tmp smt-script)
                      (let [out (ec.sys/cmd "z3" ["-T:2" "-smt2" tmp])]
                        (ec.io.fs/rm tmp)
                        {:status  (parse-z3-status (:out out))
                         :raw     (:out out)
                         :hash    digest
                         :backend :z3
                         :cached? false}))
                    (catch _
                      {:status  :offline
                       :raw     ""
                       :hash    digest
                       :backend :sandbox-kernel-only
                       :cached? false}))
                  {:status  :offline
                   :raw     ""
                   :hash    digest
                   :backend :offline
                   :cached? false})]
        (ec.table/put *cache-tab* digest res)
        res))))

(defn prove-linear-bound
  "Prove that `init + steps * step` stays within `[safety-lo, safety-hi]`.
   Uses optional `z3` when present (proving negation is `:unsat`) AND ALWAYS
   certifies independently through the trusted Rust `ec.kernel/check-invariant`!"
  [fn-name var-name init-lo init-hi step-lo step-hi max-steps safety-lo safety-hi]
  (let [reach-lo (+ init-lo (if (< step-lo 0) (* step-lo max-steps) 0))
        reach-hi (+ init-hi (if (> step-hi 0) (* step-hi max-steps) 0))
        script   (emit-smt2
                   {"x0" :Int "s" :Int "k" :Int "xf" :Int}
                   [[">=" "x0" init-lo] ["<=" "x0" init-hi]
                    [">=" "s" step-lo]  ["<=" "s" step-hi]
                    [">=" "k" 0]        ["<=" "k" max-steps]
                    ["=" "xf" ["+" "x0" ["*" "k" "s"]]]
                    ["or" ["<" "xf" safety-lo] [">" "xf" safety-hi]]])
        smt-res  (run-smt2-cached script)
        k-res    (ec.kernel/check-invariant
                   {:fn fn-name :var var-name
                    :init-lo init-lo :init-hi init-hi
                    :step-lo step-lo :step-hi step-hi
                    :max-steps max-steps
                    :inv-lo reach-lo :inv-hi reach-hi
                    :safety-lo safety-lo :safety-hi safety-hi})]
    {:proved      (and (:proved k-res)
                       (not= (:status smt-res) :sat))
     :kernel      k-res
     :smt-status  (:status smt-res)
     :smt-backend (:backend smt-res)
     :cached?     (:cached? smt-res)
     :smt2        script}))
