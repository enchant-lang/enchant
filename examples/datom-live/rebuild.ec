(ns example.rebuild
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]))

(def root (store/fresh-path ".rebuild"))
(def p (a/causal-plan "shifts" {:hours :counter :note :register}))
(defn open [suffix]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) a/schema))
(def note (when (= "1" (ec.sys/env "DATOM_LARGE_PAGES"))
            (reduce (fn [s _] (str s s)) "shifts " (range 14))))
(defn add! [c i]
  ;; The last atomic edit replaces all five large notes together.
  (let [ops (cond-> [["task" :hours :add 1]]
              (and note (< i 5)) (conj [(str i) :note :put note])
              (and note (= i 10)) (into (map (fn [k] [(str k) :note :put "done"])) (range 5)))]
    (a/accept! c p (a/prepare (d/db c) p (str i) ops))))
(defn page! [source cut]
  ;; No cursor file. A replacement process discovers its progress on open.
  (let [dst (open "-new")]
    (try
      (let [r (audit/rebuild-page! source p cut dst 4)]
        (println "Page size" (:bytes r) "bytes. Edits copied" (:written r)
                 "Durable through" (get-in r [:through :high]))
        (:done? r))
      (finally (d/close! dst)))))

(let [src (open "-live")]
  (try
    (doseq [i (range 10)] (add! src i))
    (let [source (a/snapshot! src p) cut (a/head source p)
          cursor (:through (a/changes! src p nil 3 1048576))]
      (assert (not (page! source cut)))
      ;; The original remains writable. Resume the old cut using a newer basis.
      (add! src 10)
      (let [later (a/snapshot! src p)]
        ;; Large edits can shorten any page. Only :done? marks completion.
        (loop [] (when-not (page! later cut) (recur)))
        (assert (page! later (a/head later p)))
        (let [dst (open "-new")]
          (try
            (let [db (a/snapshot! dst p)
                  changes (a/changes! dst p cursor 16 1048576)]
              (assert (= (a/head later p) (:through changes)))
              (assert (= changes (a/changes! src p cursor 16 1048576)))
              (assert (= 11 (:value (a/inspect db p "task" :hours))))
              (when note
                (doseq [k (range 5)]
                  (assert (= "done" (:value (a/inspect db p (str k) :note)))))
                (println "Replaced five 112 KiB notes in one edit."))
              (println "Resumed after edit 3 and recovered" (count (:batches changes)) "changes.")
              (println "State history rows before and after"
                       (d/count-datoms (d/history later) :aevt :sync/state)
                       (d/count-datoms (d/history db) :aevt :sync/state)))
            (finally (d/close! dst))))))
    (finally
      (d/close! src)
      (doseq [s ["-live" "-new"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str root s ext))))))
