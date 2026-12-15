(ns durable.rebuild
  (:require [datom :as d] [datom.db :as db] [datom.store.durable :as disk] [datom.store :as store]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]))

(def root (ec.sys/env "STORE_DIR"))
(def p (a/causal-plan "shift" {:hours :counter}))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) a/schema))

(let [src (open "/live") dst (open "/replacement")]
  (try
    (if (= "start" (ec.sys/env "PHASE"))
      (do
        (doseq [i (range 6)]
          (a/accept! src p (a/prepare (d/db src) p (str i) [["job" :hours :add 1]])))
        (let [db (a/snapshot! src p) sync store/sync!]
          (with-redefs [store/sync! (fn [st]
                                      (sync st)
                                      (when (= 3 (:high (a/head (d/db dst) p)))
                                        (ec.io.files/write (str root "/synced") "ok")
                                        (ec.system.process/sleep 60000)))]
            (audit/rebuild-page! db p (a/head db p) dst 3))))
      (let [db (a/snapshot! src p) cut (a/head db p)
            start (a/head (a/snapshot! dst p) p) entities db/entities]
        (assert (= 6 (:high cut)))
        (assert (= 3 (:high start)))
        (assert (= 3 (:value (a/inspect (d/db dst) p "job" :hours))))
        (with-redefs [d/entity (fn [& _] (throw (ex-info "unbounded entity cache" {})))
                      db/entities (fn [s refs]
                                    (assert (contains? #{"shift/4" "shift/5" "shift/6"}
                                                       (second (first refs))))
                                    (entities s refs))]
          (let [r (audit/rebuild-page! db p cut dst 3)]
            (assert (and (:done? r) (= 3 (:written r)) (= cut (:through r))))))
        (assert (= (a/changes! src p nil 8 8192) (a/changes! dst p nil 8 8192)))
        (assert (= (audit/compare-cut db p) (audit/compare-cut (d/db dst) p)))))
    (finally (d/close! dst) (d/close! src))))
