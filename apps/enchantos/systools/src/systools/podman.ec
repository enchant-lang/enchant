;; systools/podman.ec — `ecpod`: Pure-Enchant Podman Compatibility Shim,
;; Unix-Socket Proxy Daemon, Live Workbench Launcher, and EnchantOS Systool.
;;
;; Sibling to `systools.ps` (ecps) and `systools.top` (ectop):
;;   - Drop-in `podman` shim (lossless passthrough + bitemporal Datom mirror)
;;   - `--ec-dry-run` / `--ec-blast-radius` / `--ec-restarts` / `--ec-prove`
;;   - `ecpod top [--once] [--no-color]`   Loom TUI container & 4-axis monitor
;;   - `ecpod web [--port 7890]`           Live OKLCH Moldable Podman Workbench
;;   - `ecpod proxy --listen ... --upstream ... [--strict]`  Plane B podman.sock proxy
;;   - `ecpod sync`                        Plane C `podman ps -a --format json` drift sync
;;   - `ecpod prove [--json]`              Live Z3 5.1.0 multi-hop isolation verification
;;   - `ecpod eject <name> --to rig|ecvm|realm [--json]`     4-rung graduation compiler

(ns ^:native systools.podman
  "EnchantOS systool (`ecpod`) wrapping Podman with bitemporal Datom mirroring,
   speculative dry-runs, DBSP blast radius, Biscuit gating, Z3 isolation proofs,
   Common Lisp restarts, Plane B Unix-socket proxy, and live Web/TUI workbench."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [dev.mesh.podman-workbench :as pwb]
            [ec.core.conditions :as conds]
            [rig.core :as rc]
            [rig.podman :as rp]
            [ui.render.engine.surface.targets :as tui]))

;; ---------------------------------------------------------------------------
;; 1. State Location & Host Podman Execution Driver
;; ---------------------------------------------------------------------------

(defn default-state-dir
  "Default durable Datom directory for `ecpod` (`$ECPOD_STATE_DIR` or `~/.local/state/enchant/ecpod`)."
  []
  (or (ec.sys/env "ECPOD_STATE_DIR")
      (when-let [xdg (ec.sys/env "XDG_STATE_HOME")] (str xdg "/enchant/ecpod"))
      (when-let [home (ec.sys/env "HOME")] (str home "/.local/state/enchant/ecpod"))
      "/tmp/enchant-ecpod"))

(defn live-podman-exec
  "Execute real host `podman` binary preserving exact stdout/exit-code."
  [argv]
  (let [bin (or (ec.sys/env "ECPOD_BIN") "podman")]
    (try
      (let [[out code] (ec.sys/cmd bin (vec argv) {})]
        {:exit (or code 0) :stdout (or out "") :stderr ""})
      (catch e
        {:exit 127 :stdout "" :stderr (str "Error: unable to execute " bin ": " (str e) "\n")}))))

(defn- fleet-from-world
  "Project Datom container entities into the canonical fleet vector for Z3/TUI."
  [world]
  (let [db (d/db (:conn world))
        rows (d/q '[:find ?nm ?id ?img ?st ?mem ?priv
                    :where [?e :ctr/name ?nm]
                           [?e :ctr/id ?id]
                           [?e :ctr/image ?img]
                           [?e :ctr/status ?st]
                           [?e :ctr/memory ?mem]
                           [?e :ctr/privileged? ?priv]]
                  db)
        p-rows (d/q '[:find ?nm ?p :where [?e :ctr/name ?nm] [?e :ctr/host-port ?p]] db)
        n-rows (d/q '[:find ?nm ?net :where [?e :ctr/name ?nm] [?e :ctr/network ?net]] db)
        d-rows (d/q '[:find ?nm ?dep :where [?e :ctr/name ?nm] [?e :ctr/depends-on ?dep]] db)
        m-rows (d/q '[:find ?nm ?m :where [?e :ctr/name ?nm] [?e :ctr/mount-src ?m]] db)
        by-k (fn [rs] (reduce (fn [acc [k v]] (update acc k (fnil conj []) v)) {} rs))
        ports-m (by-k p-rows)
        nets-m  (by-k n-rows)
        deps-m  (by-k d-rows)
        mnts-m  (by-k m-rows)]
    (->> rows
         (map (fn [[nm id img st mem priv]]
                (let [ps (vec (sort (get ports-m nm [])))
                      ns-v (vec (sort (get nets-m nm ["podman"])))
                      ms (get mnts-m nm [])]
                  {:name nm
                   :id id
                   :image img
                   :status st
                   :memory mem
                   :privileged? priv
                   :ports ps
                   :networks ns-v
                   :depends-on (vec (sort (get deps-m nm [])))
                   :public? (boolean (seq ps))
                   :vault? (boolean (or (str/includes? (str/lower-case nm) "vault")
                                        (str/includes? (str/lower-case nm) "secret")))
                   :socket-mount? (boolean (some rp/dangerous-mount? ms))})))
         (sort-by :name)
         vec)))

;; ---------------------------------------------------------------------------
;; 2. Flag & Subcommand Helpers
;; ---------------------------------------------------------------------------

(defn- opt-val [args flag default-val]
  (loop [i 0 n (count args)]
    (if (>= i n)
      default-val
      (let [tok (nth args i)]
        (cond
          (= tok flag) (if (< (inc i) n) (nth args (inc i)) default-val)
          (str/starts-with? tok (str flag "=")) (subs tok (inc (count flag)))
          :else (recur (inc i) n))))))

(defn- has-flag? [args flag]
  (boolean (some #(= % flag) args)))

(defn usage-text []
  (str/join "\n"
            ["✦ ecpod — EnchantOS Podman Compatibility Shim & Moldable Container Systool"
             ""
             "Usage:"
             "  ecpod <podman-args...>                Drop-in 1:1 Podman shim + Datom mirror"
             "  ecpod run --ec-dry-run <args...>      Speculative datom/with dry-run (0 containers touched)"
             "  ecpod run --ec-restarts <args...>     Common Lisp in-place restarts on exit-125 failures"
             "  ecpod top [--once] [--no-color]       Loom TUI container & 4-axis moldable monitor"
             "  ecpod web [--host H] [--port P]       Live OKLCH Moldable Podman Workbench (Web)"
             "  ecpod proxy --listen S --upstream U [--strict]   Live Unix-socket podman.sock proxy"
             "  ecpod sync                            Reconcile live `podman ps -a --format json` drift"
             "  ecpod blast <name> [--json]           O(Δ) DBSP transitive downstream blast radius"
             "  ecpod prove [--json]                  Homoiconic Z3 5.1.0 multi-hop isolation proof"
             "  ecpod inspect [--path EDN] [--view V] 4-axis Moldable datafy/nav inspector"
             "  ecpod act '<action-edn>' [--json]     Dispatch closed-vocabulary :podman/action"
             "  ecpod eject <name> --to rig|ecvm|realm [--json]  4-rung graduation compiler"
             ""
             "Environment:"
             "  ECPOD_STATE_DIR   Durable Datom state directory (default: ~/.local/state/enchant/ecpod)"
             "  ECPOD_BIN         Podman binary to wrap (default: podman)"]))

;; ---------------------------------------------------------------------------
;; 3. Loom TUI Monitor View (Sibling to `systools.ps` / `systools.top`)
;; ---------------------------------------------------------------------------

(defn top-view
  "Build a Loom Hiccup TUI tree showing the live Datom-reified container fleet,
   DBSP blast radius, and isolation posture."
  [world]
  (let [fleet (fleet-from-world world)
        db (d/db (:conn world))
        basis (d/basis-t db)
        total-mem-mb (reduce + 0 (map #(quot (or (:memory %) 0) 1048576) fleet))]
    [:stack {:gap 1}
     [:text {:type :title :tone :accent}
      (str "✦ ecpod — EnchantOS Podman Fleet (" (count fleet) " containers · "
           total-mem-mb " MiB · basis-t " basis ")")]
     (if (empty? fleet)
       [:text {:ink :muted} "  (no tracked containers — run `ecpod sync` or `ecpod run ...`)"]
       (into [:stack {:gap 0}]
             (mapv (fn [c]
                     (let [br (rp/blast-radius world (:name c))]
                       [:row {:gap 2}
                        [:text {:tone (if (= :running (:status c)) :success :warning)}
                         (str "[" (str/upper-case (name (or (:status c) :unknown))) "]")]
                        [:text {:type :mono} (:name c)]
                        [:text {:ink :muted} (:image c)]
                        [:text {:ink :muted} (str (quot (or (:memory c) 0) 1048576) "MiB")]
                        (when (seq (:ports c))
                          [:text {:tone :info} (str "ports:" (str/join "," (:ports c)))])
                        (when (pos? (:affected-count br))
                          [:text {:tone :warning} (str "blast:" (:affected-count br))])]))
                   fleet)))]))

;; ---------------------------------------------------------------------------
;; 4. Unified Pure-Enchant Command Dispatcher (`execute!`)
;; ---------------------------------------------------------------------------

(defn- format-out [data json?]
  (if json?
    (str (ec.data.json/encode data) "\n")
    (str (pr-str data) "\n")))

(defn execute!
  "Execute an `ecpod` command argv against `{:world w :exec-fn f :restart-policy p}`.
   Returns `{:exit int :stdout string :stderr string :data map}` — pure, testable,
   and directly usable from CLI `main`, REPL, or `ecinit` services."
  ([argv] (execute! argv {}))
  ([argv {:keys [world state-dir exec-fn restart-policy root-pub token now-unix]}]
   (let [args (vec argv)
         cmd (first args)
         rest-args (if (> (count args) 1) (subvec args 1) [])
         json? (has-flag? args "--json")
         exec-f (or exec-fn live-podman-exec)
         owned-world? (nil? world)
         w (or world (rp/open-world {:dir (or state-dir (default-state-dir))}))]
     (try
       (cond
         (or (nil? cmd) (= cmd "help") (= cmd "--help") (= cmd "-h"))
         {:exit 0 :stdout (str (usage-text) "\n") :stderr "" :data {:ok true :cmd :help}}

         (= cmd "top")
         (let [no-color? (has-flag? rest-args "--no-color")
               tree (top-view w)
               rendered (tui/render-tui tree {:no-color? no-color? :width 104})]
           {:exit 0 :stdout (str rendered "\n") :stderr "" :data {:ok true :cmd :top :count (count (fleet-from-world w))}})

         (= cmd "web")
         (let [host (opt-val rest-args "--host" "127.0.0.1")
               port (or (rp/parse-int (opt-val rest-args "--port" "7890")) 7890)
               h (pwb/start-web! {:host host :port port})]
           {:exit 0
            :stdout (str "✦ ecpod Moldable Workbench listening at " (:url h) "\n")
            :stderr ""
            :data {:ok true :cmd :web :url (:url h) :port (:port h) :handle h}})

         (= cmd "proxy")
         (let [listen (opt-val rest-args "--listen" "/tmp/enchant-podman.sock")
               upstream (opt-val rest-args "--upstream"
                                 (or (ec.sys/env "ECPOD_UPSTREAM_SOCK")
                                     (str "/run/user/" (or (ec.sys/env "UID") "1000") "/podman/podman.sock")))
               strict? (has-flag? rest-args "--strict")
               h (rp/start-socket-proxy! {:listen-sock listen
                                          :upstream-sock upstream
                                          :world w
                                          :root-pub root-pub
                                          :token-fn (when token (fn [_] token))
                                          :now-fn (when now-unix (fn [] now-unix))
                                          :strict-speculate? strict?})]
           {:exit 0
            :stdout (str "✦ ecpod Plane-B socket proxy listening on " listen " -> " upstream "\n")
            :stderr ""
            :data {:ok true :cmd :proxy :listen listen :upstream upstream :handle h}})

         (= cmd "sync")
         (let [r (exec-f ["ps" "-a" "--format" "json"])]
           (if (not= 0 (:exit r))
             {:exit (:exit r) :stdout "" :stderr (:stderr r) :data {:ok false :cmd :sync}}
             (let [synced (rp/sync-ps-json! w (:stdout r))]
               {:exit 0 :stdout (format-out synced json?) :stderr "" :data (assoc synced :ok true :cmd :sync)})))

         (= cmd "blast")
         (let [target (first (remove #(str/starts-with? % "-") rest-args))]
           (if-not target
             {:exit 2 :stdout "" :stderr "Error: ecpod blast requires <container-name>\n" :data {:ok false}}
             (let [br (rp/blast-radius w target)]
               {:exit 0 :stdout (format-out br json?) :stderr "" :data (assoc br :ok true :cmd :blast)})))

         (= cmd "prove")
         (let [fleet (fleet-from-world w)
               res (rp/prove-isolation fleet "ecpod")]
           {:exit (if (:isolated? res) 0 1)
            :stdout (format-out res json?)
            :stderr ""
            :data (assoc res :ok (:isolated? res) :cmd :prove)})

         (= cmd "inspect")
         (let [path-str (opt-val rest-args "--path" nil)
               view-str (opt-val rest-args "--view" nil)
               dw (rp/datafy-world w {:now (or now-unix 1000)})
               path (when path-str (read-string path-str))
               node (if (sequential? path) (rp/nav-path dw path) dw)
               out (if (and view-str (meta node) (:ec.inspect/view (meta node)))
                     ((:ec.inspect/view (meta node)) (keyword view-str) {})
                     (datafy/datafy node))]
           {:exit 0 :stdout (format-out out json?) :stderr "" :data {:ok true :cmd :inspect :value out}})

         (= cmd "act")
         (let [act-str (first (remove #(str/starts-with? % "-") rest-args))]
           (if-not act-str
             {:exit 2 :stdout "" :stderr "Error: ecpod act requires an EDN action vector (e.g. '[:prove-isolation!]')\n" :data {:ok false}}
             (let [action (read-string act-str)
                   receipt (rp/dispatch-action! w action {:now (or now-unix 1000)})]
               {:exit (if (:ok receipt) 0 1)
                :stdout (format-out receipt json?)
                :stderr (if (:ok receipt) "" (str "Error: " (:error receipt) "\n"))
                :data (assoc receipt :cmd :act)})))

         (= cmd "eject")
         (let [target (first (remove #(str/starts-with? % "-") rest-args))
               to-str (str/lower-case (opt-val rest-args "--to" "rig"))
               db (d/db (:conn w))
               ent (when target (d/entity db [:ctr/name target]))
               pulled (when ent (d/pull db '[*] (:db/id ent)))]
           (if-not pulled
             {:exit 1 :stdout "" :stderr (str "Error: container \"" target "\" not found in ecpod world\n") :data {:ok false}}
             (let [ejected (case to-str
                             "ecvm"  (rp/eject->ecvm-spec pulled)
                             "realm" (rp/eject->realm-spec pulled)
                             "proc"  (rp/eject->rig-entry pulled :proc)
                             "value" (rp/eject->rig-entry pulled :value)
                             (rp/eject->rig-entry pulled :podman))]
               {:exit 0 :stdout (format-out ejected json?) :stderr "" :data (assoc ejected :ok true :cmd :eject)})))

         ;; Default: Drop-in 1:1 Podman Shim Mode!
         :else
         (let [ast (rp/parse-argv args)
               ec-opts (:ec-opts ast)
               spec (:spec ast)
               run-or-create? (or (= cmd "run") (= cmd "create"))
               ;; 1. Biscuit gate when root-pub + token provided
               auth-v (when (and root-pub token)
                        (rp/authorize-spec root-pub token
                                           (if run-or-create?
                                             (assoc spec :op cmd)
                                             {:op cmd})
                                           (or now-unix (ec.core.time/system-time :second))))]
           (cond
             (and auth-v (not= :allow (:verdict auth-v)))
             {:exit 125
              :stdout ""
              :stderr (str "Error: blocked by Enchant Biscuit capability gate (" (name (or (:reason auth-v) :denied)) ")\n")
              :data {:ok false :blocked :biscuit :verdict auth-v}}

             ;; 2. Speculative `--ec-dry-run` (zero containers touched!)
             (and run-or-create? (:ec-dry-run ec-opts))
             (let [sp (rp/speculate-create w spec)]
               {:exit (if (:safe? sp) 0 125)
                :stdout (format-out sp json?)
                :stderr (if (:safe? sp) "" "Error: speculative dry-run detected hazards\n")
                :data (assoc sp :cmd :dry-run)})

             ;; 3. Live execution (with optional Common Lisp `--ec-restarts`) + Datom mirror
             :else
             (let [res (if (and (:ec-restarts ec-opts) restart-policy)
                         (conds/with-condition-handler
                           restart-policy
                           (fn [] (rp/exec-resumable! exec-f args)))
                         (exec-f (:passthrough-argv ast)))]
               (when (= 0 (:exit res))
                 (cond
                   run-or-create?
                   (let [cname (or (:name spec) (str/trim (:stdout res)))]
                     (rp/record-container! w (assoc spec
                                                    :name cname
                                                    :id (str/trim (:stdout res))
                                                    :status (if (= cmd "run") :running :created))))
                   (= cmd "stop")
                   (when-let [t (first rest-args)] (rp/record-status! w t :exited))
                   (= cmd "start")
                   (when-let [t (first rest-args)] (rp/record-status! w t :running))
                   (= cmd "rm")
                   (when-let [t (last rest-args)] (rp/record-status! w t :removed))))
               (assoc res :data {:ok (= 0 (:exit res)) :cmd (keyword (or cmd "podman")) :restarted? (boolean (:restarted? res))})))))
       (finally
         (when (and owned-world? (not (contains? #{"web" "proxy"} cmd)))
           (rp/close-world! w)))))))

(defn main
  "CLI entrypoint for EnchantOS `ecpod`."
  ([] (main (vec (ec.sys/argv))))
  ([argv]
   (let [res (execute! argv)]
     (when (seq (:stdout res)) (print (:stdout res)))
     (when (seq (:stderr res)) (println (:stderr res)))
     (when (contains? #{:web :proxy} (get-in res [:data :cmd]))
       ;; Keep daemon/workbench alive until terminated
       (loop [] (ec.system.process/sleep 60000) (recur)))
     (when (not= 0 (:exit res))
       (ec.sys/exit (:exit res))))))
