(ns datom.compact-copy-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.replica.repair :as r] [datom.change.dbsp.grouped :as g]))

(def root (store/fresh-path ".compact-copy"))
(def p (a/causal-plan "desk" {:owner :register :status :register :hours :counter :team :set}))
(def q (g/plan p "schedule" :owner :status))
(defn with-store [suffix schema f]
  (let [c (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema)]
    (try (f c) (finally (d/close! c)))))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn counts [view n] (:counts (g/read! view q ["free" "busy"] n)))
(defn history [c] (d/count-datoms (d/history (d/db c)) :aevt :sync/state))

(defn rehearse [src view]
  (let [first-edit (a/prepare (d/db src) p "start" [["job" :owner :put "Ada"]
                                                    ["Ada" :status :put "free"]
                                                    ["job" :hours :add 1] ["job" :team :insert "Ada"]])
        parent (:id (a/accept! src p first-edit))
        first-db (a/snapshot! src p)
        first-cut (a/head first-db p)
        offline (a/prepare first-db p "offline" [["job" :hours :add 5] ["job" :team :insert "Ada"]] parent)]
    (g/advance! src view q 1 8192 nil)
    (assert (= {"free" 1 "busy" 0} (counts view 1)))
    (a/accept! src p (a/prepare first-db p "next" [["job" :hours :add 2] ["job" :team :remove "Ada"]
                                                  ["Ada" :status :put "busy"]] parent))
    (let [db (a/snapshot! src p) cut (a/head db p)]
      ;; A DBSP view pinned inside a coalesced transaction must still see
      ;; the second slot's withdrawal and assertion in order.
      (with-store "paged" r/schema
        (fn [other]
          (with-store "paged-view" g/schema
            (fn [reader]
              (assert (= first-cut (:through (g/advance! src reader q 1 8192 nil))))
              (assert (:done? (audit/rebuild-page! db p cut other 2)))
              (assert (= cut (:through (g/advance! other reader q 1 8192 nil))))
              (assert (= {"free" 0 "busy" 1} (counts reader 2)))))))
      ;; Another local writer wins while the source is being checked.
      ;; Its update must survive, with no imported suffix.
      (with-store "race" r/schema
        (fn [other]
          (let [check audit/compare-cut
                edit (a/prepare (d/db other) p "race" [["job" :hours :add 100]])]
            (with-redefs [audit/compare-cut (fn [snapshot policy]
                                              (a/accept! other p edit)
                                              (check snapshot policy))]
              (assert (= :destination-changed (refusal #(audit/compact-copy! db p cut other)))))
            (assert (= 1 (:high (a/head (d/db other) p))))
            (assert (= 100 (:value (a/inspect (d/db other) p "job" :hours)))))))
      (with-store "dst" r/schema
        (fn [dst]
          (assert (= :unexpected-cut (refusal #(audit/compact-copy! db p first-cut dst))))
          (assert (zero? (:high (a/head (d/db dst) p))))
          ;; A failed sync can mean the commit already happened. Lose the
          ;; reply after durability, reopen and verify without another write.
          (let [sync store/sync!]
            (with-redefs [store/sync! (fn [s]
                                        (sync s)
                                        (when (= cut (a/head (d/db dst) p))
                                          (throw (ex-info "lost reply" {:kind :lost}))))]
              (assert (= :lost (refusal #(audit/compact-copy! db p cut dst))))))
          (assert (= cut (a/head (d/db dst) p)))
          (disk/checkpoint! (:store dst))))
      (with-store "dst" r/schema
        (fn [dst]
          (let [basis (d/basis-t (d/db dst))]
            (assert (zero? (:written (audit/compact-copy! db p cut dst))))
            (assert (= basis (d/basis-t (d/db dst)))))
          (assert (= :divergent-copy (refusal #(audit/compact-copy! first-db p first-cut dst))))
          (assert (< (history dst) (history src)))
          (assert (= (a/changes! src p nil 8 8192) (a/changes! dst p nil 8 8192)))
          (assert (= cut (:through (g/advance! dst view q 1 8192 nil))))
          (assert (= {"free" 0 "busy" 1} (counts view 2)))
          (assert (:duplicate (a/accept! dst p first-edit)))
          (a/accept! dst p offline)
          (let [new (a/snapshot! dst p [parent (:id offline)])]
            (assert (= 8 (:value (a/inspect new p "job" :hours))))
            (assert (= ["Ada"] (:value (a/inspect new p "job" :team))))
            (assert (= 9 (count (:operations (audit/compare-cut new p)))))))))))

(defn check-limit [src dst]
  (let [large (reduce (fn [text _] (str text text)) "x" (range 16))]
    (doseq [i (range 6)]
      (a/accept! src p (a/prepare (d/db src) p (str "big-" i)
                         [["job" :owner :put (str i large)]])))
    (let [db (a/snapshot! src p) basis (d/basis-t (d/db dst))]
      (assert (= :copy-limit (refusal #(audit/compact-copy! db p (a/head db p) dst))))
      (assert (= basis (d/basis-t (d/db dst))))
      (loop [n 0]
        (let [r (audit/rebuild-page! db p (a/head db p) dst 64)
              end (+ n (:written r))]
          (assert (<= 1 (:bytes r) 1048576))
          (assert (< n end))
          (when (zero? n) (assert (< end 6)))
          (assert (= end (get-in r [:through :high]) (:high (a/head (d/db dst) p))))
          (assert (= (= end 6) (:done? r)))
          (when-not (:done? r) (recur end))))
      (assert (= (a/head db p) (a/head (d/db dst) p)))
      (assert (= (a/changes! src p nil 8 1048576) (a/changes! dst p nil 8 1048576))))))

(defn wide-edit [src dst width]
  ;; A small edit can touch more than a MiB of existing register state.
  (let [value (reduce (fn [x _] (str x x)) "abcdefg" (range 14))
        keys (mapv str (range width))]
    (doseq [k keys]
      (a/accept! src p (a/prepare (d/db src) p k [[k :owner :put value]])))
    (let [db (a/snapshot! src p) cut (a/head db p)]
      (loop []
        (when-not (:done? (audit/rebuild-page! db p cut dst 64)) (recur)))
      (a/accept! src p (a/prepare db p "clear" (mapv (fn [k] [k :owner :put "free"]) keys)))
      (let [later (a/snapshot! src p) basis (d/basis-t (d/db dst))]
        (if (= 5 width)
          (let [result (audit/rebuild-page! later p (a/head later p) dst 64)
                changes (a/changes! dst p cut 1 1048576)]
            (assert (and (:done? result) (= 1 (:written result)) (<= 1 (:bytes result) 1048576)))
            (assert (= (inc basis) (d/basis-t (d/db dst))))
            (assert (= changes (a/changes! src p cut 1 1048576)))
            (assert (= 10 (count (:delta (first (:batches changes))))))
            (doseq [k keys] (assert (= "free" (:value (a/inspect (d/db dst) p k :owner))))))
          (do
            (assert (= :copy-limit (refusal #(audit/rebuild-page! later p (a/head later p) dst 64))))
            (assert (= basis (d/basis-t (d/db dst))))
            (assert (= cut (a/head (d/db dst) p)))))))))

(defn clean! [suffixes]
  (doseq [suffix suffixes ext ["" ".blobs"]]
    (ec.io.files/rm-rf (str root suffix ext))))

(try
  (with-store "src" r/schema (fn [src] (with-store "view" g/schema #(rehearse src %))))
  (finally (clean! ["src" "view" "dst" "race" "paged" "paged-view"])))

(doseq [check [check-limit #(wide-edit %1 %2 5) #(wide-edit %1 %2 10)]]
  (try
    (with-store "big" a/schema (fn [src] (with-store "empty" a/schema #(check src %))))
    (finally (clean! ["big" "empty"]))))
