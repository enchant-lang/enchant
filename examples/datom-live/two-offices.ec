(ns example.two-offices
  "Each office owns different facts. Both maintain the same private query."
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.dbsp.grouped :as g]))

(def root (store/fresh-path ".offices"))
(def policy (a/plan "desk" {:task/owner :register :calendar/status :register}))
(def query (g/plan policy "workload" :task/owner :calendar/status))
(def groups ["free" "busy"])
(defn now [] (ec.lang.time/monotonic-time :millisecond))
(defn connect [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges :wal-budget 65536}) schema))
(defn office [name]
  {:name name :facts (connect name r/schema) :view (connect (str name "-counts") g/schema)})
(defn close! [site]
  (d/close! (:view site))
  (d/close! (:facts site)))
(defn refresh! [site n]
  (g/advance! (:facts site) (:view site) query 32 65536 nil)
  (:counts (g/read! (:view site) query groups n)))

(defn commit! [site turn edits]
  (let [c (:facts site) nonce (str (:name site) "-" turn)
        edit (a/prepare (d/db c) policy nonce edits)
        receipt (a/accept! c policy edit)]
    (assert (not (:duplicate receipt)))
    (assert (:duplicate (a/accept! c policy edit)))
    (:id edit)))

(defn local! [site turn edits]
  (commit! site turn edits)
  (refresh! site (dec (* 2 turn))))

(defn pull! [site peer turn]
  (let [name (:name peer) serve (r/serve (:facts peer) policy name 1)
        tick (r/service (:facts site) policy (fn [] [[name 1]]) (fn [_ _] serve) 32 65536)
        rows (tick 0)]
    (assert (:caught-up (r/progress nil rows)) (str rows))
    (refresh! site (* 2 turn))))

(defn both [f g]
  (let [left (Task/async f) right (Task/async g)]
    [(Task/await left 120000) (Task/await right 120000)]))

;; Independent reference for each local cut. A missing side of the join
;; contributes nothing until the first exchange.
(defn owner [i] (if (odd? i) "Ada" "Bo"))
(defn ada-status [i] (if (<= (mod (dec i) 4) 1) "free" "busy"))
(defn opposite [status] (if (= status "free") "busy" "free"))
(defn counts [task-turn calendar-turn]
  (let [empty-counts {"free" 0 "busy" 0} status (ada-status calendar-turn)]
    (if (zero? (min task-turn calendar-turn)) empty-counts
      (assoc empty-counts (if (= "Ada" (owner task-turn)) status (opposite status)) 1))))

(defn tasks [i] [["job" :task/owner :put (owner i)]])
(defn calendars [i]
  [["Ada" :calendar/status :put (ada-status i)]
   ["Bo" :calendar/status :put (opposite (ada-status i))]])

(defn round! [east west i]
  (let [start (now)
        local (both #(local! east i (tasks i)) #(local! west i (calendars i)))
        split (now)
        copy (Task/async #(disk/compact-ranges! (:store (:facts east))))
        results (both #(pull! east west i) #(pull! west east i))
        _ (Task/await copy 30000)
        expected (counts i i)]
    (assert (= [(counts i (dec i)) (counts (dec i) i)] local))
    (assert (= [expected expected] results))
    (println i :during-partition local :after-repair expected
             :write-and-project-ms (- split start) :repair-project-and-compact-ms (- (now) split))
    expected))

(defn exercise! [from n]
  (let [east (office "east") west (office "west")]
    (try
      (reduce (fn [_ i] (round! east west i)) nil (range from (inc n)))
      (finally (close! east) (close! west)))))

(defn head [site] (a/head (a/snapshot! (:facts site) policy) policy))

;; An extended run deliberately gives the query worker two edits per page
;; and the repair worker three. Both are restarted with work outstanding.
(defn repair-page! [site peer]
  (let [name (:name peer) serve (r/serve (:facts peer) policy name 1)]
    (r/round! (:facts site) policy (fn [_ _] serve) name 1 3 65536)))

(defn project-page! [site n until]
  (let [step (g/advance! (:facts site) (:view site) query 2 65536 nil until)
        i (get-in step [:through :high])
        local (min n i) remote (- i local)
        expected (if (= "east" (:name site)) (counts local remote) (counts remote local))
        answer (g/read! (:view site) query groups i)]
    (assert (= expected (:counts answer)))
    (assert (= (:through step) (:through answer)))
    (assert (= (- (:high until) i) (:pending step)))
    (when (zero? (:pending step)) (assert (= until (:through step))))
    step))

(defn prepare-backlog! [site n edits]
  (doseq [i (range 1 (inc n))] (commit! site i (edits i)))
  (let [cut (head site)]
    (assert (= n (:high cut)))
    (assert (= (- n 2) (:pending (project-page! site n cut))))
    cut))

(defn resume! [site peer n cut]
  ;; First finish the old answer, although the source already has newer
  ;; edits. The first three remote edits and local query cursor survived.
  (assert (= (+ n 3) (:high (head site))))
  (loop [before 2]
    (let [step (project-page! site n cut) i (get-in step [:through :high])]
      (assert (< before i))
      (when (pos? (:pending step)) (recur i))))
  (println (:name site) "finished requested source position" n)
  (let [pages (loop [after 3 k 1]
                (let [row (repair-page! site peer)]
                  (assert (< after (:through row) (inc (* 2 n))))
                  (if (pos? (:pending row)) (recur (:through row) (inc k)) (inc k))))
        end (head site)]
    (assert (= (* 2 n) (:high end)))
    (loop [before n]
      (let [step (project-page! site n end) i (get-in step [:through :high])]
        (assert (< before i))
        (when (pos? (:pending step)) (recur i))))
    pages))

(defn backlog! [n]
  (let [start (now)
        cuts (let [east (office "east") west (office "west")]
               (try
                 (let [cuts (both #(prepare-backlog! east n tasks) #(prepare-backlog! west n calendars))
                       rows (both #(repair-page! east west) #(repair-page! west east))]
                   (assert (every? #(and (= 3 (:through %)) (pos? (:pending %))) rows))
                   cuts)
                 (finally (close! east) (close! west))))
        restart (now) east (office "east") west (office "west")]
    (try
      (let [copy (Task/async #(disk/compact-ranges! (:store (:facts east))))
            pages (both #(resume! east west n (first cuts)) #(resume! west east n (second cuts)))]
        (Task/await copy 30000)
        (println :edits (* 2 n) :repair-pages pages :before-restart-ms (- restart start)
                 :resume-and-compact-ms (- (now) restart))
        (counts n n))
      (finally (close! east) (close! west)))))

(defn recovered-ids [name expected n]
  (let [site (office name)]
    (try
      (assert (= expected (:counts (g/read! (:view site) query groups n))))
      (let [end (head site)]
        (loop [cursor nil ids #{}]
          (let [page (a/changes! (:facts site) policy cursor 8 65536 end)
                seen (into ids (map :id) (:batches page))]
            (assert (= (count seen) (get-in page [:through :high])))
            (if (= (:through page) end)
              (do (assert (= n (count seen)))
                  (assert (= expected (refresh! site n)))
                  seen)
              (recur (:through page) seen)))))
      (finally (close! site)))))

(try
  (let [lag (case (ec.sys/env "DATOM_BACKLOG") "5" 5 "32" 32 nil)
        n (or lag (if (= "8" (ec.sys/env "DATOM_ROUNDS")) 8 2))
        half (quot n 2)
        expected (if lag (backlog! n)
                   (do (exercise! 1 half)
                       (println "Reopening both offices and resuming their durable cursors.")
                       (exercise! (inc half) n)))]
    (assert (= (recovered-ids "east" expected (* 2 n))
               (recovered-ids "west" expected (* 2 n))))
    (println "Both durable views survived restart. Duplicate edits counted once."))
  (finally
    (doseq [name ["east" "west"] suffix ["" ".blobs" "-counts" "-counts.blobs"]]
      (ec.io.fs/rm-rf (str root name suffix)))))
