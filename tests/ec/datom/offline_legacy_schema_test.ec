;; Offline conversion of legacy stores whose old runtime re-transacted the whole
;; schema as NEW entities on each boot (db92b849 and earlier). Identical copies
;; canonicalize onto one attribute entity; anything else refuses by name.
(ns datom.offline-legacy-schema-test
 (:require [datom.offline.audit :as audit] [datom.offline.layout :as l]
           [datom.store.fjall :as fj] [datom.store :as s] [datom.schema :as schema]
           [datom.index :as index]))

(def key-def {:db/ident :fixture/key :db/valueType :db.type/string
              :db/cardinality :db.cardinality/one :db/unique :db.unique/identity})
(def sch (assoc (schema/empty-schema) :fixture/key key-def))

(defn boot-copy
 "The datoms one legacy boot wrote: every definition on a fresh entity."
 [eid tx definition]
 (mapv (fn [op] [(get op 1) (get op 2) (get op 3) tx true]) (schema/definition-datoms eid definition)))

(defn inspect-copies [later]
 (let [path (s/fresh-path ".schema-copy")
       st (fj/open path)]
  (try
   (s/-put st l/TX-KEY (+ l/FIRST-TX 50))
   (s/-put st l/ENTITY-KEY 900)
   (doseq [dt (concat (boot-copy 500 l/FIRST-TX key-def)
                     (boot-copy 510 (+ l/FIRST-TX 10) later))]
    (fj/commit-raw! st (mapv (fn [idx] [:put (l/key-for 1 idx dt) (ec.data.bytes/term-encode dt)])
                             (index/indexes-for sch (get dt 1)))))
   (audit/inspect-store st 1)
   (finally (s/close st) (ec.io.files/rm-rf path)))))

(assert (= {510 500} (:aliases (inspect-copies key-def))))
(assert (= :offline-ambiguous-schema
           (try (inspect-copies (assoc key-def :db/doc "different")) nil
                (catch e (:kind (ex-data e))))))
