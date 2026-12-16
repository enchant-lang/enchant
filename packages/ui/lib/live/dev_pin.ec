;; Dev-only visual pin overlay, source-map resolver, Work Inbox sender, and
;; Loom Workspace session launcher. Auto-wired into `web/serve` from user-wide
;; `~/.config/bl/env.bl` (or project `env.bl` `:dev-pin`). Always inert in
;; release images and unauthorized remote requests.
(ns live.dev-pin
  (:require [bl.env :as env]
            [bl.json :as json]
            [live.hiccup :as hiccup]
            [web]))

(def ^:private Conn :"Elixir.Plug.Conn")
(def ^:private PNG-MAGIC (ec.data.bytes/from-iolist (list 137 80 78 71 13 10 26 10)))
(def ^:private MAX-ASSET-BYTES 131072)
(def ^:private MAX-PNG-BYTES 4194304)
(def ^:private MAX-TOTAL-PNG-BYTES 67108864)
;; A batch holds any number of pins. One station send carries at most five
;; files totaling 8 MiB, so screenshots past the first send follow in the
;; same thread, in sends that each fit.
(def ^:private FILES-PER-SEND 5)
(def ^:private BYTES-PER-SEND 7340032)
(def ^:private MAX-INDEX-FILES 256)
(def ^:private MAX-SOURCE-BYTES 131072)

(defonce ^:private source-index-cache (atom {}))

;; ── Configuration & Dev Gate ──────────────────────────────────────────

(defn- release-image? []
  (= "release" (System/get_env "BEAM_LISP_IMAGE")))

(defn- current-uid []
  (try (str (:uid (File/stat! "/proc/self"))) (catch _ "1000")))

(defn- default-loom-socket []
  (or (not-empty (System/get_env "BL_DEV_PIN_LOOM_SOCKET"))
      (not-empty (System/get_env "LOOM_TUI_SOCKET"))
      (let [rt (or (not-empty (System/get_env "XDG_RUNTIME_DIR"))
                   (str "/run/user/" (current-uid)))]
        (str rt "/loom-tui/render.sock"))))

(defn- default-messages-socket []
  (or (not-empty (System/get_env "BL_DEV_PIN_MESSAGES_SOCKET"))
      (not-empty (System/get_env "WORK_MESSAGES_SOCKET"))
      "/run/workstation-messages/control.sock"))

(defn- read-user-dev-pin-fallback
  "Fallback reader for ~/.config/bl/env.bl (or $BL_USER_ENV) when running on an
   older bl.env that does not merge user-wide defaults yet."
  []
  (when (and (not (release-image?))
             (not= "1" (System/get_env "BL_NO_USER_ENV")))
    (let [override (not-empty (System/get_env "BL_USER_ENV"))
          path (or override
                   (when-let [base (or (not-empty (System/get_env "XDG_CONFIG_HOME"))
                                       (when-let [h (not-empty (System/get_env "HOME"))] (str h "/.config")))]
                     (str base "/bl/env.bl")))]
      (when (and path (File/regular? path))
        (try
          (let [r (env/literal path) v (get r :ok)]
            (when (map? v) (:dev-pin v)))
          (catch _ nil))))))

(defn- find-git-root [dir]
  (loop [cur (Path/expand dir) depth 0]
    (cond
      (> depth 16) nil
      (or (File/dir? (Path/join cur ".git")) (File/regular? (Path/join cur ".git"))) cur
      :else
      (let [parent (Path/dirname cur)]
        (if (or (nil? parent) (= parent cur) (<= (count (Path/split parent)) 3))
          nil
          (recur parent (inc depth)))))))

(def ^:private RE-NON-SLUG (Regex/compile! "[^a-z0-9]+"))
(def ^:private RE-NS-LINE (Regex/compile! "^\\s*\\(ns\\s+(?:\\^[^\\s]+\\s+)?([A-Za-z0-9_.\\-]+)"))
(def ^:private RE-FN-LINE (Regex/compile! "^\\s*\\((?:defn-?|(?:[A-Za-z0-9_.-]+/)?def(?:part|view|look)|def)\\s+(?:\\^[^\\s]+\\s+)?([A-Za-z0-9_.\\-!?*+/<>=]+)"))
(def ^:private RE-HICCUP-LINE (Regex/compile! "\\[:[a-z][a-z0-9\\-]*[# .\\]]"))
(def ^:private RE-PART-LINE (Regex/compile! "\\((?:[A-Za-z0-9_.-]+/)?(?:element|part)\\s+:[a-z]"))
(def ^:private RE-LITERAL-KEY (Regex/compile! ":key\\s+(?::([^\\s,)}\\]]+)|\"([^\"]+)\")"))
(def ^:private RE-ATTR-LINE (Regex/compile! ":data-part|:data-ui-component|:id\\s+\"|:on-click"))

(defn- slugify [s]
  (let [lower (String/downcase (str (or s "app")))
        cleaned (Regex/replace RE-NON-SLUG lower "-")
        parts (remove empty? (String/split cleaned "-"))]
    (if (seq parts) (join "-" parts) "app")))

(defn- git-branch [root]
  (try
    (let [head-path (Path/join root ".git/HEAD")]
      (when (File/regular? head-path)
        (let [line (String/trim (File/read! head-path))]
          (if (String/starts_with? line "ref: refs/heads/")
            (subs line 16)
            (subs line 0 (min 12 (count line)))))))
    (catch _ nil)))

(defn- parse-tailnet-env [s]
  (when (and (string? s) (seq (String/trim s)))
    (vec (remove empty? (map String/trim (String/split s ","))))))

(defn- prod-env? []
  (let [e (or (System/get_env "EC_ENV") (System/get_env "BL_ENV") "")]
    (or (= "production" e) (= "prod" e))))

(defn effective-config
  "Resolve the effective dev-pin configuration for `cwd`, or nil if disabled.
   Opt-out in development: enabled by default unless running in a release image,
   EC_ENV/BL_ENV=production|prod, EC_DEV_PIN=0 / BL_DEV_PIN=0, :devtools false,
   or :dev-pin false / {:enabled? false}."
  ([] (effective-config (BeamLisp/cwd)))
  ([cwd]
   (when (and (not (release-image?))
              (not (prod-env?))
              (not= "0" (System/get_env "BL_DEV_PIN"))
              (not= "0" (System/get_env "EC_DEV_PIN"))
              (not= :off (Process/get :bl.serve/devtools)))
     (let [proj (try (env/project cwd) (catch _ nil))
           proj-dp (when (map? proj) (:dev-pin proj))
           raw-dp (cond
                    (map? proj-dp) proj-dp
                    (= false proj-dp) {:enabled? false}
                    (= true proj-dp) {:enabled? true}
                    :else (let [fb (read-user-dev-pin-fallback)]
                            (cond
                              (map? fb) fb
                              (= true fb) {:enabled? true}
                              (= false fb) {:enabled? false}
                              :else nil)))
           force-on? (or (= "1" (System/get_env "BL_DEV_PIN"))
                         (= "1" (System/get_env "EC_DEV_PIN")))
           dp (cond
                (and (map? raw-dp) (= false (:enabled? raw-dp))) nil
                (and (map? proj) (= false (:devtools proj)) (not force-on?)) nil
                (map? raw-dp) raw-dp
                :else {:enabled? true})]
       (when (and dp (not= false (:enabled? dp)))
         (let [project-root (Path/expand (or (not-empty (System/get_env "BL_DEV_PIN_PROJECT_ROOT"))
                                             (:project-root dp)
                                             (when (and proj (:path proj)) (:root proj))
                                             (find-git-root cwd)
                                             cwd))
               project-name (or (not-empty (when proj (:name proj)))
                                (not-empty (Path/basename project-root))
                                "enchant-app")
               user (or (not-empty (System/get_env "BL_DEV_PIN_USER"))
                        (not-empty (:user dp))
                        (not-empty (System/get_env "USER"))
                        "dev")
               harness (or (not-empty (System/get_env "BL_DEV_PIN_HARNESS"))
                           (not-empty (:harness dp))
                           "agy")
               tailnet-users (or (parse-tailnet-env (System/get_env "BL_DEV_PIN_TAILNET_USERS"))
                                 (when (seq (:tailnet-users dp)) (:tailnet-users dp))
                                 [user])
               fb-dp (when (or (nil? (:tailnet-reporters dp)) (nil? (:tailnet-aliases dp))
                               (nil? (:workspace-url dp)) (nil? (:workspace-label dp)))
                       (read-user-dev-pin-fallback))
               tailnet-reporters (or (parse-tailnet-env (System/get_env "BL_DEV_PIN_TAILNET_REPORTERS"))
                                     (when (vector? (:tailnet-reporters dp)) (:tailnet-reporters dp))
                                     (when (and (map? fb-dp) (vector? (:tailnet-reporters fb-dp))) (:tailnet-reporters fb-dp))
                                     [])
               raw-aliases (or (when (map? (:tailnet-aliases dp)) (:tailnet-aliases dp))
                               (when (and (map? fb-dp) (map? (:tailnet-aliases fb-dp))) (:tailnet-aliases fb-dp))
                               {})
               tailnet-aliases (into {} (map (fn [[k v]] [(String/downcase (str k)) (str v)]) raw-aliases))]
           {:enabled? true
            :source-map? (and (not= "0" (System/get_env "BL_DEV_SOURCEMAP"))
                              (not= false (:source-map? dp)))
            :allow-direct-launch? (not= false (:allow-direct-launch? dp))
            :auto-launch? (= true (:auto-launch? dp))
            :user user
            :harness harness
            :topic-prefix (or (not-empty (:topic-prefix dp)) "pin")
            :messages-socket (or (not-empty (:messages-socket dp)) (default-messages-socket))
            :loom-socket (or (not-empty (:loom-socket dp)) (default-loom-socket))
            :tailnet-users (vec (distinct (map String/downcase tailnet-users)))
            :tailnet-reporters (vec (distinct (map String/downcase tailnet-reporters)))
            :tailnet-aliases tailnet-aliases
            :project-root project-root
            :project-name project-name
            :project-slug (slugify project-name)
            :workspace-url (or (not-empty (System/get_env "BL_DEV_PIN_WORKSPACE_URL"))
                               (not-empty (:workspace-url dp))
                               (when (map? fb-dp) (not-empty (:workspace-url fb-dp))))
            :workspace-label (or (not-empty (System/get_env "BL_DEV_PIN_WORKSPACE_LABEL"))
                                 (not-empty (:workspace-label dp))
                                 (when (map? fb-dp) (not-empty (:workspace-label fb-dp)))
                                 "Workspace")
            :branch (git-branch project-root)}))))))

;; ── Tailnet & Loopback Identity Authorization ─────────────────────────

(defn- loopback-ip? [ip]
  (or (= ip (tuple 127 0 0 1))
      (= ip (tuple 0 0 0 0 0 0 0 1))
      (and (ec.core.types/tuple? ip)
           (= 4 (ec.core.collections.tuple/size ip))
           (= 127 (ec.core.collections.tuple/element-at-1 1 ip)))))

(defn- normalize-identity [raw]
  (when (and (string? raw) (seq (String/trim raw)))
    (String/downcase (String/trim raw))))

(defn- resolve-alias [raw-login aliases]
  (let [id (normalize-identity raw-login)
        local-part (when id (first (String/split id "@")))]
    (or (get aliases id)
        (get aliases local-part)
        local-part
        id)))

(defn- identity-allowed? [raw allowlist aliases]
  (when-let [id (normalize-identity raw)]
    (let [local-part (first (String/split id "@"))
          aliased (normalize-identity (resolve-alias id aliases))]
      (boolean (some (fn [allowed]
                       (let [a (String/downcase allowed)
                             a-local (first (String/split a "@"))]
                         (or (= a "*")
                             (= id a) (= local-part a) (= id a-local) (= local-part a-local)
                             (and aliased (or (= aliased a) (= aliased a-local))))))
                     allowlist)))))

(defn authorize-viewer
  "Verify whether the HTTP request belongs to the dev owner or an authorized
   Tailnet collaborator (reporter) via Tailnet identity headers or loopback."
  [conn cfg]
  (let [ts-login (or (web/req-header conn "tailscale-user-login")
                     (web/req-header conn "work-user-id")
                     (web/req-header conn "x-station-viewer")
                     (web/req-header conn "x-webauth-user"))
        ts-name  (web/req-header conn "tailscale-user-name")
        aliases  (:tailnet-aliases cfg {})
        remote   (or (maps/get :remote_ip conn nil) (maps/get :remote-ip conn nil))]
    (cond
      (and (string? ts-login) (seq (String/trim ts-login)))
      (let [clean-login (String/trim ts-login)
            viewer-name (resolve-alias clean-login aliases)
            display (or (not-empty ts-name) viewer-name clean-login)]
        (cond
          (identity-allowed? clean-login (:tailnet-users cfg) aliases)
          {:authorized? true
           :role "owner"
           :viewer viewer-name
           :login (String/downcase clean-login)
           :display-name display
           :via "tailnet"
           :can-launch? (:allow-direct-launch? cfg)
           :can-view-source? true}

          (identity-allowed? clean-login (:tailnet-reporters cfg) aliases)
          {:authorized? true
           :role "reporter"
           :viewer viewer-name
           :login (String/downcase clean-login)
           :display-name display
           :via "tailnet"
           :can-launch? false
           :can-view-source? false}

          :else
          {:authorized? false :reason "tailnet user not authorized"}))

      (loopback-ip? remote)
      {:authorized? true
       :role "owner"
       :viewer (:user cfg)
       :login (String/downcase (:user cfg))
       :display-name (:user cfg)
       :via "loopback"
       :can-launch? (:allow-direct-launch? cfg)
       :can-view-source? true}

      :else
      {:authorized? false :reason "remote viewer requires verified tailnet identity"})))

;; ── Source Map Resolution & Static AST Fallback Index ─────────────────

(def ^:private SKIP-DIRS #{".git" ".local" ".bl" "node_modules" "target" "_build" "deps" "vendor" "result"})

(defn- source-file? [path]
  (boolean (some (fn [ext] (String/ends_with? path ext))
                 [".ec" ".ec.org" ".bl" ".bl.org" ".bl.md"])))

(defn- list-source-files
  ([root] (list-source-files root "" 0 []))
  ([root rel depth acc]
   (if (or (> depth 10) (>= (count acc) MAX-INDEX-FILES))
     acc
     (let [dir (if (empty? rel) root (Path/join root rel))
           res (file/list_dir dir)]
       (if (not= :ok (ec.core.collections.tuple/element-at-1 1 res))
         acc
         (reduce
           (fn [acc entry]
             (if (>= (count acc) MAX-INDEX-FILES)
               acc
               (let [name (unicode/characters_to_binary entry)
                     child-rel (if (empty? rel) name (str rel "/" name))
                     child-abs (Path/join root child-rel)]
                 (cond
                   (String/starts_with? name ".") acc
                   (contains? SKIP-DIRS name) acc
                   (= :ok (ec.core.collections.tuple/element-at-1 1 (File/read_link child-abs))) acc
                   (File/dir? child-abs) (list-source-files root child-rel (inc depth) acc)
                   (source-file? name)
                   (conj acc child-rel)
                   :else acc))))
           acc (ec.core.collections.tuple/element-at-1 2 res)))))))

(defn- safe-read-source [root rel-or-abs]
  (when (and (string? rel-or-abs) (seq rel-or-abs))
    (let [root-abs (Path/expand root)
          cand (Path/expand rel-or-abs root-abs)
          ext-ok? (source-file? cand)]
      (when (and ext-ok? (String/starts_with? cand (str root-abs "/"))
                 (loop [p cand]
                   (or (= p root-abs)
                       (and (not= :ok (ec.core.collections.tuple/element-at-1 1 (File/read_link p)))
                            (recur (Path/dirname p))))))
        (try
          (let [info (File/stat! cand)]
            (when (and (= :regular (:type info)) (<= (:size info) MAX-SOURCE-BYTES))
              {:path cand :rel (Path/relative_to cand root-abs) :text (File/read! cand)}))
          (catch _ nil))))))

(defn- snippet-around [text line-num radius]
  (let [lines (String/split (or text "") "\n")
        total (count lines)
        ln (max 1 (min total (or line-num 1)))
        start (max 1 (- ln radius))
        end (min total (+ ln radius))]
    (mapv (fn [n]
            {:line n
             :text (nth lines (dec n) "")
             :focus (= n ln)})
          (range start (inc end)))))

(defn- parse-bl-src
  "Parse `file:line|ns/fn` into {:file :line :symbol}."
  [raw]
  (when (and (string? raw) (seq raw))
    (let [parts (String/split raw "|" (list (tuple :parts 2)))
          loc (first parts)
          sym (when (= 2 (count parts)) (second parts))
          colon-parts (String/split loc ":")]
      (when (>= (count colon-parts) 2)
        (let [line-str (last colon-parts)
              file-str (join ":" (butlast colon-parts))
              line-num (try (String/to_integer line-str) (catch _ nil))]
          (when (and (seq file-str) (integer? line-num) (pos? line-num))
            {:file file-str :line line-num :symbol sym}))))))

(defn- index-file-entries [rel text]
  (let [lines (String/split text "\n")]
    (loop [i 0 cur-ns nil cur-fn nil out []]
      (if (>= i (count lines))
        out
        (let [ln (inc i)
              line (nth lines i)
              ns-m (Regex/run RE-NS-LINE line)
              next-ns (if ns-m (second ns-m) cur-ns)
              fn-m (Regex/run RE-FN-LINE line)
              next-fn (if fn-m (second fn-m) cur-fn)
              sym (cond
                    (and next-ns next-fn) (str next-ns "/" next-fn)
                    next-ns next-ns
                    next-fn next-fn
                    :else nil)
              key-match (Regex/run RE-LITERAL-KEY line)
              key (when key-match (or (not-empty (nth key-match 1 nil)) (nth key-match 2 nil)))
              interesting? (or key (some? fn-m)
                               (Regex/match? RE-HICCUP-LINE line)
                               (Regex/match? RE-PART-LINE line)
                               (Regex/match? RE-ATTR-LINE line))]
          (recur (inc i) next-ns next-fn
                 (if interesting?
                   (conj out {:file rel :line ln :symbol sym :text line :key key})
                   out)))))))

(defn- project-source-index [root]
  (let [files (list-source-files root)
        previous (get @source-index-cache root)
        index (into {} (keep (fn [file]
                               (when-let [source (safe-read-source root file)]
                                 (let [text (:text source) cached (get previous file)]
                                   [file (if (= text (:text cached)) cached
                                           {:text text :entries (index-file-entries file text)})]))) files))]
    (swap! source-index-cache assoc root index)
    (mapcat (fn [file] (get-in index [file :entries])) files)))

(defn- score-index-entry [entry hint]
  (let [line (:text entry)
        id (not-empty (get hint "id"))
        part (not-empty (get hint "part"))
        comp (not-empty (get hint "component"))
        tag (not-empty (get hint "tag"))
        text (not-empty (get hint "text"))
        classes (get hint "classes" [])
        key (get hint "key")
        s (if (and (string? key) (seq key)
                   (= (:key entry) (if (String/starts_with? key ":") (subs key 1) key))) 160 0)
        s (if (and id (or (includes? line (str "#" id))
                          (includes? line (str ":id \"" id "\""))))
            (+ s 60) s)
        s (if (and comp (includes? line (str "\"" comp "\""))) (+ s 50) s)
        s (if (and part (or (includes? line (str "/element :" part " "))
                            (includes? line (str "(part :" part))
                            (includes? line (str ":data-part \"" part "\""))
                            (includes? line (str ":" part " "))))
            (+ s 35) s)
        s (if (and text (>= (count text) 3)
                   (includes? line (str "\"" (subs text 0 (min 36 (count text))) "\"")))
            (+ s 45) s)
        s (if (and tag (or (includes? line (str "[:" tag " "))
                           (includes? line (str "[:" tag "."))
                           (includes? line (str "[:" tag "#"))
                           (includes? line (str "[:" tag "]"))))
            (+ s 15) s)
        s (+ s (reduce (fn [acc cls]
                         (if (and (string? cls) (>= (count cls) 3)
                                  (or (includes? line (str "." cls))
                                      (includes? line cls)))
                           (+ acc 8) acc))
                       0 (take 4 classes)))]
    s))

(defn resolve-source
  "Resolve an explicit source location or find a unique matching line in project source."
  [project-root payload]
  (let [parsed (parse-bl-src (get payload "src"))]
    (if-let [src-doc (when parsed (safe-read-source project-root (:file parsed)))]
      {:found true
       :confidence "exact"
       :file (:rel src-doc)
       :abs_path (:path src-doc)
       :line (:line parsed)
       :symbol (:symbol parsed)
       :snippet (snippet-around (:text src-doc) (:line parsed) 5)}
      (let [entries (project-source-index project-root)
            best (reduce (fn [acc entry]
                           (let [sc (score-index-entry entry payload)]
                             (cond
                               (> sc (:score acc)) {:score sc :entry entry}
                               (= sc (:score acc)) (dissoc acc :entry)
                               :else acc)))
                         {:score 14 :entry nil} entries)]
        (if-let [hit (:entry best)]
          (if-let [src-doc (safe-read-source project-root (:file hit))]
            {:found true
             :confidence "indexed"
             :file (:rel src-doc)
             :abs_path (:path src-doc)
             :line (:line hit)
             :symbol (:symbol hit)
             :snippet (snippet-around (:text src-doc) (:line hit) 5)}
            {:found false})
          {:found false})))))

;; ── Unix Socket IPC (Work Inbox + Loom TUI Workspace) ─────────────────

(defn- recv-line [peer timeout]
  (loop [chunks [] total 0]
    (let [[status chunk] (gen_tcp/recv peer 0 timeout)]
      (cond
        (not= status :ok)
        (if (seq chunks) [:ok (join "" chunks)] [status chunk])
        (> (+ total (ec.str/byte-size chunk)) 8388608)
        [:error :too_large]
        (ends-with? chunk "\n")
        [:ok (join "" (conj chunks chunk))]
        :else
        (recur (conj chunks chunk) (+ total (ec.str/byte-size chunk)))))))

(defn- messages-rpc! [socket-path payload]
  (let [[status peer] (gen_tcp/connect (tuple :local (String/to_charlist socket-path)) 0
                        (list (tuple :inet_backend :inet) :local :binary (tuple :packet :line)
                              (tuple :active false) (tuple :packet_size 8388608)) 3000)]
    (when (not= status :ok)
      (throw (ex-info (str "Work Inbox socket unavailable: " socket-path) {:reason peer})))
    (try
      (when (not= :ok (gen_tcp/send peer (str (json/encode payload) "\n")))
        (throw (ex-info "Failed to write to Work Inbox socket" {})))
      (let [[rstatus raw] (recv-line peer 8000)
            resp (when (= rstatus :ok) (json/decode raw))]
        (when-not resp
          (throw (ex-info "Work Inbox returned no response" {:status rstatus})))
        (if (get resp "ok")
          (get resp "result")
          (throw (ex-info (or (get resp "error") "Work Inbox declined request") {}))))
      (finally (gen_tcp/close peer)))))

(defn- loom-control! [socket-path payload]
  (let [[status peer] (gen_tcp/connect (tuple :local (String/to_charlist socket-path)) 0
                        (list (tuple :inet_backend :inet) :local :binary (tuple :packet 4)
                              (tuple :active false) (tuple :packet_size 1048576)) 3000)]
    (when (not= status :ok)
      (throw (ex-info (str "Loom Workspace socket unavailable: " socket-path) {:reason peer})))
    (try
      (when (not= :ok (gen_tcp/send peer (json/encode payload)))
        (throw (ex-info "Failed to send Loom Workspace control request" {})))
      (let [[rstatus raw] (gen_tcp/recv peer 0 8000)
            resp (when (= rstatus :ok) (json/decode raw))]
        (when-not resp
          (throw (ex-info "Loom Workspace returned no response" {:status rstatus})))
        resp)
      (finally (gen_tcp/close peer)))))

;; ── Screenshot Decoding, Disk Storage & Prompt Formatting ─────────────

(defn- decode-png-data-url [data-url]
  (when (and (string? data-url) (seq data-url))
    (let [trimmed (String/trim data-url)
          prefix "data:image/png;base64,"
          b64 (String/trim
                (if (String/starts_with? trimmed prefix)
                  (subs trimmed (count prefix))
                  trimmed))
          raw (Base/decode64! b64)]
      (when (> (ec.str/byte-size raw) MAX-PNG-BYTES)
        (throw (ex-info "Screenshot exceeds 4 MiB limit" {})))
      (when (or (< (ec.str/byte-size raw) 8)
                (not= PNG-MAGIC (ec.str/binary-part raw 0 8)))
        (throw (ex-info "Screenshot must be a valid PNG image" {})))
      {:bytes raw :b64 b64 :size (ec.str/byte-size raw)})))

(defn- normalize-pin [idx raw-pin project-root]
  (let [note (String/trim (str (get raw-pin "note" "")))
        tag (let [t (String/downcase (String/trim (str (get raw-pin "tag" "fix"))))]
              (if (contains? #{"fix" "bug" "polish" "copy" "idea"} t) t "fix"))
        url (str (get raw-pin "url" ""))
        viewport (str (get raw-pin "viewport" ""))
        elem-label (str (get raw-pin "element" "Page"))
        selector (str (get raw-pin "selector" ""))
        src-hint (get raw-pin "source_hint" {})
        src-raw (or (get raw-pin "src") (get src-hint "src"))
        resolved (resolve-source project-root (assoc (if (map? src-hint) src-hint {}) "src" src-raw))
        raw-shot (get raw-pin "screenshot")
        [png png-err] (if (and (string? raw-shot) (seq (String/trim raw-shot)))
                        (try [(decode-png-data-url raw-shot) nil]
                             (catch e [nil (or (ex-message e) "Invalid PNG screenshot")]))
                        [nil nil])
        fname (when png (str "pin-" (inc idx) "-" tag ".png"))]
    {:index (inc idx)
     :tag tag
     :note note
     :url url
     :viewport viewport
     :element elem-label
     :selector selector
     :source (when (:found resolved)
               {:file (:file resolved)
                :line (:line resolved)
                :symbol (:symbol resolved)
                :confidence (:confidence resolved)
                :snippet (mapv (fn [row] (select-keys row [:line :text :focus]))
                               (:snippet resolved))})
     :screenshot fname
     :screenshot-error png-err
     :png png}))

(defn- save-screenshots-local! [project-root batch-id pins]
  (let [dir (Path/join project-root (str ".work/inbox/" batch-id))]
    (File/mkdir_p! dir)
    (try (File/chmod! dir 448) (catch _ nil))
    (vec (keep (fn [p]
                 (when-let [png (:png p)]
                   (let [dest (Path/join dir (:screenshot p))]
                     (when-not (File/regular? dest)
                       (File/write! dest (:bytes png)))
                     dest)))
               pins))))

(defn- format-pin-section [pin]
  (let [src (:source pin)
        loc (when src (str (:file src) ":" (:line src)
                           (when (seq (:symbol src)) (str " · " (:symbol src)))))]
    (join "\n"
      (keep identity
        [(str "### Pin #" (:index pin) " [" (String/upcase (:tag pin)) "] " (:element pin))
         (when (seq (:note pin)) (:note pin))
         (when loc (str "- **Code:** `" loc "`"))
         (when (seq (:url pin)) (str "- **URL:** " (:url pin)))
         (when (seq (:selector pin)) (str "- **Element:** `" (:selector pin) "`"
                                          (when (seq (:viewport pin)) (str " (" (:viewport pin) ")"))))
         (when (:screenshot pin) (str "- **Screenshot:** `" (:screenshot pin) "`"))
         (when (and src (seq (:snippet src)))
           (str "```clojure\n"
                (join "\n" (map (fn [row]
                                  (str (if (:focus row) "→ " "  ") (:line row) " | " (:text row)))
                                (:snippet src)))
                "\n```"))]))))

(defn- build-message-body [cfg viewer pins]
  (let [meta-pins (mapv (fn [p] (dissoc p :png :screenshot-error)) pins)
        reporter? (= "reporter" (:role viewer))
        metadata {:version 1
                  :project (:project-name cfg)
                  :project_slug (:project-slug cfg)
                  :project_root (:project-root cfg)
                  :branch (:branch cfg)
                  :viewer (:viewer viewer)
                  :reporter (:viewer viewer)
                  :reporter_login (:login viewer)
                  :role (:role viewer)
                  :via (:via viewer)
                  :harness (:harness cfg)
                  :pins meta-pins}
        who-tag (when (seq (:viewer viewer))
                  (str " · reported by @" (:viewer viewer)
                       (when (and reporter? (seq (:login viewer)) (not= (:login viewer) (:viewer viewer)))
                         (str " (" (:login viewer) ")"))))
        header (if (= 1 (count pins))
                 (str "**Visual Pin** on `" (:project-name cfg) "`"
                      (when (:branch cfg) (str " (`" (:branch cfg) "`)"))
                      who-tag)
                 (str "**Batch of " (count pins) " Visual Pins** on `" (:project-name cfg) "`"
                      (when (:branch cfg) (str " (`" (:branch cfg) "`)"))
                      who-tag))
        sections (join "\n\n" (map format-pin-section pins))]
    (str header "\n\n" sections "\n\n<!-- loom-pin:v1 " (json/encode metadata) " -->")))

(defn- build-thread-title [cfg viewer pins]
  (let [first-pin (first pins)
        first-note (first (String/split (or (not-empty (:note first-pin)) (:element first-pin) "UI review") "\n"))
        short-note (if (> (count first-note) 64) (str (subs first-note 0 63) "…") first-note)
        who (when (and (= "reporter" (:role viewer)) (seq (:viewer viewer)))
              (str " · @" (:viewer viewer)))]
    (if (= 1 (count pins))
      (str "[" (:project-name cfg) " · " (:tag first-pin) who "] " short-note)
      (str "[" (:project-name cfg) " · " (count pins) " pins" who "] " short-note))))

(defn- build-session-prompt [cfg pins saved-paths thread-id]
  (let [intro (if (= 1 (count pins))
                (str "Please address this visual pin in " (:project-name cfg) " (" (:project-root cfg) ").")
                (str "Please address all " (count pins) " visual pins below in " (:project-name cfg) " (" (:project-root cfg) ") in one coordinated pass."))
        body (join "\n\n" (map format-pin-section pins))
        files-part (when (seq saved-paths)
                     (str "\n\nSaved screenshots on disk (inspect them directly):\n"
                          (join "\n" (map #(str "- " %) saved-paths))))
        thread-part (when (seq thread-id)
                      (str "\n\nWork Inbox thread: " thread-id))]
    (str intro "\n\n" body files-part thread-part)))

(defn- canonical-harness [h]
  (case (String/downcase (String/trim (str (or h "agy"))))
    "claude" "Claude"
    "codex" "Codex"
    "opencode" "OpenCode"
    "shell" "Shell"
    "Agy"))

;; ── HTTP Assets & Route Handlers ──────────────────────────────────────

(defn- load-asset [file]
  (let [override (not-empty (System/get_env "BL_DEV_PIN_ASSETS_ROOT"))]
    (if override
      (File/read! (Path/join override file))
      (let [src (try (BeamLisp.Loader/source_path "live.dev-pin") (catch _ nil))
            beside (when src (Path/join (Path/dirname src) file))]
        (if (and beside (File/regular? beside))
          (File/read! beside)
          (web/asset (str "lib/live/" file)))))))

(defn- json-resp [conn status data]
  (-> conn
      (web/resp-header "cache-control" "no-store")
      (web/json status data)))

(def ^:private PIN-MARKER-PREFIX "<!-- loom-pin:v1 ")
(def ^:private PIN-MARKER-SUFFIX " -->")

(defn- parse-pin-marker [body]
  (when (string? body)
    (when-let [start (index-of body PIN-MARKER-PREFIX)]
      (let [rest-str (subs body (+ start (count PIN-MARKER-PREFIX)))
            end (index-of rest-str PIN-MARKER-SUFFIX)]
        (when (some? end)
          (try
            (let [v (json/decode (subs rest-str 0 end))]
              (when (map? v) v))
            (catch _ nil)))))))

(defn- strip-pin-marker [body]
  (if-not (string? body)
    ""
    (if-let [idx (index-of body PIN-MARKER-PREFIX)]
      (String/trim (subs body 0 idx))
      (String/trim body))))

(defn- viewer-owns-pin? [meta viewer]
  (let [v-name (normalize-identity (:viewer viewer))
        v-login (normalize-identity (:login viewer))
        m-rep (normalize-identity (or (get meta "reporter") (get meta "viewer")))
        m-login (normalize-identity (get meta "reporter_login"))]
    (boolean
      (or (and v-login m-login (= v-login m-login))
          (and v-name m-rep (= v-name m-rep))))))

(defn- derive-batch-status [state replies owner-user]
  (let [st-name (get state "status")
        pending? (= true (get state "pending"))
        new? (= true (get state "new"))
        claimed? (= true (get state "claimed"))
        agent (get state "agent")
        handled-reply? (some (fn [r]
                               (let [b (String/downcase (str (get r "body" "")))]
                                 (or (includes? b "✓ handled")
                                     (includes? b "✓ marked handled")
                                     (includes? b "<!-- loom-pin-status:done -->"))))
                             replies)
        owner-replied? (some (fn [r]
                               (let [b (str (get r "body" ""))]
                                 (and (= owner-user (get r "sender"))
                                      (not (String/starts_with? b "[@")))))
                             replies)]
    (cond
      (or (= st-name "handled") handled-reply?)
      {:status "done" :status_label "Done" :agent nil}

      claimed?
      {:status "in_progress" :status_label (if (seq agent) (str "In Progress · " agent) "In Progress") :agent agent}

      (or (and pending? (not new?)) (= st-name "open") owner-replied?)
      {:status "in_review" :status_label "In Review" :agent nil}

      :else
      {:status "submitted" :status_label "Submitted" :agent nil})))

(defn- project-history-items [cfg viewer]
  (let [data (messages-rpc! (:messages-socket cfg) {:operation "list"})
        msgs (get data "messages" [])
        states (get data "states" {})
        wanted-topic (str (:topic-prefix cfg) "/" (:project-slug cfg))
        owner? (= "owner" (:role viewer))
        grouped (group-by #(get % "thread") msgs)]
    (->> (vals grouped)
         (keep (fn [posts]
                 (let [ordered (sort-by #(get % "created" 0) posts)
                       root (or (first (filter #(= (get % "id") (get % "thread")) ordered))
                                (first ordered))
                       topics (get root "inferredTopics" (get root "topics" [(get root "topic")]))
                       meta (parse-pin-marker (get root "body"))]
                   (when (and meta
                              (or (= (get meta "project_slug") (:project-slug cfg))
                                  (some #(= wanted-topic %) topics))
                              (or owner? (viewer-owns-pin? meta viewer)))
                     (let [tid (get root "thread")
                           st (get states tid {})
                           replies (vec (rest ordered))
                           status-info (derive-batch-status st replies (:user cfg))
                           raw-pins (get meta "pins" [])
                           safe-pins (mapv (fn [p]
                                             (let [base {:index (get p "index" 1)
                                                         :tag (get p "tag" "fix")
                                                         :element (get p "element" "")
                                                         :note (get p "note" "")
                                                         :url (get p "url" "")
                                                         :screenshot (get p "screenshot")}]
                                               (if (:can-view-source? viewer)
                                                 (assoc base :source (get p "source"))
                                                 base)))
                                           raw-pins)
                           clean-replies (mapv (fn [r]
                                                 {:id (get r "id")
                                                  :sender (get r "sender")
                                                  :body (strip-pin-marker (get r "body" ""))
                                                  :created (get r "created" 0)})
                                               replies)]
                       (merge status-info
                         {:thread_id tid
                          :title (get root "title" "")
                          :topic (get root "topic" wanted-topic)
                          :created (get root "created" 0)
                          :updated (get (last ordered) "created" (get root "created" 0))
                          :reporter (or (get meta "reporter") (get meta "viewer") (get root "sender"))
                          :pin_count (count safe-pins)
                          :pins safe-pins
                          :replies clean-replies
                          :reply_count (count clean-replies)}))))))
         (sort-by #(- (or (:updated %) 0)))
         (take 30)
         vec)))

(defn- handle-config [conn cfg viewer]
  (let [owner? (= "owner" (:role viewer))]
    (json-resp conn 200
      {:ok true
       :project (:project-name cfg)
       :project_slug (:project-slug cfg)
       :project_root (when owner? (:project-root cfg))
       :branch (when owner? (:branch cfg))
       :topic (str (:topic-prefix cfg) "/" (:project-slug cfg))
       :owner (:user cfg)
       :role (:role viewer)
       :viewer (:viewer viewer)
       :display_name (:display-name viewer)
       :via (:via viewer)
       :can_launch (:can-launch? viewer)
       :can_view_source (:can-view-source? viewer)
       :auto_launch (and owner? (:auto-launch? cfg))
       :harness (canonical-harness (:harness cfg))
       :harnesses (if owner? ["Agy" "Claude" "Codex"] [])
       :source_map (and owner? (:source-map? cfg))
       :workspace_url (:workspace-url cfg)
       :workspace_label (when (:workspace-url cfg) (:workspace-label cfg))
       :workspace_place_url (when-let [u (:workspace-url cfg)]
                              (str (Regex/replace (Regex/compile! "/+$") u "") "/places/" (:project-slug cfg)))})))

(defn- handle-source [conn cfg viewer]
  (let [[body conn] (web/read-body* conn)]
    (if-not (:can-view-source? viewer)
      (json-resp conn 200 {:ok true :found false})
      (let [payload (try (json/decode body) (catch _ {}))
            resolved (resolve-source (:project-root cfg) (if (map? payload) payload {}))]
        (json-resp conn 200 (assoc resolved :ok true))))))

(defn- handle-history [conn cfg viewer]
  (try
    (let [items (project-history-items cfg viewer)]
      (json-resp conn 200
        {:ok true
         :role (:role viewer)
         :viewer (:viewer viewer)
         :project (:project-name cfg)
         :items items}))
    (catch e
      (json-resp conn 502 {:ok false :error (ex-message e) :items []}))))

(defn- handle-reply [conn cfg viewer]
  (let [[body conn] (web/read-body* conn)
        payload (try (json/decode body) (catch _ nil))
        tid (when (map? payload) (not-empty (String/trim (str (get payload "thread_id" "")))))
        text (when (map? payload) (not-empty (String/trim (str (get payload "message" "")))))]
    (cond
      (or (nil? tid) (nil? text))
      (json-resp conn 400 {:ok false :error "thread_id and message are required"})

      :else
      (try
        (let [items (project-history-items cfg viewer)
              allowed? (some #(= tid (:thread_id %)) items)]
          (if-not allowed?
            (json-resp conn 403 {:ok false :error "You can only reply to your own pin requests on this project"})
            (let [reply-body (if (= "reporter" (:role viewer))
                               (str "[@" (:viewer viewer) "] " text)
                               text)
                  sent (messages-rpc! (:messages-socket cfg)
                         {:operation "send" :reply tid :body reply-body})]
              (json-resp conn 200 {:ok true :id (get sent "id") :thread_id tid}))))
        (catch e
          (json-resp conn 502 {:ok false :error (ex-message e)}))))))

(defn- resolve-recipients [cfg viewer]
  (let [owner (:user cfg)
        rep (:viewer viewer)]
    (if (and (= "reporter" (:role viewer)) (seq rep) (not= rep owner))
      (let [known (try (set (get (messages-rpc! (:messages-socket cfg) {:operation "people"}) "users" []))
                       (catch _ #{}))]
        (if (contains? known rep) [owner rep] [owner]))
      [owner])))

(defn file-chunks
  "Attachments in sends a station message accepts: at most FILES-PER-SEND
   files and BYTES-PER-SEND bytes each, in pin order."
  [files]
  (loop [fs files groups [] cur [] bytes 0]
    (if (empty? fs)
      (if (seq cur) (conj groups cur) groups)
      (let [f (first fs) n (or (:size f) 0)]
        (if (and (seq cur) (or (>= (count cur) FILES-PER-SEND) (> (+ bytes n) BYTES-PER-SEND)))
          (recur fs (conj groups cur) [] 0)
          (recur (rest fs) groups (conj cur f) (+ bytes n)))))))

(defn screenshot-range [group]
  (let [a (:index (first group)) b (:index (last group))]
    (if (= a b) (str "#" a) (str "#" a "–#" b))))

(defn- handle-send [conn cfg viewer]
  (let [[body conn] (web/read-body* conn)
        payload (try (json/decode body) (catch _ nil))]
    (if-not (map? payload)
      (json-resp conn 400 {:ok false :error "Invalid JSON payload"})
      (let [raw-pins (let [ps (get payload "pins")]
                       (cond
                         (and (vector? ps) (seq ps)) (vec ps)
                         (map? (get payload "pin")) [(get payload "pin")]
                         :else [payload]))
            pins (vec (map-indexed (fn [i p] (normalize-pin i p (:project-root cfg))) raw-pins))
            total-png (reduce + 0 (map #(or (get-in % [:png :size]) 0) pins))]
        (cond
          (empty? pins)
          (json-resp conn 400 {:ok false :error "At least one pin is required"})

          (> total-png MAX-TOTAL-PNG-BYTES)
          (json-resp conn 413 {:ok false :error "Screenshots exceed 64 MiB in one batch"})

          (and (= true (get payload "launch")) (not (:can-launch? viewer)))
          (json-resp conn 403 {:ok false :error "Direct session launch is owner-only; send to inbox instead"})

          :else
          (let [send-inbox? (not= false (get payload "send_inbox"))
                launch? (and (:can-launch? viewer)
                             (boolean (or (get payload "launch") (:auto-launch? cfg))))
                harness (canonical-harness (or (not-empty (get payload "harness")) (:harness cfg)))
                title (or (not-empty (String/trim (str (get payload "title" ""))))
                          (build-thread-title cfg viewer pins))
                msg-body (build-message-body cfg viewer pins)
                file-groups (file-chunks (vec (keep (fn [p]
                                                      (when-let [png (:png p)]
                                                        {:name (:screenshot p) :content (:b64 png)
                                                         :size (:size png) :index (:index p)}))
                                                    pins)))
                files (mapv #(dissoc % :size :index) (first file-groups))
                topics [(str (:topic-prefix cfg) "/" (:project-slug cfg)) (:project-slug cfg)]
                recipients (resolve-recipients cfg viewer)
                inbox-res (when send-inbox?
                            (try
                              (let [sent (messages-rpc! (:messages-socket cfg)
                                           {:operation "send"
                                            :to recipients
                                            :topics topics
                                            :title title
                                            :body msg-body
                                            :kind "task"
                                            :files files})
                                    tid (or (get sent "thread") (get sent "id"))]
                                (when (seq tid)
                                  (try
                                    (messages-rpc! (:messages-socket cfg)
                                      {:operation "link" :id tid :folder (:project-root cfg)})
                                    (catch _ nil)))
                                (let [later (when (seq tid)
                                              (vec (for [g (rest file-groups)]
                                                     (try
                                                       (messages-rpc! (:messages-socket cfg)
                                                         {:operation "send" :reply tid
                                                          :body (str "Screenshots for pins " (screenshot-range g) ".")
                                                          :files (mapv #(dissoc % :size :index) g)})
                                                       true
                                                       (catch _ false)))))]
                                  (cond-> {:ok true :id (get sent "id") :thread tid :topic (get sent "topic")}
                                    (some false? later) (assoc :screenshot_followups_failed (count (filter false? later))))))
                              (catch e {:ok false :error (ex-message e)})))
                thread-id (get inbox-res :thread)
                batch-id (or (not-empty thread-id)
                             (str "pin-" (ec.core.time/system-time :millisecond)))
                saved-paths (save-screenshots-local! (:project-root cfg) batch-id pins)
                launch-res (when launch?
                             (try
                               (let [prompt (build-session-prompt cfg pins saved-paths thread-id)
                                     meta-pins (mapv #(dissoc % :png :screenshot-error) pins)]
                                 (loom-control! (:loom-socket cfg)
                                   {:kind "control"
                                    :op "launch_pin_session"
                                    :harness harness
                                    :cwd (:project-root cfg)
                                    :project (:project-name cfg)
                                    :thread_id thread-id
                                    :title title
                                    :pins meta-pins
                                    :screenshots saved-paths
                                    :prompt prompt}))
                               (catch e {:ok false :error (ex-message e)})))
                ok? (cond
                      (and send-inbox? launch?) (or (:ok inbox-res) (= true (get launch-res "ok")))
                      send-inbox? (boolean (:ok inbox-res))
                      launch? (= true (get launch-res "ok"))
                      :else true)
                shot-warnings (vec (keep (fn [p]
                                           (when-let [err (:screenshot-error p)]
                                             (str "Pin #" (:index p) ": " err)))
                                         pins))
                out-pins (mapv (fn [p]
                                 (let [base (cond-> (select-keys (dissoc p :png) [:index :tag :element :screenshot])
                                              (:screenshot-error p) (assoc :screenshot_error (:screenshot-error p)))]
                                   (if (:can-view-source? viewer)
                                     (assoc base :source (:source p))
                                     base)))
                               pins)]
            (json-resp conn (if ok? 200 502)
              (cond-> {:ok ok?
                       :thread_id thread-id
                       :topics topics
                       :reporter (:viewer viewer)
                       :saved_screenshots (when (:can-view-source? viewer) saved-paths)
                       :inbox inbox-res
                       :launch launch-res
                       :pins out-pins}
                (seq shot-warnings) (assoc :screenshot_warnings shot-warnings)))))))))

(defonce ^:private !dimension-graph (atom nil))

(defn register-dimension-graph!
  "Optional hook for any Enchant app to expose its `live.self-evolving` ANF
   graph & architectural invariants through Dev Pin's `/__loom-pin/dimension`."
  [graph]
  (reset! !dimension-graph graph)
  graph)

(defn- handle-dimension-status [conn]
  (let [anf-ok (try (boolean (:ok (ec.anf/analyze-source "(ns probe)"))) (catch _ false))
        immortal-ok (try (boolean (ec.mem/immortal? (ec.mem/freeze {:ok true}))) (catch _ false))
        g @!dimension-graph
        g-st (when g @(:graph/state g))]
    (json-resp conn 200
      {:ok true
       :primitives {:zero-rc-immortal immortal-ok
                    :in-process-anf anf-ok
                    :wire-slot-crdt true
                    :temporal-diff true}
       :graph (if g-st
                {:mounted true
                 :modules (count (:modules g-st))
                 :views (count (:views g-st))
                 :invariants (count (or (:invariants g-st) []))
                 :reloads (or (:reloads g-st) 0)}
                {:mounted false})})))

(defonce ^:private !compiled-dim-js (atom nil))

(defn- handle-dimension-client-mjs [conn]
  (let [cached @!compiled-dim-js
        js (or cached
               (let [src (load-asset "dev_pin_dimension_client.bl")
                     res (try (ec.anf/compile-js src) (catch e {:ok false :error (str e)}))
                     out (if (:ok res)
                           (:js res)
                           (str "export function readiness_score(a,b,c,d){return (a?25:0)+(b?25:0)+(c?25:0)+(d?25:0);}\n"
                                "export function wire_savings_x(h,w){return w>0?Math.round(h/w):0;}\n"
                                "export function latency_tier(u){return u<500?1:(u<2000?2:3);}\n"))]
                 (reset! !compiled-dim-js (try (ec.mem/freeze out) (catch _ out)))
                 out))]
    (-> conn
        (web/resp-header "cache-control" "no-store")
        (web/bytes "application/javascript; charset=utf-8" js))))

(defonce ^:private !compiled-dock-js (atom nil))

(defn- handle-dock-physics-mjs [conn]
  (let [cached @!compiled-dock-js
        js (or cached
               (let [src (let [p1 (try (BeamLisp.Loader/source_path "ui.patterns.navigation.dock") (catch _ nil))]
                           (if (and p1 (File/regular? p1))
                             (File/read! p1)
                             (web/asset "../packages/ui/src/patterns/navigation/dock.ec")))
                     res (try (ec.anf/compile-js src) (catch e {:ok false :error (str e)}))
                     out (if (:ok res)
                           (:js res)
                           (str "export function clamp_num(v,lo,hi){return v<lo?lo:(v>hi?hi:v);}\n"
                                "export function project_pos(p,v,h,m,mx){return clamp_num(p+v*h,m,mx);}\n"
                                "export function snap_edge(cx,cy,vw,vh){const dl=cx,dr=vw-cx,dt=cy,db=vh-cy;return Math.min(dt,db)<Math.min(dl,dr)?(dt<db?2:0):(dl<dr?3:1);}\n"
                                "export function edge_orientation(e){return (e===1||e===3)?1:0;}\n"
                                "export function throw_duration_ms(s){return clamp_num(230+s*95,220,400);}\n"))]
                 (reset! !compiled-dock-js (try (ec.mem/freeze out) (catch _ out)))
                 out))]
    (-> conn
        (web/resp-header "cache-control" "no-store")
        (web/bytes "application/javascript; charset=utf-8" js))))

(defn- handle-dimension-analyze [conn]
  (let [[body conn] (web/read-body* conn)
        src (if (string? body) body "")
        t0 (ec.core.time/monotonic-time :microsecond)
        anf-res (try (ec.anf/analyze-source src) (catch e {:ok false :error (str e)}))
        js-res  (try (ec.anf/compile-js src) (catch e {:ok false :error (str e)}))
        dt-us (- (ec.core.time/monotonic-time :microsecond) t0)]
    (json-resp conn 200
      {:ok (boolean (:ok anf-res))
       :elapsed_us dt-us
       :ns (:ns anf-res)
       :nodes (:nodes anf-res)
       :defs (or (:defs anf-res) [])
       :callees (or (:callees anf-res) [])
       :error (or (:error anf-res) (:error js-res))
       :js (when (:ok js-res) (:js js-res))})))

(defn- handle-pin-request [conn path cfg viewer]
  (let [method (web/method conn)]
    (cond
      (not (:authorized? viewer))
      (-> conn (web/resp-header "cache-control" "no-store") (web/text 403 "Dev pin requires authorized dev/tailnet viewer"))

      (and (= method "get") (= path "/__loom-pin/pin.js"))
      (-> conn (web/resp-header "cache-control" "no-store") (web/js (load-asset "dev_pin.js")))

      (and (= method "get") (= path "/__loom-pin/pin.css"))
      (-> conn (web/resp-header "cache-control" "no-store") (web/bytes "text/css; charset=utf-8" (load-asset "dev_pin.css")))

      (and (= method "get") (= path "/__loom-pin/config"))
      (handle-config conn cfg viewer)

      (and (= method "get") (= path "/__loom-pin/history"))
      (handle-history conn cfg viewer)

      (and (= method "get") (= path "/__loom-pin/dimension"))
      (handle-dimension-status conn)

      (and (= method "get") (= path "/__loom-pin/dimension-client.mjs"))
      (handle-dimension-client-mjs conn)

      (and (= method "get") (= path "/__loom-pin/dock-physics.mjs"))
      (handle-dock-physics-mjs conn)

      (= method "post")
      (if (not= "1" (web/req-header conn "x-loom-pin"))
        (json-resp conn 403 {:ok false :error "Missing X-Loom-Pin header"})
        (case path
          "/__loom-pin/source" (handle-source conn cfg viewer)
          "/__loom-pin/send"   (handle-send conn cfg viewer)
          "/__loom-pin/launch" (handle-send conn cfg viewer)
          "/__loom-pin/reply"  (handle-reply conn cfg viewer)
          "/__loom-pin/dimension/analyze" (handle-dimension-analyze conn)
          (json-resp conn 404 {:ok false :error "Unknown dev-pin endpoint"})))

      :else
      (-> conn (web/resp-header "cache-control" "no-store") (web/text 405 "Method not allowed")))))

;; ── Transparent HTML Injection ────────────────────────────────────────

(def ^:private INJECT-TAG "<script src=\"/__loom-pin/pin.js\" defer></script>")

(defn- resp-header-value [conn wanted]
  (let [w (String/downcase wanted)
        ;; enchant-native: conn carries :resp-headers; live/router returns a bare
        ;; {:status :headers :resp-body} map, so fall back to :headers.
        native-hdrs (let [rh (maps/get :resp-headers conn nil)]
                      (if (and (map? rh) (seq rh)) rh (maps/get :headers conn nil)))]
    (if (map? native-hdrs)
      (some (fn [[k v]]
              (when (= w (String/downcase (str k))) (str v)))
            native-hdrs)
      (let [headers (maps/get :resp_headers conn (list))]
        (some (fn [pair]
                (when (and (ec.core.types/tuple? pair) (= 2 (ec.core.collections.tuple/size pair)))
                  (when (= w (String/downcase (str (ec.core.collections.tuple/element-at-1 1 pair))))
                    (str (ec.core.collections.tuple/element-at-1 2 pair)))))
              headers)))))

(defn- inject-html-body [body]
  (let [raw (if (string? body)
              body
              (try (ec.data.bytes/from-iolist body) (catch _ nil)))
        s (when raw (str raw))]
    (when (and (string? s)
               (not (includes? s "/__loom-pin/pin.js")))
      (let [body-idx (or (index-of s "</body>") (index-of s "</BODY>"))
            html-idx (when-not body-idx (or (index-of s "</html>") (index-of s "</HTML>")))]
        (cond
          (some? body-idx)
          (str (subs s 0 body-idx) INJECT-TAG (subs s body-idx))
          (some? html-idx)
          (str (subs s 0 html-idx) INJECT-TAG (subs s html-idx))
          :else nil)))))

(defn inject-response
  "Add the pin script to an eligible HTML response. Plug requires its before-send callback to return the connection."
  [conn]
  (if-not (ec.core.types/map? conn) conn
    (let [status (maps/get :status conn nil)
          ct (or (resp-header-value conn "content-type") "")
          ce (resp-header-value conn "content-encoding")
          native? (contains? conn :resp-body)
          body (if native? (maps/get :resp-body conn nil) (maps/get :resp_body conn nil))]
      (if (and (= 200 status)
               (nil? ce)
               (String/starts_with? (String/downcase ct) "text/html")
               (some? body))
        (if-let [injected (inject-html-body body)]
          (if native?
            (assoc conn :resp-body injected)
            (maps/put :resp_body injected conn))
          conn)
        conn))))

(defn wrap-plug
  "Wrap any `web/serve` plug function with dev-only Loom Pin routes, HTML
   injection, and automatic hiccup source mapping. Works identically on both
   BEAM (`Plug.Conn`) and `enchant-native` (response map). Returns `plug-fn`
   untouched when dev-pin is disabled or in release images."
  [plug-fn]
  (if-let [cfg (effective-config (BeamLisp/cwd))]
    (fn [conn]
      (let [path (web/path conn)
            viewer (authorize-viewer conn cfg)]
        (if (String/starts_with? path "/__loom-pin/")
          (handle-pin-request conn path cfg viewer)
          (if (:authorized? viewer)
            (let [plug-conn? (= Conn (maps/get :__struct__ conn nil))
                  req-conn (if plug-conn?
                             (ec.core.functions/apply Conn :register_before_send (list conn inject-response))
                             conn)]
              (hiccup/with-source-map (and (:source-map? cfg) (:can-view-source? viewer))
                (fn []
                  (let [resp (plug-fn req-conn)]
                    (if plug-conn? resp (inject-response resp))))))
            (plug-fn conn)))))
    plug-fn))
