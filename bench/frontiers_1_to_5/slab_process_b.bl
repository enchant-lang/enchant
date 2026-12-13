(ns bench.slab-process-b
  "Frontier 4 Process B: Separate OS process attaching a shared mmap columnar slab
   with 0 bytes copied and 0 us JSON/EDN parsing.")

(let [now-us (fn [] (ec.core.time/monotonic-time :microsecond))
      t0 (now-us)
      sid (ec.slab/attach "/tmp/ec_frontier4_test.slab")
      t-attach (- (now-us) t0)
      info (ec.slab/info sid)
      t1 (now-us)
      s (ec.slab/sum-where sid :score [:status :open :active true])
      t-query (- (now-us) t1)]
  (println (str "[Process B mmap attach] attach=" (/ t-attach 1000.0) " ms"
                " | query-50k=" (/ t-query 1000.0) " ms"
                " | rows=" (:rows info)
                " | cols=" (:cols info)
                " | bytes=" (:bytes info)
                " | zero-copy=" (:zero-copy info)
                " | sum=" s)))
