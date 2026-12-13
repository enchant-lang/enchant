;; src/ec/dev/build/watch.ec — Pure-Enchant DBSP Incremental Workspace Watcher & Loom Reporter.
;; Uses `ec.dev.build.tasks/scan-tree-stat` (Linux dirfd/getdents64/statx) + `ec.dev.check.verify.incremental`
;; (DBSP Z-Set delta engine) to verify ONLY changed `.ec` files in O(|Δ|) microseconds.
(ns ^:native ec.dev.build.watch
  (:require [ec.dev.build.tasks :as tasks]
            [ec.dev.check.verify.incremental :as incv]
            [ui.render.engine.surface.targets :as tui]))

(defn new-watcher
  "Create a DBSP incremental workspace watcher state."
  []
  {:mtimes {}
   :verify (incv/new-state)})

(defn scan-and-verify
  "Scan `root` for `.ec` files, read ONLY files whose `(mtime, size)` changed since the
   last pass, and apply an O(|Δ|) DBSP Z-set verification delta."
  [watcher root]
  (let [entries (filterv #(ec.str/ends-with? (:name %) ".ec")
                         (tasks/scan-tree-stat root))
        prev-mt (:mtimes watcher)
        curr-mt (reduce (fn [m e] (assoc m (:path e) [(:mtime e) (:size e)])) {} entries)
        ;; Collect changed/added files
        changed (reduce
                  (fn [acc e]
                    (let [p (:path e)
                          sig [(:mtime e) (:size e)]]
                      (if (= (get prev-mt p) sig)
                        acc
                        (let [content (ec.io.fs/read p)]
                          (if (string? content) (assoc acc p content) acc)))))
                  {}
                  entries)
        ;; Collect deleted files (retract -1 from DBSP Z-set)
        deleted (reduce-kv
                  (fn [acc p _]
                    (if (contains? curr-mt p) acc (assoc acc p nil)))
                  changed
                  prev-mt)
        next-v (incv/apply-delta (:verify watcher) deleted)]
    {:mtimes curr-mt
     :verify next-v
     :scanned (count entries)
     :reverified (:reverified next-v)
     :findings (incv/active-findings next-v)}))

(defn watch-view
  "Build a Loom Hiccup summary view for a `scan-and-verify` pass."
  [root res dt-us]
  (let [fs (:findings res)]
    [:div {:look [:stack :gap :tight]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :heading :tone (if (empty? fs) :success :warning)}}
       (if (empty? fs) "✓ DBSP WATCH" "⚠ DBSP WATCH")]
      [:span {:look {:type :mono}} root]
      [:span {:look {:ink :muted}}
       (str "files=" (:scanned res)
            " reverified=" (:reverified res)
            " findings=" (count fs)
            " (" dt-us " us)")]]
     (for [f (take 10 fs)]
       [:row {:look [:row :gap :tight]}
        [:span {:look {:tone :warning :type :mono}} (str "[" (:rule f) "]")]
        [:span {:look {:ink :muted}} (str "(" (:fn f) ")")]
        [:span {} (:message f)]])]))

(defn print-watch-pass!
  [root res dt-us]
  (tui/print-tui! (watch-view root res dt-us) {:palette :workstation}))
