(ns test.ec.datom.m20-raft-net-test
  (:require [datom :as d]
            [datom.replica.raft :as raft]
            [datom.replica.raft.net :as rnet]
            [datom.store.durable :as disk]
            [dev.test]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-m20-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

(defn- wait-until [pred max-ms]
  (let [deadline (+ (ec.core.time/monotonic :millisecond) max-ms)]
    (loop []
      (if (pred)
        true
        (if (>= (ec.core.time/monotonic :millisecond) deadline)
          false
          (do (receive (after 15 :ok)) (recur)))))))

;; 1. HMAC-SHA256 wire frame authentication & tamper rejection
(let [secret "cluster-shared-secret-32b"
      frame (rnet/encode-frame secret {:type :request-vote :term 3 :candidate-id :n1})
      decoded (rnet/decode-frame secret frame)
      bad-mac (try (rnet/decode-frame "wrong-secret" frame) nil (catch e (ex-data e)))
      bad-hdr (try (rnet/decode-frame secret "JUNK:123:abc\n") nil (catch e (ex-data e)))]
  (dev.test/assert-eq! "authenticated frame round-trips" (:term decoded) 3)
  (dev.test/assert-eq! "wrong HMAC secret rejected" (:kind bad-mac) :auth-failed)
  (dev.test/assert-eq! "malformed header rejected" (:kind bad-hdr) :invalid-frame))

;; 2. Pure Snapshot Install RPC + Dynamic Membership Reconfiguration
(let [s1 (raft/init-node :n1 [:n1 :n2 :n3])
      s2 (raft/init-node :n2 [:n1 :n2 :n3])
      ;; Single-node leader compacts log at index 2 with snapshot-data
      solo0 (:state (raft/start-election (raft/init-node :n1 [:n1])))
      solo1 (:state (raft/propose solo0 "c1" {:k "a"}))
      solo2 (:state (raft/propose solo1 "c2" {:k "b"}))
      solo3 (raft/compact-log solo2 2 {:summary "snap-at-2"})
      ;; Follower :n2 receives :install-snapshot from :n1
      snap-rpc {:type :install-snapshot
                :term (:term solo3)
                :leader-id :n1
                :last-included-index 2
                :last-included-term (:term solo3)
                :snapshot-data {:summary "snap-at-2"}
                :members [:n1 :n2 :n3]}
      res (raft/step s2 snap-rpc)
      s2-after (:state res)]
  (dev.test/assert-eq! "follower installed snapshot index=2" (:snapshot-index s2-after) 2)
  (dev.test/assert-eq! "follower installed snapshot data" (:snapshot-data s2-after) {:summary "snap-at-2"})
  (dev.test/assert-eq! "follower commit advanced to 2" (:commit-index s2-after) 2)
  (dev.test/assert-eq! "follower emitted install-snapshot-reply"
                       (:type (:msg (first (:emit res)))) :install-snapshot-reply))

;; 3. Live 3-Node Real TCP Socket Raft Cluster + Leader Crash Failover + Dynamic 4th Node Join with Snapshot!
(let [dir (temp-dir "live-tcp-raft")
      sch (into (vec raft/schema)
                [{:db/ident :kv/key :db/valueType :db.type/string :db/unique :db.unique/identity}
                 {:db/ident :kv/val :db/valueType :db.type/string}])
      apply-kv (fn [_db ent]
                 (let [e (:entry ent)]
                   (if (and (map? e) (:kv/key e))
                     [{:db/id -2 :kv/key (:kv/key e) :kv/val (:kv/val e)}]
                     [])))
      secret "live-tcp-raft-cluster-secret"
      c1 (d/connect-with (disk/open (str dir "/n1") {:layout :paged-ranges}) sch)
      c2 (d/connect-with (disk/open (str dir "/n2") {:layout :paged-ranges}) sch)
      c3 (d/connect-with (disk/open (str dir "/n3") {:layout :paged-ranges}) sch)
      c4 (d/connect-with (disk/open (str dir "/n4") {:layout :paged-ranges}) sch)
      n1 (rnet/start-node! c1 {:id :n1 :members [:n1 :n2 :n3] :secret secret :bind {:host "127.0.0.1" :port 0} :apply-fn apply-kv})
      n2 (rnet/start-node! c2 {:id :n2 :members [:n1 :n2 :n3] :secret secret :bind {:host "127.0.0.1" :port 0} :apply-fn apply-kv})
      n3 (rnet/start-node! c3 {:id :n3 :members [:n1 :n2 :n3] :secret secret :bind {:host "127.0.0.1" :port 0} :apply-fn apply-kv})
      n4 (rnet/start-node! c4 {:id :n4 :members [:n1 :n2 :n3 :n4] :secret secret :bind {:host "127.0.0.1" :port 0} :apply-fn apply-kv})]
  (try
    (let [ep-map {:n1 (:endpoint n1) :n2 (:endpoint n2) :n3 (:endpoint n3) :n4 (:endpoint n4)}]
      (doseq [n [n1 n2 n3 n4]] (rnet/set-peers! n ep-map))

      ;; Elect :n1 over real TCP sockets
      (rnet/elect! n1)
      (dev.test/assert-eq! "n1 elected leader over TCP"
                           (wait-until #(= :leader (:role (rnet/status n1))) 3000) true)

      ;; Propose 3 ordered KV writes over real TCP sockets
      (rnet/propose! n1 "cmd-1" {:kv/key "k1" :kv/val "v1"})
      (rnet/propose! n1 "cmd-2" {:kv/key "k2" :kv/val "v2"})
      (rnet/propose! n1 "cmd-3" {:kv/key "k3" :kv/val "v3"})
      (rnet/heartbeat! n1)

      ;; All 3 durable Datom stores must commit & apply all 3 KV entries identically!
      (dev.test/assert-eq! "all 3 TCP nodes committed index 3"
                           (wait-until #(and (= 3 (:last-applied (rnet/status n1)))
                                             (= 3 (:last-applied (rnet/status n2)))
                                             (= 3 (:last-applied (rnet/status n3))))
                                       4000)
                           true)
      (let [q-kv '[:find ?k ?v :where [?e :kv/key ?k] [?e :kv/val ?v]]
            expected #{["k1" "v1"] ["k2" "v2"] ["k3" "v3"]}]
        (dev.test/assert-eq! "n1 Datom matches" (d/q q-kv (d/db c1)) expected)
        (dev.test/assert-eq! "n2 Datom matches" (d/q q-kv (d/db c2)) expected)
        (dev.test/assert-eq! "n3 Datom matches" (d/q q-kv (d/db c3)) expected))

      ;; Real leader crash: stop :n1's TCP server completely!
      (rnet/stop-node! n1)

      ;; Elect :n2 as new leader among surviving majority {:n2, :n3}
      (rnet/elect! n2)
      (dev.test/assert-eq! "n2 elected leader after n1 crash"
                           (wait-until #(= :leader (:role (rnet/status n2))) 3000) true)

      ;; Commit 2 more writes on :n2 over real TCP
      (rnet/propose! n2 "cmd-4" {:kv/key "k4" :kv/val "v4"})
      (rnet/propose! n2 "cmd-5" {:kv/key "k5" :kv/val "v5"})
      (rnet/heartbeat! n2)
      (dev.test/assert-eq! "n2 & n3 committed index 5 after failover"
                           (wait-until #(and (= 5 (:last-applied (rnet/status n2)))
                                             (= 5 (:last-applied (rnet/status n3))))
                                       4000)
                           true)

      ;; Compact :n2's log up to index 4 with snapshot data, then dynamically add :n4!
      (rnet/compact! n2 4 {:kv-count 4})
      (rnet/add-member! n2 :n4 "cfg-add-n4")
      ;; Heartbeats trigger :install-snapshot + tail replication to newly joined :n4!
      (dev.test/assert-eq! "n4 joined & caught up via TCP :install-snapshot"
                           (wait-until (fn []
                                         (rnet/heartbeat! n2)
                                         (let [s4 (rnet/status n4)]
                                           (and (>= (:snapshot-index s4) 4)
                                                (>= (:commit-index s4) 6))))
                                       5000)
                           true)
      (let [s4 (rnet/status n4)]
        (dev.test/assert-eq! "n4 received snapshot data over TCP" (:snapshot-data s4) {:kv-count 4})
        (dev.test/assert-eq! "n4 applied post-snapshot entry k5"
                             (d/q '[:find ?v :where [?e :kv/key "k5"] [?e :kv/val ?v]] (d/db c4))
                             #{["v5"]})))
    (finally
      (doseq [n [n1 n2 n3 n4]] (rnet/stop-node! n))
      (doseq [c [c1 c2 c3 c4]] (try (d/close! c) (catch _ nil)))
      (ec.io.files/rm-rf dir))))

(println "PASS: m20_raft_net_test")
