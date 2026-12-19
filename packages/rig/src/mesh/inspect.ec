(ns ^:native rig.mesh.inspect
  "Moldable Datafiable / Navigable Inspection & Declarative Action Spine for `rig.mesh`.

   Unifies:
     - `rig.mesh.ops` telemetry, health reports, Epistemic views, and outbox queues
     - `datom.inspect` 4-axis `nav` + Datom-stored living `:mesh.view/*` queries
     - `datom.store.segments` integrity scrubbing & `datom.store.backup` PITR snapshots
     - Closed-vocabulary declarative `:mesh/actions` (`[:scrub!]`, `[:backup! dir]`,
       `[:reconcile-outbox! id outcome]`, `[:define-view! spec]`) runnable identically
       from Browser LiveView intents, `ec mesh` CLI, and REPL/MCP."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.inspect :as dinspect]
            [datom.store.backup :as backup]
            [datom.store.segments :as segs]
            [rig.mesh.ops :as ops]
            [rig.mesh.process :as proc]
            [rig.podman :as podman]))

;; ── Portable Loom Hiccup helpers ────────────────────────────────────────────

(defn- kv-hiccup [title pairs]
  [:stack {:gap :tight :pad :tight}
   [:text {:type :caption :ink :accent} title]
   (into [:stack {:gap 2}]
         (mapv (fn [[k v]]
                 [:row {:gap :related}
                  [:text {:type :mono :ink :muted :width 22} (if (keyword? k) (name k) (str k))]
                  [:text {:type :mono} (pr-str v)]])
               pairs))])

(defn- table-hiccup [title headers rows]
  [:stack {:gap :tight :pad :tight}
   [:text {:type :caption :ink :accent} title]
   (into [:row {:gap :related :surface :sunken :pad 4}]
         (mapv (fn [h] [:text {:type :caption :width 18} (str h)]) headers))
   (into [:stack {:gap 2}]
         (mapv (fn [r]
                 (into [:row {:gap :related}]
                       (mapv (fn [c] [:text {:type :mono :width 18} (if (string? c) c (pr-str c))]) r)))
               (take 50 rows)))])

;; ── Outbox Item Datafication with Declarative Remediation Actions ───────────

(defn datafy-outbox-item
  "Datafy a single durable outbox obligation with causal `nav` to its entity/process
   and closed-vocabulary remediation `:mesh/actions`."
  [item ctx]
  (let [status (:status item)
        id (:id item)
        actions (cond-> []
                  (= status :uncertain) (conj [:reconcile-outbox! id :done] [:reconcile-outbox! id :failed])
                  (= status :failed)    (conj [:reconcile-outbox! id :done]))
        data (assoc item
                    :datom.inspect/kind :mesh/outbox-item
                    :mesh/actions actions)
        nav-fn (fn [_coll k v]
                 (cond
                   (and (= k :entity) (:db ctx) (int? (:eid item)))
                   (dinspect/datafy-entity (:db ctx) (:eid item) ctx)

                   (and (= k :process) (:db ctx) (int? (:process-eid item)))
                   (dinspect/datafy-entity (:db ctx) (:process-eid item) ctx)

                   :else v))]
    (with-meta data
      {'clojure.core.protocols/datafy (fn [_] data)
       'clojure.core.protocols/nav nav-fn
       :ec.inspect/views [:summary :actions]
       :ec.inspect/view (fn [view-kw _opts]
                          (case view-kw
                            :actions {:id id :status status :actions actions}
                            (assoc data :hiccup (kv-hiccup (str "Outbox Obligation " id " (" (name status) ")")
                                                           (sort-by #(pr-str (first %))
                                                                    (select-keys item [:id :status :effect :idempotency-key :attempts :error]))))))})))

;; ── Mesh Node Datafication (Root Moldable Hub) ──────────────────────────────

(defn datafy-mesh
  "Build a Datafiable, Navigable, Moldable root handle for a Mesh node context:
     {:node \"node-1\" :conn conn :views {id eview} :retention r :raft raft :segments seg-state :backup-dir dir}."
  [ctx]
  (let [metrics (ops/collect-metrics ctx)
        health (ops/health-report metrics)
        conn (:conn ctx)
        db (when conn (d/db conn))
        outbox (when db (ops/inspect-outbox db))
        views (or (:views ctx) {})
        stored (if db (dinspect/list-stored-views db) [])
        stored-kws (mapv :view-kw stored)
        ctx2 (assoc ctx :db db)
        actions (cond-> []
                  (:segments ctx) (conj [:scrub!])
                  (and conn (:backup-dir ctx)) (conj [:backup! (:backup-dir ctx)])
                  (and outbox (pos? (:uncertain outbox)))
                  (into (mapv (fn [it] [:reconcile-outbox! (:id it) :done]) (:uncertain-items outbox))))
        data {:datom.inspect/kind :mesh/node
              :node (:node health)
              :status (:status health)
              :issues (:issues health)
              :basis-t (:basis-t metrics)
              :wal-bytes (:wal-bytes metrics)
              :wal-records (:wal-records metrics)
              :outbox (when outbox (select-keys outbox [:total :pending :claimed :done :uncertain :failed]))
              :view-ids (vec (sort (keys views)))
              :stored-views (mapv #(select-keys % [:id :title :for-type]) stored)
              :raft (:raft metrics)
              :retention (:retention metrics)
              :mesh/actions actions}
        nav-fn (fn [_coll k v]
                 (cond
                   (= k :db) (when db (dinspect/datafy-value db ctx2))
                   (= k :health) health
                   (= k :metrics) metrics
                   (= k :prometheus) (ops/prometheus-text metrics)
                   (= k :outbox) (when outbox
                                   (with-meta outbox
                                     {'clojure.core.protocols/nav
                                      (fn [_ ok ov]
                                        (cond
                                          (and (vector? ok) (= :item (first ok)))
                                          (when-let [it (first (filter #(= (second ok) (:id %))
                                                                       (concat (:uncertain-items outbox) (:failed-items outbox))))]
                                            (datafy-outbox-item it ctx2))
                                          :else ov))}))
                   (and (vector? k) (= :view (first k)))
                   (when-let [vw (get views (second k))]
                     (dinspect/datafy-value vw ctx2))
                   (and (vector? k) (= :stored-view (first k)) db)
                   (when-let [vdef (first (filter #(= (second k) (:id %)) stored))]
                     (dinspect/datafy-value (dinspect/eval-stored-view db vdef {:now (:now ctx2)}) ctx2))
                   (and (vector? k) (= :as-of (first k)) db (int? (second k)))
                   (dinspect/datafy-value (d/as-of db (second k)) ctx2)
                   (= k :raft) (when (:raft ctx) (dinspect/datafy-value (:raft ctx) ctx2))
                   (= k :segments) (when (:segments ctx) (dinspect/datafy-value (:segments ctx) ctx2))
                   (= k :tenants) (when (:tenants ctx) (dinspect/datafy-value (:tenants ctx) ctx2))
                   (= k :podman) (when (:podman ctx) (podman/datafy-world (:podman ctx) (select-keys ctx2 [:now :peers :views])))
                   :else v))
        avail-views (cond-> (into [:summary :health :outbox :views :stored-views :prometheus] stored-kws)
                      (:podman ctx) (conj :podman))]
    (with-meta data
      {'clojure.core.protocols/datafy (fn [_] data)
       'clojure.core.protocols/nav nav-fn
       :ec.inspect/views avail-views
       :ec.inspect/view
       (fn [view-kw opts]
         (if (and (= "stored" (namespace view-kw)) db)
           (let [vid (keyword (name view-kw))
                 vdef (first (filter #(= vid (:id %)) stored))]
             (if vdef
               (let [ev (dinspect/eval-stored-view db vdef {:now (or (:now opts) (:now ctx2))})]
                 (dinspect/render-view ev :table ctx2))
               {:error (str "Stored view not found: " view-kw)}))
           (case view-kw
             :health
             (assoc health
                    :actions actions
                    :hiccup [:stack {:gap :tight :pad :tight}
                             [:row {:gap :related}
                              [:text {:type :title} (str "Mesh Node: " (:node health))]
                              [:badge {:pill true :tone (case (:status health) :healthy :ok :degraded :warn :error)}
                               (name (:status health))]]
                             (kv-hiccup "Telemetry"
                                        [[:basis-t (:basis-t metrics)]
                                         [:wal-bytes (:wal-bytes metrics)]
                                         [:wal-records (:wal-records metrics)]
                                         [:issues (count (:issues health))]])
                             (when (seq (:issues health))
                               (table-hiccup "Issues" ["severity" "kind" "detail"]
                                             (mapv (fn [is] [(:severity is) (:kind is) (dissoc is :severity :kind)])
                                                   (:issues health))))])

             :outbox
             (if-not outbox
               {:total 0 :items [] :hiccup [:text {:ink :muted} "No connected store for outbox inspection"]}
               (let [attention (into (vec (:uncertain-items outbox)) (:failed-items outbox))]
                 (assoc outbox
                        :actions actions
                        :hiccup [:stack {:gap :tight :pad :tight}
                                 (kv-hiccup "Durable Outbox Summary"
                                            [[:total (:total outbox)]
                                             [:pending (:pending outbox)]
                                             [:claimed (:claimed outbox)]
                                             [:uncertain (:uncertain outbox)]
                                             [:failed (:failed outbox)]
                                             [:done (:done outbox)]])
                                 (when (seq attention)
                                   (table-hiccup "Attention Required (:uncertain / :failed)"
                                                 ["id" "status" "effect" "idempotency-key"]
                                                 (mapv (fn [it] [(:id it) (:status it) (:effect it) (:idempotency-key it)])
                                                       attention)))])))

             :views
             (let [vrows (mapv (fn [[vid vw]]
                                 [vid (or (:view-status vw) :complete)
                                  (count (or (:present-rows vw) (:rows vw) #{}))
                                  (count (or (:unknown-rows vw) {}))])
                               (sort-by #(pr-str (first %)) views))]
               {:views (:views metrics)
                :hiccup (table-hiccup "Live DBSP / Epistemic Views" ["view-id" "status" "present" "unknown"] vrows)})

             :stored-views
             {:views stored
              :hiccup (table-hiccup "Datom-Stored Living Moldable Views" ["id" "title" "for-type"]
                                    (mapv (fn [s] [(:id s) (:title s) (:for-type s)]) stored))}

             :prometheus
             (let [txt (ops/prometheus-text metrics)]
               {:text txt :hiccup [:stack {:gap :tight :pad :tight}
                                   [:text {:type :caption :ink :accent} "Prometheus Exposition"]
                                   [:text {:type :mono} txt]]})

             :podman
             (if-let [pw (:podman ctx)]
               (let [dw (podman/datafy-world pw (select-keys ctx2 [:now :peers :views]))
                     view-fn (:ec.inspect/view (meta dw))]
                 (if view-fn (view-fn :summary opts) (datafy/datafy dw)))
               {:containers [] :hiccup [:text {:ink :muted} "No Podman world attached to this mesh node"]})

             ;; :summary default
             (assoc data
                    :nav-keys (cond-> [:health :metrics :prometheus]
                                db (conj :db :outbox)
                                (seq views) (conj [:view (first (sort (keys views)))])
                                (seq stored) (conj [:stored-view (:id (first stored))])
                                (:segments ctx) (conj :segments)
                                (:raft ctx) (conj :raft))
                    :hiccup (kv-hiccup (str "Mesh Node " (:node health) " [" (name (:status health)) "]")
                                       [[:status (:status health)]
                                        [:basis-t (:basis-t metrics)]
                                        [:wal-bytes (:wal-bytes metrics)]
                                        [:outbox-uncertain (get-in outbox [:uncertain] 0)]
                                        [:live-views (count views)]
                                        [:stored-views (count stored)]])))))})))

;; ── Closed-Vocabulary Declarative Action Dispatcher ─────────────────────────

(defn dispatch-action!
  "Execute a closed-vocabulary declarative `:mesh/action` vector against `ctx`:
     `[:reconcile-outbox! id :done|:failed]`
     `[:scrub!]`
     `[:backup! backup-dir]`
     `[:define-view! {:id ... :title ... :query ...}]`
   Returns a structured receipt `{:ok true|false :action ... :result ...}`."
  [ctx action]
  (when-not (and (vector? action) (keyword? (first action)))
    (throw (ex-info "Invalid declarative mesh action (must be vector starting with keyword)"
                    {:kind :invalid-action :action action})))
  (let [op (first action)]
    (case op
      :reconcile-outbox!
      (let [[_ id outcome] action
            conn (:conn ctx)]
        (when-not conn
          (throw (ex-info "reconcile-outbox! requires :conn in ctx" {:action action})))
        (let [res (proc/reconcile-uncertain! conn id (or outcome :done) {:source :moldable-action})]
          {:ok true :action action :result res}))

      :scrub!
      (let [st (:segments ctx)]
        (when-not st
          (throw (ex-info "scrub! requires :segments in ctx" {:action action})))
        {:ok true :action action :result (segs/scrub! st)})

      :backup!
      (let [[_ dir] action
            conn (:conn ctx)
            target (or dir (:backup-dir ctx))]
        (when-not (and conn target)
          (throw (ex-info "backup! requires :conn and backup directory" {:action action})))
        {:ok true :action action :result (backup/backup-full! (d/db conn) target)})

      :define-view!
      (let [[_ spec] action
            conn (:conn ctx)]
        (when-not conn
          (throw (ex-info "define-view! requires :conn in ctx" {:action action})))
        (let [r (dinspect/define-view! conn spec)]
          {:ok true :action action :result {:id (:id spec) :tx (:tx r)}}))

      {:ok false :action action :error (str "Unknown closed-vocabulary action: " op)})))
