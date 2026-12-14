(ns example.shard-count
  "Two independent offices. Jobs and slots belong to exactly one office each."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.ballot :as ballot] [datom.query.live :as live]
            [datom.change.dbsp.product :as product]))

(def query '[:find (count ?job) :with ?slot
             :where [?job :job/desk 7] [?slot :slot/desk 7]])
(def plan (product/plan "dispatch" [["east" 1] ["west" 1]] query))
(def schema (into product/schema
              [{:db/ident :job/desk :db/valueType :db.type/long :db/index true}
               {:db/ident :slot/desk :db/valueType :db.type/long :db/index true}]))
(def phase (ec.sys/env "DATOM_SHARD_PHASE"))
(def root (if phase (ec.sys/env "RELAY_DIR") (store/fresh-path ".shard-count")))
(defn open [name attrs]
  (d/connect-with (disk/open (str root "/shard-" name) {:layout :paged-ranges}) attrs))

(defn office [name many one]
  (let [c (open name schema)]
    (try
      ;; Provision once. Entity ids are local to this source incarnation.
      (d/transact! c [[:db/add 10 :product/origin [name 1]] [:db/add 20 one 7]])
      (doseq [i (range 0 512 128)]
        (d/load-facts! c (mapv #(vector :db/add (+ 100 %) many 7) (range i (+ i 128)))))
      (let [v (product/resume (d/db c) plan nil)
            before (product/sample! c plan v)
            edit (d/transact! c [[:db/retract 100 many 7]])
            after (product/sample! c plan (live/advance v edit))]
        [before after])
      (finally (d/close! c)))))

(defn local! []
  ;; No voter or other office is needed to make either local change.
  (let [[east next-east] (office "east" :job/desk :slot/desk)
        [west next-west] (office "west" :slot/desk :job/desk)
        initial (product/combine plan east west)
        merged (product/combine plan next-west next-east)
        names ["a" "b" "c"] group (ballot/cut-group "office-counts" names)
        stores (mapv #(open % ballot/schema) names)]
    (try
      (assert (= #{[263169]} (product/rows plan initial)))
      (assert (= #{[262144]} (product/rows plan merged)))
      (println "Both offices worked offline. Combined result" (product/rows plan merged))
      (doseq [i (range 3)] (ballot/enroll! (nth stores i) group (nth names i)))
      (let [[a b c] (mapv ballot/local stores names)
            first-pair (ballot/directory group [a b])
            second-pair (ballot/directory group [b c])]
        (product/publish! first-pair plan initial)
        (product/publish! second-pair plan next-west)
        (product/publish! first-pair plan next-east)
        (assert (= merged (product/publish! second-pair plan initial)))
        (let [snapshot (product/read! (ballot/directory group [a c]) plan)]
          (assert (= merged snapshot))
          (println "Late retries kept both removals. Summary bytes"
                   (ec.data.bytes/size (ec.data.bytes/term-encode snapshot)))
          ;; East has its source but no local query checkpoint.
          (let [source (open "east" schema)]
            (try
              (let [v (product/resume (d/db source) plan snapshot)
                    edit (d/transact! source [[:db/add 100 :job/desk 7]])
                    fresh (product/sample! source plan (live/advance v edit))
                    result (product/publish! second-pair plan fresh)]
                (assert (= [0 [511 1]] [(:pages v) (:factors v)]))
                (assert (= #{[262656]} (product/rows plan result)))
                (println "East resumed with zero input pages. One new job added 512 matches."))
              (finally (d/close! source))))))
      (finally (doseq [db stores] (d/close! db))))))

;; The three-guest test uses the same offices, with one local voter
;; per machine and a pinned TLS relay to the third voter.
(def voters (ballot/cut-group "office-counts" ["east" "west" "witness"]))
(defn voter [name]
  (let [db (open (str name "-vote") ballot/schema)]
    (ballot/enroll! db voters name)
    db))
(defn directory [db name]
  (ballot/directory voters [(ballot/local db name)
                            (ballot/remote voters "witness" (:stream plan) (str root "/shard-peer.sock"))]))

(case phase
  nil (try (local!) (finally (ec.io.files/rm-rf root)))
  "witness"
  (let [db (voter "witness")
        [ok listener] (ec.io.net/listen-unix (str root "/shard-voter.sock") :line)]
    (assert (= :ok ok))
    (ec.io.files/write (str root "/shard-id") (ballot/endpoint voters "witness" (:stream plan)))
    (loop [] (ballot/serve! db voters "witness" (:stream plan) listener) (recur)))
  "west"
  (let [db (voter "west") [_ next] (office "west" :slot/desk :job/desk)]
    (try (product/publish! (directory db "west") plan next)
         (finally (d/close! db))))
  "east"
  (let [db (voter "east") [_ next] (office "east" :job/desk :slot/desk)
        advance ballot/advance!]
    (with-redefs [ballot/advance!
                  (fn [dir stream build]
                    (let [answer (advance dir stream build)]
                      (assert (= 2 (:revision (second answer))))
                      (ec.io.files/write (str root "/shard-cut") "ready")
                      (ec.system.process/sleep 300000)
                      answer))]
      (product/publish! (directory db "east") plan next)))
  "recover"
  (let [db (open "west-vote" ballot/schema) source (open "west" schema)]
    (try
      (let [dir (directory db "west") chosen (product/read! dir plan)
            v (product/resume (d/db source) plan chosen)]
        (assert (= #{[262144]} (product/rows plan chosen)))
        (assert (= [0 [1 511]] [(:pages v) (:factors v)]))
        (let [edit (d/transact! source [[:db/add 100 :slot/desk 7]])
              state (product/sample! source plan (live/advance v edit))]
          (assert (= #{[262656]} (product/rows plan (product/publish! dir plan state))))
          (println "West recovered 262144 matches without East and added 512.")))
      (finally (d/close! source) (d/close! db)))))
