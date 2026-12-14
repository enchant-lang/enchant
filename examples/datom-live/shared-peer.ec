(ns example.shared-peer
  "VM phases of shared-desk. The relay authenticates each channel separately."
  (:require [examples.datom-live.shared-desk :as desk]
            [datom :as d] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair] [datom.replica.exchange :as exchange]
            [datom.replica.routing :as route]
            [datom.replica.apply :as log] [datom.replica.ballot :as ballot]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub]))

(def root (ec.sys/env "RELAY_DIR"))
(def group (ballot/window-group "results" ["east" "west" "witness"] 4))
(def stream (:stream desk/feed))
(def origin ["east" 1])
(def receiver ["west" 1])
(def replacement ["spare" 1])
(defn listen [tag id]
  (let [[ok listener] (ec.io.net/listen-unix (str root "/" tag "-voter.sock") :line)]
    (assert (= :ok ok))
    (ec.io.files/write (str root "/" tag "-id") id)
    listener))
(defn voter [name]
  (let [db (desk/open "vote" ballot/schema)]
    (ballot/enroll! db group name)
    db))
(defn directory [db name]
  (ballot/directory group [(ballot/local db name)
                           (ballot/remote group "witness" stream (str root "/shared-peer.sock"))]))

(defn now [] (ec.core.time/monotonic-time :millisecond))

;; Probe the shared first edit over the same pinned channel used for
;; backup selection. A valid reply resets suspicion, a bad proof aborts.
(defn wait-for-loss! [west primary]
  (let [cut {:high 1 :prefix (a/prefix-at (d/db west) desk/policy 1)}
        first-miss (atom nil)
        probe (fn [fetch]
                (let [start (now)]
                  (try
                    (a/check (repair/confirmed? desk/policy receiver origin cut fetch) :invalid-proof)
                    (reset! first-miss nil)
                    :alive
                    (catch e
                      (when-not (= :exchange-failed (:kind (ex-data e))) (throw e))
                      (when-not @first-miss (reset! first-miss start))
                      :unreachable))))
        full (exchange/page-client (str root "/primary-peer.sock") 1500)
        suspect? (route/failure-detector #(probe primary) 3 #(probe full))]
    (assert (= :alive (probe full)))
    (ec.io.files/write (str root "/shared-armed") "ready")
    (loop []
      (ec.system.process/sleep 100)
      (if (suspect?)
        (do (ec.io.files/write (str root "/shared-detected") "ready") @first-miss)
        (recur)))))

(case desk/phase
  "witness"
  (let [db (voter "witness")
        listener (listen "shared" (ballot/endpoint group "witness" stream))]
    (loop [] (ballot/serve! db group "witness" stream listener) (recur)))
  "seed"
  (let [east (desk/open "east" repair/schema)]
    (try
      (desk/start! east)
      (desk/left! east)
      (let [handler (repair/serve east desk/policy "east" 1)
            listener (listen "facts" (repair/endpoint desk/policy "east" 1))]
        (dotimes [_ 2] (assert (= :sent (exchange/serve-page! handler listener)))))
      (finally (d/close! east))))
  "copy"
  (let [west (desk/open "west" repair/schema)
        fetch (exchange/page-client (str root "/facts-peer.sock"))
        pull #(repair/round! west desk/policy (fn [_ _] fetch) "east" 1 1 32768)]
    (try
      (assert (= 1 (:pending (pull))))
      (desk/right! west)
      (assert (zero? (:pending (pull))))
      (let [handler (repair/serve-coverage west desk/policy origin receiver)
            listener (listen "proof" (repair/coverage-endpoint desk/policy origin receiver))]
        (assert (= :sent (exchange/serve-page! handler listener))))
      (finally (d/close! west))))
  "east"
  (let [east (desk/open "east" repair/schema) view (desk/open "x" g/schema)
        out (desk/open "from" sub/schema) token (log/handoff! out stream 0 nil "east")
        dir (directory (voter "east") "east") advance ballot/advance!]
    (assert (= {"North" 3 "South" 2 "Remote" 0} (desk/refresh! east view [] 1)))
    (with-redefs [ballot/advance!
                  (fn [directory topic build]
                    (let [answer (advance directory topic build)]
                      (assert (= 1 (:revision (second answer))))
                      (ec.io.files/write (str root "/shared-cut") "ready")
                      ;; The publisher remains suspended before the cache
                      ;; append. Its input store still answers until power loss.
                      (let [handler (repair/serve-coverage east desk/policy receiver origin)
                            live (listen "primary" (repair/coverage-endpoint desk/policy receiver origin))]
                        (loop [] (exchange/serve-page! handler live) (recur)))))]
      (pub/publish-covered! dir desk/feed out token east view [] nil origin receiver
                            (exchange/page-client (str root "/proof-peer.sock")))))
  "spare"
  (let [db (desk/open "spare" repair/schema)
        pages (exchange/page-client (str root "/refill-peer.sock"))
        restore (repair/serve-restoring db desk/policy receiver replacement (fn [_ _] pages) 2 32768)
        socket (listen "replacement" (repair/coverage-endpoint desk/policy receiver replacement))]
    (try
      (doseq [expected [2 3 4]]
        (assert (= :sent (exchange/serve-page! restore socket)))
        (assert (= expected (:high (a/head (a/snapshot! db desk/policy) desk/policy)))))
      (finally (d/close! db))))
  "check"
  (let [db (desk/open "spare" repair/schema) view (desk/open "restored" g/schema)]
    (try
      (assert (= {"North" 4 "South" 4 "Remote" 0} (desk/refresh! db view [] 1)))
      (println "Spare recomputed all counts after reopening.")
      (finally (d/close! view) (d/close! db))))
  "recover"
  (let [west (desk/open "west" repair/schema) view (desk/open "y" g/schema)
        out (desk/open "to" sub/schema) token (log/handoff! out stream 0 nil "west")
        db (voter "west") dir (directory db "west")
        pages (repair/serve west desk/policy "west" 1)
        socket (listen "refill" (repair/endpoint desk/policy "west" 1))
        primary (exchange/page-client (str root "/primary-peer.sock") 300)
        spare (exchange/page-client (str root "/replacement-peer.sock"))
        routes (desk/open "routes" route/schema)
        attempts (atom [])
        client (desk/placement west routes primary spare attempts)
        publish (fn [floor via]
                  (pub/publish-placed! dir desk/feed out token west view floor via receiver client))
        missed-at (wait-for-loss! west primary)]
    (println "West detected missed probes in milliseconds" (- (now) missed-at))
    (try
      (pub/follow! dir desk/feed out token 4)
      (let [old (pub/materialize! dir desk/feed out token nil 4 :cpu)]
        (assert (= {"North" 3 "South" 2 "Remote" 0} (:counts old)))
        (assert (= :conflict (:status (a/inspect (d/db west) desk/policy "j1" :job))))
        (assert (= {"North" 6 "South" 1 "Remote" 0} (desk/refresh! west view [] 1)))
        (assert (= :diverged (try (sub/ready! out token desk/feed west view [] nil)
                                  (catch e (:kind (ex-data e))))))
        (let [serving (Task/async (fn []
                                    (dotimes [_ 3] (assert (= :sent (exchange/serve-page! pages socket))))
                                    :done))
              started (ec.core.time/monotonic-time :millisecond)
              _ (assert (= :insufficient-copies (try (publish [] origin) (catch e (:kind (ex-data e))))))
              _ (assert (= 1 (:revision (ballot/latest! dir stream nil))))
              ;; Keep writing while the backup is still a page behind.
              decision (desk/decision! west)]
          (publish [] origin)
          (println "Restored coverage of the disputed revision in milliseconds"
                   (- (ec.core.time/monotonic-time :millisecond) started))
          (assert (:duplicate (a/accept! west desk/policy (a/event (d/db west) decision))))
          (assert (= {"North" 4 "South" 4 "Remote" 0} (desk/refresh! west view [decision] 1)))
          (publish [decision] nil)
          (desk/check-placement! attempts)
          (assert (= :done (Task/await serving 15000)))
          (let [result (pub/materialize! dir desk/feed out token old 4 :cpu)]
            (assert (= 3 (get-in result [:cursor :position])))
            (assert (= {"North" 4 "South" 4 "Remote" 0} (:counts result)))
            (println "First missed probe to resolved result in milliseconds" (- (now) missed-at))
            (println "West recovered the disputed job and resolved it once."))))
      (finally (doseq [c [west view out db routes]] (d/close! c))))))
