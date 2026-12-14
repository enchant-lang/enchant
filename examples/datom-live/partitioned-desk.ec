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

(def dashboard (pub/cut-plan ranges [0 1 2 3]))
(defn materialize [results expected dir route paths local]
  ;; Only use complete, approved graph results. A partial write can be
  ;; retried by reconciling each partition with the next complete sample.
  (let [cut (pub/publish-cut! results dashboard expected (constantly dir) route
              (inputs paths (:links local)))
        n (:totals cut)]
    {:counts {"free" (+ (n 0) (n 2)) "busy" (+ (n 1) (n 3))}}))

(def root (str (ec.sys/tmp-dir) "/dispatch-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name schema] (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) schema))
(defn locate [caches live bases]
  ;; One serial dispatcher in this example. Each site provisions a
  ;; fresh fenced stream once and keeps its own cache across requests.
  (fn [site dir plan]
    (let [key [site (first (:groups plan))]]
      (or (get @live key)
          (let [cache (caches site)
                token (log/handoff! cache (:stream plan) 0 nil site)
                base (pub/seed-counts! dir plan cache token 16)
                worker (pub/count-worker dir plan cache token 1 :cpu)]
            (swap! bases assoc key (:position base))
            (swap! live assoc key worker)
            worker)))))

(let [names ["a" "b" "c"] group (b/count-group "assignments" names 2)
      stores (mapv #(open % b/schema) names)
      board (b/cut-group "dashboard" names)
      outputs (mapv #(open (str "board-" %) b/schema) names)
      tasks (open "tasks" repair/schema) ledger (access/open-ledger)
      west (open "west" counts/schema) east (open "east" counts/schema)]
  (try
    (doseq [i (range 3)] (b/enroll! (nth stores i) group (nth names i)))
    (doseq [i (range 3)] (b/enroll! (nth outputs i) board (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call desk/reply]
      (let [dir (b/directory group (mapv b/local stores names))
            live (atom {}) bases (atom {})
            resolve! (locate {"west" west "east" east} live bases)
            both (pub/worker-router ["west" "east"] resolve! 1)
            route (atom both)
            results (b/directory board (mapv b/local outputs names))
            latest #(pub/published-cut! results dashboard)
            expected (atom nil)
            [host stage deliver!] (desk/channel ledger tasks
                                    (fn [paths local] (materialize results @expected dir @route paths local)))
            ;; Capture the dashboard version before sampling any source.
            queue (fn [] (reset! expected (latest)) (stage))
            read! #(deliver! (queue) nil)
            positions #(mapv (fn [k] (get-in (@route dir (counts/partition-plan ranges k)) [:pin :position])) [0 2])]
        (desk/approve! ledger host)
        (desk/assign! tasks "first" "call" "Ada")
        (desk/assign! tasks "second" "visit" "Lin")
        (assert (= [[2 1] [1 1]] (:edits (read!))))
        (assert (= [[2 1] [1 1]] (:edits (read!))))
        (assert (= [1 1] (positions)))
        (assert (= 1 (:revision (latest))))
        (println "One busy and one free. Repeating the read added no batches.")
        (desk/assign! tasks "third" "mail" "Ada")
        (assert (= [[2 1] [1 2]] (:edits (read!))))
        (assert (= [2 1] (positions)))
        (println "Ada gained a task. Only her partition advanced.")
        (let [stale (queue)]
          (desk/assign! tasks "move" "visit" "Ada")
          (assert (= "clear" (:kind (deliver! stale nil)))))
        (let [before (latest) visited (atom 0)]
          (reset! route (fn [d p]
                          (when (= 2 (swap! visited inc))
                            ;; One range has changed. A separate reader
                            ;; must still see the whole previous result.
                            (assert (= before (latest))))
                          (both d p)))
          (assert (= [[2 0] [1 3]] (:edits (read!))))
          (assert (= 2 @visited))
          (assert (= [2 3] [(:revision before) (:revision (latest))]))
          (println "During the move readers saw revision two. Both sides appeared together at three."))
        (reset! route both)
        (assert (= [3 2] (positions)))
        (assert (= {["west" 0] 0 ["east" 2] 0} @bases))
        (reset! route (pub/worker-router ["east"] resolve! 1))
        (assert (= [[2 0] [1 3]] (:edits (read!))))
        (assert (= 2 (get @bases ["east" 0])))
        (desk/assign! tasks "return" "mail" "Lin")
        (assert (= [[2 1] [1 2]] (:edits (read!))))
        (reset! route both)
        (assert (= [[2 1] [1 2]] (:edits (read!))))
        (assert (= [4 3] (positions)))
        (println "East recovered Ada from batch two. West returned and caught up without another write.")
        (let [waiting (queue)]
          (desk/decide! ledger host desk/calendar :revoke)
          (let [frame (deliver! waiting nil)]
            (assert (= ["clear" []] [(:kind frame) (:edits frame)]))))
        (assert (= 4 @desk/calls))
        (println "Both stale deliveries cleared. Mock People and Calendar calls" @desk/calls)))
    (finally
      (doseq [db (into (into stores outputs) [tasks ledger west east])] (d/close! db))
      (ec.io.files/rm-rf root))))
