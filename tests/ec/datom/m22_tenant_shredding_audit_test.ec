(ns test.ec.datom.m22-tenant-shredding-audit-test
  (:require [datom :as d]
            [datom.store.tenant :as tenant]
            [dev.test]))

(let [root (str (ec.sys/tmp-dir) "/ec-m22-tenant-" (ec.sys/unique-id))
      sch [{:db/ident :cust/id    :db/valueType :db.type/string :db/unique :db.unique/identity}
           {:db/ident :cust/email :db/valueType :db.type/string}]]
  (ec.io.files/mkdir-p root)
  (try
    (let [mgr (tenant/open-manager root {:default-max-bytes 2048 :default-max-rows 2})]
      (try
        (tenant/provision-tenant! mgr "acme" sch)
        (tenant/provision-tenant! mgr "beta" sch {:max-bytes 128 :max-rows 1})

        ;; 1. Hard tenant isolation: acme writes sealed PII, beta cannot read or write acme
        (let [sealed-alice (tenant/seal-pii! mgr "acme" "acme" "cust-alice" :cust/email "alice@acme.io")]
          (dev.test/assert-eq! "ciphertext hides plaintext"
                               (clojure.string/includes? sealed-alice "alice@acme.io") false)
          (tenant/tenant-transact! mgr "acme" "acme"
                                   [{:db/id -1 :cust/id "cust-alice" :cust/email sealed-alice}])

          ;; Cross-tenant read & write refused fail-closed!
          (let [xread (try (tenant/tenant-db mgr "beta" "acme") nil (catch e (ex-data e)))
                xwrite (try (tenant/tenant-transact! mgr "beta" "acme" [{:db/id -1 :cust/id "evil"}]) nil (catch e (ex-data e)))]
            (dev.test/assert-eq! "cross-tenant read denied" (:kind xread) :unauthorized)
            (dev.test/assert-eq! "cross-tenant write denied" (:kind xwrite) :unauthorized))

          ;; Per-tenant byte budget & row budget fail closed without hurting other tenants!
          (let [big-str (apply str (repeat 200 "z"))
                b-err (try (tenant/tenant-transact! mgr "beta" "beta" [{:db/id -1 :cust/id "b1" :cust/email big-str}])
                           nil (catch e (ex-data e)))]
            (dev.test/assert-eq! "beta byte cap enforced" (:kind b-err) :budget-exceeded))
          (tenant/tenant-transact! mgr "beta" "beta" [{:db/id -1 :cust/id "b1" :cust/email "1"}
                                                      {:db/id -2 :cust/id "b2" :cust/email "2"}])
          (let [r-err (try (tenant/tenant-q mgr "beta" "beta" '[:find ?id :where [?e :cust/id ?id]])
                           nil (catch e (ex-data e)))]
            (dev.test/assert-eq! "beta row cap enforced" (:kind r-err) :query-row-limit))

          ;; Authorized unseal succeeds; wrong AAD/attribute or tampered ciphertext fails!
          (let [stored (ffirst (tenant/tenant-q mgr "acme" "acme"
                                                '[:find ?em :where [?e :cust/id "cust-alice"] [?e :cust/email ?em]]))
                plain (tenant/unseal-pii! mgr "acme" "acme" "cust-alice" :cust/email stored)
                wrong-aad (try (tenant/unseal-pii! mgr "acme" "acme" "cust-alice" :cust/phone stored)
                               nil (catch e (ex-data e)))]
            (dev.test/assert-eq! "unseal recovered exact email" plain "alice@acme.io")
            (dev.test/assert-eq! "wrong AAD rejected by GCM" (:kind wrong-aad) :pii-auth-failed)

            ;; 2. GDPR crypto-shredding: destroys subject key -> historical ciphertext permanently unreadable!
            (let [shred (tenant/erasure-shred! mgr :admin "acme" "cust-alice")
                  after-err (try (tenant/unseal-pii! mgr "acme" "acme" "cust-alice" :cust/email stored)
                                 nil (catch e (ex-data e)))]
              (dev.test/assert-eq! "key shredded" (:key-destroyed? shred) true)
              (dev.test/assert-eq! "historical ciphertext permanently unreadable" (:kind after-err) :pii-shredded))

            ;; 3. Hash-chained PII audit log verification & tamper detection!
            (let [chain (tenant/audit-log mgr)
                  ver (tenant/verify-audit-chain mgr)]
              (dev.test/assert-eq! "3 audit records (seal, unseal, erasure)"
                                   (mapv :action chain) [:seal :unseal :erasure])
              (dev.test/assert-eq! "audit hash chain valid" (:ok? ver) true)
              ;; Tamper 1 character in the persisted audit file -> verify-audit-chain catches it!
              (let [apath (str root "/audit/pii-audit.ec")
                    raw (ec.io.files/read apath)]
                (ec.io.files/write apath (clojure.string/replace raw ":unseal" ":tamper"))
                (dev.test/assert-eq! "tampered audit chain detected fail-closed"
                                     (:ok? (tenant/verify-audit-chain mgr)) false)))))
        (finally (tenant/close-all! mgr))))
    (finally (ec.io.files/rm-rf root))))

(println "PASS: m22_tenant_shredding_audit_test")
