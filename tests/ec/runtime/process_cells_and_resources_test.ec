(ns runtime.process-cells-and-resources-test
  (:require [datom :as d]
            [dev.test :as t]))

;; ── 1. ec.system/lazy-resource lifecycle (materialize! / materialized? / release-resource!) ──
(let [builds (atom 0)
      cleaned (atom [])
      res (ec.system/lazy-resource :test/gpu-handle
            (fn [] (let [n (swap! builds inc)] {:handle-id n})))]
  (t/assert-eq! "lazy-resource starts unmaterialized" (ec.system/materialized? res) false)
  (let [h1 (ec.system/materialize! res)
        h2 (ec.system/materialize! res)]
    (t/assert-eq! "materialize! calls ctor once" @builds 1)
    (t/assert-eq! "materialize! returns stable handle" h1 {:handle-id 1})
    (t/assert-eq! "second materialize! reuses handle" h2 h1)
    (t/assert-eq! "materialized? is true after materialize!" (ec.system/materialized? res) true))
  (ec.system/release-resource! res (fn [h] (swap! cleaned conj (:handle-id h))))
  (t/assert-eq! "release-resource! clears handle" (ec.system/materialized? res) false)
  (t/assert-eq! "release-resource! invokes cleanup fn" @cleaned [1])
  (let [h3 (ec.system/materialize! res)]
    (t/assert-eq! "re-materialize after release builds fresh handle" h3 {:handle-id 2})
    (t/assert-eq! "ctor count is now 2" @builds 2)))

;; ── 2. ec.system/ephemeral-atom carries :ec.image/ephemeral metadata ──
(let [ea (ec.system/ephemeral-atom {:frame 1})]
  (t/assert-eq! "ephemeral-atom holds initial value" @ea {:frame 1})
  (t/assert-eq! "ephemeral-atom carries :ec.image/ephemeral metadata"
                (:ec.image/ephemeral (meta ea)) true))

;; ── 3. First-class ec.system.process serialized process cells ──
(let [nm (keyword (str "test-cell-" (ec.system/unique-id)))
      s1 (ec.system.process/start-cell (fn [] {:count 0}) {:name nm})
      s2 (ec.system.process/start-cell (fn [] {:count 99}) {:name nm})
      pid (:pid s1)]
  (try
    (t/assert-eq! "first start-cell succeeds" (:status s1) :ok)
    (t/assert-eq! "second start-cell with same name returns :already-started" (:status s2) :already-started)
    (t/assert-eq! "both return identical pid" (:pid s2) pid)
    (t/assert-eq! "ensure-named-cell! returns same pid"
                  (ec.system.process/ensure-named-cell! nm (fn [] {:count 123})) pid)
    (t/assert-eq! "cell-get reads initial state"
                  (ec.system.process/cell-get pid :count) 0)
    (t/assert-eq! "cell-update! mutates state under lock"
                  (ec.system.process/cell-update! nm (fn [m] (update m :count inc))) :ok)
    (t/assert-eq! "cell-get-and-update! returns answer and updates state"
                  (ec.system.process/cell-get-and-update! pid (fn [m] [(:count m) (update m :count + 10)])) 1)
    (t/assert-eq! "state reflects get-and-update!"
                  (ec.system.process/cell-get nm :count) 11)
    ;; Exception safety: thrown callback leaves cell state untouched
    (t/assert-eq! "throwing cell-update! surfaces error"
                  (try (ec.system.process/cell-update! pid (fn [_] (throw (ex-info "boom" {}))))
                       false
                       (catch _ true))
                  true)
    (t/assert-eq! "state unchanged after throwing callback"
                  (ec.system.process/cell-get pid :count) 11)
    ;; Legacy Agent/* adapter shares the exact same cell seamlessly
    (t/assert-eq! "Agent/get sees native cell state" (Agent/get nm :count) 11)
    (finally
      (ec.system.process/stop-cell! nm))))

;; ── 4. Datom conn / opening / corpus work cleanly on native process cells ──
(let [conn (d/connect [{:db/ident :item/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}])]
  (d/transact! conn [{:db/id -1 :item/name "native-cell-ok"}])
  (let [rows (d/q '[:find ?n :where [_ :item/name ?n]] (d/db conn))]
    (t/assert-eq! "datom transact + query works on native process cells"
                  rows #{["native-cell-ok"]}))
  (d/close! conn))

(println "ALL PROCESS CELLS & LAZY RESOURCE TESTS PASSED")
