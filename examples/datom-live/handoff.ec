(ns example.handoff
  (:require [datom :as d] [datom.query.live :as live]
            [datom.replica.concurrent :as peer] [datom.store.durable :as disk]))

;; Both processes can accept edits. Each owns a different durable store.
(def path (str (ec.sys/tmp-dir) "/handoff-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [suffix] (d/connect-with (disk/open (str path suffix) {:layout :paged-ranges}) peer/schema))
(def task "demo.task-10")
(def q '[:find ?state :where [?id :concurrent/key "demo.task-10"] [?id :concurrent/value ?state]])
(defn copy! [source target] (peer/pull! target task (peer/fetcher! source task)))

(let [a (open "-blue") b (open "-green")]
  (try
    (let [initial (peer/snapshot! a task)
          start (peer/edit initial "create" "Open")]
      (peer/accept! a task start)
      (assert (try (peer/snapshot! b task [(:id start)]) false
                   (catch e (= :behind (:kind (ex-data e))))))
      (println "Green cannot serve this session yet.")
      (let [shared (copy! a b) view (live/materialize (d/db b) q)]
        ;; The two edits have the same parent. Neither saw the other.
        (peer/accept! a task (peer/edit shared "blue-1" "Done"))
        (peer/accept! b task (peer/edit shared "green-1" "In review"))
        (let [conflict (copy! a b)
              hidden (live/catch-up view (d/db b))]
          (assert (= conflict (copy! b a)))
          (assert (= :conflict (:status conflict)))
          (assert (= #{} (:rows hidden)))
          (assert (live/verify! hidden (d/db b)))
          (println "Both edits survived" (:values conflict) "Published rows" (:rows hidden))
          ;; An explicit business decision observes both versions.
          (let [decision (peer/edit conflict "resolve-1" "Done")]
            (peer/accept! b task decision)
            (peer/accept! b task decision)
            (let [ready (copy! b a)
                  final (live/catch-up hidden (d/db b))]
              (assert (= ready (peer/snapshot! b task [(:id decision)])))
              (assert (= #{["Done"]} (:rows final)))
              (assert (live/verify! final (d/db b)))
              (println "Both replicas have the decision. Green can serve" (:rows final)))))))
    (finally
      (d/close! a) (d/close! b)
      (doseq [suffix ["-blue" "-green" "-blue.blobs" "-green.blobs"]]
        (ec.io.files/rm-rf (str path suffix))))))
