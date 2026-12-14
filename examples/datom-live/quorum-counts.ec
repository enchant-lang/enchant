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
(def group (b/count-group "shifts" ["east" "west" "witness"] 1))
(def ranges (counts/layout "visits" 3))
(def plan (counts/partition-plan ranges 1))
(def other (counts/partition-plan ranges 7))
(def primary (:stream plan))
(def secondary (:stream other))
(defn provision [name]
  (let [db (open name b/schema)]
    (b/enroll! db group name)
    db))

(defn east! [{:keys [follow! publish!]} cache]
  (let [start (:pin (follow!))
        ;; The second desk has tasks but no slots. These tasks must survive.
        tasks (into [[1 101 1]] (mapv #(vector 2 (+ 800000 %) 1) (range 96)))
        one (publish! [primary 1 (:receipt start) tasks [[1 7 1] [1 8 1]]])
        advance b/advance!]
    (assert (= [0 2 0] (:totals one)))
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
      (assert (= :stopped (try (publish! [primary 2 (get-in one [:pin :receipt]) [[1 102 1]] []])
                               (catch e (:kind (ex-data e)))))))
    (println "Two batches chosen. East cached only one.")))

(defn resume-first! [{:keys [follow! publish!]} cache]
  (assert (= 1 (log/position (d/db cache) primary)))
  (let [recovered (follow!)
        _ (assert (= [2 [0 4 0] 0] [(get-in recovered [:pin :position]) (:totals recovered) (:pending recovered)]))
        ;; Move a slot to desk two. Its previously unmatched tasks now count.
        edit [primary 3 (get-in recovered [:pin :receipt]) [] [[1 7 -1] [2 7 1]]]
        answer (publish! edit)]
    (assert (= answer (publish! edit)))
    (assert (= [3 [0 2 96]] [(get-in answer [:pin :position]) (:totals answer)]))
    (println "West recovered four matches and published two without East. Desk two gained 96.")))

(defn run-east! [peer]
  (let [vote (provision "east") cache (open "east-cache" counts/schema)
        dir (b/directory group [(b/local vote "east") peer])
        token (log/handoff! cache primary 0 nil "east")]
    (try (east! (pub/count-worker dir plan cache token 1 :cpu) cache)
         (finally (d/close! cache) (d/close! vote)))))

(defn run-west! [peer second-peer interrupt!]
  (let [vote (provision "west") local (b/local vote "west")
        directory (b/directory group [local peer])
        second-dir (b/directory group [local second-peer])
        cache (open "desk-seven" counts/schema)
        token (log/handoff! cache secondary 0 nil "west")
        live (pub/count-worker second-dir other cache token 1 :cpu)
        start (:pin ((:follow! live)))]
    (try
      (let [one ((:publish! live) [secondary 1 (:receipt start) [[7 301 1]] [[7 9 1]]])]
        (assert (= [0 1 0] (:totals one)))
        (interrupt!)
        ;; West can still commit desk seven before restoring desks one and two.
        (let [two ((:publish! live) [secondary 2 (get-in one [:pin :receipt]) [[7 302 1]] []])]
          (assert (= [0 2 0] (:totals two)))
          (assert (not (ec.io.files/exists? (path "replacement"))))
          (println "Desk seven advanced while the first partition was offline.")))
      (let [replacement (open "replacement" counts/schema)
            writer (log/handoff! replacement primary 0 nil "west")]
        (try
          (let [expected (:checkpoint (b/latest! directory primary nil))]
            (assert (> (:bytes expected) 8192))
            (assert (= 1 (:position (pub/seed-counts! directory plan replacement writer 4))))
            (println "West restored checkpoint 1 from voters. Bytes" (:bytes expected)))
          (let [first-worker (pub/count-worker directory plan replacement writer 3 :cpu)
                _ (resume-first! first-worker replacement)
                cut (pub/read-partitions! ranges [7 2 1]
                      (fn [p] (if (= p plan) directory second-dir))
                      (fn [_ p] ((:follow! (if (= p plan) first-worker live)))))]
            (assert (= {1 2 2 96 7 2} (:totals cut)))
            (assert (= [3 2] (mapv #(get-in cut [:pins % :position]) [0 6])))
            (println "Verified both partitions" (:totals cut)))
          (finally (d/close! replacement))))
      (finally (d/close! cache) (d/close! vote)))))

(defn serve! [db stream prefix]
  (let [[ok listener] (ec.io.net/listen-unix (path (str prefix "voter.sock")) :line)]
    (assert (= :ok ok))
    (ec.io.files/write (path (str prefix "id")) (b/endpoint group "witness" stream))
    (loop [] (b/serve! db group "witness" stream listener) (recur))))

(defn remote [stream prefix]
  (b/remote group "witness" stream (path (str prefix "peer.sock"))))

(case phase
  "witness" (let [db (provision "witness")]
              (ec.system.process/spawn #(serve! db secondary "next-"))
              (serve! db primary ""))
  "east" (run-east! (remote primary ""))
  "west" (run-west! (remote primary "") (remote secondary "next-")
           (fn []
             (ec.io.files/write (path "ready") "ready")
             (loop []
               (when-not (ec.io.files/exists? (path "down"))
                 (ec.system.process/sleep 50)
                 (recur)))))
  (let [witness (provision "witness") peer (b/local witness "witness")]
    (try
      (run-west! peer peer
        (fn []
          (run-east! peer)
          (doseq [file ["east" "east-cache"] ext ["" ".blobs"]]
            (ec.io.files/rm-rf (str (path file) ext)))))
      (finally (d/close! witness) (ec.io.files/rm-rf root)))))
