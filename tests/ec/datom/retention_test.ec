(ns datom.retention-test
  (:require [datom :as d] [datom.change.current :as current] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit] [datom.replica.repair :as repair]))

(def p (a/causal-plan "desk" {:hours :counter :team :set :owner :register}))
(def root (store/fresh-path ".retention"))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) a/schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn cursor [db i] {:high i :prefix (a/prefix-at db p i)})
(defn changes [c after] (a/changes! c p after 16 32768))

;; Exhaust every contiguous window up to one page. Also check pivots
;; near the admission ceiling without constructing that many records.
(defn check-window [high retired]
  (let [reads (volatile! 0)
        db {:high high :retired retired :reads reads}]
    (assert (= {:high retired :prefix (str retired)} (a/oldest-cursor db p)))
    (assert (<= @reads 27))))
(let [receipt (ec.io.crypto/sha256 (ec.data.bytes/term-encode ["receipt"]))]
  (with-redefs [a/head (fn [db _] db)
                a/prefix-at (fn [_ _ i] (str i))
                current/lookup-fields
                (fn [db [_ slot] _]
                  (let [i (parse-long (subs slot 5))]
                    (assert (<= 1 i (:high db)))
                    (vswap! (:reads db) inc)
                    {:sync/change (if (<= i (:retired db)) receipt [])}))]
    (doseq [n (range 65) i (range (inc n))] (check-window n i))
    (doseq [i [0 1 49999999 50000000 99999999 100000000]] (check-window 100000000 i))))

(defn start! [db cut saved]
  (let [dst (open "new") copy (fn [xs] (audit/rebuild-page! db p cut dst 2 xs :packed))]
    (try
      (assert (= :invalid-layout (refused #(audit/rebuild-page! db p cut dst 2 nil :other))))
      (assert (= :empty-packed-history (refused #(audit/rebuild-page! db p (cursor db 0) dst 2 nil :packed))))
      (assert (= :missing-consumers (refused #(copy []))))
      ;; Even a consumer at genesis cannot mask a fork or a future cursor.
      (doseq [bad [(assoc saved :prefix (:prefix cut)) (assoc cut :high 6) nil]]
        (assert (= :unverified-cut (refused #(copy [(cursor db 0) bad])))))
      (assert (zero? (:high (a/head (d/db dst) p))))
      (assert (= (cursor db 2) (:through (copy [cut saved]))))
      (assert (= :retention-mismatch (refused #(copy [(cursor db 1)]))))
      (assert (= :retention-mismatch (refused #(copy nil))))
      (disk/checkpoint! (:store dst))
      (finally (d/close! dst)))))

(defn resume! [src db cut saved first-edit offline]
  (let [dst (open "new") full (open "full") copy (open "copy")]
    (try
      (assert (= :layout-mismatch (refused #(audit/rebuild-page! db p cut dst 3 [saved cut]))))
      (assert (:done? (audit/rebuild-page! db p cut dst 3 [saved cut] :packed)))
      (let [request [(repair/endpoint p "desk" 1) 0 (:version p) 5 32768]]
        (assert (= ((repair/serve src p "desk" 1) request)
                   ((repair/serve dst p "desk" 1) request))))
      (let [r (a/snapshot! dst p [(:id first-edit)])]
        (assert (= :packed (:layout (a/tip r p))))
        (assert (= first-edit (a/event r (:id first-edit))))
        (assert (= saved (a/oldest-cursor r p)))
        (let [ids (mapv (fn [i] (:sync/id (a/entry r p i))) [3 2 1])
              floor (vec (mapcat identity (repeat 12 ids)))
              missing (assoc floor 16 (a/digest ["missing"]))]
          (assert (a/check-cut! r p saved floor))
          (assert (= cut (a/head (a/snapshot! dst p floor) p)))
          (assert (= :behind (refused #(a/check-cut! r p saved missing))))
          (assert (= :behind (refused #(a/snapshot! dst p missing))))
          (assert (= :behind (refused #(a/check-cut! r p saved [(:sync/id (a/entry r p 4))])))))
        (assert (= (audit/compare-cut db p) (audit/compare-cut r p)))
        (assert (= (changes src saved) (changes dst saved)))
        (doseq [after [nil (cursor db 2)]]
          (assert (= :resnapshot-required (refused #(changes dst after)))))
        ;; A compact copy preserves the same window. A full rebuild
        ;; reconstructs the old deltas from immutable edit identities.
        (audit/compact-copy! r p cut copy)
        (assert (= saved (a/oldest-cursor (d/db copy) p)))
        (assert (= :copy-mismatch (refused #(audit/compact-copy! db p cut copy))))
        (assert (:done? (audit/rebuild-page! r p cut full 5)))
        (assert (= (cursor db 0) (a/oldest-cursor (d/db full) p)))
        (assert (= :packed (:layout (a/tip (d/db copy) p))))
        (assert (= :plain (:layout (a/tip (d/db full) p))))
        (assert (= (changes src nil) (changes full nil)))
        ;; Same history and current projection, wrong receipt on slot two.
        (let [row (a/entry r p 2) other (:sync/change (a/entry r p 1))]
          (d/transact! dst [[:db/add (:db/id row) :sync/change other]])
          (assert (= :change-mismatch (refused #(audit/compare-cut (d/db dst) p))))
          (d/transact! dst [[:db/add (:db/id row) :sync/change (:sync/change row)]])))
      (assert (:duplicate (a/accept! dst p first-edit)))
      (a/accept! dst p offline)
      (assert (:duplicate (a/accept! dst p offline)))
      (a/accept! src p offline)
      (let [latest (a/snapshot! dst p [(:id offline)])]
        (assert (tuple? (:sync/edit (d/entity latest [:sync/id (:id offline)]))))
        (assert (= saved (a/oldest-cursor latest p)))
        (assert (= 12 (:value (a/inspect latest p "job" :hours))))
        (assert (= :conflict (:status (a/inspect latest p "job" :owner))))
        (assert (= ["Ada"] (:value (a/inspect latest p "job" :team))))
        (assert (= (changes src saved) (changes dst saved)))
        (assert (= (audit/compare-cut (d/db src) p) (audit/compare-cut latest p)))
        (d/transact! dst [[:db/add (:db/id (a/entry latest p 2)) :sync/edit (a/stored-edit :packed first-edit)]])
        (assert (= :history-mismatch (refused #(a/entry (d/db dst) p 2)))))
      (finally (doseq [c [dst full copy]] (d/close! c))))))

(let [src (open "src")]
  (try
    (let [first-edit (a/prepare (d/db src) p "open" [["job" :hours :add 1] ["job" :team :insert "Ada"]
                                                     ["job" :owner :put "Ada"]])
          parent (:id (a/accept! src p first-edit))
          offline (a/prepare (d/db src) p "offline" [["job" :hours :add 7] ["job" :team :remove "Ada"]
                                                      ["job" :owner :put "Bob"]] parent)]
      (a/accept! src p (a/prepare (d/db src) p "move" [["job" :owner :put "Eve"]
                                                       ["job" :team :insert "Ada"]] parent))
      (doseq [i [1 1 2]]
        (a/accept! src p (a/prepare (d/db src) p (str (:high (a/head (d/db src) p)))
                                    [["job" :hours :add i]])))
      (let [db (a/snapshot! src p) cut (a/head db p) saved (cursor db 3)]
        (start! db cut saved)
        (resume! src db cut saved first-edit offline)))
    (finally
      (d/close! src)
      (doseq [s ["src" "new" "full" "copy"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root s ext))))))
