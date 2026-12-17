(ns test.ec.datom.living-math-realm-test
  (:require [dev.math :as dmath]
            [dev.mcp.server :as mcp]
            [logic.kernel :as kernel]
            [logic.math.realm :as realm]))

;; ── 1. Accelerated `logic.kernel` public APIs ──
(let [add-c [:const ["Nat" "add"] []]
      add (fn [x y] [:app [:app add-c x] y])
      x [:var 0] y [:var 1]
      rules [{:name :comm :lhs (add '?a '?b) :rhs (add '?b '?a)}]
      eq (kernel/equal-via-egraph? (add x y) (add y x) rules)]
  (assert (:equiv? eq) "kernel/equal-via-egraph? must equate a+b and b+a")
  (assert (seq (:proof eq)) "kernel/equal-via-egraph? must emit proof witness"))

;; ── 2. Unified Living Mathematical Realm over real Lean 4 export (`reverse.ndjson`) ──
(let [r (realm/open "tests/fixtures/lean/reverse.ndjson" {:name "test-realm"})
      st0 (realm/status r)]
  (assert (= 41 (:dbsp-decls st0)))
  (assert (:router-exact? st0) "active discovery tactic router must start exact")
  (assert (= 4 (:router-quotient st0)))
  (assert (string? (realm/describe r)))

  ;; 2a. Closed-loop autonomous proving via Multiverse strategy race + live indexing
  (let [prop [:sort :zero]
        goal [:pi prop [:pi [:var 0] [:var 1]]]
        good-pf [:lambda prop [:lambda [:var 0] [:var 0]]]
        bad-pf [:lambda prop [:var 0]]
        res (realm/prove! r ["User" "identity_thm"] goal
              {:candidates [{:name :bad-branch :proof bad-pf}
                            {:name :good-branch :proof good-pf}]})]
    (assert (= :checked (:status res)))
    (assert (= :multiverse-kernel (:via res)))
    (assert (= :good-branch (:winner res)))
    (assert (= 1 (:rejected res)) "invalid branch must be rejected by kernel")
    (assert (string? (:cert-hash res)))
    ;; Newly proved theorem must IMMEDIATELY rank #1 in live neuro-symbolic retrieval!
    (let [hits (realm/retrieve r goal 3 {:kind :thm})]
      (assert (= "User.identity_thm" (:name (first hits)))
              (str "newly proved theorem must rank #1 immediately, got " (pr-str hits))))
    ;; Bit-exact O(Δ) time-travel rewind + fast-forward
    (let [rw (realm/rewind! r (:tx-before res))
          ff (realm/fast-forward! r (:tx-after res))
          diff (realm/time-diff r (:tx-before res) (:tx-after res))]
      (assert (= :rewound (:status rw)))
      (assert (= :fast-forwarded (:status ff)))
      (assert (seq diff))))

  ;; 2b. Closed-loop Resumable Realm with `:supply-lemma` + `:bridge-with-egraph`
  (let [nat [:const ["Nat"] []]
        add-c [:const ["Nat" "add"] []]
        add (fn [x y] [:app [:app add-c x] y])
        prop [:sort :zero]]
    (realm/admit-const! r ["Nat"] {:kind :ind :params [] :us [] :type [:sort [:succ :zero]]})
    (realm/admit-const! r ["Nat" "add"] {:kind :axiom :params [] :us [] :type [:pi nat [:pi nat nat]]})
    (realm/admit-const! r ["P"] {:kind :axiom :params [] :us [] :type [:pi nat prop]})
    (realm/admit-const! r ["a"] {:kind :axiom :params [] :us [] :type nat})
    (realm/admit-const! r ["b"] {:kind :axiom :params [] :us [] :type nat})
    (realm/admit-const! r ["h_ab"] {:kind :axiom :params [] :us []
                                    :type [:app [:const ["P"] []] (add [:const ["a"] []] [:const ["b"] []])]})
    (let [res (realm/prove! r ["User" "comm_bridged"]
                [:app [:const ["P"] []] (add [:const ["b"] []] [:const ["a"] []])]
                {:evidence [:const ["h_ab"] []]})]
      (assert (= :checked-via-egraph (:status res)))
      (assert (= :resumable-egraph (:via res)))
      (assert (seq (:egraph-proof res)))))

  ;; 2c. Self-certifying superoptimized Enchant code (`certify-enchant!` + fail-closed verify)
  (let [c1 (realm/certify-enchant! r "app.math/calc" '(+ (+ (+ x 1) 0) (+ 2 (- y y))))
        v1 (realm/verify-enchant-cert r (:cert c1))]
    (assert (= '(+ x 3) (:after c1)))
    (assert (:valid? v1))
    ;; Updating the function automatically supersedes & fails-closed old certificate!
    (let [c2 (realm/certify-enchant! r "app.math/calc" '(+ x 4))
          v1-after (realm/verify-enchant-cert r (:cert c1))
          v2-after (realm/verify-enchant-cert r (:cert c2))]
      (assert (not (:valid? v1-after)) "superseded cert must fail closed")
      (assert (= :cert-superseded (:reason v1-after)))
      (assert (:valid? v2-after))))

  ;; 2d. O(Δ) DBSP incremental edit + SHA-256 certificate fail-closed
  (let [cert0 (realm/certify-decl r "List.reverse_reverse")
        e (realm/edit! r "List.reverse_reverse" {:new-body-hash "v2-short"})]
    (assert (= 1 (:rechecked-count e)))
    (assert (not (:valid? (realm/verify-cert r cert0))))
    (assert (:valid? (realm/verify-cert r (:cert e)))))

  ;; 2e. Freeze realm to TAG_IMMORTAL + 4-peer distributed proof receipt mesh
  (let [fz (realm/freeze! r)
        mesh (realm/verify-mesh! r "tests/fixtures/lean/reverse.ndjson")]
    (assert (:frozen? fz))
    (assert (= :mesh-verified (:status mesh)))
    (assert (= 41 (:total-checked mesh)))))

;; ── 3. `dev.math` REPL facade & `dev.mcp.server` `enchant_math` MCP tool ──
(let [st (dmath/open!)
      opt-res (dmath/optimize '(+ (* a b) (* a c)))
      math-atom (atom nil)
      mcp-opt (dmath/handle-mcp-op! math-atom {"action" "optimize-form"
                                               "code" "(+ (+ (+ x 1) 0) (+ 2 (- y y)))"})
      mcp-cert (dmath/handle-mcp-op! math-atom {"action" "certify-enchant"
                                                "name" "mcp.demo/expr"
                                                "code" "(+ (* x y) (* x z))"})
      mcp-ver (dmath/handle-mcp-op! math-atom {"action" "verify-enchant-cert"
                                               "cert" (:cert mcp-cert)})
      mcp-status (dmath/handle-mcp-op! math-atom {"action" "status"})]
  (assert (map? st))
  (assert (= '(* a (+ b c)) (:after opt-res)))
  (assert (:ok mcp-opt))
  (assert (= "(+ x 3)" (:after mcp-opt)))
  (assert (:ok mcp-cert))
  (assert (= "(* x (+ y z))" (:after mcp-cert)))
  (assert (get-in mcp-ver [:verification :valid?]))
  (assert (:ok mcp-status))
  (assert (some #(= "enchant_math" (:name %)) mcp/tool-specs)
          "dev.mcp.server/tool-specs must register enchant_math"))

(println "ALL living_math_realm_test checks passed!")
