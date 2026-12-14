(ns example.quorum-counts
  "Recover a chosen private join batch without the original worker's disk."
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [datom.change.dbsp.counts :as counts] [datom.change.dbsp.publication :as pub]))

(def phase (ec.sys/env "DATOM_CHOSEN_PHASE"))
(def root (if phase (ec.sys/env "RELAY_DIR")
            (str (ec.sys/tmp-dir) "/counts-" (ec.sys/pid) "-" (ec.sys/unique-id))))
(defn path [file] (str root "/chosen-" file))
(defn open [file schema]
  (d/connect-with (disk/open (path file) {:layout :paged-ranges}) schema))

;; All three members are authorized to store the private input batches.
(def group (b/group "shifts" ["east" "west" "witness"]))
(def plan (counts/plan "visits" [1]))
(defn provision [name]
  (let [db (open name b/schema)]
    (b/enroll! db group name)
    db))

(defn run-host! [name peer work]
  (let [vote (provision name) cache (open (str name "-cache") counts/schema)
        dir (b/directory group [(b/local vote name) peer])
        token (log/handoff! cache "visits" 0 nil name)]
    (try
      (let [worker (pub/count-worker dir plan cache token (if (= name "east") 1 3) :cpu)]
        (work worker cache))
      (finally (d/close! vote) (d/close! cache)))))

(defn east! [{:keys [follow! publish!]} cache]
  (let [start (:pin (follow!))
        one (publish! ["visits" 1 (:receipt start) [[1 101 1]] [[1 7 1] [1 8 1]]])
        advance b/advance!]
    (assert (= [2] (:totals one)))
    ;; Interrupt after quorum sync and before the second local cache write.
    (with-redefs [b/advance!
                  (fn [dir stream build]
                    (let [[_ chosen] (advance dir stream build)]
                      (assert (= 2 (:revision chosen)))
                      (assert (= 1 (log/position (d/db cache) stream)))
                      (when phase
                        (ec.io.files/write (path "cut") "ready")
                        (ec.system.process/sleep 180000))
                      (throw (ex-info "publisher stopped" {:kind :stopped}))))]
      (assert (= :stopped (try (publish! ["visits" 2 (get-in one [:pin :receipt]) [[1 102 1]] []])
                               (catch e (:kind (ex-data e)))))))
    (println "Two batches chosen. East cached only one.")))

(defn west! [{:keys [follow! publish!]} cache]
  (assert (zero? (log/position (d/db cache) "visits")))
  (let [recovered (follow!)
        _ (assert (= [2 [4] 0] [(get-in recovered [:pin :position]) (:totals recovered) (:pending recovered)]))
        ;; Remove a slot. Both earlier tasks lose a match.
        edit ["visits" 3 (get-in recovered [:pin :receipt]) [] [[1 7 -1]]]
        answer (publish! edit)]
    (assert (= answer (publish! edit)))
    (assert (= [3 [2]] [(get-in answer [:pin :position]) (:totals answer)]))
    (println "West recovered four matches and published two without East.")))

(defn remote [] (b/remote group "witness" "visits" (path "peer.sock")))
(case phase
  "witness"
  (let [db (provision "witness")
        [ok listener] (ec.io.net/listen-unix (path "voter.sock") :line)]
    (assert (= :ok ok))
    (ec.io.files/write (path "id") (b/endpoint group "witness" "visits"))
    (loop [] (b/serve! db group "witness" "visits" listener) (recur)))
  "east" (run-host! "east" (remote) east!)
  "west" (run-host! "west" (remote) west!)
  (let [witness (provision "witness") peer (b/local witness "witness")]
    (try
      (run-host! "east" peer east!)
      (doseq [file ["east" "east-cache"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str (path file) ext)))
      (run-host! "west" peer west!)
      (finally (d/close! witness) (ec.io.files/rm-rf root)))))
