(ns datom.rebuild-test
  (:require [datom :as d] [datom.db :as db] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.replica.repair :as r]))

(def p (a/causal-plan "desk" {:status :register :team :set :hours :counter}))
(def root (store/fresh-path ".rebuild"))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn at [c] (a/head (d/db c) p))
(defn seed! [src]
  (let [base (a/prepare (d/db src) p "base" [["job" :hours :add 1] ["job" :status :put "open"]
                                             ["job" :team :insert "Ada"]])
        id (:id (a/accept! src p base))
        first-db (a/snapshot! src p)
        left (a/prepare first-db p "left" [["job" :status :put "busy"]
                                           ["job" :team :remove "Ada"]] id)
        right (a/prepare first-db p "right" [["job" :status :put "free"]
                                             ["job" :team :insert "Ada"]] id)]
    (a/accept! src p left)
    (a/accept! src p right)
    (a/accept! src p (a/prepare (d/db src) p "end" [["job" :hours :add 3]
                                                    ["job" :status :put nil]] (:id right)))
    (a/accept! src p (a/prepare (d/db src) p "again" [["job" :status :put "new"]
                                                      ["job" :team :remove "Ada"]]))
    base))

(defn lost! [db cut]
  (let [dst (open "new") sync store/sync!]
    (try
      (assert (= :invalid-page (refused #(audit/rebuild-page! db p cut dst 65))))
      (assert (= :unexpected-cut (refused #(audit/rebuild-page! db p (assoc cut :prefix "wrong") dst 1))))
      (with-redefs [store/sync! (fn [s]
                                  (sync s)
                                  (when (= 2 (:high (at dst)))
                                    (throw (ex-info "lost reply" {:kind :lost}))))]
        (assert (= :lost (refused #(audit/rebuild-page! db p cut dst 2)))))
      (finally (d/close! dst)))))

(defn check! [src db cut base]
  (let [dst (open "new")]
    (try
      (assert (= 2 (:high (at dst))))
      (assert (= 1 (:written (audit/rebuild-page! db p cut dst 1))))
      (assert (= :conflict (:status (a/inspect (d/db dst) p "job" :status))))
      (assert (= ["Ada"] (:value (a/inspect (d/db dst) p "job" :team))))
      (assert (= #{["job" :status]} (:conflicts (audit/compare-cut (d/db dst) p))))
      (disk/checkpoint! (:store dst))
      (assert (:done? (audit/rebuild-page! db p cut dst 64)))
      (let [t (d/basis-t (d/db dst))]
        (assert (zero? (:written (audit/rebuild-page! db p cut dst 2))))
        (assert (:duplicate (a/accept! dst p base)))
        (assert (= t (d/basis-t (d/db dst)))))
      (assert (= (audit/compare-cut db p) (audit/compare-cut (a/snapshot! dst p) p)))
      (doseq [i (range 1 6)]
        (let [cursor {:high i :prefix (a/prefix-at db p i)}]
          (assert (= (a/changes! src p cursor 8 32768) (a/changes! dst p cursor 8 32768)))))
      (finally (d/close! dst)))))

(defn faults! [db cut]
  (let [dst (open "fault") entities db/entities
        other (a/prepare (d/db dst) p "other" [["job" :hours :add 10]])]
    (try
      (with-redefs [db/entities (fn [s refs]
                                  (let [rows (entities s refs)]
                                    (if (= [[:sync/slot "desk/2"]] refs)
                                      [(assoc (first rows) :sync/change [])] rows)))]
        (assert (= :change-mismatch (refused #(audit/rebuild-page! db p cut dst 3)))))
      (assert (zero? (:high (at dst))))
      (with-redefs [db/entities (fn [s refs]
                                  (when (= [[:sync/slot "desk/2"]] refs) (a/accept! dst p other))
                                  (entities s refs))]
        (assert (= :destination-changed (refused #(audit/rebuild-page! db p cut dst 3)))))
      (assert (= :divergent-copy (refused #(audit/rebuild-page! db p cut dst 1))))
      (assert (= 10 (:value (a/inspect (d/db dst) p "job" :hours))))
      (finally (d/close! dst)))))

(let [src (open "source")]
  (try
    (let [base (seed! src) db (a/snapshot! src p) cut (a/head db p)]
      (lost! db cut)
      (check! src db cut base)
      (faults! db cut))
    (finally
      (d/close! src)
      (doseq [s ["source" "new" "fault"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str root s ext))))))
