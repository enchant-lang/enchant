(ns ec.datom.txfn-symbol.helper
  (:require [datom.db :as db]))

(def not-a-fn 42)
(def false-val false)

(defn bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(defn overridable [d eid]
  [[:db/add eid :counter/n 1]])

(defn bad-output [_d eid]
  [[:db/add eid :counter/n "not-a-number"]])

(defn compose-direct [_d eid]
  [['ec.datom.txfn-symbol.helper/bump eid 3]
   [:txfn-sym/bump eid 4]])

(ns ec.datom.txfn-symbol-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [datom]
            [datom.db :as db]
            [datom.tx :as tx]
            [ec.datom.txfn-symbol.helper :as h]))

(defn- counter-conn []
  (datom/connect
    [{:db/ident :counter/id :db/valueType :db.type/keyword :db/unique :db.unique/identity}
     {:db/ident :counter/n :db/valueType :db.type/long}]))

(defn- new-counter [c k init]
  (let [r (datom/transact! c [{:db/id -1 :counter/id k :counter/n init}])]
    (get (:tempids r) -1)))

(defn- counter-n [d eid]
  (db/attr-value d eid :counter/n))

(defn local-bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(deftest quoted-and-syntax-quoted-symbols-resolve-normal-functions
  (let [c (counter-conn)
        eid (new-counter c :a 10)]
    ;; Explicit :db/fn with quoted qualified symbol (no register-tx-fn!)
    (datom/transact! c [[:db/fn 'ec.datom.txfn-symbol.helper/bump eid 5]])
    (is (= 15 (counter-n (datom/db c) eid)))
    ;; Direct sugar-free quoted qualified symbol
    (datom/transact! c [['ec.datom.txfn-symbol.helper/bump eid 10]])
    (is (= 25 (counter-n (datom/db c) eid)))
    ;; Syntax-quoted alias (`h/bump -> ec.datom.txfn-symbol.helper/bump)
    (datom/transact! c [[:db/fn `h/bump eid 7]])
    (is (= 32 (counter-n (datom/db c) eid)))
    (datom/transact! c [[`h/bump eid 8]])
    (is (= 40 (counter-n (datom/db c) eid)))
    ;; Syntax-quoted local defn (`local-bump -> ec.datom.txfn-symbol-test/local-bump)
    (datom/transact! c [[:db/fn `local-bump eid 2]])
    (is (= 42 (counter-n (datom/db c) eid)))
    (datom/transact! c [[`local-bump eid 3]])
    (is (= 45 (counter-n (datom/db c) eid)))))

(deftest registered-keywords-work-with-or-without-db-fn
  (datom/register-tx-fn! :txfn-sym/bump h/bump)
  (let [c (counter-conn)
        eid (new-counter c :kw 100)]
    (datom/transact! c [[:db/fn :txfn-sym/bump eid 10]])
    (is (= 110 (counter-n (datom/db c) eid)))
    (datom/transact! c [[:txfn-sym/bump eid 15]])
    (is (= 125 (counter-n (datom/db c) eid)))))

(deftest unregistered-keywords-stay-registry-only-and-db-ops-never-shadow
  (let [c (counter-conn)
        eid (new-counter c :strict 1)]
    ;; Namespaced keyword matching a real fn is NOT auto-resolved without registration
    (is (thrown-with-msg? "unknown transaction function"
          (datom/transact! c [[:db/fn :ec.datom.txfn-symbol.helper/bump eid 5]])))
    ;; Unregistered keyword in op position is not auto-resolved as a tx-fn
    (is (thrown-with-msg? "unknown operation"
          (datom/transact! c [[:ec.datom.txfn-symbol.helper/bump eid :counter/n 5]])))
    (is (= 1 (counter-n (datom/db c) eid)))
    ;; Built-in :db/* operations can never be shadowed by direct keyword dispatch
    (datom/register-tx-fn! :db/add (fn [_ _ _ _] (throw (ex-info "should not run" {}))))
    (datom/transact! c [[:db/add eid :counter/n 9]])
    (is (= 9 (counter-n (datom/db c) eid)))))

(deftest registry-takes-precedence-over-symbol-var-and-supports-unqualified-symbols
  (datom/register-tx-fn! 'ec.datom.txfn-symbol.helper/overridable
    (fn [_d eid] [[:db/add eid :counter/n 999]]))
  (datom/register-tx-fn! 'txfn-sym-unqualified h/bump)
  (let [c (counter-conn)
        eid (new-counter c :override 0)]
    (datom/transact! c [['ec.datom.txfn-symbol.helper/overridable eid]])
    (is (= 999 (counter-n (datom/db c) eid)))
    (datom/transact! c [['txfn-sym-unqualified eid 1]])
    (is (= 1000 (counter-n (datom/db c) eid)))
    ;; Unregistered unqualified symbol is rejected (no ambient ns resolution)
    (is (thrown-with-msg? "unknown transaction function"
          (datom/transact! c [['no-such-unqualified-fn eid]])))))

(deftest error-cases-and-atomic-rollback
  (let [c (counter-conn)
        eid (new-counter c :err 50)]
    ;; Missing qualified var
    (is (thrown-with-msg? "unknown transaction function"
          (datom/transact! c [['ec.datom.txfn-symbol.helper/missing eid]])))
    (is (thrown-with-msg? "unknown transaction function"
          (datom/transact! c [[:db/fn 'ec.datom.txfn-symbol.helper/missing eid]])))
    ;; Non-callable var (truthy and falsy values)
    (is (thrown-with-msg? "transaction function is not callable"
          (datom/transact! c [['ec.datom.txfn-symbol.helper/not-a-fn]])))
    (is (thrown-with-msg? "transaction function is not callable"
          (datom/transact! c [['ec.datom.txfn-symbol.helper/false-val]])))
    ;; Empty [:db/fn]
    (is (thrown-with-msg? "Missing transaction function"
          (datom/transact! c [[:db/fn]])))
    ;; Bad output from a symbol tx-fn rolls back sibling ops atomically
    (is (thrown?
          (datom/transact! c [{:db/id -1 :counter/id :sibling :counter/n 7}
                              [`h/bad-output eid]])))
    (is (= 50 (counter-n (datom/db c) eid)))
    (is (= 0 (count (datom/q '[:find ?e :where [?e :counter/id :sibling]] (datom/db c)))))))

(deftest composition-speculative-with-and-closed-input
  (datom/register-tx-fn! :txfn-sym/bump h/bump)
  (let [c (counter-conn)
        eid (new-counter c :comp 10)]
    ;; Speculative `with` executes direct symbol tx-fn without mutating conn
    (let [spec (datom/with c [[`h/bump eid 5]])]
      (is (= 15 (counter-n (:db-after spec) eid)))
      (is (= 10 (counter-n (datom/db c) eid))))
    ;; Recursive composition: outer symbol tx-fn returns direct symbol + direct keyword tx-fns.
    ;; Both see the same before-snapshot (10), so the later (+4 -> 14) wins.
    (datom/transact! c [[`h/compose-direct eid]])
    (is (= 14 (counter-n (datom/db c) eid)))
    ;; expand-tx-fns expands pure-data symbol calls to plain :db/add ops
    (let [expanded (tx/expand-tx-fns (datom/db c) [[`h/bump eid 6]])]
      (is (= [[:db/add eid :counter/n 20]] expanded)))))

(let [r (run-ns-report 'ec.datom.txfn-symbol-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r)) (throw (ex-info "Datom symbol tx-fn test failed" r))))
