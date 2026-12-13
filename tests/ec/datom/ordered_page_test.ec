(ns ec.datom.ordered-page-test
  (:require [datom.store :as store]
            [datom.store-ec :as disk]
            [datom.store-durable :as durable]
            [datom.store-ets :as ram]))

(defn check-pages [s]
  (let [entry (fn [k] [k [12 :event/key k 1 true]])
        page (fn [lo cursor hi direction]
               (mapv #(nth % 2) (:datoms (store/ordered-page s lo cursor hi 8 direction))))]
    (assert (= [] (page nil nil nil :desc)))
    (store/put-all s (mapv entry ["a" "c" "d" "e" "g"]))
    (store/-delete s "d")
    (assert (= ["g" "e" "c" "a"] (page nil nil nil :desc)))
    (assert (= ["c" "e" "g"] (page "c" "0" "g" :asc)))
    (assert (= ["e" "c" "a"] (page "a" "z" "e" :desc)))
    (assert (= ["e"] (page "c" "c" "e" :asc)))
    (assert (= ["c"] (page "c" "e" "e" :desc)))
    (assert (= ["c" "a"] (page "a" "d" "g" :desc)))
    (assert (= ["e" "g"] (page "a" "d" "g" :asc)))
    (assert (= [] (page "a" "z" "e" :asc)))
    (doseq [dir [:asc :desc]]
      (let [first-page (store/ordered-page s nil nil nil 1 dir)
            cursor (:last first-page)
            next-page (store/ordered-page s nil cursor nil 1 dir)
            needed (:bytes next-page)
            retry (fn [n] (store/ordered-page s nil cursor nil 8 dir n))
            blocked (retry (dec needed))
            admitted (retry needed)]
        (assert (pos? needed))
        (assert (= [] (:datoms blocked)))
        (assert (nil? (:last blocked)))
        (assert (= 0 (:bytes blocked)))
        (assert (:byte-limited? blocked))
        (assert (false? (:end? blocked)))
        (assert (= (:datoms next-page) (:datoms admitted)))
        (assert (= (:last next-page) (:last admitted)))
        (assert (= needed (:bytes admitted)))
        (assert (:byte-limited? admitted))))))

(let [s (ram/open)]
  (try (check-pages s) (finally (ram/close s)))
  (assert (not (store/-alive? s)))
  (ram/close s))
(let [path (str (ec.sys/env "TMPDIR" "/tmp") "/ec-pages-" (ec.sys/pid) "-" (ec.sys/unique-id))
      s (disk/open path)]
  (try (check-pages s) (finally (disk/close! s) (ec.io.files/rm-rf path))))
(let [s (durable/open-fresh)]
  (try (check-pages s)
       (finally (durable/close! s) (ec.io.files/rm-rf (:path s)))))
:ok
