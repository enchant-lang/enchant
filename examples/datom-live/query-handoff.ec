(ns example.query-handoff
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.routing :as r] [datom.replica.attributes :as a]
            [datom.change.dbsp.grouped :as g]))

;; Two independent local replicas and two restartable query workers.
;; All data is synthetic. Keep the last read cut as well as the session write floor.
(def p (a/plan "schedule" {:owner :register :calendar :register}))
(def q (g/plan p "counts" :owner :calendar))
(def root (str (ec.sys/tmp-dir) "/query-handoff-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def east (open "east" a/schema))
(def west (open "west" a/schema))
(def views {"east" (open "e-view" g/schema) "west" (open "w-view" g/schema)})
(def outbox (open "session" r/schema))
(def nodes [(r/local east p "east" "e") (r/local west p "west" "w")])
(def registry (atom {:epoch 1 :nodes nodes}))
(def client (r/client outbox p "reader" (fn [] @registry) 2))
(defn read-view [node] (g/read! (get views node) q ["busy" "free"] 0))
(defn route [] (r/read-view! client [] read-view))
(defn catch-up! [node source] (g/advance! source (get views node) q 8 16384 nil))
(defn unavailable? [f] (try (f) false (catch e (= :unavailable (:kind (ex-data e))))))

(try
  ;; A local note means the two stores allocate different entity IDs.
  (d/transact! west [{:db/id -1 :db/doc "West only"}])
  (let [edit (a/prepare (d/db east) p "appointment"
               [["task" :owner :put "Ada"] ["Ada" :calendar :put "free"]])]
    (r/stage! client edit)
    (assert (= :confirmed (:status (r/deliver! client))))
    (let [local-ids (mapv (fn [c] (:db/id (d/entity (d/db c) [:sync/id (:id edit)]))) [east west])]
      (assert (every? int? local-ids))
      (assert (apply not= local-ids))
      (println "The same edit has local IDs" local-ids "and one shared edit hash" (:id edit)))
    (assert (= "east" (:node (r/read! client []))))
    (assert (unavailable? route))
    (println "Both stores have the write. Neither query can answer yet.")
    (catch-up! "west" west)
    (let [answer (route)]
      (assert (= "west" (:node answer)))
      (assert (= {"free" 1 "busy" 0} (get-in answer [:view :counts])))
      (println "Serving from" (:node answer) (get-in answer [:view :counts])))
    (catch-up! "east" east)
    ;; The directory changes as a worker computes. Discard that answer.
    (assert (unavailable?
              #(r/read-view! client [] (fn [node]
                                         (reset! registry {:epoch 2 :nodes [(first nodes)]})
                                         (read-view node)))))
    (let [answer (route)]
      (assert (= "east" (:node answer)))
      (assert (= {"free" 1 "busy" 0} (get-in answer [:view :counts])))
      (println "After handoff" (:node answer) (get-in answer [:view :counts])))
    ;; Someone else changes Ada's calendar. The session's own writes
    ;; alone cannot tell us whether a replacement has seen that update.
    (let [external (a/prepare (d/db east) p "calendar" [["Ada" :calendar :put "busy"]])]
      (a/accept! east p external)
      (catch-up! "east" east)
      (let [observed (route)
            prior (:through observed)
            follow (fn [] (r/read-view! client [] read-view prior nil))]
        (assert (= 1 (get-in observed [:view :counts "busy"])))
        (reset! registry {:epoch 3 :nodes [(second nodes)]})
        (assert (unavailable? follow))
        (a/accept! west p external)
        (assert (= prior (:through (r/read! client [] prior nil))))
        (assert (unavailable? follow))
        (println "West now has the calendar edit. Its old query answer is still fenced.")
        (catch-up! "west" west)
        (let [answer (follow)]
          (assert (= {"busy" 1 "free" 0} (get-in answer [:view :counts])))
          (println "Monotonic read from" (:node answer) (get-in answer [:view :counts]))))))
  (finally
    (doseq [c [east west outbox (get views "east") (get views "west")]] (d/close! c))
    (doseq [name ["east" "west" "session" "e-view" "w-view"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
