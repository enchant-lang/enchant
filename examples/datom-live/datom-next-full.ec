;; examples/datom-live/datom-next-full.ec
;; End-to-end Datom Next benchmark & showcase across Milestones 13-18:
;;   - M16: Multi-distribution durable storage benchmark (uniform vs Zipfian hot-key)
;;          + bounded retention/backpressure sweep
;;   - M17: Three-valued CRM follow-up decision under complete vs stale calendar
;;   - M18: Distributed trace-vs-spec validation + self-invalidating evidence ledger

(ns datom-next-full-demo
  (:require [datom :as d]
            [datom.replica.evidence :as evidence]
            [datom.store.durable :as disk]
            [datom.store.retention :as ret]
            [integrations.sync.coverage :as cov]))

(defn- bench-distribution [label dir key-fn n-writes]
  (let [sch [{:db/ident :k/id :db/valueType :db.type/string :db/unique :db.unique/identity}
             {:db/ident :k/val :db/valueType :db.type/long :db/index true}]
        conn (d/connect-with (disk/open dir {:layout :paged-ranges}) sch)]
    (try
      (let [t0 (ec.core.time/monotonic :microsecond)
            latencies
            (mapv (fn [i]
                    (let [k (key-fn i)
                          w0 (ec.core.time/monotonic :microsecond)
                          _ (d/transact! conn [{:db/id -1 :k/id k :k/val i}])
                          w1 (ec.core.time/monotonic :microsecond)]
                      (- w1 w0)))
                  (range n-writes))
            elapsed-ms (/ (- (ec.core.time/monotonic :microsecond) t0) 1000.0)
            sorted (vec (sort latencies))
            p50 (nth sorted (quot n-writes 2))
            p99 (nth sorted (min (dec n-writes) (quot (* 99 n-writes) 100)))
            mx (peek sorted)]
        {:dist label :writes n-writes :elapsed-ms elapsed-ms :p50-us p50 :p99-us p99 :max-us mx})
      (finally (d/close! conn)))))

(defn- run-demo []
  (let [dir (str (ec.sys/tmp-dir) "/ec-datom-next-full-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p dir)
    (try
      ;; M16: Uniform vs Zipfian hot-key durable writes + retention backpressure
      (let [u-res (bench-distribution :uniform (str dir "/uniform") #(str "k-" %) 100)
            z-res (bench-distribution :zipf-hot (str dir "/zipf")
                                      #(str "hot-" (if (< (rem % 10) 8) (rem % 4) %))
                                      100)
            r0 (-> (ret/make-tracker {:head-tx 100 :max-lag-tx 25 :max-bytes 4096})
                   (ret/register-subscriber "fast" 95 1000)
                   (ret/register-subscriber "stalled" 10 1000))
            sw (ret/sweep-stalled r0 2000)]
        (println "M16 Storage uniform: " u-res)
        (println "M16 Storage zipf-hot:" z-res)
        (println "M16 Retention sweep: " {:expired (mapv :id (:expired-subscribers sw))
                                          :safe-reclaim-tx (:safe-reclaim-tx sw)}))

      ;; M17: Three-valued CRM follow-up under complete vs stale calendar
      (let [paid (cov/observe {:observed-at 900 :expires-at 2000 :complete? true :matches? true} 1000)
            cal-clear (cov/observe {:observed-at 950 :expires-at 2000 :complete? true :matches? false} 1000)
            cal-stale (cov/observe {:observed-at 100 :expires-at 500  :complete? true :matches? false} 1000)
            a1 (cov/authorize-action (cov/join-all [paid (cov/negate cal-clear)]) true)
            a2 (cov/authorize-action (cov/join-all [paid (cov/negate cal-stale)]) true)]
        (println "M17 CRM (fresh complete calendar): " (:decision a1))
        (println "M17 CRM (stale expired calendar):  " (:decision a2) (:reasons a2)))

      ;; M18: Trace validator + self-invalidating evidence ledger
      (let [tr (evidence/validate-trace
                 [{:kind :fenced-write :resource "r" :epoch 1 :owner "a"}
                  {:kind :fenced-write :resource "r" :epoch 2 :owner "b"}
                  {:kind :raft-leader :term 1 :node :n1}
                  {:kind :raft-commit :node :n1 :index 1 :cmd-id "c1"}
                  {:kind :dbsp-step :view :q :incremental #{[42]} :oracle #{[42]}}
                  {:kind :escrow-audit :pool "p" :issued 10 :unspent 4 :in-transit 1 :consumed 5}])
            c (d/connect evidence/schema)]
        (try
          (evidence/record-artifact! c {:id "test/raft" :depends-on ["mod/raft"] :revision "v1"})
          (evidence/record-artifact! c {:id "test/dbsp" :depends-on ["mod/dbsp"] :revision "v1"})
          (evidence/record-artifact! c {:id "qual/release" :depends-on ["test/raft" "test/dbsp"] :revision "v1"})
          (let [inv (evidence/record-change! c "mod/raft" "v2")
                st (evidence/ledger-status (d/db c))]
            (println "M18 Trace validation:" (select-keys tr [:ok? :checked-events]))
            (println "M18 Evidence invalidation:" {:invalidated (:invalidated inv)
                                                   :still-valid (mapv :id (:valid st))}))
          (finally (d/close! c))))
      (finally (ec.io.files/rm-rf dir)))))

(run-demo)
