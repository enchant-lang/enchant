(ns ec.datom.txfn-symbol.helper
  (:require [datom]
            [datom.db :as db]))

(def not-a-fn 42)
(def false-val false)

(defmacro not-a-runtime-fn [x]
  [[:db/add 1 :counter/n x]])

(defn- secret-bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(defn ^:private meta-secret-bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(defn secret-bump-fn [] secret-bump)

(datom/deftx bump-declared
  "Increment :counter/n by delta (first-class deftx)."
  [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(defn bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(defn bump-list [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    (list [:db/add eid :counter/n (+ cur delta)])))

(defn zero-arg-inc-all [d]
  (mapv (fn [datom]
          [:db/add (get datom 0) :counter/n (inc (get datom 2))])
        (db/datoms d :aevt :counter/n)))

(defn overridable [_d eid]
  [[:db/add eid :counter/n 1]])

(defn bad-output [_d eid]
  [[:db/add eid :counter/n "not-a-number"]])

(defn compose-direct [_d eid]
  [['ec.datom.txfn-symbol.helper/bump eid 3]
   [:txfn-sym/bump eid 4]])

(defn recur-symbol [_d]
  [['ec.datom.txfn-symbol.helper/recur-symbol]])

(defn recur-keyword [_d]
  [[:txfn-sym/recur]])

(ns ec.datom.txfn-symbol-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [datom]
            [datom.conn :as conn]
            [datom.db :as db]
            [datom.store.tenant :as tenant]
            [datom.tx :as tx]
            [ec.datom.txfn-symbol.helper :as h]
            [reload.declaration :as declaration]))

(defn- counter-conn []
  (datom/connect
    [{:db/ident :counter/id :db/valueType :db.type/keyword :db/unique :db.unique/identity}
     {:db/ident :counter/n :db/valueType :db.type/long}]))

(defn- with-counter-conn [f]
  (let [c (counter-conn)]
    (try
      (f c)
      (finally
        (conn/release! c)))))

(defn- with-clean-registry [f]
  (let [before (tx/registered-fns)]
    (try
      (f)
      (finally
        (let [after (tx/registered-fns)]
          (doseq [k (keys after)]
            (when-not (contains? before k)
              (tx/unregister-fn! k)))
          (doseq [[k v] before]
            (tx/register-fn! k v)))))))

(defn- new-counter [c k init]
  (let [r (datom/transact! c [{:db/id -1 :counter/id k :counter/n init}])]
    (get (:tempids r) -1)))

(defn- counter-n [d eid]
  (db/attr-value d eid :counter/n))

(defn- error-kind [thunk]
  (try (thunk) nil (catch e (:kind (ex-data e)))))

(defn local-bump [d eid delta]
  (let [cur (or (db/attr-value d eid :counter/n) 0)]
    [[:db/add eid :counter/n (+ cur delta)]]))

(deftest quoted-and-syntax-quoted-symbols-resolve-normal-functions
  (with-counter-conn
    (fn [c]
      (let [eid (new-counter c :a 10)]
        ;; Explicit :db/fn with quoted canonical symbol (no register-tx-fn!)
        (datom/transact! c [[:db/fn 'ec.datom.txfn-symbol.helper/bump eid 5]])
        (is (= 15 (counter-n (datom/db c) eid)))
        ;; Direct sugar-free quoted canonical symbol
        (datom/transact! c [['ec.datom.txfn-symbol.helper/bump eid 10]])
        (is (= 25 (counter-n (datom/db c) eid)))
        ;; Zero-arg direct symbol call -> (f db)
        (datom/transact! c [['ec.datom.txfn-symbol.helper/zero-arg-inc-all]])
        (is (= 26 (counter-n (datom/db c) eid)))
        ;; Syntax-quoted alias (`h/bump -> ec.datom.txfn-symbol.helper/bump)
        (datom/transact! c [[:db/fn `h/bump eid 7]])
        (is (= 33 (counter-n (datom/db c) eid)))
        (datom/transact! c [[`h/bump eid 8]])
        (is (= 41 (counter-n (datom/db c) eid)))
        ;; Quoted alias ('h/bump) is NOT alias-expanded and is rejected
        (is (thrown-with-msg? "unknown transaction function"
              (datom/transact! c [['h/bump eid 1]])))
        ;; Syntax-quoted local defn (`local-bump -> ec.datom.txfn-symbol-test/local-bump)
        (datom/transact! c [[:db/fn `local-bump eid 2]])
        (is (= 43 (counter-n (datom/db c) eid)))
        (datom/transact! c [[`local-bump eid 3]])
        (is (= 46 (counter-n (datom/db c) eid)))))))

(deftest registered-keywords-work-with-or-without-db-fn
  (with-clean-registry
    (fn []
      (datom/register-tx-fn! :txfn-sym/bump h/bump)
      ;; Non-callable registrations are refused upfront
      (is (thrown-with-msg? "transaction function is not callable"
            (datom/register-tx-fn! :txfn-sym/bad 42)))
      (is (thrown-with-msg? "transaction function is not callable"
            (datom/register-tx-fn! :txfn-sym/bad-false false)))
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :kw 100)]
            (datom/transact! c [[:db/fn :txfn-sym/bump eid 10]])
            (is (= 110 (counter-n (datom/db c) eid)))
            (datom/transact! c [[:txfn-sym/bump eid 15]])
            (is (= 125 (counter-n (datom/db c) eid)))))))))

(deftest unregistered-keywords-stay-registry-only-and-db-ops-never-shadow
  (with-clean-registry
    (fn []
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :strict 1)]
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
            (is (= 9 (counter-n (datom/db c) eid)))))))))

(deftest registry-takes-precedence-over-symbol-var-and-supports-unqualified-symbols
  (with-clean-registry
    (fn []
      (datom/register-tx-fn! 'ec.datom.txfn-symbol.helper/overridable
        (fn [_d eid] [[:db/add eid :counter/n 999]]))
      (datom/register-tx-fn! 'txfn-sym-unqualified h/bump)
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :override 0)]
            (datom/transact! c [['ec.datom.txfn-symbol.helper/overridable eid]])
            (is (= 999 (counter-n (datom/db c) eid)))
            (datom/transact! c [['txfn-sym-unqualified eid 1]])
            (is (= 1000 (counter-n (datom/db c) eid)))
            ;; Unregistered unqualified symbol is rejected (no ambient ns resolution)
            (is (thrown-with-msg? "unknown transaction function"
                  (datom/transact! c [['no-such-unqualified-fn eid]])))))))))

(deftest macros-and-private-vars-are-rejected-for-ambient-symbol-resolution
  (with-clean-registry
    (fn []
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :vis 10)]
            ;; Macros are never invoked as runtime transaction functions
            (is (thrown-with-msg? "transaction function is not callable"
                  (datom/transact! c [['ec.datom.txfn-symbol.helper/not-a-runtime-fn 99]])))
            (is (thrown-with-msg? "transaction function is not callable"
                  (datom/transact! c [[:db/fn 'ec.datom.txfn-symbol.helper/not-a-runtime-fn 99]])))
            ;; Private defn- and ^:private vars are not exposed via ambient symbol resolution
            (is (thrown-with-msg? "transaction function is private"
                  (datom/transact! c [['ec.datom.txfn-symbol.helper/secret-bump eid 5]])))
            (is (thrown-with-msg? "transaction function is private"
                  (datom/transact! c [[:db/fn 'ec.datom.txfn-symbol.helper/secret-bump eid 5]])))
            (is (thrown-with-msg? "transaction function is private"
                  (datom/transact! c [['ec.datom.txfn-symbol.helper/meta-secret-bump eid 5]])))
            (is (= 10 (counter-n (datom/db c) eid)))
            ;; Explicit registration of a private fn by its owner still works
            (datom/register-tx-fn! :txfn-sym/explicit-priv (h/secret-bump-fn))
            (datom/transact! c [[:txfn-sym/explicit-priv eid 5]])
            (is (= 15 (counter-n (datom/db c) eid)))))))))

(deftest error-cases-bounds-and-atomic-rollback
  (with-clean-registry
    (fn []
      (datom/register-tx-fn! :txfn-sym/recur h/recur-keyword)
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :err 50)]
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
            (is (= 0 (count (datom/q '[:find ?e :where [?e :counter/id :sibling]] (datom/db c)))))
            ;; Direct symbol and direct keyword recursion hit expansion bounds atomically
            (is (= :tx-function-expansion-limit
                   (error-kind #(datom/transact! c [[:db/add eid :counter/n 99]
                                                    ['ec.datom.txfn-symbol.helper/recur-symbol]]))))
            (is (= :tx-function-expansion-limit
                   (error-kind #(datom/transact! c [[:db/add eid :counter/n 99]
                                                    [:txfn-sym/recur]]))))
            (is (= 50 (counter-n (datom/db c) eid)))))))))

(deftest managed-closed-and-tenant-boundaries-refuse-ambient-symbols
  (with-clean-registry
    (fn []
      (datom/register-tx-fn! :txfn-sym/dev-only h/bump)
      (datom/register-tx-fn! :txfn-sym/closed-list h/bump-list)
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :bound 10)
                d (datom/db c)]
            ;; 1. Managed reload mode disables ambient symbol resolution and ignores dev registry
            (let [prev (Process/get :bl_generation)]
              (try
                (Process/put :bl_generation {:declarations {:tx {}}})
                (is (declaration/managed?))
                (is (thrown-with-msg? "unknown transaction function"
                      (tx/expand-tx-fns d [['ec.datom.txfn-symbol.helper/bump eid 5]])))
                (is (thrown-with-msg? "unknown transaction function"
                      (tx/expand-tx-fns d [[:db/fn 'ec.datom.txfn-symbol.helper/bump eid 5]])))
                (is (thrown-with-msg? "unknown transaction function"
                      (tx/expand-tx-fns d [[:db/fn :txfn-sym/dev-only eid 5]])))
                (is (nil? (tx/registered-fn :txfn-sym/dev-only)))
                (finally
                  (if (nil? prev)
                    (Process/delete :bl_generation)
                    (Process/put :bl_generation prev)))))
            ;; 2. Closed-policy mode refuses ambient symbol resolution while allowing registered tx-fns
            (is (thrown-with-msg? "unknown transaction function"
                  (tx/expand-tx-fns d (list ['ec.datom.txfn-symbol.helper/bump eid 5]) true)))
            (is (thrown-with-msg? "unknown transaction function"
                  (tx/expand-tx-fns d (list [:db/fn 'ec.datom.txfn-symbol.helper/bump eid 5]) true)))
            (is (= [[:db/add eid :counter/n 15]]
                   (tx/expand-tx-fns d (list [:txfn-sym/closed-list eid 5]) true))))))
      ;; 3. Multi-tenant tenant-transact! rejects symbol, :db/fn, and registered keyword tx-fns
      (let [root (str (ec.sys/tmp-dir) "/ec-txfn-tenant-" (ec.sys/unique-id))
            sch [{:db/ident :counter/id :db/valueType :db.type/keyword :db/unique :db.unique/identity}
                 {:db/ident :counter/n :db/valueType :db.type/long}]]
        (ec.io.files/mkdir-p root)
        (try
          (let [mgr (tenant/open-manager root)]
            (try
              (tenant/provision-tenant! mgr "acme" sch)
              (let [r (tenant/tenant-transact! mgr "acme" "acme"
                        [{:db/id -1 :counter/id :t1 :counter/n 1}])
                    teid (get (:tempids r) -1)]
                (is (= :tenant-tx-fn-disallowed
                       (error-kind #(tenant/tenant-transact! mgr "acme" "acme"
                                      [['ec.datom.txfn-symbol.helper/bump teid 5]]))))
                (is (= :tenant-tx-fn-disallowed
                       (error-kind #(tenant/tenant-transact! mgr "acme" "acme"
                                      [[:db/fn 'ec.datom.txfn-symbol.helper/bump teid 5]]))))
                (is (= :tenant-tx-fn-disallowed
                       (error-kind #(tenant/tenant-transact! mgr "acme" "acme"
                                      [[:txfn-sym/dev-only teid 5]]))))
                (is (= 1 (counter-n (tenant/tenant-db mgr "acme" "acme") teid))))
              (finally (tenant/close-all! mgr))))
          (finally (ec.io.files/rm-rf root)))))))

(deftest composition-and-speculative-with
  (with-clean-registry
    (fn []
      (datom/register-tx-fn! :txfn-sym/bump h/bump)
      (with-counter-conn
        (fn [c]
          (let [eid (new-counter c :comp 10)]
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
              (is (= [[:db/add eid :counter/n 20]] expanded)))
            ;; Local non-global :tx-fns capability map works without mutating global registry
            (let [local-exp (tx/expand-tx-fns (datom/db c)
                                              [[:local-cap/bump eid 3]]
                                              {:tx-fns {:local-cap/bump h/bump}})]
              (is (= [[:db/add eid :counter/n 17]] local-exp))
              (is (nil? (tx/registered-fn :local-cap/bump)))))))))

(deftest deftx-metadata-discovery-and-invocation
  (let [vm (ec.env/var-meta "ec.datom.txfn-symbol.helper" "bump-declared")
        declared (tx/declared-tx-fns)]
    (is (true? (:datom/tx-fn vm)))
    (is (= "Increment :counter/n by delta (first-class deftx)." (:doc vm)))
    (is (fn? (get declared 'ec.datom.txfn-symbol.helper/bump-declared)))
    (is (nil? (get declared 'ec.datom.txfn-symbol.helper/bump)))
    (with-counter-conn
      (fn [c]
        (let [eid (new-counter c :deftx 5)]
          (datom/transact! c [['ec.datom.txfn-symbol.helper/bump-declared eid 7]])
          (is (= 12 (counter-n (datom/db c) eid)))
          (datom/transact! c [[`h/bump-declared eid 8]])
          (is (= 20 (counter-n (datom/db c) eid)))))))))

(let [r (run-ns-report 'ec.datom.txfn-symbol-test)]
  (assert (pos? (:total r)))
  (when (seq (:failed r)) (throw (ex-info "Datom symbol tx-fn test failed" r))))
