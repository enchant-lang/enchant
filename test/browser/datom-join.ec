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
