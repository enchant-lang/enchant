(ns datom.concurrent-test
  (:require [datom :as d] [datom.replica.concurrent :as p]
            [datom.store-durable :as disk] [ec.runtime.cluster :as wire]))
(def path (str (ec.sys/tmp-dir) "/concurrent-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) p/schema))
(defn refused? [kind f]
  (try (f) false (catch e (= kind (:kind (ex-data e))))))
(defn envelope [e] (wire/decode-wire (wire/encode-wire e)))
(defn after [key & events] {:key key :heads (vec (sort (map :id events)))})
(defn exercise [c key order]
  (let [base (p/edit (after key) "init" "open")
        a (p/edit (after key base) "a" "paid")
        b (p/edit (after key base) "b" nil)
        late (p/edit (after key base) "late" "pending")
        choice (p/edit (after key a b) "decision" "review")
        removed (p/edit (after key choice late) "delete" nil)]
    (assert (refused? :behind #(p/accept! c key choice)))
    (assert (refused? :invalid-envelope #(p/accept! c "another" base)))
    (assert (refused? :invalid-envelope #(p/accept! c key (assoc base :value "tampered"))))
    (assert (= :absent (:status (p/snapshot! c key))))
    (p/accept! c key base)
    (doseq [idx order]
      (let [e (nth [a b late] idx)]
        (p/accept! c key (envelope e))
        (p/accept! c key e)))
    (assert (= (:heads (after key a b late)) (:heads (p/snapshot! c key))))
    ;; A resolution issued by a peer unaware of the late branch must leave it live.
    (p/accept! c key choice)
    (let [v (p/snapshot! c key [(:id base)])]
      (assert (= :conflict (:status v)))
      (assert (= (:heads (after key choice late)) (:heads v)))
      (assert (= #{"review" "pending"} (set (:values v)))))
    (p/accept! c key removed)
    (let [t (d/basis-t (d/db c))]
      (doseq [e [base a b choice removed late]] (p/accept! c key e))
      (assert (= t (d/basis-t (d/db c)))))
    (assert (= :deleted (:status (p/snapshot! c key))))))

(try
  (let [c (open)]
    (try
      (doseq [order [[0 1 2] [1 0 2] [2 0 1] [2 1 0] [1 2 0] [0 2 1]]]
        (exercise c (apply str order) order))
      (let [k "stream" a (p/edit (after k) "first" "a")
            b (p/edit (after k a) "second" "b")
            c1 (p/edit (after k b) "third" "c")
            events (zipmap (map :id [a b c1]) [a b c1])
            src {:heads [(:id c1)] :fetch #(envelope (get events %))}]
        (assert (refused? :invalid-envelope #(p/pull! c k (assoc src :fetch (fn [_] a)))))
        (assert (= :absent (:status (p/snapshot! c k))))
        (assert (= ["c"] (:values (p/pull! c k src))))
        (assert (= ["c"] (:values (p/pull! c k (assoc src :fetch (fn [_] (assert false))))))))
      (disk/checkpoint! (:store c))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (assert (= :deleted (:status (p/snapshot! c "012"))))
      (assert (= #{["stream" "c"]}
                 (d/q '[:find ?k ?v :where [?e :concurrent/key ?k] [?e :concurrent/value ?v]] (d/db c))))
      (finally (d/close! c))))
  (finally (ec.io.fs/rm-rf path) (ec.io.fs/rm-rf (str path ".blobs"))))
