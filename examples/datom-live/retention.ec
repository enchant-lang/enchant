(ns example.retention
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.replica.repair :as repair] [datom.dbsp.grouped :as g]))

;; Each task links to a person. Changing one person's availability moves
;; every linked task between groups, including tasks from offline devices.
(def p (a/causal-plan "work" {:owner :register :availability :register}))
(def q (g/plan p "schedule" :owner :availability))
(def root (store/fresh-path ".retention"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn advance [src view n] (:through (g/advance! src view q n 8192 nil)))
(defn counts [view] (:counts (g/read! view q ["free" "busy"] 5)))
(defn change-bytes [db]
  (transduce (map (fn [i] (ec.data.bytes/size (ec.data.bytes/term-encode
                                               (:sync/change (a/entry db p i))))))
             + 0 (range 1 6)))

(let [src (open "source" repair/schema) dst (open "new" repair/schema)
      replay (open "replay" repair/schema) slow (open "slow" g/schema)
      fast (open "fast" g/schema) late (open "late" g/schema)]
  (try
    (doseq [[name attr value] [["Ada" :availability "free"] ["mail" :owner "Ada"]
                               ["call" :owner "Ada"] ["Ada" :availability "busy"]
                               ["visit" :owner "Ada"]]]
      (a/accept! src p (a/prepare (d/db src) p (str name "-" value) [[name attr :put value]])))
    (let [db (a/snapshot! src p) cut (a/head db p)
          cursors [(advance src fast 4) (advance src slow 3)]]
      (audit/rebuild-page! db p cut dst 2 cursors)
      (assert (:done? (audit/rebuild-page! db p cut dst 3 cursors)))
      (let [replacement (a/snapshot! dst p)]
        (assert (= (second cursors) (a/oldest-cursor replacement p)))
        (println "Retired through slot" (:high (a/oldest-cursor replacement p))
                 "Encoded change bytes" (change-bytes db) "to" (change-bytes replacement)))
      (doseq [view [slow fast]]
        (assert (= cut (advance dst view 5)))
        (assert (= {"free" 0 "busy" 3} (counts view))))
      (println "Both saved views caught up" (counts slow))
      ;; A new view cannot skip the first three changes. Replay the retained
      ;; edits to an empty store using the ordinary private repair protocol.
      (assert (= :resnapshot-required
                 (try (advance dst late 5) (catch e (:kind (ex-data e))))))
      (let [serve (repair/serve dst p "new" 1)]
        (assert (zero? (:pending (repair/round! replay p (fn [_ _] serve) "new" 1 5 65536)))))
      (assert (= cut (advance replay late 5)))
      (assert (= (counts slow) (counts late)))
      (println "A new reader recovered by replay" (counts late)))
    (finally
      (doseq [c [src dst replay slow fast late]] (d/close! c))
      (doseq [s ["source" "new" "replay" "slow" "fast" "late"] ext ["" ".blobs"]]
        (ec.io.fs/rm-rf (str root s ext))))))
