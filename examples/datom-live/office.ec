(ns examples.datom-live.office
  "Each office owns different facts. Both maintain the same private query."
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.change.dbsp.grouped :as g]))

(def policy (a/plan "desk" {:task/owner :register :calendar/status :register}))
(def query (g/plan policy "workload" :task/owner :calendar/status))
(def groups ["free" "busy"])
(defn now [] (ec.core.time/monotonic-time :millisecond))
(defn connect [root name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges :wal-budget 65536}) schema))
(defn open-site [root name]
  {:name name :facts (connect root name r/schema) :view (connect root (str name "-counts") g/schema)})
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
    (assert (:duplicate ((if (:queued-retry site) a/accept! a/retry!) c policy edit)))
    (:id edit)))

(defn local! [site turn edits]
  (commit! site turn edits)
  (refresh! site (dec (* 2 turn))))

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

(defn head [site] (a/head (a/snapshot! (:facts site) policy) policy))

;; An extended run deliberately gives the query worker two edits per page
;; and the repair worker three. Both are restarted with work outstanding.
(defn repair-page!
  ([site peer] (repair-page! site peer 3))
  ([site peer limit]
   (let [name (:name peer) serve (or (:fetch peer) (r/serve (:facts peer) policy name 1))]
     (r/round! (:facts site) policy (fn [_ _] serve) name 1 limit 65536))))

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
  (let [answer (g/read! (:view site) query groups 2)]
    (assert (= 2 (get-in answer [:through :high])))
    (assert (= 1 (:position answer))))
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

(defn recovered-ids [root name expected n]
  (let [site (open-site root name)]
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
