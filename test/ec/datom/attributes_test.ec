(ns datom.attributes-test
  (:require [datom :as d] [datom.replica.audit :as audit] [datom.replica.attributes :as a] [datom.store-durable :as disk]
            [ec.dev.check.verify.model :as model]))
(def p (a/plan "ops" {:score :counter :link :set :stage :register}))
(def q '[:find ?s ?a ?v :where [?e :sync/subject ?s] [?e :sync/attr ?a] [?e :sync/value ?v]])
(defn law [order]
  (let [path (str (ec.sys/tmp-dir) "/attrs-" (ec.sys/pid) "-" (ec.sys/unique-id))
        open (fn [] (d/connect-with (disk/open path {:layout :paged-ranges}) a/schema))]
    (try
      (let [c (open)]
        (try
          (let [start (a/prepare (d/db c) p "first" [["1" :link :insert "old"]])
                _ (a/accept! c p start)
                shared (a/snapshot! c p)
                edits (mapv (fn [i] (a/prepare shared p (str i)
                                      [["1" :score :add i] ["1" :stage :put (str i)]
                                       ["1" :link (if (= 2 i) :insert :remove) "old"]])) [1 2 3])]
            (assert (try (a/prepare shared p "x" [["1" :score :add 1] ["2" :bad :put "A"]])
                         false (catch _ true)))
            (assert (try (a/prepare shared p "x" [["1" :score :add 1000001]]) false (catch _ true)))
            (assert (try (a/snapshot! c (a/plan "ops" {:score :register})) false (catch _ true)))
            (loop [done [] pending order visible (d/q q shared)]
              (when (seq pending)
                (let [i (first pending) e (nth edits (dec i))
                      r (a/accept! c p e) replay (a/accept! c p e)
                      now (conj done i) db (a/snapshot! c p [(:id e)])
                      rows (reduce (fn [s [sign [id attr] value]]
                                     ((if (= 1 sign) conj disj) s [id attr value])) visible (:delta r))
                      oracle (cond-> #{["1" :score (reduce + 0 now)]
                                       ["1" :link (if (some #{2} now) ["old"] [])]}
                               (= 1 (count now)) (conj ["1" :stage (str i)]))]
                  (assert (:duplicate replay))
                  (assert (empty? (:delta replay)))
                  (assert (= oracle rows (d/q q db) (:rows (audit/compare-cut db p))))
                  (recur now (rest pending) rows))))
            (disk/checkpoint! (:store c)))
          (finally (d/close! c))))
      (let [c (open)]
        (try
          (let [db (a/snapshot! c p)]
            (assert (= :conflict (:status (a/inspect db p "1" :stage))))
            (assert (= 6 (:value (a/inspect db p "1" :score))))
            (assert (= 4 (:high (a/head db p))))
            true)
          (finally (d/close! c))))
      (finally (ec.io.fs/rm-rf path) (ec.io.fs/rm-rf (str path ".blobs"))))))
(def orders [[1 2 3] [1 3 2] [2 1 3] [2 3 1] [3 1 2] [3 2 1]])
(let [result (model/forall (model/gen-elements orders) law {})]
  (when-not (= :proven-bounded (:modality result)) (law (:witness result)))
  (assert (= 6 (:tried result))))
