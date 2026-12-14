(ns ec.api.history-test
  (:require [integrations.preview :as access] [integrations.sync.observation :as obs]
            [datom :as d] [datom.store.durable :as disk] [datom.store.ec :as store]))

(def ctx {:connection :test :scope ["local" "account"] :grant-generation 1})
(def q [:message "1"])
(def p {:scope ["fixture"] :initial :review :mode :personal})
(defn observation [t payload]
  {:at t :expires-at (+ t 50) :payload payload :complete? (not= payload :invalid)})

(defn check [open checkpoint]
  (let [path (str (ec.sys/tmp-dir) "/heads-" (ec.sys/pid) "-" (ec.sys/unique-id))
        old-schema (filterv #(not (contains? #{:access/head :access/decision :access/approval
                                                :access/stream :access/grants :access/shares :access/retiring
                                                :observation/head :observation/latest} (:db/ident %)))
                            (into access/schema obs/schema))
        old (d/connect-with (open path) old-schema)]
    (try
      (d/transact! old [{:db/id -1 :access/scope (:scope p) :access/revision 1
                         :access/action :allow :access/role :owner :access/status :allowed}
                        {:db/id -2 :observation/query-key (obs/key ctx q)
                         :observation/at 10 :observation/expires-at 60
                         :observation/complete? true :observation/payload :legacy}])
      (let [basis (d/basis-t (d/db old))]
        (assert (= :legacy (:observation/payload (obs/latest (d/db old) ctx q 11))))
        (d/close! old)
        (let [s (open path) c (access/open-ledger s)]
          (try
            (assert (= {:status :allowed :revision 1} (access/current (d/db c) p)))
            (doseq [[t payload expected] [[9 :late :legacy] [10 :equal :equal]
                                          [11 :ok :ok] [11 :invalid :invalid]
                                          [11 :ok :invalid] [1 :late :invalid]]]
              (obs/put! c ctx q (observation t payload))
              (assert (= expected (:observation/payload (obs/latest (d/db c) ctx q 12)))))
            (doseq [[revision role action] [[1 :app :run] [2 :app :run] [3 :owner :revoke]]]
              (let [result (access/apply! c p [(:scope p) revision] role action)
                    db (d/db c) [rev status] (last (access/history db p))]
                (assert (= {:status status :revision rev} result (access/current db p)))))
            (checkpoint s)
            (finally (d/close! c))))
        (let [c (access/open-ledger (open path))]
          (try
            (let [db (d/db c) prior (d/as-of db basis)]
              (assert (= :allowed (:status (access/current prior p))))
              (assert (= :revoked (:status (access/current db p))))
              (assert (= :legacy (:observation/payload (obs/latest prior ctx q 12))))
              (assert (= :invalid (:observation/payload (obs/latest db ctx q 12)))))
            (finally (d/close! c)))))
      (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))))

(check disk/open disk/checkpoint!)
(check store/open store/checkpoint!)
