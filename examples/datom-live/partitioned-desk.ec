(ns example.partitioned-desk
  "Private per-person joins. Only checked workload totals reach the reader."
  (:require [examples.datom-live.desk :as desk] [gateway.client :as api]
            [integrations.preview :as access] [datom :as d] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as b] [datom.replica.repair :as repair]
            [datom.change.dbsp.counts :as counts] [datom.change.dbsp.publication :as pub]))

;; Fixed private IDs for this fixture. Ada owns keys 0 and 1, Lin owns
;; 2 and 3. Within each range the two keys mean free and busy.
(def ranges (counts/layout "mock-dispatch" 2))
(def person {"Ada" 0 "Lin" 2})
(def task {"call" 11 "visit" 12 "mail" 13})
(def status {"free" 0 "busy" 1})
(defn inputs [paths links]
  (let [jobs (into [] (mapcat (fn [[job owner]]
                                 (let [k (person owner) id (task job)]
                                   [[k id 1] [(inc k) id 1]]))) links)
        slots (mapv (fn [name] [(+ (person name) (status (last (paths name)))) 0 1]) desk/people)]
    (counts/split-inputs ranges jobs slots)))

(defn materialize [dir workers paths local]
  ;; Only use complete, approved graph results. A partial write can be
  ;; retried by reconciling each partition with the next complete sample.
  (doseq [[start part] (inputs paths (:links local))]
    (let [worker (workers start) prior ((:follow! worker))]
      (assert (zero? (:pending prior)))
      ((:replace! worker) (:pin prior) (:left part) (:right part))))
  (let [cut (pub/read-partitions! ranges [0 1 2 3] (constantly dir)
              (fn [_ plan] ((:follow! (workers (first (:groups plan)))))))
        n (:totals cut)]
    {:counts {"free" (+ (n 0) (n 2)) "busy" (+ (n 1) (n 3))}}))

(def root (str (ec.sys/tmp-dir) "/dispatch-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name schema] (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) schema))
(defn worker [dir cache k]
  (let [plan (counts/partition-plan ranges k)
        token (log/handoff! cache (:stream plan) 0 nil "local")]
    (pub/count-worker dir plan cache token 1 :cpu)))

(let [names ["a" "b" "c"] group (b/count-group "assignments" names 2)
      stores (mapv #(open % b/schema) names)
      tasks (open "tasks" repair/schema) ledger (access/open-ledger)
      ada (open "ada" counts/schema) lin (open "lin" counts/schema)]
  (try
    (doseq [i (range 3)] (b/enroll! (nth stores i) group (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call desk/reply]
      (let [dir (b/directory group (mapv b/local stores names))
            workers {0 (worker dir ada 0) 2 (worker dir lin 2)}
            [host queue deliver!] (desk/channel ledger tasks (partial materialize dir workers))
            read! #(deliver! (queue) nil)
            positions #(mapv (fn [k] (get-in ((:follow! (workers k))) [:pin :position])) [0 2])]
        (desk/approve! ledger host)
        (desk/assign! tasks "first" "call" "Ada")
        (desk/assign! tasks "second" "visit" "Lin")
        (assert (= [[2 1] [1 1]] (:edits (read!))))
        (assert (= [[2 1] [1 1]] (:edits (read!))))
        (assert (= [1 1] (positions)))
        (println "One busy and one free. Repeating the read added no batches.")
        (desk/assign! tasks "third" "mail" "Ada")
        (assert (= [[2 1] [1 2]] (:edits (read!))))
        (assert (= [2 1] (positions)))
        (println "Ada gained a task. Only her partition advanced.")
        (let [stale (queue)]
          (desk/assign! tasks "move" "visit" "Ada")
          (assert (= "clear" (:kind (deliver! stale nil)))))
        (assert (= [[2 0] [1 3]] (:edits (read!))))
        (assert (= [3 2] (positions)))
        (let [waiting (queue)]
          (desk/decide! ledger host desk/calendar :revoke)
          (let [frame (deliver! waiting nil)]
            (assert (= ["clear" []] [(:kind frame) (:edits frame)]))))
        (assert (= 4 @desk/calls))
        (println "Both stale deliveries cleared. Mock People and Calendar calls" @desk/calls)))
    (finally
      (doseq [db (into stores [tasks ledger ada lin])] (d/close! db))
      (ec.io.files/rm-rf root))))
