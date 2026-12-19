(ns vc.system
  "Supervised live `evc` component topology powered by Enchant's `rig`!

   Declares the native SHA-256 object store, durable Datom repository owner, and
   optional native `inotify` watcher as fault-tolerant `:value` component fibers
   in a Rig blueprint. Concurrent CLI, MCP, and multi-agent callers communicate
   with the repository via serialized `rig/ask` RPC — and new subsystems (remote
   sync, Git bridge, CI hooks, UI projectors) can be added dynamically."
  (:require [rig]
            [datom :as d]
            [vc.store :as store]
            [vc.repo :as repo]
            [vc.dag :as dag]
            [vc.logic :as evc-logic]
            [vc.worktree :as wt]
            [vc.push :as push]))

;; ── Rig Component Lifecycle Handlers ────────────────────────────────────────

(defn start-object-store [cfg _inputs]
  (store/open (:evc-dir cfg)))

(defn handle-object-store [st msg]
  (let [[op & args] (if (vector? msg) msg [msg])]
    (case op
      :store  st
      :blob   (store/read-blob st (first args))
      :commit (store/read-commit st (first args))
      :tree   (store/read-tree st (first args))
      (throw (ex-info (str "vc.system :object-store unknown msg: " op) {:op op})))))

(defn stop-object-store [_st]
  :stopped)

(defn start-datom-repo [cfg inputs]
  (let [root (:root cfg)
        st (rig/ask (:object-store inputs) [:store])
        r (if (:init? cfg)
            (:repo (repo/init! root {:git? (boolean (:git? cfg))
                                     :max-commits (or (:max-commits cfg) 2000)}))
            (repo/open root {:wc-id (or (:wc-id cfg) "default")
                             :sync-git? (boolean (:sync-git? cfg))}))]
    (assoc r :store st :status-cache (atom nil))))

(defn handle-datom-repo [r msg]
  (let [[op & args] (if (vector? msg) msg [msg])
        invalidate! (fn [] (reset! (:status-cache r) nil))]
    (case op
      :root       (:root r)
      :status     (let [st (repo/status r)]
                    (reset! (:status-cache r) st)
                    st)
      :status-cached (or @(:status-cache r)
                         (let [st (repo/status r)]
                           (reset! (:status-cache r) st)
                           st))
      :snapshot!  (do (invalidate!) (repo/snapshot! r))
      :log        (repo/log r (or (first args) "all()") (or (second args) 30))
      :diff       (repo/diff r (or (first args) "@"))
      :describe!  (do (invalidate!) (repo/describe! r (or (first args) "@") (or (second args) "")))
      :new!       (do (invalidate!) (repo/new! r (or (first args) ["@"]) (or (second args) "")))
      :commit!    (do (invalidate!) (repo/commit! r (or (first args) "")))
      :edit!      (do (invalidate!) (repo/edit! r (first args)))
      :squash!    (do (invalidate!) (repo/squash! r (or (first args) "@") (second args)))
      :abandon!   (do (invalidate!) (repo/abandon! r (or (first args) "@")))
      :rebase!    (do (invalidate!) (repo/rebase! r (first args) (second args) (or (nth args 2 nil) {})))
      :merge!     (do (invalidate!) (repo/merge! r (first args)))
      :push-wave! (do (invalidate!) (push/apply-push-wave! r (first args) (second args)))
      :export-git! (repo/export-git! r (or (first args) {}))
      :sync-git!  (do (invalidate!) (repo/sync-git! r (or (first args) {})))
      :bookmarks  (repo/bookmarks r)
      :bookmark-set! (do (invalidate!) (repo/bookmark-set! r (first args) (or (second args) "@")))
      :op-log     (repo/op-log r (or (first args) 25))
      :undo!      (do (invalidate!) (repo/undo! r))
      :op-restore! (do (invalidate!) (repo/op-restore! r (first args)))
      :attest!    (repo/attest! r (or (first args) "@") (second args) (nth args 2) (or (nth args 3 nil) ""))
      :workspace-list (repo/workspace-list r)
      :workspace-add! (repo/workspace-add! r (first args) (second args) (or (nth args 2 nil) "@"))
      :revset     (dag/topo-sort (d/db (:conn r)) (dag/eval-revset (d/db (:conn r)) (first args) (:wc-id r)))
      :query      (dag/run-datalog (d/db (:conn r)) (first args))
      :invariants (evc-logic/verify-invariants (d/db (:conn r)))
      :culprits   (evc-logic/find-culprits (d/db (:conn r)) (or (first args) :tests))
      :paths      (evc-logic/find-paths (d/db (:conn r)) (first args) (second args))
      :merge-plan (evc-logic/conflict-free-plan (d/db (:conn r)) (first args) (:wc-id r))
      (throw (ex-info (str "vc.system :datom-repo unknown msg: " op) {:op op})))))

(defn stop-datom-repo [r]
  (repo/close! r)
  :stopped)

(defn start-watcher [cfg inputs]
  (let [root (rig/ask (:datom-repo inputs) [:root])
        w (wt/watch-repo! root)]
    {:watcher w :root root :repo-addr (:datom-repo inputs) :dirty-events (atom 0)}))

(defn handle-watcher [st msg]
  (let [[op & args] (if (vector? msg) msg [msg])]
    (case op
      :status-fast (let [evs (wt/poll-watch (:watcher st) 0)]
                     (if (seq evs)
                       (do (swap! (:dirty-events st) + (count evs))
                           (rig/ask (:repo-addr st) [:status] 30000))
                       ;; O(1) zero-scan fast path when inotify reports 0 FS events!
                       (rig/ask (:repo-addr st) [:status-cached] 30000)))
      :poll! (let [evs (wt/poll-watch (:watcher st) (or (first args) 0))]
               (when (seq evs)
                 (swap! (:dirty-events st) + (count evs))
                 (rig/ask (:repo-addr st) [:snapshot!]))
               {:events evs :total-dirty @(:dirty-events st)})
      :dirs  (count (:dirs (:watcher st)))
      (throw (ex-info (str "vc.system :watcher unknown msg: " op) {:op op})))))

(defn stop-watcher [st]
  (wt/close-watch! (:watcher st))
  :stopped)

;; ── Blueprint Builder & Public System API ───────────────────────────────────

(defn blueprint
  "Build a pure-data Rig blueprint for an `evc` repository at `root`.
   Pass `{:watch? true}` to include the native Linux `inotify` watcher component,
   or merge additional components dynamically before calling `rig/apply!`."
  ([root] (blueprint root {}))
  ([root {:keys [init? git? watch? wc-id sync-git? extra]
          :or {init? false git? false watch? false wc-id "default" sync-git? false extra {}}}]
   (let [abs-root (str (ec.io.files/expand-path root))
         evc-dir (str abs-root "/.evc")
         base {:object-store {:kind :value
                              :evc-dir evc-dir
                              :start 'vc.system/start-object-store
                              :handle 'vc.system/handle-object-store
                              :stop 'vc.system/stop-object-store}
               :datom-repo   {:kind :value
                              :needs [:object-store]
                              :root abs-root
                              :init? (boolean init?)
                              :git? (boolean git?)
                              :wc-id wc-id
                              :sync-git? (boolean sync-git?)
                              :start 'vc.system/start-datom-repo
                              :handle 'vc.system/handle-datom-repo
                              :stop 'vc.system/stop-datom-repo}}]
     (merge (if watch?
              (assoc base :watcher {:kind :value
                                    :needs [:datom-repo]
                                    :start 'vc.system/start-watcher
                                    :handle 'vc.system/handle-watcher
                                    :stop 'vc.system/stop-watcher})
              base)
            extra))))

(defn start!
  "Boot a live Rig-supervised `evc` system for `root` and await full convergence."
  ([root] (start! root {}))
  ([root opts]
   (let [bp (blueprint root opts)
         h (rig/open {:cgroup-root false})]
     (rig/apply! h bp)
     (when-not (rig/await h 10000)
       (let [st (rig/status h)]
         (rig/close! h)
         (throw (ex-info "evc Rig system did not converge" {:status st}))))
     {:rig h :blueprint bp :root root})))

(defn ask-repo
  "Send a typed RPC message to the supervised `:datom-repo` fiber via `rig/ask`."
  ([sys msg] (ask-repo sys msg 10000))
  ([sys msg timeout-ms]
   (rig/ask (rig/address (:rig sys) :datom-repo) msg timeout-ms)))

(defn ask-watcher
  ([sys msg] (ask-watcher sys msg 5000))
  ([sys msg timeout-ms]
   (rig/ask (rig/address (:rig sys) :watcher) msg timeout-ms)))

(defn status [sys]
  (rig/status (:rig sys)))

(defn extend!
  "Dynamically add/update Rig components in a running `evc` system with zero restart!"
  [sys extra-components]
  (let [next-bp (merge (:blueprint sys) extra-components)]
    (rig/apply! (:rig sys) next-bp)
    (rig/await (:rig sys) 10000)
    (assoc sys :blueprint next-bp)))

(defn stop!
  "Gracefully shut down every component in reverse dependency order and close Datom."
  [sys]
  (when-let [h (:rig sys)]
    (rig/close! h))
  :stopped)
