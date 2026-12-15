(ns example.two-offices
  "Each office owns different facts. Both maintain the same private query."
  (:require [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.repair :as r]
            [examples.datom-live.office :refer [open-site close! now policy tasks calendars counts
                                               local! refresh! prepare-backlog! repair-page! resume! recovered-ids]]))

(def root (store/fresh-path ".offices"))
(defn office [name] (open-site root name))

(defn pull! [site peer turn]
  (let [name (:name peer) serve (r/serve (:facts peer) policy name 1)
        tick (r/service (:facts site) policy (fn [] [[name 1]]) (fn [_ _] serve) 32 65536)
        rows (tick 0)]
    (assert (:caught-up (r/progress nil rows)) (str rows))
    (refresh! site (* 2 turn))))

(defn both [f g]
  (let [left (Task/async f) right (Task/async g)]
    [(Task/await left 120000) (Task/await right 120000)]))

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

(try
  (let [lag (case (ec.sys/env "DATOM_BACKLOG") "5" 5 "32" 32 nil)
        n (or lag (if (= "8" (ec.sys/env "DATOM_ROUNDS")) 8 2))
        half (quot n 2)
        expected (if lag (backlog! n)
                   (do (exercise! 1 half)
                       (println "Reopening both offices and resuming their durable cursors.")
                       (exercise! (inc half) n)))]
    (assert (= (recovered-ids root "east" expected (* 2 n))
               (recovered-ids root "west" expected (* 2 n))))
    (println "Both durable views survived restart. Duplicate edits counted once."))
  (finally
    (doseq [name ["east" "west"] suffix ["" ".blobs" "-counts" "-counts.blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
