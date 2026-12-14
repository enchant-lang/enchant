(ns example.hot-key
  (:require [datom :as d] [datom.replica.concurrent :as peer]
            [datom.store.durable :as disk]))

;; One task changes many times. A client carries the hash of its last edit
;; and asks for an answer at least that recent, even after a deletion.
(def path (str (ec.sys/tmp-dir) "/hot-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def task "task-42")
(defn us [] (ec.core.time/monotonic-time :microsecond))

(let [c (d/connect-with (disk/open path {:layout :paged-ranges}) peer/schema)]
  (try
    (loop [i 1 previous (peer/snapshot! c task)]
      (let [value (when-not (= i 64) (str "revision-" i))
            edit (peer/edit previous (str i) value)
            id (peer/accept! c task edit)
            start (us)
            answer (peer/snapshot! c task [id])
            elapsed (- (us) start)]
        (assert (= [id] (:heads answer)))
        (assert (= [value] (:values answer)))
        (when (contains? #{16 64 192} i)
          ;; Compare against a full entity read on the same unchanged store.
          (let [begin (us)
                row (d/entity (d/db c) [:concurrent/key task])
                full (- (us) begin)]
            (assert (= (:heads answer) (:concurrent/heads row)))
            (assert (= value (:concurrent/value row)))
            (println i "edits" (:status answer) "verified read (us)" elapsed
                     "full entity (us)" full)))
        (when (< i 192) (recur (inc i) answer))))
    (finally
      (d/close! c)
      (ec.io.files/rm-rf path)
      (ec.io.files/rm-rf (str path ".blobs")))))
