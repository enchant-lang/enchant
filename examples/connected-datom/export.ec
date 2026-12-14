(ns connected.export
  (:require [datom :as d] [datom.store.durable :as durable]
            [integrations.sync.observation :as obs] [integrations.sync.projection :as projection]))

;; Synthetic fixture. No provider identifiers or credentials leave the host.
(let [store (durable/open-fresh)
      conn (d/connect-with store obs/schema)
      ctx {:connection :fixture :scope "tenant" :grant-generation 1}
      observe (fn [q v] (obs/put! conn ctx q {:at 1 :expires-at 100 :complete? true :payload {:value v}}))]
  (try
    (observe [:contact "c1"] "Amal")
    (observe [:contact "c2"] "Noor")
    (observe [:opportunity "a"] "c2")
    (observe [:opportunity "b"] "c1")
    (observe [:opportunity "c"] "c2")
    (let [page (projection/contact-groups (d/db conn) ctx ["a" "b" "c"] 2)]
      (assert (= ["c1" "c2"] (:contacts page)))
      (println (:digest page) (ec.io.crypto/b64-encode (:bytes page))))
    (finally
      (d/close! conn)
      (ec.io.files/rm-rf (:path store))
      (ec.io.files/rm-rf (str (:path store) ".blobs")))))
