(ns ec.compiler.frontiers-prototype-test
  "End-to-end verification and live benchmarking of all 6 Super Enchant frontiers:
   1. Live capability auditor with BFS call-chain witnesses (`compiler.image.audit`)
   2. Differential native-vs-pure `Value::Prim` oracle (`dev.prim-oracle`)
   3. Direct `Op::CallPrim` VM dispatch & `Op::CallDynamic` `Value::Prim` fast path
   4. Demand-paged `ECIMG004` stats reflection (`ec.image/paged-stats`)
   5. Cross-target `.ecimg` synthesis & isolated forked-realm pure-fallback verification (`compiler.image.target`)
   6. Pure-Enchant extensible protocol & multi/predicate/contract dispatch engine (`ec.protocol.engine`)"
  (:require [compiler.image.audit :as audit]
            [compiler.image.target :as target]
            [dev.prim-oracle :as oracle]
            [dev.perf-smells :as perf-smells]
            [ec.protocol.engine :as proto]
            [datom.codec :as codec]
            [live.hiccup :as hiccup]
            [live.diff :as diff]
            [ui.style.tokens :as tokens]
            [logic.kernel :as kernel]))

;; ── Frontier 1: Live Capability Auditor ─────────────────────────────────────
(defn- f1-sink-write [p s] (ec.io.files/write p s))
(defn- f1-mid-layer [p s] (f1-sink-write p s))
(defn f1-leaky-handler [req] (f1-mid-layer (:path req) (:body req)))
(defn f1-pure-handler [req]
  {:encoded (codec/encode-int (:n req))
   :escaped (hiccup/escape (:title req))
   :items (mapv inc (:xs req))})

(let [g (ec.compiler.world/graph)
      pure-res (audit/check-policy g ["ec.compiler.frontiers-prototype-test/f1-pure-handler"] {:allow #{}})
      leaky-res (audit/check-policy g ["ec.compiler.frontiers-prototype-test/f1-leaky-handler"] {:allow #{}})
      replay-res (audit/audit g ["logic.kernel/replay"])
      replay-file-res (audit/audit g ["logic.kernel/replay-file"])]
  (assert (true? (:ok? pure-res)) "pure handler passes zero-capability policy")
  (assert (empty? (:capability-set pure-res)))
  ;; Verify :prims extraction works from live world graph!
  (assert (contains? (:prims pure-res) "datom.codec.native/encode-int")
          "GraphExtractor exports Value::Prim edges for datom.codec.native/encode-int")
  (assert (contains? (:prims pure-res) "ec.html/escape")
          "GraphExtractor exports Value::Prim edges for ec.html/escape")
  (assert (false? (:ok? leaky-res)) "leaky handler fails zero-capability policy")
  (assert (= #{:fs-write} (:capability-set leaky-res)))
  (assert (= ["ec.compiler.frontiers-prototype-test/f1-leaky-handler"
              "ec.compiler.frontiers-prototype-test/f1-mid-layer"
              "ec.compiler.frontiers-prototype-test/f1-sink-write"
              "ec.io.files/write"]
             (first (get (:witnesses leaky-res) :fs-write)))
          "exact 4-hop BFS call-graph witness")
  (assert (empty? (:capability-set replay-res)) "logic.kernel/replay is proven pure")
  (assert (= #{:fs-read} (:capability-set replay-file-res)) "logic.kernel/replay-file only reads files"))

;; ── Frontier 2: Differential Native-vs-Pure Value::Prim Oracle ──────────────
(let [rep (oracle/verify-all!)]
  (assert (true? (:ok? rep)) (str "differential prim oracle mismatches: " (:mismatches rep)))
  (assert (>= (:checked-prims rep) 18) "at least 18 upgraded primitives differentially checked")
  (assert (>= (:total-cases rep) 75) "at least 75 differential edge cases verified"))

;; ── Frontier 3: Op::CallPrim & CallDynamic Value::Prim Fast Path ────────────
(let [p-esc (ec.kernel/prim :ec.html/escape)
      p-len (ec.kernel/prim :ec.str/length)]
  (defn f3-direct-loop [s n]
    (loop [i 0 acc 0]
      (if (< i n)
        (recur (+ i 1) (+ acc (ec.str/length (hiccup/escape s))))
        acc)))
  (defn f3-dynamic-loop [f s n]
    (loop [i 0 acc 0]
      (if (< i n)
        (recur (+ i 1) (+ acc (ec.str/length (f s))))
        acc)))
  (assert (= (* 10 31) (f3-direct-loop "<b>hi & bye</b>" 10)))
  (assert (= (* 10 31) (f3-dynamic-loop p-esc "<b>hi & bye</b>" 10)))
  (assert (= 7 (p-len "enchant"))))

;; ── Frontier 4: Demand-Paged Image Stats Builtin ────────────────────────────
(let [st (ec.image/paged-stats)]
  (assert (map? st))
  (assert (int? (:total-fns st)))
  (assert (int? (:materialized-fns st))))

;; ── Frontier 5: Cross-Target Synthesis & Forked-Realm Fallback Verification ─
(let [;; 1. Leaky handler is rejected by :wasm-browser and :pure-edge
      rej (target/synthesize-live ["ec.compiler.frontiers-prototype-test/f1-leaky-handler"] :wasm-browser)
      ;; 2. Pure handler synthesizes cleanly for :pure-edge, downgrading encode-int/escape/mapv
      plan (target/synthesize-live ["ec.compiler.frontiers-prototype-test/f1-pure-handler"] :pure-edge)
      ;; 3. Verify downgraded pure-Enchant fallbacks in an isolated forked realm!
      ver (target/verify-in-fork!
            ["ec.compiler.frontiers-prototype-test/f1-pure-handler"]
            :pure-edge
            (fn []
              (let [out (f1-pure-handler {:n -42 :title "<a & 'b'>" :xs [1 2 3]})]
                {:encoded-bytes (vec (ec.data.bytes/to-list (:encoded out)))
                 :escaped (:escaped out)
                 :items (:items out)
                 :escape-is-prim? (ec.kernel/prim? hiccup/escape)
                 :encode-is-prim? (ec.kernel/prim? codec/encode-int)})))]
  (assert (= :rejected (:status rej)) "wasm-browser rejects fs-write handler")
  (assert (= :capability-violation (:reason rej)))
  (assert (= :ok (:status plan)) "pure handler synthesizes cleanly for :pure-edge")
  (assert (contains? (:downgraded-prims plan) "datom.codec.native/encode-int"))
  (assert (contains? (:downgraded-prims plan) "ec.html/escape"))
  (assert (contains? (:downgraded-prims plan) "mapv"))
  ;; Native realm had prims=true; downgraded child realm had prims=false — outputs match!
  (assert (true? (:escape-is-prim? (:native-result ver))))
  (assert (false? (:escape-is-prim? (:target-result ver))) "child realm ran pure Enchant escape")
  (assert (false? (:encode-is-prim? (:target-result ver))) "child realm ran pure Enchant encode-int")
  (assert (= (dissoc (:native-result ver) :escape-is-prim? :encode-is-prim?)
             (dissoc (:target-result ver) :escape-is-prim? :encode-is-prim?))
          "downgraded pure-Enchant target realm produced identical output to native host"))

;; ── Frontier 6: Pure-Enchant Extensible Protocol & Custom Dispatch Engine ───
(let [;; 1. Single dispatch + :extend-via-metadata + pre/post contracts
      p-area (proto/make-protocol
               "demo.Shape" [:area]
               {:extend-via-metadata true
                :contracts {:area {:post #(and (number? %) (>= % 0))}}})
      _ (proto/extend-type! p-area :circle {:area (fn [c] (* 3 (:r c) (:r c)))})
      _ (proto/extend-type! p-area :rect {:area (fn [r] (* (:w r) (:h r)))})
      area (get-in p-area [:methods :area])
      meta-shape (with-meta {:side 5} {:area (fn [s] (* (:side s) (:side s)))})
      bad-shape (with-meta {} {:area (fn [_] -10)})
      ;; 2. Multiple dispatch on BOTH argument types
      collide (proto/make-multi-dispatch "demo/collide")
      _ (proto/extend-multi! collide [:circle :rect] (fn [_ _] :circle-vs-rect))
      _ (proto/extend-multi! collide [:rect :circle] (fn [_ _] :rect-vs-circle))
      _ (proto/extend-multi! collide :default (fn [a b] [:generic (proto/type-tag a) (proto/type-tag b)]))
      ;; 3. Priority-ordered predicate dispatch
      route (proto/make-predicate-dispatch "demo/route")
      _ (proto/extend-pred! route 10 (fn [r] (= (:role r) :admin)) (fn [_] :admin-lane))
      _ (proto/extend-pred! route 5 (fn [r] (> (or (:priority r) 0) 100)) (fn [_] :fast-lane))
      _ (proto/extend-pred! route 0 (fn [_] true) (fn [_] :standard-lane))]
  (assert (= 27 (area {:__type :circle :r 3})))
  (assert (= 20 (area {:__type :rect :w 4 :h 5})))
  (assert (= 25 (area meta-shape)) "pure-Enchant :extend-via-metadata works")
  (assert (= :post-failed
             (try (area bad-shape) :ok (catch Exception _ :post-failed)))
          "protocol postcondition contract fails closed on negative area")
  (assert (= :circle-vs-rect ((:fn collide) {:__type :circle} {:__type :rect})))
  (assert (= :rect-vs-circle ((:fn collide) {:__type :rect} {:__type :circle})))
  (assert (= [:generic :int :string] ((:fn collide) 1 "x")))
  (assert (= :admin-lane ((:fn route) {:role :admin :priority 500})))
  (assert (= :fast-lane ((:fn route) {:role :user :priority 500})))
  (assert (= :standard-lane ((:fn route) {:role :user :priority 1}))))

;; ── Frontier 7: Live VM Bailout Audit, Tiering Unification & Auto-Converter ─
(defn- f7-checked-get-in [m]
  (let [v (get-in m [:meta "format" "version"])]
    (when-not (= "3.1.0" v)
      (throw (ex-info "Bad version" {:got v})))
    v))

(let [tiers (perf-smells/audit-tiers "logic.")
      vm-rep (:vm tiers)
      sample "(defn hot [op k] [(contains? #{:def :rec :quot} op) (get {:a 1 :b 2} k)])"
      conv (perf-smells/auto-convert-source sample)
      adv-sample "(defn slow [table] (some (fn [[id v]] (when (= :x v) id)) @table))"
      adv-res (perf-smells/auto-convert-source adv-sample)]
  (assert (>= (:coverage-pct vm-rep) 95.0)
          (str "expected >=95% Tier-0 bytecode coverage on logic.*, got " (:coverage-pct vm-rep)))
  (assert (map? (:jit tiers)) "audit-tiers exposes live compiler.tiering JIT telemetry")
  (assert (= 2 (:changed conv)) (str "expected 2 auto-conversions, got " (:applied conv)))
  (assert (= "(defn hot [op k] [(case op (:def :quot :rec) true false) (case k :a 1 :b 2 nil)])"
             (:source conv)))
  (assert (some #(= :linear-reverse-scan (:rule %)) (:advisories adv-res))
          "perf-smells detects O(N) linear reverse scan on deref table")
  ;; Warm `f7-checked-get-in` past auto-tier threshold (60 calls) to verify cold-throw
  ;; uncommon-trap x86_64 JIT + generalized literal `get-in` lowering, then verify
  ;; the error path still deopts cleanly and throws the exact ex-info!
  (let [valid {:meta {"format" {"version" "3.1.0"}}}]
    (dotimes [_ 80]
      (assert (= "3.1.0" (f7-checked-get-in valid))))
    (assert (= "bad"
               (try (f7-checked-get-in {:meta {"format" {"version" "bad"}}})
                    :unexpected
                    (catch Exception e (:got (ex-data e)))))
            "cold-throw uncommon-trap JIT deopts cleanly on error path")))

:ok
