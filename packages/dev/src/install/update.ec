(ns dev.install.update
  "Check for Enchant releases, maintain the non-blocking version cache, and self-update."
  (:require [clojure.string :as s]
            [dev.install :as install]))

(def default-repo "enchant-lang/enchant")
(def cache-schema-version 1)
(def ^:private mode-file 420) ;; 0o644
(def ^:private mode-exec 493) ;; 0o755

(defn- err-msg [e]
  (or (when (map? e) (:message e)) (str e)))

(def supported-assets
  {["linux" "x86_64"]   "enchant-linux-x86_64.tar.gz"
   ["linux" "aarch64"]  "enchant-linux-aarch64.tar.gz"
   ["darwin" "aarch64"] "enchant-darwin-aarch64.tar.gz"})

(defn asset-name
  "Return the release archive filename for OS and CPU architecture, or nil if unsupported."
  [os arch]
  (let [norm-os   (case (s/lower-case (str (or os "")))
                    "linux" "linux"
                    ("darwin" "macos") "darwin"
                    nil)
        norm-arch (case (s/lower-case (str (or arch "")))
                    ("x86_64" "amd64") "x86_64"
                    ("aarch64" "arm64") "aarch64"
                    nil)]
    (when (and norm-os norm-arch)
      (get supported-assets [norm-os norm-arch]))))

(defn- non-blank [v]
  (let [t (s/trim (str (or v "")))]
    (when (seq t) t)))

(defn- env-get [env k]
  (non-blank (if (map? env) (get env k) (ec.sys/env k))))

(defn- parse-int [x]
  (try (long (read-string (str x))) (catch _ nil)))

(defn parse-semver
  "Parse a 3-component semantic version like \"0.69.0\", \"v0.69.0\", or \"0.69.0-5c25c171e305\"."
  [raw]
  (when-let [t (non-blank raw)]
    (when-let [[_ a b c] (re-matches #"v?([0-9]+)\.([0-9]+)\.([0-9]+)(?:[-+].*)?" t)]
      [(parse-int a) (parse-int b) (parse-int c)])))

(defn parse-numeric-tag
  "Parse dotted numeric release tags such as \"v2026.13\" or \"v0.70.0\" into a vector of ints."
  [raw]
  (when-let [t (non-blank raw)]
    (when-let [[_ body] (re-matches #"v?([0-9]+(?:\.[0-9]+)+)" t)]
      (mapv parse-int (s/split body #"\.")))))

(defn extract-short-rev
  "Extract the hex commit suffix from an Enchant build version like \"0.69.0-5c25c171e305\"."
  [version]
  (when-let [t (non-blank version)]
    (when-let [[_ rev] (re-matches #"[0-9]+\.[0-9]+\.[0-9]+-([0-9a-fA-F]{7,40})" t)]
      (s/lower-case rev))))

(defn- compare-int-vecs [a b]
  (loop [i 0]
    (cond
      (and (= i (count a)) (= i (count b))) 0
      (= i (count a)) -1
      (= i (count b)) 1
      :else (let [x (nth a i) y (nth b i)]
              (cond (< x y) -1 (> x y) 1 :else (recur (inc i)))))))

(defn- rev-match? [a b]
  (let [la (some-> (non-blank a) s/lower-case)
        lb (some-> (non-blank b) s/lower-case)]
    (boolean
      (and la lb (>= (count la) 7) (>= (count lb) 7)
           (or (s/starts-with? la lb)
               (s/starts-with? lb la))))))

(defn compare-versions
  "Compare local installation metadata with a remote GitHub release map."
  [local remote]
  (let [tag          (:tag remote)
        remote-rev   (non-blank (:rev remote))
        local-rev    (or (non-blank (:rev local))
                         (non-blank (:installed-rev local))
                         (extract-short-rev (:build-version local)))
        local-tag    (non-blank (:installed-tag local))
        local-ver    (or (non-blank (:pkg-version local))
                         (non-blank (:build-version local)))
        local-sem    (parse-semver local-ver)
        remote-sem   (parse-semver tag)
        local-num    (parse-numeric-tag local-tag)
        remote-num   (parse-numeric-tag tag)]
    (cond
      (nil? (:asset-url remote))
      {:status :unavailable
       :update-available false
       :reason (str "Release " tag " does not include a prebuilt archive for this platform ("
                    (or (:asset remote) "unsupported") ").")}

      (and local-rev remote-rev (rev-match? local-rev remote-rev))
      {:status :up-to-date
       :update-available false
       :reason (str "Already on revision " (subs remote-rev 0 (min 12 (count remote-rev))) ".")}

      (and local-tag (= local-tag tag))
      (if (and remote-rev (non-blank (:installed-rev local))
               (not (rev-match? (:installed-rev local) remote-rev)))
        {:status :update-available
         :update-available true
         :reason (str "Release " tag " updated to revision "
                      (subs remote-rev 0 (min 12 (count remote-rev))) ".")}
        {:status :up-to-date
         :update-available false
         :reason (str "Already on release " tag ".")})

      (and local-sem remote-sem)
      (let [cmp (compare-int-vecs local-sem remote-sem)]
        (cond
          (< cmp 0) {:status :update-available :update-available true
                     :reason (str "Newer release " tag " available.")}
          (= cmp 0) {:status :up-to-date :update-available false
                     :reason (str "Already on version " local-ver ".")}
          :else     {:status :ahead :update-available false
                     :reason (str "Installed version " local-ver " is newer than " tag ".")}))

      (and local-num remote-num (= (count local-num) (count remote-num)))
      (let [cmp (compare-int-vecs local-num remote-num)]
        (cond
          (< cmp 0) {:status :update-available :update-available true
                     :reason (str "Newer release " tag " available.")}
          (= cmp 0) {:status :up-to-date :update-available false
                     :reason (str "Already on release " tag ".")}
          :else     {:status :ahead :update-available false
                     :reason (str "Installed release " local-tag " is newer than " tag ".")}))

      :else
      {:status :update-available
       :update-available true
       :reason (str "Release " tag " is available.")})))

(defn parse-sha256sums
  "Parse a SHA256SUMS file into a map of {filename lower-case-hex-digest}."
  [text]
  (reduce (fn [acc line]
            (let [trimmed (s/trim line)]
              (if (empty? trimmed)
                acc
                (let [[_ digest fname] (re-matches #"([0-9a-fA-F]{64})[ \t]+[*]?([^ \t]+)" trimmed)]
                  (when-not fname
                    (throw (ex-info (str "Invalid SHA256SUMS entry: " trimmed) {:line trimmed})))
                  (when (contains? acc fname)
                    (throw (ex-info (str "Duplicate SHA256SUMS entry for " fname) {:file fname})))
                  (assoc acc fname (s/lower-case digest))))))
          {} (s/split-lines (str (or text "")))))

(defn verify-sha256
  "Verify raw bytes (string or byte buffer) against an expected 64-character hex SHA-256 digest."
  [bytes expected-hex]
  (let [exp (s/lower-case (s/trim (str (or expected-hex ""))))
        act (s/lower-case (ec.io.crypto/hex-encode (ec.io.crypto/sha256 bytes)))]
    {:ok (and (= 64 (count exp)) (= exp act))
     :expected exp
     :actual act}))

(defn validate-tar-entries
  "Ensure every tar archive listing line is relative, free of `..`, and inside `enchant/`."
  [lines]
  (let [entries (remove s/blank? (map s/trim lines))]
    (when (empty? entries)
      (throw (ex-info "Archive is empty" {})))
    (doseq [e entries]
      (let [norm (if (s/starts-with? e "./") (subs e 2) e)
            parts (s/split norm #"/")]
        (when (or (s/starts-with? e "/")
                  (some #(= % "..") parts)
                  (not (or (= norm "enchant")
                           (s/starts-with? norm "enchant/"))))
          (throw (ex-info (str "Unsafe or unexpected path in archive: " e) {:entry e})))))
    {:ok true :count (count entries)}))

(defn validate-tag
  "Reject malformed release tags that could inject path or URL segments."
  [tag]
  (let [t (non-blank tag)]
    (when-not (and t (re-matches #"[A-Za-z0-9._-]+" t) (not (s/includes? t "..")))
      (throw (ex-info (str "Invalid release tag: " tag) {:tag tag})))
    t))

;; ── Paths, Cache & Install Receipts ─────────────────────────────────────────

(defn cache-path
  "Return the path to Enchant's update-check cache file."
  [env]
  (let [base (or (env-get env "XDG_CACHE_HOME")
                 (when-let [h (env-get env "HOME")] (str h "/.cache")))]
    (when base (str base "/enchant/update-check.json"))))

(defn state-path
  "Return the path to Enchant's user-level installation receipt."
  [env]
  (let [base (or (env-get env "XDG_STATE_HOME")
                 (when-let [h (env-get env "HOME")] (str h "/.local/state")))]
    (when base (str base "/enchant/install.json"))))

(defn- read-json-file [path]
  (when (and path (ec.io.files/file? path))
    (try (ec.data.json/decode (ec.io.files/read path))
         (catch _ nil))))

(defn- write-atomic-file! [path content mode]
  (let [slash (s/last-index-of path "/")
        dir   (if slash (subs path 0 slash) ".")
        fname (if slash (subs path (inc slash)) path)
        tmp   (str dir "/." fname ".ec-update." (ec.sys/pid) ".tmp")]
    (when (seq dir)
      (ec.io.files/mkdir-p dir))
    (ec.io.files/write tmp content)
    (when mode
      (ec.io.files/chmod tmp mode))
    (let [r (ec.io.files/rename tmp path)]
      (when (not= r :ok)
        (try (ec.io.files/rm tmp) (catch _ nil))
        (throw (ex-info (str "Failed to replace " path ": " r) {:path path :error r}))))
    path))

(defn- write-atomic-symlink! [target link-path]
  (let [slash (s/last-index-of link-path "/")
        dir   (if slash (subs link-path 0 slash) ".")
        fname (if slash (subs link-path (inc slash)) link-path)
        tmp   (str dir "/." fname ".ec-link." (ec.sys/pid) ".tmp")]
    (when (seq dir)
      (ec.io.files/mkdir-p dir))
    (try (ec.io.files/rm tmp) (catch _ nil))
    (let [sres (ec.io.files/symlink target tmp)]
      (when (not= sres :ok)
        (throw (ex-info (str "Failed to create symlink " link-path ": " sres) {:path link-path}))))
    (let [r (ec.io.files/rename tmp link-path)]
      (when (not= r :ok)
        (try (ec.io.files/rm tmp) (catch _ nil))
        (throw (ex-info (str "Failed to activate symlink " link-path ": " r) {:path link-path}))))
    link-path))

(defn read-install-receipt
  "Load release metadata recorded during installation, if present."
  [share-dir env]
  (or (when share-dir (read-json-file (str share-dir "/enchant-native/.release.json")))
      (read-json-file (state-path env))))

(defn read-update-cache
  "Read the cached update check result, or nil if absent or invalid."
  [env]
  (read-json-file (cache-path env)))

(defn write-update-cache!
  "Atomically write the update check cache file."
  [env data]
  (when-let [p (cache-path env)]
    (try
      (write-atomic-file! p (str (ec.data.json/encode data) "\n") mode-file)
      (catch _ nil))))

(defn- truthy-env? [env k]
  (when-let [v (env-get env k)]
    (contains? #{"1" "true" "yes" "on"} (s/lower-case v))))

(defn cached-update-info
  "Return cached update metadata when a newer Enchant release is available, or nil."
  ([] (cached-update-info nil nil))
  ([local-info] (cached-update-info local-info nil))
  ([local-info env]
   (when-not (or (truthy-env? env "ENCHANT_NO_UPDATE_CHECK")
                 (some? (env-get env "CI")))
     (when-let [c (read-update-cache env)]
       (when (and (map? c) (true? (get c "update_available")))
         (let [latest-tag (non-blank (get c "latest_tag"))
               latest-rev (non-blank (get c "latest_rev"))
               pkg-ver    (non-blank (:pkg-version local-info))
               build-ver  (or (non-blank (:build-version local-info))
                              (non-blank (get c "current_version")))
               git-rev    (or (non-blank (:git-rev local-info))
                              (extract-short-rev build-ver))
               already?   (or (and git-rev latest-rev (rev-match? git-rev latest-rev))
                              (and pkg-ver latest-tag
                                   (= (s/replace latest-tag #"^v" "") pkg-ver)))]
           (when (and latest-tag (not already?))
             {"latest_tag" latest-tag
              "latest_rev" latest-rev
              "current_version" build-ver
              "release_url" (get c "release_url")
              "command" "ec update"
              "notice" (str "Update available: Enchant " latest-tag
                            (when build-ver (str " (current: " build-ver ")"))
                            ". Let the user know and offer to run `ec update` to upgrade.")})))))))

(defn cached-update-notice
  "Return a concise update notice string when a newer Enchant release is cached, or nil."
  ([] (cached-update-notice nil nil))
  ([local-info] (cached-update-notice local-info nil))
  ([local-info env]
   (when-let [info (cached-update-info local-info env)]
     (get info "notice"))))

;; ── Target & Argument Resolution ────────────────────────────────────────────

(defn- parent-dir [path]
  (when-let [p (non-blank path)]
    (let [clean (if (and (> (count p) 1) (s/ends-with? p "/"))
                  (subs p 0 (dec (count p)))
                  p)
          idx   (s/last-index-of clean "/")]
      (when (and idx (> idx 0))
        (subs clean 0 idx)))))

(defn- sibling-share [dir]
  (when (and dir (re-find #"/bin/?$" dir))
    (s/replace dir #"/bin/?$" "/share")))

(defn- cargo-build-path? [exe-path]
  (boolean
    (and exe-path
         (or (re-find #"/target/(release|debug)/enchant-native$" exe-path)
             (re-find #"/target/[^/]+/(release|debug)/enchant-native$" exe-path)))))

(defn- nix-store-path? [exe-path]
  (boolean (and exe-path (s/starts-with? exe-path "/nix/store/"))))

(defn resolve-target
  "Resolve destination directories for self-update, refusing unsafe in-place writes to Nix store or Cargo build targets."
  [{:keys [prefix dir]} exe-path env]
  (let [plan-env (if (map? env)
                   {:install-dir (env-get env "ENCHANT_INSTALL_DIR")
                    :xdg-bin     (env-get env "XDG_BIN_HOME")
                    :xdg-data    (env-get env "XDG_DATA_HOME")
                    :home        (env-get env "HOME")}
                   {})]
    (cond
      prefix
      (install/plan (assoc plan-env :prefix prefix))

      dir
      (install/plan (assoc plan-env :dir dir))

      (nix-store-path? exe-path)
      {:error (str "Enchant is running from the read-only Nix store (" exe-path "). "
                   "Update with `nix profile upgrade` / `nix profile install github:"
                   (or (env-get env "ENCHANT_REPO") default-repo)
                   "`, or pass --prefix DIR to install a standalone copy.")}

      (cargo-build-path? exe-path)
      {:error (str "Enchant is running from a local Cargo build (" exe-path "). "
                   "Update with `git pull && ./bin/ec install --self`, or pass --prefix DIR / --dir DIR to install a release.")}

      :else
      (let [exe-bin (parent-dir exe-path)]
        (if exe-bin
          (let [sib (sibling-share exe-bin)
                share (cond
                        (and sib (ec.io.files/dir? (str sib "/enchant-native"))) sib
                        sib sib
                        :else (or (env-get env "XDG_DATA_HOME")
                                  (when-let [h (env-get env "HOME")] (str h "/.local/share"))))]
            {:bin exe-bin :share share :man (when share (str share "/man/man1/ec.1"))})
          (install/plan plan-env))))))

(defn parse-args
  "Parse CLI arguments for `ec update`."
  [argv global-json]
  (loop [args (vec argv)
         cfg  {:check false
               :force false
               :no-man false
               :cache-only false
               :json (boolean global-json)
               :channel nil
               :version nil
               :prefix nil
               :dir nil
               :repo nil}]
    (if (empty? args)
      cfg
      (let [a (first args)
            more (rest args)]
        (cond
          (= a "--check")      (recur (vec more) (assoc cfg :check true))
          (= a "--force")      (recur (vec more) (assoc cfg :force true))
          (= a "--no-man")     (recur (vec more) (assoc cfg :no-man true))
          (= a "--cache-only") (recur (vec more) (assoc cfg :cache-only true :check true))
          (= a "--json")       (recur (vec more) (assoc cfg :json true))
          (= a "--version")
          (if (seq more)
            (recur (vec (rest more)) (assoc cfg :version (first more)))
            {:error "usage: ec update: --version requires a release tag" :usage? true})
          (s/starts-with? a "--version=")
          (recur (vec more) (assoc cfg :version (subs a (count "--version="))))
          (= a "--channel")
          (if (seq more)
            (recur (vec (rest more)) (assoc cfg :channel (first more)))
            {:error "usage: ec update: --channel requires stable or nightly" :usage? true})
          (s/starts-with? a "--channel=")
          (recur (vec more) (assoc cfg :channel (subs a (count "--channel="))))
          (= a "--prefix")
          (if (seq more)
            (recur (vec (rest more)) (assoc cfg :prefix (first more)))
            {:error "usage: ec update: --prefix requires a directory path" :usage? true})
          (s/starts-with? a "--prefix=")
          (recur (vec more) (assoc cfg :prefix (subs a (count "--prefix="))))
          (or (= a "--dir") (= a "--bin-dir"))
          (if (seq more)
            (recur (vec (rest more)) (assoc cfg :dir (first more)))
            {:error "usage: ec update: --dir requires a directory path" :usage? true})
          (s/starts-with? a "--dir=")
          (recur (vec more) (assoc cfg :dir (subs a (count "--dir="))))
          (= a "--repo")
          (if (seq more)
            (recur (vec (rest more)) (assoc cfg :repo (first more)))
            {:error "usage: ec update: --repo requires OWNER/REPO" :usage? true})
          (s/starts-with? a "--repo=")
          (recur (vec more) (assoc cfg :repo (subs a (count "--repo="))))
          :else
          {:error (str "usage: ec update: unknown option '" a "'") :usage? true})))))

;; ── HTTP & Release Discovery ────────────────────────────────────────────────

(defn- url-origin [url]
  (when-let [[_ origin] (re-find #"^(https?://[^/]+)" (str url))]
    origin))

(defn- resolve-redirect-url [current-url location]
  (cond
    (or (s/starts-with? location "http://")
        (s/starts-with? location "https://"))
    location
    (s/starts-with? location "/")
    (str (url-origin current-url) location)
    :else location))

(defn- tls-missing-error? [msg]
  (let [m (s/lower-case (str msg))]
    (or (s/includes? m "libssl")
        (s/includes? m "openssl")
        (s/includes? m "dlopen"))))

(defn- curl-fetch-to-file! [url headers dest timeout-ms]
  (let [secs (str (max 1 (quot (+ timeout-ms 999) 1000)))
        hargs (mapcat (fn [[k v]] ["-H" (str k ": " v)]) headers)
        args (vec (concat ["-fsSL" "--max-time" secs "--connect-timeout" secs
                           "-w" "\n%{http_code}\n%{url_effective}" "-o" dest]
                          hargs [url]))
        [out code] (ec.sys/cmd "curl" args {:stderr_to_stdout true})]
    (if (zero? code)
      (let [lines (s/split-lines (s/trim out))
            n (count lines)
            final-url (when (>= n 1) (nth lines (dec n)))
            status (if (>= n 2) (or (parse-int (nth lines (- n 2))) 200) 200)]
        {:status status :final-url (or final-url url) :file dest})
      {:status 0 :error (s/trim out) :final-url url})))

(defn- http-get
  "Perform a bounded GET request following up to 5 redirects. Drops Authorization across origins."
  [url {:keys [headers timeout-ms follow-redirects]
        :or {headers {} timeout-ms 15000 follow-redirects true}}]
  (loop [cur-url url
         cur-hdrs headers
         hops 0]
    (let [res (try
                (ec.http/request {:method "GET"
                                  :url cur-url
                                  :headers cur-hdrs
                                  :timeout-ms timeout-ms
                                  :verify-peer true})
                (catch e
                  (let [m (err-msg e)]
                    {:error m :tls-missing (tls-missing-error? m)})))]
      (cond
        (:tls-missing res)
        (let [tmp (str (ec.sys/tmp-dir) "/ec-http-" (ec.sys/pid) "-" (ec.sys/unique-id) ".tmp")]
          (try
            (let [cr (curl-fetch-to-file! cur-url cur-hdrs tmp timeout-ms)]
              (if (= 200 (:status cr))
                {:status 200 :body (ec.io.files/read tmp) :headers {} :final-url (:final-url cr)}
                {:status (:status cr) :error (or (:error cr) "curl failed") :final-url (:final-url cr)}))
            (finally
              (try (ec.io.files/rm tmp) (catch _ nil)))))

        (:error res)
        res

        (and follow-redirects
             (contains? #{301 302 303 307 308} (:status res))
             (< hops 5)
             (get (:headers res) "location"))
        (let [next-url (resolve-redirect-url cur-url (get (:headers res) "location"))
              same-origin? (= (url-origin cur-url) (url-origin next-url))
              next-hdrs (if same-origin?
                          cur-hdrs
                          (dissoc cur-hdrs "Authorization" "authorization"))]
          (recur next-url next-hdrs (inc hops)))

        :else
        (assoc res :final-url cur-url)))))

(defn- trim-trailing-slash [s]
  (if (and s (> (count s) 1) (s/ends-with? s "/"))
    (subs s 0 (dec (count s)))
    s))

(defn- github-headers [version env accept]
  (let [token (or (env-get env "GITHUB_TOKEN") (env-get env "GH_TOKEN"))
        h0    {"User-Agent" (str "enchant/" (or version "0"))}
        h1    (if accept (assoc h0 "Accept" accept) h0)]
    (if token (assoc h1 "Authorization" (str "Bearer " token)) h1)))

(defn- release-from-api-json [data asset-fname release-base]
  (let [tag     (non-blank (get data "tag_name"))
        assets  (or (get data "assets") [])
        by-name (into {} (map (fn [a] [(get a "name") (get a "browser_download_url")]) assets))
        asset-u (get by-name asset-fname)
        sums-u  (get by-name "SHA256SUMS")
        rev-u   (get by-name "revision")]
    (when tag
      {:tag tag
       :name (or (get data "name") tag)
       :prerelease (boolean (get data "prerelease"))
       :published-at (get data "published_at")
       :release-url (or (get data "html_url") (str release-base "/releases/tag/" tag))
       :asset asset-fname
       :asset-url asset-u
       :sums-url sums-u
       :rev-url rev-u})))

(defn- resolve-release-via-redirect [release-base tag-opt channel asset-fname version env timeout-ms]
  (let [hdrs (github-headers version env nil)
        tag  (cond
               tag-opt (validate-tag tag-opt)
               (= channel "nightly") "latest"
               :else
               (let [r (http-get (str release-base "/releases/latest")
                                 {:headers hdrs :timeout-ms timeout-ms :follow-redirects true})
                     final (or (:final-url r) "")]
                 (when-let [[_ t] (re-find #"/releases/tag/([^/?#]+)" final)]
                   (validate-tag t))))]
    (when tag
      (let [dl-base (str release-base "/releases/download/" tag)
            sums-r  (http-get (str dl-base "/SHA256SUMS")
                              {:headers hdrs :timeout-ms timeout-ms})
            sums-ok (= 200 (:status sums-r))
            sums-map (when sums-ok
                       (try (parse-sha256sums (:body sums-r)) (catch _ nil)))
            has-asset (and sums-map (contains? sums-map asset-fname))]
        {:tag tag
         :name tag
         :prerelease (= tag "latest")
         :published-at nil
         :release-url (str release-base "/releases/tag/" tag)
         :asset asset-fname
         :asset-url (when has-asset (str dl-base "/" asset-fname))
         :sums-url (when sums-ok (str dl-base "/SHA256SUMS"))
         :sums-text (when sums-ok (:body sums-r))
         :rev-url (when (and sums-map (contains? sums-map "revision"))
                    (str dl-base "/revision"))}))))

(defn fetch-release
  "Discover release metadata, asset URLs, and commit revision for the requested channel or tag."
  [{:keys [repo channel version asset-fname build-version env timeout-ms]
    :or {timeout-ms 15000}}]
  (let [repo         (or (non-blank repo) (env-get env "ENCHANT_REPO") default-repo)
        release-base (trim-trailing-slash
                       (or (env-get env "ENCHANT_RELEASE_BASE_URL")
                           (str "https://github.com/" repo)))
        api-base     (trim-trailing-slash
                       (or (env-get env "ENCHANT_API_BASE_URL")
                           (str "https://api.github.com/repos/" repo)))
        explicit-tag (when (non-blank version) (validate-tag version))
        api-url      (cond
                       explicit-tag (str api-base "/releases/tags/" explicit-tag)
                       (= channel "nightly") (str api-base "/releases/tags/latest")
                       :else (str api-base "/releases/latest"))
        api-hdrs     (github-headers build-version env "application/vnd.github+json")
        api-res      (http-get api-url {:headers api-hdrs :timeout-ms timeout-ms})
        rel          (if (= 200 (:status api-res))
                       (let [parsed (try (ec.data.json/decode (:body api-res)) (catch _ nil))]
                         (when (map? parsed)
                           (release-from-api-json parsed asset-fname release-base)))
                       (resolve-release-via-redirect
                         release-base explicit-tag channel asset-fname build-version env timeout-ms))]
    (if-not rel
      {:error (str "Could not fetch release information from " api-url
                   (when (:status api-res) (str " (HTTP " (:status api-res) ")"))
                   (when (:error api-res) (str ": " (:error api-res))))}
      (let [rev (if-let [ru (:rev-url rel)]
                  (let [rr (http-get ru {:headers (github-headers build-version env nil)
                                         :timeout-ms timeout-ms})]
                    (when (= 200 (:status rr))
                      (let [cand (s/trim (str (:body rr)))]
                        (when (re-matches #"[0-9a-fA-F]{40}" cand)
                          (s/lower-case cand)))))
                  nil)]
        (assoc rel :repo repo :rev rev)))))

;; ── Atomic Directory Swap & Installation ────────────────────────────────────

(defn- copy-tree! [src dst]
  (let [[out code] (ec.sys/cmd "cp" ["-R" src dst] {:stderr_to_stdout true})]
    (when-not (zero? code)
      (throw (ex-info (str "Failed to copy " src " -> " dst ": " (s/trim out))
                      {:src src :dst dst})))))

(defn- write-release-receipt! [path {:keys [repo tag rev channel version asset]}]
  (let [payload {"schema_version" cache-schema-version
                 "repository" repo
                 "tag" tag
                 "rev" (or rev "")
                 "channel" channel
                 "version" version
                 "archive" asset
                 "installed_at" (ec.core.time/system-time :second)}]
    (write-atomic-file! path (str (ec.data.json/encode payload) "\n") mode-file)))

(defn- install-share-atomic! [src-share share-dir meta]
  (ec.io.files/mkdir-p share-dir)
  (let [pid    (ec.sys/pid)
        stage  (str share-dir "/.enchant-native.ec-update." pid ".tmp")
        target (str share-dir "/enchant-native")
        backup (str share-dir "/.enchant-native.ec-old." pid ".tmp")]
    (try (ec.io.files/rm-rf stage) (catch _ nil))
    (try (ec.io.files/rm-rf backup) (catch _ nil))
    (copy-tree! src-share stage)
    (write-release-receipt! (str stage "/.release.json") meta)
    (let [had-existing (ec.io.files/exists? target)]
      (when had-existing
        (let [r (ec.io.files/rename target backup)]
          (when (not= r :ok)
            (try (ec.io.files/rm-rf stage) (catch _ nil))
            (throw (ex-info (str "Failed to stage backup of " target ": " r) {:target target})))))
      (let [r (ec.io.files/rename stage target)]
        (when (not= r :ok)
          (when had-existing
            (try (ec.io.files/rename backup target) (catch _ nil)))
          (try (ec.io.files/rm-rf stage) (catch _ nil))
          (throw (ex-info (str "Failed to activate " target ": " r) {:target target}))))
      (when had-existing
        (try (ec.io.files/rm-rf backup) (catch _ nil))))
    target))

;; ── Core Operations: Check & Update ─────────────────────────────────────────

(defn- build-local-info [ctx target env]
  (let [receipt (read-install-receipt (:share target) env)]
    {:pkg-version   (:pkg-version ctx)
     :build-version (:build-version ctx)
     :rev           (non-blank (:git-rev ctx))
     :installed-tag (when (map? receipt) (non-blank (get receipt "tag")))
     :installed-rev (when (map? receipt) (non-blank (get receipt "rev")))
     :receipt-channel (when (map? receipt) (non-blank (get receipt "channel")))}))

(defn- resolve-channel [cfg local env]
  (let [ch (or (non-blank (:channel cfg))
               (env-get env "ENCHANT_CHANNEL")
               (when (= "latest" (:version cfg)) "nightly")
               (:receipt-channel local)
               "stable")]
    (when-not (contains? #{"stable" "nightly"} ch)
      (throw (ex-info (str "Invalid channel '" ch "' (expected stable or nightly)") {:channel ch})))
    ch))

(defn check!
  "Check for a newer Enchant release and refresh the local update-check cache."
  [ctx cfg]
  (let [env         (or (:env ctx) nil)
        target      (let [t (resolve-target cfg (:exe-path ctx) env)]
                      (if (:error t) {:bin nil :share nil :man nil} t))
        local       (build-local-info ctx target env)
        channel     (resolve-channel cfg local env)
        asset-fname (asset-name (:os ctx) (:arch ctx))
        timeout-ms  (if (:cache-only cfg) 3500 15000)
        rel         (fetch-release {:repo (:repo cfg)
                                    :channel channel
                                    :version (:version cfg)
                                    :asset-fname asset-fname
                                    :build-version (:build-version ctx)
                                    :env env
                                    :timeout-ms timeout-ms})]
    (if (:error rel)
      {:ok false :error (:error rel)}
      (let [cmp   (compare-versions local rel)
            now   (ec.core.time/system-time :second)
            cache {"schema_version"   cache-schema-version
                   "checked_at"       now
                   "channel"          channel
                   "current_version"  (:build-version ctx)
                   "current_rev"      (or (:rev local) (:installed-rev local) "")
                   "latest_tag"       (:tag rel)
                   "latest_rev"       (or (:rev rel) "")
                   "update_available" (boolean (:update-available cmp))
                   "release_url"      (:release-url rel)}]
        (when-not (:version cfg)
          (write-update-cache! env cache))
        {:ok true
         :status (name (:status cmp))
         :update_available (boolean (:update-available cmp))
         :reason (:reason cmp)
         :channel channel
         :repository (:repo rel)
         :current_version (:build-version ctx)
         :current_tag (:installed-tag local)
         :current_rev (or (:rev local) (:installed-rev local))
         :latest_tag (:tag rel)
         :latest_rev (:rev rel)
         :release_url (:release-url rel)
         :asset (:asset rel)
         :release rel}))))

(defn update!
  "Check for a newer release, download and verify it, and atomically update Enchant."
  [ctx cfg]
  (let [env    (or (:env ctx) nil)
        target (resolve-target cfg (:exe-path ctx) env)]
    (if (:error target)
      {:ok false :error (:error target)}
      (let [chk (check! ctx cfg)]
        (cond
          (not (:ok chk)) chk

          (= "unavailable" (:status chk))
          {:ok false :error (:reason chk)}

          (and (not (:update_available chk)) (not (:force cfg)))
          (assoc (dissoc chk :release) :updated false)

          :else
          (let [rel        (:release chk)
                asset      (:asset rel)
                asset-url  (:asset-url rel)
                sums-url   (:sums-url rel)
                hdrs       (github-headers (:build-version ctx) env nil)
                work-dir   (str (ec.sys/tmp-dir) "/ec-self-update-" (ec.sys/pid) "-" (ec.sys/unique-id))]
            (when-not sums-url
              (throw (ex-info (str "Release " (:tag rel) " is missing SHA256SUMS; refusing unverified update.")
                              {:tag (:tag rel)})))
            (try
              (ec.io.files/mkdir-p work-dir)
              ;; 1. Fetch & parse SHA256SUMS
              (let [sums-text (or (:sums-text rel)
                                  (let [sr (http-get sums-url {:headers hdrs :timeout-ms 20000})]
                                    (when-not (= 200 (:status sr))
                                      (throw (ex-info (str "Failed to download SHA256SUMS (HTTP " (:status sr) ")")
                                                      {:url sums-url})))
                                    (:body sr)))
                    sums      (parse-sha256sums sums-text)
                    expected  (get sums asset)]
                (when-not expected
                  (throw (ex-info (str "SHA256SUMS does not contain a digest for " asset)
                                  {:asset asset})))
                ;; 2. Download archive & verify SHA-256
                (let [ar (http-get asset-url {:headers hdrs :timeout-ms 120000})]
                  (when-not (= 200 (:status ar))
                    (throw (ex-info (str "Failed to download " asset " (HTTP " (:status ar) ")")
                                    {:url asset-url :status (:status ar)})))
                  (let [archive-bytes (:body ar)
                        v (verify-sha256 archive-bytes expected)]
                    (when-not (:ok v)
                      (throw (ex-info (str "SHA-256 verification failed for " asset
                                           " (expected " (:expected v) ", got " (:actual v) ")")
                                      v)))
                    (let [archive-path (str work-dir "/" asset)
                          extract-dir  (str work-dir "/extract")]
                      (ec.io.files/write archive-path archive-bytes)
                      ;; 3. Validate tar listing before extracting
                      (let [[list-out list-code] (ec.sys/cmd "tar" ["-tzf" archive-path] {:stderr_to_stdout true})]
                        (when-not (zero? list-code)
                          (throw (ex-info (str "Failed to inspect archive: " (s/trim list-out)) {})))
                        (validate-tar-entries (s/split-lines list-out)))
                      (ec.io.files/mkdir-p extract-dir)
                      (let [[ext-out ext-code] (ec.sys/cmd "tar" ["-xzf" archive-path "-C" extract-dir] {:stderr_to_stdout true})]
                        (when-not (zero? ext-code)
                          (throw (ex-info (str "Failed to extract archive: " (s/trim ext-out)) {}))))
                      ;; 4. Locate & smoke-test the extracted binary BEFORE swapping
                      (let [pkg-root (str extract-dir "/enchant")
                            src-bin  (cond
                                       (ec.io.files/file? (str pkg-root "/bin/enchant-native"))
                                       (str pkg-root "/bin/enchant-native")
                                       (ec.io.files/file? (str pkg-root "/bin/ec"))
                                       (str pkg-root "/bin/ec")
                                       :else
                                       (throw (ex-info "Archive is missing enchant/bin/enchant-native" {})))
                            [ver-out ver-code] (ec.sys/cmd src-bin ["--version"] {:stderr_to_stdout true})]
                        (when-not (zero? ver-code)
                          (throw (ex-info (str "Downloaded binary failed smoke test (--version): " (s/trim ver-out))
                                          {:status ver-code})))
                        (let [new-ver      (s/trim ver-out)
                              bin-dir      (:bin target)
                              share-dir    (:share target)
                              man-path     (:man target)
                              runtime-bin  (str bin-dir "/enchant-native")
                              ec-link      (str bin-dir "/ec")
                              bin-bytes    (ec.io.files/read src-bin)
                              meta         {:repo (:repo rel)
                                            :tag (:tag rel)
                                            :rev (:rev rel)
                                            :channel (:channel chk)
                                            :version new-ver
                                            :asset asset}]
                          ;; 5. Atomically swap binary + symlink + share + man
                          (write-atomic-file! runtime-bin bin-bytes mode-exec)
                          (write-atomic-symlink! "enchant-native" ec-link)
                          (let [installed-share (when (and share-dir (ec.io.files/dir? (str pkg-root "/share/enchant-native")))
                                                  (install-share-atomic! (str pkg-root "/share/enchant-native") share-dir meta))
                                installed-man   (when (and (not (:no-man cfg)) man-path (ec.io.files/file? (str pkg-root "/share/man/man1/ec.1")))
                                                  (write-atomic-file! man-path (ec.io.files/read (str pkg-root "/share/man/man1/ec.1")) mode-file))
                                lic-src         (str pkg-root "/share/doc/enchant/LICENSE")]
                            (when (and share-dir (ec.io.files/file? lic-src))
                              (try (write-atomic-file! (str share-dir "/doc/enchant/LICENSE")
                                                       (ec.io.files/read lic-src) mode-file)
                                   (catch _ nil)))
                            (when-let [sp (state-path env)]
                              (try (write-release-receipt! sp meta) (catch _ nil)))
                            (write-update-cache! env
                              {"schema_version"   cache-schema-version
                               "checked_at"       (ec.core.time/system-time :second)
                               "channel"          (:channel chk)
                               "current_version"  new-ver
                               "current_rev"      (or (:rev rel) "")
                               "latest_tag"       (:tag rel)
                               "latest_rev"       (or (:rev rel) "")
                               "update_available" false
                               "release_url"      (:release-url rel)})
                            {:ok true
                             :updated true
                             :status "updated"
                             :channel (:channel chk)
                             :repository (:repo rel)
                             :previous_version (:build-version ctx)
                             :installed_version new-ver
                             :tag (:tag rel)
                             :rev (:rev rel)
                             :bin ec-link
                             :share installed-share
                             :man installed-man
                             :release_url (:release-url rel)})))))))
              (finally
                (try (ec.io.files/rm-rf work-dir) (catch _ nil))))))))))

;; ── Formatting & CLI Entrypoint ─────────────────────────────────────────────

(defn format-result
  "Format a check! or update! result for human terminal output or --json."
  [res json?]
  (if json?
    (ec.data.json/encode (dissoc res :release))
    (cond
      (not (:ok res))
      (str "update: " (:error res))

      (:updated res)
      (str "Updated Enchant to " (:tag res) " (" (:installed_version res) ")\n"
           "  binary: " (:bin res)
           (when (:share res) (str "\n  share:  " (:share res)))
           (when (:man res) (str "\n  man:    " (:man res))))

      (= "update-available" (:status res))
      (str "New Enchant version available: " (:latest_tag res)
           (when (:latest_rev res) (str " (" (subs (:latest_rev res) 0 (min 12 (count (:latest_rev res)))) ")"))
           "\n  current: " (:current_version res)
           "\n  release: " (:release_url res)
           "\nRun `ec update` to upgrade.")

      (= "up-to-date" (:status res))
      (str "Enchant is up to date (" (:current_version res) ", latest: " (:latest_tag res) ").")

      (= "ahead" (:status res))
      (str "Enchant is ahead of latest release (" (:current_version res) " > " (:latest_tag res) ").")

      :else
      (or (:reason res) (str "Status: " (:status res))))))

(defn run-cli!
  "Execute `ec update` from the native CLI bridge. Returns {:ok bool :exit int :stdout str :stderr str}."
  [argv ctx]
  (let [cfg (parse-args argv (:global-json ctx))]
    (if (:error cfg)
      {:ok false :exit (if (:usage? cfg) 2 1)
       :stdout "" :stderr (:error cfg) :json (:json cfg)}
      (try
        (let [res (if (:check cfg)
                    (check! ctx cfg)
                    (update! ctx cfg))]
          (cond
            (:cache-only cfg)
            {:ok true :exit 0 :stdout "" :stderr "" :json false}

            (:ok res)
            {:ok true :exit 0
             :stdout (format-result (dissoc res :release) (:json cfg))
             :stderr ""
             :json (:json cfg)}

            :else
            {:ok false :exit 1
             :stdout (if (:json cfg) (format-result res true) "")
             :stderr (if (:json cfg) "" (format-result res false))
             :json (:json cfg)}))
        (catch e
          (let [msg (err-msg e)]
            (if (:cache-only cfg)
              {:ok true :exit 0 :stdout "" :stderr "" :json false}
              {:ok false :exit 1
               :stdout (if (:json cfg) (ec.data.json/encode {:ok false :error msg}) "")
               :stderr (if (:json cfg) "" (str "update: " msg))
               :json (:json cfg)})))))))
