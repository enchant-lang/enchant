(ns example.rebuild
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]))

(def root (store/fresh-path ".rebuild"))
(def p (a/causal-plan "shifts" {:hours :counter}))
(defn open [suffix]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) a/schema))
(defn add! [c i]
  (a/accept! c p (a/prepare (d/db c) p (str i) [["task" :hours :add 1]])))
(defn page! [source cut]
  ;; No cursor file. A replacement process discovers its progress on open.
  (let [dst (open "-new")]
    (try
      (let [r (audit/rebuild-page! source p cut dst 4)]
        (println "Copied" (:written r) "edits. Durable through" (get-in r [:through :high]))
        (:done? r))
      (finally (d/close! dst)))))

(let [src (open "-live")]
  (try
    (doseq [i (range 10)] (add! src i))
    (let [source (a/snapshot! src p) cut (a/head source p)
          cursor (:through (a/changes! src p nil 3 8192))]
      (assert (not (page! source cut)))
      ;; The original remains writable. Resume the old cut using a newer basis.
      (add! src 10)
      (let [later (a/snapshot! src p)]
        (assert (not (page! later cut)))
        (assert (page! later cut))
        (assert (page! later (a/head later p)))
        (let [dst (open "-new")]
          (try
            (let [db (a/snapshot! dst p)
                  changes (a/changes! dst p cursor 16 8192)]
              (assert (= changes (a/changes! src p cursor 16 8192)))
              (assert (= 11 (:value (a/inspect db p "task" :hours))))
              (println "Resumed after edit 3 and recovered" (count (:batches changes)) "changes.")
              (println "State history rows before and after"
                       (d/count-datoms (d/history later) :aevt :sync/state)
                       (d/count-datoms (d/history db) :aevt :sync/state)))
            (finally (d/close! dst))))))
    (finally
      (d/close! src)
      (doseq [s ["-live" "-new"] ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root s ext))))))
