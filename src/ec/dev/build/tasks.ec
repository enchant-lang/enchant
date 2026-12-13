;; Enchant Standard Library — Pure-Enchant Manifest, DAG Planner & Loom Task Views (`ec.dev.build.tasks`).
;;
;; Pure-data `env.ec` / `env.bl` manifest inspection, `:aliases` composition,
;; topological `:depends` DAG planning with cycle detection, JSON emission via
;; `ec.data.codec.json/encode`, and Loom TUI rendering via `ui.render.engine.surface.targets/render-tui`.
(ns ^:native ec.dev.build.tasks
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))

(defn parse-manifest
  "Parse an `env.ec` / `env.bl` manifest string as pure EDN data (never executes code)."
  [edn-str]
  (let [m (read-string edn-str)]
    (when-not (map? m)
      (throw "env.ec manifest must be a map"))
    m))

(defn task-key-name [k]
  (if (keyword? k) (name k) (str k)))

(defn private-task? [tname spec]
  (or (str/starts-with? tname "-")
      (and (map? spec) (boolean (:private spec)))))

(defn task-kind [spec]
  (cond
    (string? spec) :run
    (and (map? spec) (:shell spec)) :shell
    (and (map? spec) (:task spec))  :task
    (and (map? spec) (:fn spec))    :fn
    (and (map? spec) (:run spec))   :run
    (and (map? spec) (seq (:depends spec))) :group
    :else :unknown))

(defn task-depends [spec]
  (if (and (map? spec) (sequential? (:depends spec)))
    (mapv task-key-name (:depends spec))
    []))

(defn task-doc [spec]
  (when (map? spec) (:doc spec)))

(defn normalize-tasks
  "Normalize `:tasks` map into `{name-str {:name :kind :doc :depends :inputs :outputs :private :raw}}`."
  [manifest]
  (let [raw (or (:tasks manifest) {})]
    (reduce
      (fn [acc [k v]]
        (let [nm (task-key-name k)]
          (assoc acc nm
                 {:name    nm
                  :kind    (task-kind v)
                  :doc     (task-doc v)
                  :depends (task-depends v)
                  :inputs  (if (and (map? v) (sequential? (:inputs v))) (vec (:inputs v)) [])
                  :outputs (if (and (map? v) (sequential? (:outputs v))) (vec (:outputs v)) [])
                  :private (private-task? nm v)
                  :raw     v})))
      {}
      raw)))

(defn resolve-dag
  "Resolve deduplicated topological execution order for `root-name`, throwing on cycles or missing tasks."
  [tasks-map root-name]
  (let [order (atom [])
        state (atom {})]
    (letfn [(visit [nm stack]
              (let [st (get @state nm)]
                (cond
                  (= st :done) nil
                  (= st :visiting)
                  (throw (str "cyclic task dependency: " (str/join " -> " (conj stack nm))))
                  (not (contains? tasks-map nm))
                  (throw (str "unknown task '" nm "'"))
                  :else
                  (do
                    (swap! state assoc nm :visiting)
                    (doseq [dep (:depends (get tasks-map nm))]
                      (visit dep (conj stack nm)))
                    (swap! state assoc nm :done)
                    (swap! order conj nm)))))]
      (visit root-name [])
      @order)))

(defn resolve-aliases
  "Compose `:paths`, `:deps`, and `:env` with active `:aliases`, returning `{:paths :env :unknown-aliases}`."
  [manifest active-aliases]
  (let [aliases (or (:aliases manifest) {})
        base-paths (vec (or (:paths manifest) []))
        base-env   (or (:env manifest) {})]
    (reduce
      (fn [acc al]
        (let [ak (if (keyword? al) al (keyword al))
              spec (or (get aliases ak) (get aliases (name ak)))]
          (if-not (map? spec)
            (update acc :unknown-aliases conj (name ak))
            (-> acc
                (update :paths into (or (:extra-paths spec) []))
                (update :env merge (or (:env spec) {}))))))
      {:paths base-paths :env base-env :unknown-aliases []}
      active-aliases)))

;; ── Loom TUI Views (`ec tasks` & `ec task --plan`) ──────────────────────────

(defn tasks-view [manifest-path manifest & [show-all?]]
  (let [tmap (normalize-tasks manifest)
        visible (->> (vals tmap)
                     (filter #(or show-all? (not (:private %))))
                     (sort-by :name))
        aliases (sort (map task-key-name (keys (or (:aliases manifest) {}))))]
    [:div {:look [:stack]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :title :tone :accent}} "Tasks"]
      [:span {:look {:ink :muted}} (str "(" manifest-path ")")]]
     ""
     (if (empty? visible)
       [:div {:look {:ink :muted}} "  (no tasks declared)"]
       [:div {:look [:stack :pad [:none :tight]]}
        (for [t visible]
          [:row {:look [:row :gap :tight]}
           [:span {:look {:type :mono :tone :info} :width 16} (:name t)]
           [:span {:look {:ink :muted} :width 8} (str "[" (name (:kind t)) "]")]
           [:span (or (:doc t) "")]
           (when (seq (:depends t))
             [:span {:look {:ink :muted}} (str "(depends: " (str/join ", " (:depends t)) ")")])])])
     (when (seq aliases)
       [:div {:look [:stack]}
        ""
        [:row {:look [:row :gap :tight]}
         [:span {:look {:type :heading :tone :warning}} "Aliases:"]
         [:span {:look {:type :mono :tone :success}}
          (str/join "  " (map #(str "-A:" %) aliases))]]])]))

(defn render-tasks-list [manifest-path manifest & [opts]]
  (tui/render-tui (tasks-view manifest-path manifest (:all? opts)) opts))

(defn print-tasks-list! [manifest-path manifest & [opts]]
  (tui/print-tui! (tasks-view manifest-path manifest (:all? opts)) opts))

(defn plan-view [root-name steps]
  [:div {:look [:stack]}
   [:row {:look [:row :gap :tight]}
    [:span {:look {:type :title :tone :accent}} "Execution Plan:"]
    [:span {:look {:type :mono :tone :info}} root-name]]
   ""
   [:div {:look [:stack :pad [:none :tight]]}
    (for [[idx step] (map-indexed vector steps)]
      [:row {:look [:row :gap :tight]}
       [:span {:look {:ink :muted} :width 4} (str (inc idx) ".")]
       [:span {:look {:type :mono :tone :info} :width 16} (:name step)]
       [:span {:look {:tone (if (:up-to-date? step) :success :warning)} :width 12}
        (if (:up-to-date? step) "up-to-date" "run")]
       (when (:reason step)
         [:span {:look {:ink :muted}} (:reason step)])])]])

(defn render-plan [root-name steps & [opts]]
  (tui/render-tui (plan-view root-name steps) opts))

(defn print-plan! [root-name steps & [opts]]
  (tui/print-tui! (plan-view root-name steps) opts))

(defn tasks->json [manifest-path manifest show-all?]
  (let [tmap (normalize-tasks manifest)
        visible (->> (vals tmap)
                     (filter #(or show-all? (not (:private %))))
                     (sort-by :name))]
    (ec.data.codec.json/encode
      {"ok" true
       "manifest" manifest-path
       "aliases" (vec (sort (map task-key-name (keys (or (:aliases manifest) {})))))
       "tasks" (mapv (fn [t]
                       {"name" (:name t)
                        "kind" (name (:kind t))
                        "doc" (:doc t)
                        "depends" (:depends t)
                        "inputs" (:inputs t)
                        "outputs" (:outputs t)
                        "private" (:private t)})
                     visible)})))

(def ^:private ignored-dirs #{".git" "target" ".local" "_build" ".enchant-cache" "node_modules"})

(defn scan-tree-stat
  "Recursively scan `dir` using native parallel `ec.io.fs/ls-stat`, skipping build/VCS dirs.
   Returns a flat vector of `{:path :name :type :size :mtime}` maps."
  [dir]
  (let [res (ec.io.fs/ls-stat dir)]
    (if (and (vector? res) (= :ok (first res)))
      (reduce
        (fn [acc entry]
          (let [nm (:name entry)
                full (str dir "/" nm)]
            (cond
              (contains? ignored-dirs nm) acc
              (= :directory (:type entry)) (into acc (scan-tree-stat full))
              :else (conj acc (assoc entry :path full)))))
        []
        (second res))
      [])))

(defn git-dep-cache-dir
  "Deterministic cache path under `.enchant-cache/deps/` for a `:git/url` + `:git/sha` dep."
  [workspace-root dep-name sha]
  (let [safe-name (str/replace (str/replace (str dep-name) "/" "_") ":" "")
        short-sha (if (> (count (str sha)) 12) (subs (str sha) 0 12) (str sha))]
    (str workspace-root "/.enchant-cache/deps/" safe-name "-" short-sha)))

(defn fetch-git-dep!
  "Ensure a `{:git/url ... :git/sha ...}` dep is checked out in `.enchant-cache/deps/`."
  [workspace-root dep-name {:keys [git/url git/sha]}]
  (when-not (and url sha)
    (throw (str "fetch-git-dep!: dep " dep-name " requires both :git/url and :git/sha")))
  (let [dest (git-dep-cache-dir workspace-root dep-name sha)]
    (if (ec.io.fs/dir? dest)
      {:ok true :path dest :cached? true}
      (do
        (ec.io.fs/mkdir-p (str workspace-root "/.enchant-cache/deps"))
        (let [[out1 c1] (ec.sys/cmd "git" ["clone" "--quiet" "--no-checkout" (str url) dest])]
          (when-not (zero? c1)
            (throw (str "git clone failed for " dep-name ": " out1)))
          (let [[out2 c2] (ec.sys/cmd "git" ["-C" dest "checkout" "--quiet" (str sha)])]
            (when-not (zero? c2)
              (throw (str "git checkout " sha " failed for " dep-name ": " out2)))
            {:ok true :path dest :cached? false}))))))
