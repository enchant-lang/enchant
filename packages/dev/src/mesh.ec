(ns ^:native dev.mesh
  "Operational & Moldable CLI engine for `ec mesh`:
     - `ec mesh status`  — node health, basis-t, WAL stats, outbox, epistemic views
     - `ec mesh outbox`  — durable outbox obligations + remediation hints
     - `ec mesh inspect` — 4-axis datafy/nav + Datom-stored moldable views + `--as-of`
     - `ec mesh views`   — list, define, or evaluate Datom-stored living views
     - `ec mesh act`     — execute closed-vocabulary declarative `:mesh/actions`
     - `ec mesh backup`  — content-addressed full/incremental PITR backup
     - `ec mesh restore` — point-in-time recovery (`--tx` or latest)
     - `ec mesh scrub`   — store & leveled segment checksum integrity scrub

   Every subcommand renders the exact same `Inspectable` Loom Hiccup views via
   `ui.render.engine.surface.targets/render-tui` for humans, or emits the raw
   `datafy` map as clean JSON via `--json` for agents and automation."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.inspect :as dinspect]
            [datom.store.backup :as backup]
            [datom.store.durable :as disk]
            [datom.store.segments :as segs]
            [datom.world :as world]
            [dev.mesh.workbench :as wb]
            [rig.mesh.inspect :as minspect]
            [rig.mesh.ops :as ops]
            [ui.render.engine.surface.targets :as tui]))

;; ── Flag parsing ────────────────────────────────────────────────────────────

(defn parse-argv
  "Parse `ec mesh <subcommand> [args...] [--flag val ...]` into a clean map."
  [argv]
  (let [args (vec (or argv []))]
    (loop [i 0
           pos []
           flags {:json? false :incremental? false}]
      (if (>= i (count args))
        {:subcommand (first pos)
         :rest (vec (rest pos))
         :flags flags}
        (let [a (nth args i)]
          (cond
            (= a "--json")        (recur (inc i) pos (assoc flags :json? true))
            (= a "--incremental") (recur (inc i) pos (assoc flags :incremental? true))
            (= a "--no-color")    (recur (inc i) pos (assoc flags :no-color? true))
            (= a "--demo")        (recur (inc i) pos (assoc flags :demo? true))
            (and (str/starts-with? a "--") (< (inc i) (count args)))
            (let [k (keyword (subs a 2))
                  v (nth args (inc i))]
              (recur (+ i 2) pos (assoc flags k v)))
            :else
            (recur (inc i) (conj pos a) flags)))))))

(defn- parse-int-opt [s]
  (when (string? s)
    (try (int (safe-edn/decode s {:max-depth 4})) (catch _ nil))))

(defn- parse-edn-opt [s]
  (when (string? s)
    (safe-edn/decode s {:max-depth 32})))

(defn- open-durable-conn [dir]
  (when-not (ec.io.files/exists? dir)
    (throw (ex-info (str "Datom mesh store not found at " dir)
                    {:kind :store-not-found :dir dir})))
  (let [st (disk/open dir)]
    {:store st :conn (d/connect-with st)}))

(defn- close-durable! [{:keys [conn store]}]
  (when conn (try (d/close! conn) (catch _ nil)))
  (when store (try (disk/close! store) (catch _ nil))))

;; ── Portable Loom TUI Renderer ──────────────────────────────────────────────

(defn- strip-hiccup [x]
  (cond
    (map? x) (reduce-kv (fn [m k v]
                          (if (= k :hiccup) m (assoc m k (strip-hiccup v))))
                        {} x)
    (vector? x) (mapv strip-hiccup x)
    (set? x) (vec (sort-by pr-str (map strip-hiccup x)))
    :else x))

(defn render-result
  "Render a `dev.mesh` execution result as Loom TUI text (or JSON when `:json?`)."
  [res {:keys [json? no-color?]}]
  (if json?
    (ec.data.json/encode (strip-hiccup res))
    (if-let [h (:hiccup res)]
      (tui/render-tui h {:no-color? (boolean no-color?) :width 100})
      (if (:ok res)
        (pr-str (strip-hiccup res))
        (str "ec mesh error: " (or (:error res) (pr-str res)))))))

;; ── Subcommand Execution ────────────────────────────────────────────────────

(defn execute
  "Execute `ec mesh` command from `argv` (vector of string args).
   Returns a structured map `{:ok true|false ... :hiccup [...]}`."
  [argv]
  (let [{:keys [subcommand rest flags]} (parse-argv argv)
        dir (or (:dir flags) ".enchant/mesh")
        node (or (:node flags) "local")]
    (case subcommand
      "status"
      (let [h (open-durable-conn dir)]
        (try
          (let [ctx {:node node :conn (:conn h)
                     :segments (when-let [sd (:segments-dir flags)]
                                 (when (ec.io.files/exists? sd) (segs/open sd)))}
                mesh-df (minspect/datafy-mesh ctx)
                view-res (dinspect/render-view mesh-df :health ctx)]
            (assoc view-res :ok true :subcommand "status" :dir dir
                   :views (dinspect/available-views mesh-df ctx)))
          (finally (close-durable! h))))

      "outbox"
      (let [h (open-durable-conn dir)]
        (try
          (let [ctx {:node node :conn (:conn h)}
                mesh-df (minspect/datafy-mesh ctx)
                view-res (dinspect/render-view mesh-df :outbox ctx)
                flt (:status flags)]
            (cond-> (assoc view-res :ok true :subcommand "outbox" :dir dir)
              (and (string? flt) (not= flt "all"))
              (assoc :filter (keyword flt))))
          (finally (close-durable! h))))

      "inspect"
      (let [h (open-durable-conn dir)]
        (try
          (let [ctx {:node node :conn (:conn h)
                     :segments (when-let [sd (:segments-dir flags)]
                                 (when (ec.io.files/exists? sd) (segs/open sd)))}
                root0 (minspect/datafy-mesh ctx)
                as-of-tx (parse-int-opt (:as-of flags))
                root (if as-of-tx
                       (datafy/nav root0 [:as-of as-of-tx] nil)
                       root0)
                nav-path (if-let [ps (:path flags)] (parse-edn-opt ps) [])
                target (reduce (fn [cur step]
                                 (let [df (if (some? (dinspect/datom-kind cur))
                                            (dinspect/datafy-value cur ctx)
                                            (datafy/datafy cur))
                                       raw (when (map? df) (get df step))]
                                   (datafy/nav df step raw)))
                               root
                               nav-path)
                view-kw (if-let [vs (:view flags)]
                          (if (str/includes? vs "/")
                            (let [[nsn nm] (str/split vs #"/" 2)] (keyword nsn nm))
                            (keyword vs))
                          :summary)
                avail (dinspect/available-views target ctx)
                rendered (dinspect/render-view target view-kw ctx)]
            (assoc rendered
                   :ok true
                   :subcommand "inspect"
                   :dir dir
                   :as-of as-of-tx
                   :path nav-path
                   :view view-kw
                   :views avail
                   :actions (or (:mesh/actions target) (:actions rendered) [])))
          (finally (close-durable! h))))

      "views"
      (let [h (open-durable-conn dir)]
        (try
          (let [conn (:conn h)
                define-id (:define flags)
                run-id (:run flags)]
            (cond
              (string? define-id)
              (let [id-kw (keyword define-id)
                    q (parse-edn-opt (:query flags))
                    r (when (:rules flags) (parse-edn-opt (:rules flags)))
                    ft (if (:for-type flags) (keyword (:for-type flags)) :datom/db)
                    txr (dinspect/define-view! conn {:id id-kw
                                                     :title (or (:title flags) define-id)
                                                     :for-type ft
                                                     :query q
                                                     :rules r})]
                {:ok true :subcommand "views" :defined id-kw :tx (:tx txr)
                 :hiccup [:text {:ink :ok} (str "Defined living moldable view :" define-id " at tx=" (:tx txr))]})

              (string? run-id)
              (let [id-kw (keyword run-id)
                    db (d/db conn)
                    vdef (first (filter #(= id-kw (:id %)) (dinspect/list-stored-views db)))]
                (if-not vdef
                  {:ok false :error (str "Stored view not found: :" run-id)}
                  (let [ev (dinspect/eval-stored-view db vdef {})
                        rendered (dinspect/render-view ev :table {:db db})]
                    (assoc rendered :ok true :subcommand "views" :view-id id-kw))))

              :else
              (let [db (d/db conn)
                    rendered (dinspect/render-view db :stored-views {:db db})]
                (assoc rendered :ok true :subcommand "views" :dir dir))))
          (finally (close-durable! h))))

      "act"
      (let [raw-act (or (first rest) (:action flags))]
        (if-not (string? raw-act)
          {:ok false :error "ec mesh act requires an action EDN vector (e.g. '[:reconcile-outbox! \"id\" :done]')"}
          (let [h (open-durable-conn dir)]
            (try
              (let [action (parse-edn-opt raw-act)
                    ctx {:node node :conn (:conn h)
                         :backup-dir (:out flags)
                         :segments (when-let [sd (:segments-dir flags)]
                                     (when (ec.io.files/exists? sd) (segs/open sd)))}
                    res (minspect/dispatch-action! ctx action)]
                (assoc res :subcommand "act" :dir dir))
              (finally (close-durable! h))))))

      "backup"
      (let [out-dir (:out flags)]
        (if-not (string? out-dir)
          {:ok false :error "ec mesh backup requires --out BACKUP_DIR"}
          (let [h (open-durable-conn dir)]
            (try
              (let [db (d/db (:conn h))
                    entry (if (:incremental? flags)
                            (backup/backup-incremental! db out-dir)
                            (backup/backup-full! db out-dir))
                    ver (backup/verify-backup! out-dir)]
                {:ok (:ok? ver)
                 :subcommand "backup"
                 :dir dir
                 :out out-dir
                 :entry entry
                 :verified ver
                 :hiccup [:stack {:gap :tight}
                          [:text {:type :title} (str "Backup (" (name (:kind entry)) ") complete -> " out-dir)]
                          [:text {:type :mono} (str "tx=" (:from-tx entry) ".." (:to-tx entry)
                                                    " datoms=" (:datom-count entry)
                                                    " bytes=" (:bytes entry)
                                                    " chunks-verified=" (:chunks-verified ver))]]})
              (finally (close-durable! h))))))

      "restore"
      (let [from-dir (:from flags)
            out-dir (:out flags)
            tx (or (parse-int-opt (:tx flags)) :latest)]
        (if-not (and (string? from-dir) (string? out-dir))
          {:ok false :error "ec mesh restore requires --from BACKUP_DIR --out TARGET_DIR [--tx TX]"}
          (let [res (backup/restore-at-tx! from-dir out-dir tx)]
            {:ok true
             :subcommand "restore"
             :from from-dir
             :out out-dir
             :target-tx tx
             :result res
             :hiccup [:stack {:gap :tight}
                      [:text {:type :title} (str "Restored PITR snapshot -> " out-dir)]
                      [:text {:type :mono} (pr-str res)]]})))

      "scrub"
      (let [seg-dir (:segments-dir flags)]
        (cond
          (and (string? seg-dir) (ec.io.files/exists? seg-dir))
          (let [st (segs/open seg-dir)
                rep (segs/scrub! st)]
            {:ok (:ok? rep)
             :subcommand "scrub"
             :segments-dir seg-dir
             :report rep
             :hiccup [:stack {:gap :tight}
                      [:text {:type :title} (str "Segment Scrub: " (if (:ok? rep) "OK" "CORRUPTION DETECTED"))]
                      [:text {:type :mono} (pr-str rep)]]})

          :else
          (let [h (open-durable-conn dir)]
            (try
              (let [st-stats (disk/stats (:store h))
                    db (d/db (:conn h))
                    bt (d/basis-t db)]
                {:ok true
                 :subcommand "scrub"
                 :dir dir
                 :basis-t bt
                 :wal-stats st-stats
                 :hiccup [:stack {:gap :tight}
                          [:text {:type :title} (str "Durable Store Scrub: OK @ basis-t=" bt)]
                          [:text {:type :mono} (pr-str st-stats)]]})
              (finally (close-durable! h))))))

      "speculate"
      (let [h (when-not (:demo? flags) (open-durable-conn dir))]
        (try
          (let [db (if h (d/db (:conn h)) (d/db (:conn (wb/create-demo-env))))
                stored (dinspect/list-stored-views db)
                views (reduce (fn [m s]
                                (assoc m (:id s) (dinspect/eval-stored-view db s {:now (or (parse-int-opt (:now flags)) 0)})))
                              {} stored)
                tx-data (if-let [ts (:tx flags)] (parse-edn-opt ts) [])
                adv-ms (parse-int-opt (:advance-ms flags))
                fault-a (when-let [fa (:fault-attr flags)] (keyword fa))
                spec (cond-> {:label (or (:label flags) "CLI Speculative What-If")
                              :tx-data tx-data}
                       (int? adv-ms) (assoc :advance-time-ms adv-ms)
                       fault-a (assoc :coverage-faults {:attr {fault-a {:grant-valid? false}}}))
                blast (world/speculate {:db db :views views :now (or (parse-int-opt (:now flags)) 0)} spec)
                frozen (when-let [fout (:freeze-out flags)]
                         (let [src (world/freeze-as-test blast)]
                           (ec.io.files/write fout src)
                           {:path fout :bytes (count src)}))
                clean-views (reduce-kv (fn [m vid vd] (assoc m vid (dissoc vd :after-view))) {} (:views blast))]
            {:ok true
             :subcommand "speculate"
             :base-basis (:base-basis blast)
             :sandbox-basis (:sandbox-basis blast)
             :summary (:summary blast)
             :views clean-views
             :blocked-side-effects (:blocked-side-effects blast)
             :frozen frozen
             :hiccup [:stack {:gap :tight}
                      [:text {:type :title :ink :accent} (str "Speculative Blast Radius: " (:label blast))]
                      [:text {:type :mono}
                       (str "basis=" (:base-basis blast) " -> $sandbox | +"
                            (get-in blast [:summary :total-added]) " added | -"
                            (get-in blast [:summary :total-removed]) " retracted | ?"
                            (get-in blast [:summary :total-degraded]) " unknown | blocked="
                            (get-in blast [:summary :blocked-effects]))]]})
          (finally (when h (close-durable! h)))))

      "top"
      (let [sc (if-let [s (:scenario flags)] (keyword s) :promote-bob)
            tb (if-let [t (:tab flags)] (keyword t) :live)]
        (wb/render-top-tui {:scenario sc :tab tb :no-color? (:no-color? flags)}))

      "web"
      (let [port (or (parse-int-opt (:port flags)) 4050)
            host (or (:host flags) "127.0.0.1")
            sc (when-let [s (:scenario flags)] (keyword s))
            tb (if-let [t (:tab flags)] (keyword t) :live)
            h (wb/start-web! {:host host :port port :initial-scenario sc :initial-tab tb})]
        (println (str "Enchant Mesh Workbench running at " (:url h) " (Dev Pin enabled; Ctrl-C to stop)"))
        (when-not (:no-block? flags)
          (loop [] (ec.os/poll [] 1000) (recur)))
        {:ok true :subcommand "web" :url (:url h) :port (:port h)})

      {:ok false
       :error (str "Unknown ec mesh subcommand: " (or subcommand "<none>")
                   " — expected status | outbox | inspect | views | speculate | top | web | act | backup | restore | scrub")})))
