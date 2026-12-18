(ns ^:native dev.realm.host
  (:require [ec.system.realm.reload :as reload] [dev.repl.core :as repl] [dev.source.transaction]
            [dev.repl.debugger :as dbg]
            [dev.repl.inspector :as insp]
            [dev.ask :as ask]))

;; ============================================================================
;; dev.realm.host — Pure-Enchant Living Project Realm & Interactive Session Host
;;
;; 0 lines of custom Rust server plumbing! Uses existing native builtins:
;;   `ec.io.net/{listen-unix, connect-unix, accept, recv, send, close}`
;;   `ec.data.json/{encode, decode}` · `ec.system.process/{spawn, exit, alive?}`
;;   `ec.repl.{core, debugger, inspector}` · `ec.realm/run-isolated`
;;
;; Reads `env.ec` (`:paths`, `:aliases`, `:repl {:init-ns :preload :aliases :socket}`),
;; keeps the project realm live across evals, supports suspended CL/Smalltalk
;; debug sessions, Smalltalk discoverability, live->source promotion, and
;; speculative isolated realm forks.
;; ============================================================================

(defn- join-path [root p]
  (if (or (ec.str/starts-with? p "/") (= root ".") (= root ""))
    p
    (str root "/" p)))

(defn read-project-manifest
  "Read `env.ec` (or `env.bl`) in `root` as pure data (never executes code)."
  [root]
  (let [p-ec (join-path root "env.ec")
        p-bl (join-path root "env.bl")
        path (cond
               (ec.io.files/exists? p-ec) p-ec
               (ec.io.files/exists? p-bl) p-bl
               :else nil)]
    (when path
      (try
        (let [forms (ec.edn/read-string-all (ec.io.files/read path))]
          (first (filter map? forms)))
        (catch _ nil)))))

(defn boot-project-realm!
  "Configure the live runtime from `env.ec` (`:paths`, `:aliases`, `:repl`)
   and return a living realm state handle."
  ([] (boot-project-realm! "."))
  ([root] (boot-project-realm! root {}))
  ([root opts]
   (dev.source.transaction/recover-tx! root)
   (let [manifest  (read-project-manifest root)
         repl-cfg  (or (:repl manifest) {})
         alias-kws (or (:aliases opts) (:aliases repl-cfg) [:dev])
         base-ps   (or (:paths manifest) ["src"])
         alias-ps  (reduce (fn [acc ak]
                             (let [acfg (get (:aliases manifest) ak)
                                   eps  (or (:extra-paths acfg) [])]
                               (vec (concat acc eps))))
                           []
                           alias-kws)
         all-ps    (vec (concat base-ps alias-ps))]
     ;; Register project paths on the live loader
     (reduce (fn [_ p]
               (let [full (join-path root p)]
                 (when (ec.io.files/dir? full)
                   (ec.sys/add-load-path full)))
               nil)
             nil
             all-ps)
     ;; Preload configured namespaces (best-effort)
     (let [preloads (or (:preload repl-cfg) [])
           loaded   (reduce (fn [acc ns-sym]
                              (let [ns-s (str ns-sym)]
                                (try
                                  (ec.sys/ensure-loaded ns-s)
                                  (conj acc {:ns ns-s :ok true})
                                  (catch e
                                    (conj acc {:ns ns-s :ok false :error (str e)})))))
                            []
                            preloads)
           init-ns  (str (or (:init-ns opts) (:init-ns repl-cfg) "user"))]
       (ec.env/set-ns! init-ns)
       {:root      root
        :project   (or (:name manifest) "enchant-project")
        :init-ns   init-ns
        :paths     all-ps
        :preloaded loaded
        :started-ns (ec.core.time/monotonic :millisecond)
        :sessions  (atom {"default" {:id        "default"
                                     :ns        init-ns
                                     :star1     nil
                                     :star2     nil
                                     :star3     nil
                                     :star-e    nil
                                     :suspended {}}})}))))

(defn- ensure-session! [realm sid]
  (let [sid (if (and (string? sid) (> (count sid) 0)) sid "default")]
    (when-not (contains? @(:sessions realm) sid)
      (swap! (:sessions realm) assoc sid
             {:id        sid
              :ns        (:init-ns realm)
              :star1     nil
              :star2     nil
              :star3     nil
              :star-e    nil
              :suspended {}}))
    sid))

(defn- sync-star-vars! [ns-s s1 s2 s3 se]
  (let [prev (ec.env/set-ns! ns-s)]
    (try
      (eval (list 'def '*1 (list 'quote s1)))
      (eval (list 'def '*2 (list 'quote s2)))
      (eval (list 'def '*3 (list 'quote s3)))
      (eval (list 'def '*e (list 'quote se)))
      (finally
        (ec.env/set-ns! prev)))))

(defn- record-eval-outcome! [realm sid res]
  (let [cur-s (get @(:sessions realm) sid)
        ns-s  (or (:ns res) (:ns cur-s) (:init-ns realm))]
    (cond
      (= (:status res) :suspended)
      (let [did (:debug-id res)]
        (swap! (:sessions realm)
               (fn [m]
                 (let [s (get m sid)]
                   (assoc m sid (assoc s :suspended (assoc (:suspended s) did res))))))
        res)

      (= (:status res) :ok)
      (let [v  (:value res)
            s1 (:star1 cur-s)
            s2 (:star2 cur-s)]
        (swap! (:sessions realm)
               (fn [m]
                 (let [s (get m sid)]
                   (assoc m sid (assoc s :ns ns-s :star1 v :star2 s1 :star3 s2)))))
        (sync-star-vars! ns-s v s1 s2 (:star-e cur-s))
        res)

      :else
      (let [err (or (:error res) "error")]
        (swap! (:sessions realm)
               (fn [m]
                 (let [s (get m sid)]
                   (assoc m sid (assoc s :ns ns-s :star-e err)))))
        (sync-star-vars! ns-s (:star1 cur-s) (:star2 cur-s) (:star3 cur-s) err)
        res))))

(defn- kw-or-nil [x]
  (cond
    (nil? x) nil
    (keyword? x) x
    (string? x) (let [s (if (ec.str/starts-with? x ":")
                          (ec.str/subs x 1 (count x))
                          x)]
                  (keyword s))
    :else nil))

(defn- wire-safe
  "Normalize any Enchant value to clean JSON-encodable data (keywords/symbols/pids -> strings)."
  [v]
  (cond
    (nil? v) nil
    (or (boolean? v) (int? v) (float? v) (string? v)) v
    (keyword? v) (name v)
    (symbol? v) (str v)
    (ec.system.process/pid? v) (str v)
    (atom? v) {"__atom" (wire-safe @v)}
    (fn? v) (str "#<fn " (ec.env/type-tag v) ">")
    (map? v)
    (reduce (fn [acc entry]
              (let [k (first entry)
                    val (second entry)
                    ks (cond
                         (string? k) k
                         (keyword? k) (name k)
                         :else (str k))]
                (assoc acc ks (wire-safe val))))
            {}
            v)
    (or (vector? v) (list? v) (set? v) (seq? v))
    (mapv wire-safe (vec v))
    :else (pr-str v)))

(defn handle-op!
  "Execute one realm control/REPL/debugger/discoverability operation map `req`
   against living `realm`. Keys may be keywords or JSON strings."
  [realm req]
  (let [g   (fn [k] (let [v (get req k)] (if (some? v) v (get req (name k)))))
        op  (let [raw (g :op)] (if (keyword? raw) (name raw) (str raw)))
        sid (ensure-session! realm (g :session))]
    (cond
      (= op "memory")
      {:ok true :schema "ec.mem.runtime.v1" :scope "process"
       :pid (ec.sys/pid) :counters (ec.mem/stats)}

      (= op "status")
      (let [sess (get @(:sessions realm) sid)]
        {:ok         true
         :project    (:project realm)
         :root       (:root realm)
         :realm-id   (ec.realm/current-id)
         :session    sid
         :ns         (:ns sess)
         :paths      (:paths realm)
         :suspended  (vec (keys (:suspended sess)))
         :dirty-vars (count (repl/dirty))
         :namespaces (count (ec.env/namespaces))})

      (= op "eval")
      (let [code       (str (or (g :code) ""))
            sess       (get @(:sessions realm) sid)
            target-ns  (or (g :ns) (:ns sess) (:init-ns realm))
            timeout-ms (or (g :timeout_ms) (g :timeout-ms) 30000)
            res        (dbg/start-debug-eval! target-ns code {:timeout-ms timeout-ms})]
        (record-eval-outcome! realm sid res)
        (if (= (:status res) :suspended)
          {:ok          false
           :status      "suspended"
           :debug_id    (:debug-id res)
           :level       (:level res)
           :condition   (wire-safe (:condition res))
           :frames      (wire-safe (:frames res))
           :restarts    (wire-safe (:restarts res))
           :proof_hints (wire-safe (:proof-hints res))}
          {:ok     (= (:status res) :ok)
           :status (name (:status res))
           :value  (when (= (:status res) :ok) (pr-str (:value res)))
           :out    (or (:out res) "")
           :ns     (or (:ns res) target-ns)
           :error  (:error res)}))

      (= op "debug")
      (let [did    (str (or (g :debug_id) (g :debug-id) ""))
            sess   (get @(:sessions realm) sid)
            active (get (:suspended sess) did)]
        (if-not active
          {:ok false :error (str "no suspended debug session '" did "' (active: " (vec (keys (:suspended sess))) ")")}
          (let [act-kw (or (kw-or-nil (g :action)) :eval-in-frame)
                cmd    {:action   act-kw
                        :frame-id (or (g :frame_id) (g :frame-id))
                        :code     (g :code)
                        :expr     (g :expr)
                        :ns       (g :ns)
                        :restart  (kw-or-nil (g :restart))
                        :value    (g :value)
                        :args     (g :args)
                        :sym      (g :sym)
                        :expected (g :expected)
                        :file     (g :file)
                        :save?    (boolean (or (g :save) (g :save?)))
                        :path     (g :path)
                        :view     (kw-or-nil (g :view))}
                res    (dbg/debug-command! active cmd)]
            ;; Clean up old debug-id if execution resumed (either finished or suspended at a new debug-id)
            (when (or (= act-kw :restart) (= act-kw :abort))
              (swap! (:sessions realm)
                     (fn [m]
                       (let [s (get m sid)]
                         (assoc m sid (assoc s :suspended (dissoc (:suspended s) did))))))
              (when (:status res)
                (record-eval-outcome! realm sid res)))
            (cond
              (= (:status res) :suspended)
              {:ok           false
               :status       "suspended"
               :debug_id     (:debug-id res)
               :level        (:level res)
               :condition    (wire-safe (:condition res))
               :frames       (wire-safe (:frames res))
               :restarts     (wire-safe (:restarts res))
               :last_restart (wire-safe (:last-restart res))}

              (= (:status res) :ok)
              {:ok           true
               :status       "ok"
               :value        (pr-str (:value res))
               :out          (or (:out res) "")
               :ns           (:ns res)
               :last_restart (wire-safe (:last-restart res))}

              (= (:status res) :error)
              {:ok           false
               :status       "error"
               :error        (:error res)
               :last_restart (wire-safe (:last-restart res))}

              :else
              (wire-safe res)))))

      (= op "inspect")
      (let [sess   (get @(:sessions realm) sid)
            target (or (g :target) "*1")
            val    (if (= target "*1")
                     (:star1 sess)
                     (let [r (ec.eval/eval-captured (:ns sess) (str target))]
                       (if (:ok r) (:value r) (throw (:error r)))))
            opts   {:path      (or (g :path) [])
                    :view      (or (kw-or-nil (g :view)) :summary)
                    :max-depth (or (g :max_depth) (g :max-depth) 3)
                    :max-items (or (g :max_items) (g :max-items) 16)}]
        (wire-safe (insp/inspect val opts)))

      (= op "discover")
      (let [kind      (or (g :kind) (g :subop) "browse")
            target    (g :target)
            sess      (get @(:sessions realm) sid)
            prev-rns  (ec.system.process/pdict-get :repl/ns)
            prev      (ec.env/set-ns! (:ns sess))]
        (ec.system.process/pdict-put :repl/ns (:ns sess))
        (try
          (let [ans
                (case kind
                  "browse"       (if (some? target)
                                   (dev.repl.core/browse (if (and (string? target) (ec.str/starts-with? target ":"))
                                                          (kw-or-nil target)
                                                          target))
                                   (dev.repl.core/browse))
                  "spotter"      (let [res (dev.repl.core/spotter (str (or target "")) {:k (or (g :k) 10)})]
                                   (if (and (sequential? res) (empty? res))
                                     (or (ask/discover-fallback "spotter" target) res)
                                     res))
                  "complete"     {:prefix target :candidates (dev.repl.core/completions (str (or target "")))}
                  "doc"          (let [res (dev.repl.core/doc target)]
                                   (if (or (nil? res) (and (map? res) (false? (:found res))))
                                     (or (ask/discover-fallback "doc" target) res)
                                     res))
                  "source"       {:symbol target :source (dev.repl.core/source target)}
                  "dir"          {:ns (or target (:ns sess)) :vars (if target (dev.repl.core/dir target) (dev.repl.core/dir))}
                  "apropos"      (let [ms (dev.repl.core/apropos (str (or target "")))]
                                   (if (empty? ms)
                                     (or (ask/discover-fallback "apropos" target) {:query target :matches ms})
                                     {:query target :matches ms}))
                  "find-doc"     (let [ms (dev.repl.core/find-doc (str (or target "")))]
                                   (if (empty? ms)
                                     (or (ask/discover-fallback "find-doc" target) {:query target :matches ms})
                                     {:query target :matches ms}))
                  "senders"      (dev.repl.core/senders target)
                  "impact"       (dev.repl.core/impact target)
                  "implementors" (dev.repl.core/implementors target)
                  "what-can"     (let [r (ec.eval/eval-captured (:ns sess) (str target))]
                                   (if (:ok r) (dev.repl.core/what-can (:value r)) {:ok false :error (:error r)}))
                  "find-fn"      (let [ex-args (or (g :args) [])
                                       ex-exp  (g :expected)
                                       ex-nss  (g :namespaces)]
                                   (dev.repl.core/find-fn ex-args ex-exp (if ex-nss {:namespaces ex-nss} {})))
                  "proof"        (dev.repl.core/proof target)
                  "trace"        (dev.repl.core/trace! target)
                  "untrace"      (if target (dev.repl.core/untrace! target) (dev.repl.core/untrace!))
                  "trace-log"    {:entries (dev.repl.core/trace-log (or (g :limit) 32))}
                  "dirty"        {:vars (if target (dev.repl.core/dirty target) (dev.repl.core/dirty))}
                  "macroexpand"  (let [r (ec.eval/eval-captured (:ns sess) (str "(ec.env/macroexpand-all '" target ")"))]
                                   (if (:ok r) {:expanded (pr-str (:value r))} {:ok false :error (:error r)}))
                  {:ok false :error (str "unknown discover kind: " kind)})]
            {:ok true :kind kind :result (dev.realm.host/wire-safe ans)})
          (catch e
            {:ok false :kind kind :error (str e)})
          (finally
            (ec.system.process/pdict-put :repl/ns prev-rns)
            (ec.env/set-ns! prev))))

      (= op "reload")
      (let [files (g :files)
            nss   (g :namespaces)]
        (try
          (let [paths (vec (concat (map #(join-path (:root realm) (str %)) (or files []))
                                  (map #(or (ec.sys/source-path (str %))
                                            (throw (str "unknown namespace " %))) (or nss []))))
                result (if (and (= 1 (count paths)) (nil? (ec.env/loaded-source (first paths))))
                         (do (ec.sys/load-file (first paths)) {:ok true :reloaded paths})
                         (reload/reload-files! paths))]
            (assoc result :files (vec (or files []))
                          :namespaces (mapv (fn [n] {:ns (str n) :ok true}) (or nss []))))
          (catch e
            {:ok false :error (str e)})))

      (= op "commit-def")
      (try
        (let [sym (g :symbol)
              res (repl/save-def! sym {:file    (when-let [file (g :file)] (join-path (:root realm) file))
                                       :root    (:root realm)
                                       :code    (g :code)
                                       :basis   (g :basis)
                                       :dry-run (boolean (or (g :dry_run) (g :dry-run)))})]
          (wire-safe res))
        (catch e
          {:ok false :error (str e)}))

      (= op "fork")
      (try
        (let [code (str (or (g :code) "nil"))
              sess (get @(:sessions realm) sid)
              res  (repl/fork! code {:ns (or (g :ns) (:ns sess)) :caps (g :caps)})]
          {:ok       true
           :realm_id (:realm-id res)
           :result   (wire-safe (:result res))})
        (catch e
          {:ok false :error (str e)}))

      :else
      {:ok false :error (str "unknown realm op: " op)})))

;; ── Unix-Socket Server & Client (pure Enchant over ec.io.net/*) ────────────────

(defn- unwrap-ok [res label]
  (if (and (tuple? res) (= (elem res 0) :ok))
    (elem res 1)
    (throw (str label ": " (pr-str res)))))

(defn- read-line-sock [sock]
  (let [r (ec.io.net/recv sock 0 15000)]
    (when (and (tuple? r) (= (elem r 0) :ok))
      (let [raw (elem r 1)
            s   (if (string? raw) raw (ec.str/from-unicode raw))]
        (ec.str/trim-right s)))))

(defn rpc-unix
  "Send one JSON-line op to a running project realm at `sock-path` and decode reply."
  [sock-path req]
  (let [sock (unwrap-ok (ec.io.net/connect-unix sock-path :line) "connect-unix")]
    (try
      (ec.io.net/send sock (str (ec.data.json/encode req) "\n"))
      (let [line (read-line-sock sock)]
        (when line
          (ec.data.json/decode line)))
      (finally
        (ec.io.net/close sock)))))

(defn serve-unix!
  "Start a living project realm listening on Unix domain socket `sock-path`
   in pure Enchant. Handles JSON-line ops (`status`, `eval`, `debug`, `inspect`,
   `discover`, `reload`, `commit-def`, `fork`, `stop`)."
  ([realm sock-path]
   (when (ec.io.files/exists? sock-path)
     (ec.io.files/rm sock-path))
   (let [srv  (unwrap-ok (ec.io.net/listen-unix sock-path :line) "listen-unix")
         stop (atom false)]
     (try
       (loop []
         (when-not @stop
           (let [acc  (try (ec.io.net/accept srv) (catch _ nil))
                 conn (when (and (tuple? acc) (= (elem acc 0) :ok)) (elem acc 1))]
             (when conn
               (try
                 (let [line (read-line-sock conn)]
                   (when (and (string? line) (> (count (ec.str/trim line)) 0))
                     (let [req (try (ec.data.json/decode (ec.str/trim line)) (catch e {:op "invalid" :err (str e)}))
                           op  (get req "op")]
                       (if (= op "stop")
                         (do
                           (reset! stop true)
                           (ec.io.net/send conn "{\"ok\":true,\"stopping\":true}\n"))
                         (let [resp (handle-op! realm req)]
                           (ec.io.net/send conn (str (ec.data.json/encode resp) "\n")))))))
                 (catch e
                   (try (ec.io.net/send conn (str (ec.data.json/encode {:ok false :error (str e)}) "\n")) (catch _ nil)))
                 (finally
                   (try (ec.io.net/close conn) (catch _ nil)))))
             (recur))))
       (finally
         (try (ec.io.net/close srv) (catch _ nil))
         (when (ec.io.files/exists? sock-path)
           (try (ec.io.files/rm sock-path) (catch _ nil))))))))
