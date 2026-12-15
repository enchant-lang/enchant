(and
  (= ["ticket" [[1 [[101 1]] [[10 2]] 2] [2 [[102 1]] [[9 1]] 1]]]
     (move-counts ["ticket" [[1 [[101 2]] [[8 1]] [[101 -1]] [[8 -1] [10 2]]]
                             [2 [[102 1]] [] [] [[9 1]]]]]))
  (let [left {0 {:id 0 :slot :am} 1 {:id 1 :slot :am}}
        a (replica "A" 10 :slot left {:am {:value :busy}})
        b1 {:lineage "A" :position 11 :left {} :right {:am {:value :free}}}
        b2 {:lineage "A" :position 12 :left {0 {:id 0 :slot :pm}}
            :right {:am nil :pm {:value :busy}}}
        b (advance a b1)
        c (advance b b2)]
    (and (= :position-mismatch (:error (advance a b2)))
         (= (:left b2) (changes left (get-in c [:state :l-map])))
         (= (:right b2) (changes (:right b1) (get-in c [:state :r-by-k])))
         (= {} (changes left left))
         (= :wrong-lineage (:error (advance b (assoc b2 :lineage "B"))))
         (= [] (:delta (advance b b1)))
         (= 2 (count (:delta a))) (= 4 (count (:delta b)))
         (= 3 (count (:delta c))) (= 1 (count (get-in c [:state :joined])))
         (= :busy (get-in c [:state :joined 0 1 :value]))))
  ;; A calendar slot moves, but the visible group and count do not.
  ;; Its position still advances. A delayed old reply cannot replace it.
  (let [start (replica "appointments" 0 :slot {1 {:slot :am}} {:am {:value :free}})
        b1 {:lineage "appointments" :position 1 :left {1 {:slot :pm}}
            :right {:am nil :pm {:value :free}}}
        next (advance start b1)
        b2 {:lineage "appointments" :position 2 :left {2 {:slot :pm}} :right {}}
        end (advance next b2)]
    (and (= 1 (count (get-in next [:state :joined])))
         (= 2 (count (:delta next)))
         (= [] (:delta (advance next b1)))
         (= :position-mismatch (:error (advance end b1)))
         (= 2 (count (get-in end [:state :joined])))))
  (let [moved (group-step [2 "free"] [[-1 "free"] [1 "busy"] [1]] {})
        cancelled (group-step [3 "busy"] [[-1] [-1 "busy"] [1 "free"]] (second moved))]
    (and (= {:error :invalid-state} (group-step [-1 nil] [] {}))
         (= {:error :invalid-group} (group-step [2 nil] [[1 nil]] {}))
         (= [[3 "busy"] {"free" -2 "busy" 3}] moved)
         (= [[2 "free"] {}] cancelled)
         (= {:error :negative-support} (group-step [0 nil] [[-1]] {}))
         (= {:error :wrong-retraction} (group-step [1 "busy"] [[-1 "free"]] {}))
         (= {:error :duplicate-group} (group-step [1 "busy"] [[1 "free"]] {}))
         (= {:error :invalid-weight} (group-step [1 nil] [[0]] {})))))
