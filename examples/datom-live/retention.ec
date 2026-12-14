(ns example.retention
  (:require [datom :as d] [datom.db :as db] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.replica.repair :as repair] [datom.change.dbsp.grouped :as g]))

;; Each task links to a person. Changing one person's availability moves
;; every linked task between groups, including tasks from offline devices.
(def p (a/causal-plan "work" {:owner :register :availability :register}))
(def q (g/plan p "schedule" :owner :availability))
(def root (store/fresh-path ".retention"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn advance [src view n] (:through (g/advance! src view q n 8192 nil)))
(defn counts [view] (:counts (g/read! view q ["free" "busy"] 5)))
(defn sizes [snapshot]
  (let [rows (db/entities snapshot (mapv (fn [i] [:sync/slot (str "work/" i)]) (range 1 6)))
        total (fn [attr]
                (transduce (map (fn [row] (ec.data.bytes/size (ec.data.bytes/term-encode (get row attr)))))
                           + 0 rows))]
    (assert (= 5 (count rows)))
    [(total :sync/edit) (total :sync/change)]))

(let [src (open "source" repair/schema) dst (open "new" repair/schema)
      plain (open "plain" repair/schema)
      replay (open "replay" repair/schema) slow (open "slow" g/schema)
      fast (open "fast" g/schema) late (open "late" g/schema)]
  (try
    (doseq [[name attr value] [["Ada" :availability "free"] ["mail" :owner "Ada"]
                               ["call" :owner "Ada"] ["Ada" :availability "busy"]
                               ["visit" :owner "Ada"]]]
      (a/accept! src p (a/prepare (d/db src) p (str name "-" value) [[name attr :put value]])))
    (let [db (a/snapshot! src p) cut (a/head db p)
          cursors [(advance src fast 4) (advance src slow 3)]]
      ;; Hold page boundaries and retention constant to isolate the layout.
      (doseq [[target layout] [[plain :plain] [dst :packed]]]
        (audit/rebuild-page! db p cut target 2 cursors layout)
        (assert (:done? (audit/rebuild-page! db p cut target 3 cursors layout))))
      (println "Range checkpoint bytes, plain and packed"
               (mapv (fn [c] (:bytes (disk/compact-ranges! (:store c)))) [plain dst]))
      (let [replacement (a/snapshot! dst p)
            [edits changes] (sizes db) [packed retained] (sizes replacement)]
        (assert (= (second cursors) (a/oldest-cursor replacement p)))
        (assert (= (audit/compare-cut db p) (audit/compare-cut replacement p)))
        (assert (< packed edits))
        (println "Encoded edit bytes" edits "to" packed)
        (println "Retired through slot" (:high (a/oldest-cursor replacement p))
                 "Encoded change bytes" changes "to" retained))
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
      (doseq [c [src dst plain replay slow fast late]] (d/close! c))
      (doseq [s ["source" "new" "plain" "replay" "slow" "fast" "late"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root s ext))))))
