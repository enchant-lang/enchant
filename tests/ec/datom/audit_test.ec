(ns datom.audit-test
  (:require [datom :as d] [datom.replica.audit :as audit]
            [datom.replica.attributes :as a] [datom.store.durable :as disk]))
(def path (str (ec.sys/tmp-dir) "/audit-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [suffix]
  (d/connect-with (disk/open (str path suffix) {:layout :paged-ranges}) a/schema))
(def old (a/plan "desk" {:hours :counter :owner :register :contact :set}))
(def next (a/plan "desk-v2" (assoc (:policies old) :stage :register)))
(let [src (open "a") dst (open "b")]
  (try
    (let [base (a/prepare (d/db src) old "start" [["task" :owner :put "A"] ["task" :contact :insert "A"]])
          _ (a/accept! src old base)
          first-cut (d/db src)
          remove-a (a/prepare first-cut old "delete" [["task" :owner :put nil] ["task" :hours :add 2]
                                                        ["task" :contact :remove "A"]])
          change (a/prepare first-cut old "change" [["task" :owner :put "B"] ["task" :hours :add 2]
                                                     ["task" :contact :insert "A"]])
          late (a/prepare first-cut old "late" [["task" :owner :put "C"]])]
      (assert (= 1 (:rewritten (audit/replay-copy! first-cut old dst next))))
      (doseq [e [change remove-a remove-a]]
        (a/accept! src old e)
        (audit/compare-cut (d/db src) old))
      (let [cut (audit/compare-cut (d/db src) old)]
        (assert (= #{["task" :hours 4] ["task" :contact ["A"]]} (:rows cut)))
        (assert (= #{["task" :owner]} (:conflicts cut)))
        (assert (= 3 (count (:parents cut)))))
      (a/accept! src old (a/prepare (d/db src) old "settle" [["task" :owner :put "B"]]))
      (a/accept! src old late)
      (let [db (d/db src)]
        (assert (= 4 (:rewritten (audit/replay-copy! db old dst next))))
        (assert (zero? (:rewritten (audit/replay-copy! db old dst next))))
        (assert (= :conflict (:status (a/inspect (d/db dst) next "task" :owner))))
        (assert (= "A" (:value (a/inspect first-cut old "task" :owner))))
        (let [first-page (a/changes! src old nil 2 4096)
              tail (a/changes! src old (:through first-page) 5 4096)
              apply-one (fn [rows [weight key value]]
                          ((if (pos? weight) conj disj) rows (conj key value)))
              deltas (mapcat :delta (into (:batches first-page) (:batches tail)))
              expected (:rows (audit/compare-cut db old))]
          (assert (= [2 3] (mapv #(count (:batches %)) [first-page tail])))
          (assert (= expected (reduce apply-one #{} deltas)))
          (assert (not= expected (reduce apply-one #{} (filter #(pos? (first %)) deltas))))
          (assert (try (a/changes! src old nil 1 1) false (catch _ true)))
          (assert (try (a/changes! dst next (:through first-page) 2 4096) false
                       (catch e (= :diverged (:kind (ex-data e)))))))
        ;; Corrupt only the private copy. The independent oracle must detect a
        ;; duplicate contribution even if the edit log still looks correct.
        (let [eid (ffirst (d/q '[:find ?e :where [?e :sync/attr :hours]] (d/db dst)))]
          (d/transact! dst [[:db/add eid :sync/value 6]])
          (assert (try (audit/compare-cut (d/db dst) next) false
                       (catch e (= :projection-mismatch (:kind (ex-data e)))))))))
    (finally
      (d/close! src) (d/close! dst)
      (doseq [suffix ["a" "b" "a.blobs" "b.blobs"]] (ec.io.files/rm-rf (str path suffix))))))
