(ns ec.compiler.world-reflection-test
  "Verify the unified Super Enchant kernel & compiler reflection ABI:
   first-class Value::Prim handles, live world-graph shaking & explainability,
   lazy embedded compat/storage loading, and protocol value metadata."
  (:require [compiler.image.shake :as shake]
            [datom.codec :as codec]
            [live.hiccup :as hiccup]))

;; 1. First-class Value::Prim handles & Enchant alias preservation
(let [p-len (ec.kernel/prim :ec.str/length)
      p-missing (ec.kernel/prim :nonexistent/prim-xyz)]
  (assert (ec.kernel/prim? p-len) "ec.str/length is a Value::Prim")
  (assert (fn? p-len) "Value::Prim satisfies fn?")
  (assert (= "ec.str/length" (ec.kernel/prim-name p-len)))
  (assert (= 7 (p-len "enchant")) "Value::Prim is directly callable")
  (assert (= [3 4] (mapv p-len ["abc" "wxyz"])) "Value::Prim works in higher-order calls")
  (assert (nil? p-missing) "unknown primitive returns nil cleanly")
  (assert (pos? (count (ec.kernel/prims))) "ec.kernel/prims lists kernel fast-op primitives")
  ;; Core & package native upgrades are bound as first-class Value::Prim
  (assert (ec.kernel/prim? mapv) "core mapv bound to Value::Prim")
  (assert (ec.kernel/prim? codec/encode-int) "datom.codec/encode-int bound to Value::Prim")
  (assert (ec.kernel/prim? hiccup/escape) "live.hiccup/escape bound to Value::Prim")
  (assert (= "&lt;b&gt;" (hiccup/escape "<b>")))
  (assert (= -99 (codec/decode-int (codec/encode-int -99)))))

;; 2. Live world-graph reflection (`ec.compiler.world/graph`) + live shaking & `why`
(defn- sample-leaf [x] (+ x 1))
(defn sample-root [x] (sample-leaf x))
(defn sample-dead [x] (* x 2))

(let [g (ec.compiler.world/graph)
      st (shake/stats g ["ec.compiler.world-reflection-test/sample-root"])
      res (shake/explain g ["ec.compiler.world-reflection-test/sample-root"])]
  (assert (vector? (:fns g)) "graph exports dense :fns vector")
  (assert (map? (:ns-vars g)) "graph exports :ns-vars map")
  (assert (pos? (:pruned-fns st)) "live shake prunes unreachable functions")
  (assert (< (:kept-fns st) (:total-fns st)) "kept-fns < total-fns")
  (assert (= [:root "ec.compiler.world-reflection-test/sample-root"]
             (shake/why g ["ec.compiler.world-reflection-test/sample-root"]
                        "ec.compiler.world-reflection-test/sample-root")))
  (assert (some? (shake/why g ["ec.compiler.world-reflection-test/sample-root"]
                            "ec.compiler.world-reflection-test/sample-leaf")))
  (assert (nil? (shake/why g ["ec.compiler.world-reflection-test/sample-root"]
                           "ec.compiler.world-reflection-test/sample-dead")))
  (assert (contains? (get (:ns-vars res) "ec.system") "boot!")
          "live shake keeps ec.system/boot! lifecycle hook"))

;; 3. Lazy embedded module observability & transparent on-demand loading
(let [lazy-before (ec.system/lazy-modules)
      gen-before (ec.env/binding-generation)]
  (assert (map? lazy-before))
  (assert (contains? lazy-before "datom.wal"))
  (assert (contains? lazy-before "Plug.Conn"))
  (assert (fn? Plug.Conn/put_resp_header))
  (assert (true? (get (ec.system/lazy-modules) "Plug.Conn")))
  (assert (= gen-before (ec.env/binding-generation))
          "lazy materialization of immutable embedded compat preserves binding-generation"))

;; 4. Protocol methods carry first-class metadata & satisfy `fn?`
(defprotocol PWorldProbe :extend-via-metadata true
  (probe-val [this]))

(assert (fn? probe-val) "protocol method satisfies fn?")
(let [v (with-meta {:n 40} {'ec.compiler.world-reflection-test/probe-val (fn [m] (+ (:n m) 2))})]
  (assert (= 42 (probe-val v))))

;; 5. Ephemeral atom helper & runtime boot hooks
(let [cell (ec.system/ephemeral-atom :live)]
  (assert (= :live @cell))
  (assert (true? (:ec.image/ephemeral (meta cell)))))

:ok
