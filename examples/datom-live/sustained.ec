(ns example.sustained
  "Keep editing during repair. Check each local answer before asking for convergence."
  (:require [datom.store :as store] [datom.store.durable :as disk]
            [examples.datom-live.writer-time :as timing]
            [datom.change.dbsp.grouped :as g] [examples.datom-live.office :as o]))

(def root (store/fresh-path ".sustained"))
(def rounds (if (= "64" (ec.sys/env "DATOM_ROUNDS")) 64 4))
(def limit (case (ec.sys/env "DATOM_REPAIR") "fixed" 3 "wide" 8 [3 8]))
(def half (quot rounds 2))
;; Alternate one and three edits so the last owner changes every round.
(defn authored [i] (- (* 2 i) (mod i 2)))

(defn write! [site edits i]
  (mapv (fn [j]
          (let [start (o/now)]
            (o/commit! site j (edits j))
            (- (o/now) start)))
        (range (inc (authored (dec i))) (inc (authored i)))))

(defn exchange [east west]
  [(Task/async #(o/repair-page! east west limit)) (Task/async #(o/repair-page! west east limit))])

(defn finish [jobs] (mapv #(Task/await % 120000) jobs))

;; Each peer sends its own edits in order, interleaved with echoes of ours.
;; Only distinct admissions advance the local head.
(defn check! [site n project?]
  (let [cut (o/head site) remote (- (:high cut) n)
        expected (if (= "east" (:name site)) (o/counts n remote) (o/counts remote n))]
    (assert (<= 0 remote n))
    (when project?
      (loop [previous -1]
        (let [step (g/advance! (:facts site) (:view site) o/query 4 65536 nil cut)
              i (get-in step [:through :high])]
          (assert (< previous i))
          (if (pos? (:pending step)) (recur i) (assert (= cut (:through step)))))))
    (let [answer (g/read! (:view site) o/query o/groups (:high cut))]
      (assert (= cut (:through answer)))
      (assert (= expected (:counts answer))))
    (- n remote)))

(defn round! [east west i]
  (let [offline (or (= i half) (= 1 (mod i 8)))
        copy (when (or (= i half) (zero? (mod i 8)))
               (Task/async #(disk/compact-ranges! (:store (:facts east)))))
        writers [(Task/async #(write! east o/tasks i)) (Task/async #(write! west o/calendars i))]
        pulls (if offline [] (exchange east west))
        times (finish writers)
        pages (finish pulls)
        _ (when copy (Task/await copy 120000))
        lag (mapv #(check! % (authored i) true) [east west])]
    (when (= i half) (assert (every? pos? lag)))
    {:lag (apply max lag) :times (into [] (mapcat identity) times) :pages (count pages)}))

(defn drain! [east west]
  (let [start (o/now) n (authored rounds)]
    (loop [i 1]
      (assert (<= i (inc (* 2 rounds))))
      (let [pages (finish (exchange east west))
            lag (mapv #(check! % n true) [east west])]
        (if (every? #(= (* 2 n) (:through %)) pages)
          (do (assert (= [0 0] lag))
              (doseq [p (finish (exchange east west))]
                (assert (and (= (* 2 n) (:through p)) (zero? (:pending p)) (empty? (:changes p)))))
              (println :drain-rounds i :drain-and-confirm-ms (- (o/now) start)))
          (recur (inc i)))))))

(defn phase! [from to]
  (let [queued? (= "1" (ec.sys/env "DATOM_QUEUED_RETRY"))
        east (assoc (o/open-site root "east") :queued-retry queued?)
        west (assoc (o/open-site root "west") :queued-retry queued?)]
    (try
      (when (> from 1)
        (doseq [site [east west]] (assert (pos? (check! site (authored half) false)))))
      (let [rows (mapv #(round! east west %) (range from (inc to)))]
        (when (= to rounds) (drain! east west))
        rows)
      (finally (o/close! east) (o/close! west)))))

(defn percentiles [times]
  (let [xs (vec (sort times)) n (count xs)]
    (mapv #(nth xs (dec (quot (+ (* n %) 99) 100))) [50 95 99 100])))

(try
  (let [start (o/now)
        work #(into (phase! 1 half) (phase! (inc half) rounds))
        [rows samples] (if (= "1" (ec.sys/env "DATOM_TIMINGS")) (timing/run! work) [(work) nil])
        elapsed (- (o/now) start)
        times (into [] (mapcat :times) rows)
        n (authored rounds) expected (o/counts n n)]
    (assert (= (* 2 n) (count times)))
    (when samples (timing/report samples (* 2 n) percentiles))
    (assert (= (o/recovered-ids root "east" expected (* 2 n))
               (o/recovered-ids root "west" expected (* 2 n))))
    (when (= 64 rounds)
      ;; Compare before the next disconnection, with both authors active.
      ;; A gap smaller than the number of new edits per author proves
      ;; every pre-reconnect edit has arrived in both directions.
      (let [window (mapv :lag (subvec rows half (+ half 8)))
            added (- (authored (+ half 8)) (authored (inc half)))]
        (println :max-missing-either-office-rounds-33-to-40 window)
        (when (vector? limit)
          (assert (< (apply min (rest window)) (first window)))
          (assert (< (peek window) added)))))
    (println :limit limit :retry-mode (if (= "1" (ec.sys/env "DATOM_QUEUED_RETRY")) :queued :receipt)
             :rounds rounds :edits (count times) :write-and-retry-ms-p50-p95-p99-max (percentiles times)
             :peak-missing (transduce (map :lag) max 0 rows)
             :missing-before-drain (:lag (peek rows)) :live-pulls (transduce (map :pages) + 0 rows)
             :total-ms elapsed :edits-per-second (quot (* 1000 (count times)) (max 1 elapsed))))
  (finally
    (doseq [name ["east" "west"] suffix ["" ".blobs" "-counts" "-counts.blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
