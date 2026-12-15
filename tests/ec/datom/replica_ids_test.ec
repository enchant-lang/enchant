(ns datom.replica-ids-test
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.repair :as repair]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.change.dbsp.grouped :as g]))

(def p (a/plan "desk" {:owner :register :calendar :register}))
(def q (g/plan p "bycalendar" :owner :calendar))
(def root (store/fresh-path ".replica-ids"))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn edit! [c nonce ops]
  (:id (a/accept! c p (a/prepare (d/db c) p nonce ops))))
(defn pull! [from label to]
  (let [f (repair/serve from p label 1)]
    (loop [left 8]
      (assert (pos? left))
      (let [page (repair/round! to p (fn [_ _] f) label 1 1 8192)]
        (when (pos? (:pending page)) (recur (dec left)))))))
(defn check! [c v floor expected]
  (let [result (g/advance! c v q 8 65536 nil)]
    (assert (zero? (:pending result)))
    (assert (= expected (:counts (g/read-after! c v q ["free" "busy"] floor))))))
(defn cell [c id] (:db/id (d/entity (d/db c) [:sync/id id])))
(defn run! [reopen?]
  (let [x (open "x" repair/schema) y (open "y" repair/schema)
        vx (open "vx" g/schema) vy (open "vy" g/schema)]
    (try
      (if reopen?
        (do
          (pull! x "x" y)
          (pull! y "y" x)
          (doseq [[c v] [[x vx] [y vy]]]
            (assert (= 4 (:high (a/head (d/db c) p))))
            (assert (zero? (:visited (g/advance! c v q 8 65536 nil))))
            (check! c v [] {"free" 0 "busy" 1})))
        (do
          ;; Disposable fixture only. Both the source and materialized view
          ;; cross the allocation boundary without creating a million rows.
          (doseq [db [x vx]]
            (store/-put (:store db) conn/ENTITY-COUNTER-KEY (dec conn/FIRST-TX)))
          (let [initial (edit! x "initial" [["task" :owner :put "Ada"]
                                            ["Ada" :calendar :put "free"]
                                            ["Bo" :calendar :put "busy"]])]
            (pull! x "x" y)
            (assert (>= (cell x initial) conn/FIRST-HIGH-ENTITY))
            (assert (< (cell y initial) conn/FIRST-TX))
            (doseq [[c v] [[x vx] [y vy]]]
              (check! c v [initial] {"free" 1 "busy" 0}))
            (let [left (edit! x "left" [["task" :owner :put "Ada"]])
                  right (edit! y "right" [["task" :owner :put "Bo"]])]
              (pull! y "y" x)
              (pull! x "x" y)
              (doseq [[c v] [[x vx] [y vy]]]
                (assert (= :conflict (:status (a/inspect (d/db c) p "task" :owner))))
                (check! c v [left right] {"free" 0 "busy" 0}))
              (let [review (edit! x "review" [["task" :owner :put "Bo"]])]
                (pull! x "x" y)
                (doseq [[c v] [[x vx] [y vy]]]
                  (check! c v [left right review] {"free" 0 "busy" 1})))))))
      (assert (= (:rows (audit/compare-cut (d/db x) p)) (:rows (audit/compare-cut (d/db y) p))))
      (finally (doseq [c [x y vx vy]] (d/close! c))))))
(try
  (run! false)
  (run! true)
  (finally
    (doseq [name ["x" "y" "vx" "vy"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
