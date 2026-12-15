(ns datom.restore-audit-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]))

(def p (a/causal-plan "desk" {:hours :counter :team :set :owner :register}))
(def path (store/fresh-path ".restore-audit"))
(defn open [suffix] (d/connect-with (disk/open (str path suffix) {:layout :paged-ranges}) a/schema))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))

(let [src (open "src") dst (open "dst")]
  (try
    (let [first-edit (a/prepare (d/db src) p "one" [["job" :hours :add 1]
                                                    ["job" :team :insert "Ada"]
                                                    ["job" :owner :put "Ada"]])
          _ (a/accept! src p first-edit)
          second-edit (a/prepare (d/db src) p "two" [["job" :hours :add 2]] (:id first-edit))
          _ (a/accept! src p second-edit)
          db (a/snapshot! src p)
          first-row (a/entry db p 1)
          job (fn [attr] (d/entity db [:sync/cell (a/digest [(:version p) "job" attr])]))
          intact (:rows (audit/compare-cut db p))]
      ;; Mutate one part at a time while retaining the visible query answer.
      (doseq [[row field bad reason]
              [[(job :hours) :sync/state 77 :projection-mismatch]
               [(job :team) :sync/state {"Ada" #{(:id second-edit)}} :projection-mismatch]
               [(job :owner) :sync/state {(:id second-edit) "Ada"} :projection-mismatch]
               [first-row :sync/change [] :change-mismatch]
               [first-row :sync/prefix (:version p) :history-mismatch]
               [first-row :sync/id (:version p) :history-mismatch]
               [(d/entity db [:sync/scope "desk"]) :sync/prefix (:version p) :history-mismatch]]]
        (d/transact! src [[:db/add (:db/id row) field bad]])
        (assert (= 3 (:value (a/inspect (d/db src) p "job" :hours))))
        (assert (= reason (refusal #(audit/replay-copy! (d/db src) p dst p))))
        (assert (zero? (:high (a/head (d/db dst) p))))
        (d/transact! src [[:db/add (:db/id row) field (get row field)]])
        (assert (= intact (:rows (audit/compare-cut (d/db src) p)))))
      ;; An orphan can be invisible to the rows query but capture a future upsert.
      (doseq [[attr reason] [[:sync/id :history-mismatch] [:sync/slot :history-mismatch]
                            [:sync/cell :projection-mismatch]]]
        (d/transact! src [[:db/add 8001 attr "orphan"]])
        (assert (= reason (refusal #(audit/compare-cut (d/db src) p))))
        (d/transact! src [[:db/retract 8001 attr "orphan"]]))
      (assert (= 2 (:rewritten (audit/replay-copy! (d/db src) p dst p))))
      (assert (= intact (:rows (audit/compare-cut (a/snapshot! dst p) p)))))
    (finally
      (d/close! src) (d/close! dst)
      (doseq [suffix ["src" "dst"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str path suffix ext))))))
