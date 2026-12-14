(ns datom.shard-count-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.ballot :as ballot] [datom.change.dbsp.product :as product]
            [datom.query.live :as live] [dev.verify.model :as model]))

(defn refusal [f] (try (f) (catch e (or (:kind (ex-data e)) (:reason (ex-data e))))))
(def query '[:find (count ?j) :with ?s :where [?j :job 7] [?s :slot 7]])
(def east ["east" 1])
(def west ["west" 2])
(def p (product/plan "desk" [east west] query))
(defn sample [slots] {:stream (:stream p) :slots slots})
(def e1 (sample {east [1 4 0]}))
(def e2 (sample {east [2 2 0]}))
(def w1 (sample {west [1 0 3]}))
(def w2 (sample {west [2 0 5]}))
(defn combine [x y] (product/combine p x y))
(def both (combine e2 w2))

(assert (= p (product/plan "desk" [west east] query)))
(assert (= :invalid-plan (refusal #(product/plan "desk" [east ["east" 2]] query))))
(assert (= :incomplete-snapshot (refusal #(product/rows p e1))))
(assert (= :wrong-subscription (refusal #(combine e1 (sample {["east" 2] [1 4 0]})))))
(assert (= :wrong-subscription (refusal #(combine w2 (assoc e1 :stream "other")))))
(assert (= :wrong-subscription (refusal #(combine w2 (sample {east [1 -1 2]})))))
(assert (= :diverged (refusal #(combine e1 (sample {east [1 1 0]})))))
(assert (= :count-overflow (refusal #(product/rows p (sample {east [2 9223372036854775807 0] west [1 1 0]})))))
(assert (= :count-overflow (refusal #(product/rows p (sample {east [2 9223372036854775807 0] west [1 0 2]})))))
(assert (= #{} (product/rows p (combine e2 (sample {west [3 0 0]})))))
(assert (= #{[10]} (product/rows p both)))
(let [domain (model/gen-elements [(sample {}) e1 e2 w1 w2 both])
      triples (model/gen-tuple [domain domain domain])
      law (fn [[x y z]]
            (and (= x (combine x x)) (= (combine x y) (combine y x))
                 (= (combine (combine x y) z) (combine x (combine y z)))))
      proof (model/forall triples law {})]
  (assert (= [:proven-bounded 216] [(:modality proof) (:tried proof)])))

(def root (store/fresh-path ".shard-count"))
(defn open [name attrs]
  (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) attrs))
(def schema (into product/schema
              [{:db/ident :job :db/valueType :db.type/long :db/index true}
               {:db/ident :slot :db/valueType :db.type/long :db/index true}]))
(let [names ["a" "b" "c"] group (ballot/cut-group "test" names)
      stores (mapv #(open % ballot/schema) names)
      [a b c] (mapv ballot/local stores names)
      ab (ballot/directory group [a b]) bc (ballot/directory group [b c])
      local (open "desk" schema)]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth stores i) group (nth names i)))
    (assert (= (sample {}) (product/read! ab p)))
    (assert (= e1 (product/publish! ab p e1)))
    (assert (= :incomplete-snapshot (refusal #(product/rows p (product/read! bc p)))))
    ;; Two majorities publish different sources against the same prior.
    ;; Interleave before the prepare call, after the prior was read.
    (let [trigger (atom true)
          slow (assoc a :call (fn [msg]
                                (when (and (= :prepare (:op msg)) (= 2 (:revision msg)) @trigger)
                                  (reset! trigger false)
                                  (product/publish! bc p w2))
                                ((:call a) msg)))
          race (ballot/directory group [slow b])]
      (assert (= :route-changed (refusal #(product/publish! race p e2))))
      (assert (false? @trigger)))
    (assert (= both (product/publish! ab p e2)))
    (assert (= both (product/publish! bc p (combine e1 w1))))
    (assert (= 3 (:revision (ballot/latest! ab (:stream p) nil))))
    (assert (= :no-quorum (refusal #(product/read! (ballot/directory group [a]) p))))
    (assert (= :wrong-source (refusal #(product/resume (d/db local) p nil))))
    (d/transact! local [[:db/add 10 :product/origin east] [:db/add 11 :job 7] [:db/add 12 :slot 7]])
    (let [v (product/resume (d/db local) p nil)
          summary (product/sample! local p v)
          report (d/transact! local [[:db/add 13 :slot 7]])
          next (live/advance v report)
          restored (product/resume (d/db local) p summary)]
      (assert (= :stale-view (refusal #(product/sample! local p v))))
      (assert (= [1 2] (:factors next) (:factors restored)))
      (assert (= 1 (:pages restored)))
      (assert (= :rebuild-required (refusal #(product/resume (:db-before report) p (product/sample! local p next)))))
      (d/transact! local [[:db/add 15 :product/origin west]])
      (assert (= :wrong-source (refusal #(product/resume (d/db local) p summary)))))
    (finally
      (doseq [db (conj stores local)] (d/close! db))
      (ec.io.files/rm-rf root))))
