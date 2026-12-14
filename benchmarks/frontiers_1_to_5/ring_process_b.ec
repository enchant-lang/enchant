(ns bench.ring-process-b
  "Frontier 4.5 Process B: Separate OS process polling live /dev/shm Δ-Ring
   with zero sockets, zero serialization, and Acquire atomic ordering."
  (:require [datom.store.slab :as slab]))

(let [now-us (fn [] (ec.core.time/monotonic-time :microsecond))
      t0 (now-us)
      ring (slab/ring-attach "/dev/shm/ec_delta_ring_test.ring")
      t-att (- (now-us) t0)
      t1 (now-us)
      res (slab/ring-poll! ring 0)
      t-poll (- (now-us) t1)
      first-d (nth (:deltas res) 0)
      last-d (nth (:deltas res) (- (:count res) 1))]
  (println (str "[Process B /dev/shm Δ-Ring] attach=" t-att " us | poll 1,000 deltas=" t-poll " us"
                " | cursor=" (:cursor res) " | count=" (:count res)
                " | first=" first-d " | last=" last-d)))
