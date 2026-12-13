(ns ec.runtime.table-take-test)

(let [t (ec.table/new-anon "attempts")
      old (tuple "state" 1 {:verifier "old"})
      fresh (tuple "state" 99 {:verifier "new"})]
  (try
    (ec.table/put t "state" old)
    (ec.table/put t "state" fresh)
    (assert (nil? (ec.table/take t "state" old)))
    (assert (= fresh (ec.table/take t "state" fresh)))
    (assert (nil? (ec.table/take t "state")))
    (ets/insert t (tuple "a" 10))
    (ets/insert t (tuple "b" 20))
    (assert (= 1 (ets/match_delete t (tuple "a" :_))))
    (assert (= (list (tuple "b" 20)) (ets/take t "b")))
    (assert (empty? (ets/take t "b")))
    (finally (ec.table/drop t))))
