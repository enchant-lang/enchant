(ns vc.hub
  "evchub — Hosted multi-repository `evc` server (`evc hub serve`).

   Supervises bare Datom-native SHA-256 repositories with per-repo serialized
   access, serving:
     - `GET  /api/repos`           — list hosted repositories
     - `POST /api/repos/:name`     — create a bare repository
     - `GET  /:name/refs`          — JSON refs & proof counts
     - `POST /:name/evc-upload-pack`  — native Datom-to-Datom clone/fetch/pull
     - `POST /:name/evc-receive-pack` — native Datom-to-Datom push (with auto-merge!)
     - `POST /:name/push-wave`     — JSON high-throughput concurrent push wave
     - `POST /:name/export-git`    — opt-in Git mirror export for legacy clients"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.store.durable :as disk]
            [vc.schema :as schema]
            [vc.store :as store]
            [vc.proto :as proto]
            [vc.push :as push]
            [vc.bridge.git :as git-bridge]))

;; ── Repo Management on Hub Root ─────────────────────────────────────────────

(defn- safe-repo-name? [nm]
  (and (string? nm)
       (pos? (count nm))
       (not (str/includes? nm ".."))
       (boolean (re-find #"^[A-Za-z0-9][A-Za-z0-9._-]*$" nm))))

(defn- repo-dir [hub-root nm]
  (str hub-root "/" nm ".evc"))

(defn ensure-bare-repo!
  "Create a bare Datom-native SHA-256 repo at `dir` if it doesn't exist yet."
  [dir]
  (ec.io.files/mkdir-p dir)
  (let [st (store/open dir)
        conn (d/connect-with (disk/open (str dir "/db") {:layout :paged-ranges}) schema/schema)]
    {:root dir :evc-dir dir :git-dir (str dir "/git-mirror") :store st :conn conn :bare? true}))

(defn- get-or-open-repo! [hub nm auto-create?]
  (when-not (safe-repo-name? nm)
    (throw (ex-info (str "Invalid repository name: " nm) {:name nm})))
  (ec.system.process/with-lock (:registry-lock hub)
    (fn []
      (if-let [entry (get @(:repos hub) nm)]
        entry
        (let [dir (repo-dir (:root hub) nm)
              exists? (ec.io.files/dir? (str dir "/db"))]
          (when-not (or exists? auto-create?)
            (throw (ex-info (str "Repository not found: " nm) {:status 404 :name nm})))
          (let [r (ensure-bare-repo! dir)
                entry {:repo r :lock (ec.system.process/lock) :name nm :dir dir}]
            (swap! (:repos hub) assoc nm entry)
            entry))))))

(defn list-hub-repos [hub-root]
  (if-not (ec.io.files/dir? hub-root)
    []
    (vec (sort (keep (fn [entry]
                       (when (and (str/ends-with? entry ".evc")
                                  (ec.io.files/dir? (str hub-root "/" entry "/db")))
                         (subs entry 0 (- (count entry) 4))))
                     (ec.io.files/ls hub-root))))))

;; ── HTTP Responses ──────────────────────────────────────────────────────────

(defn- json-resp [status data]
  {:status status
   :headers {"content-type" "application/json"}
   :body (ec.data.json/encode data)})

(defn- text-resp [status body]
  {:status status
   :headers {"content-type" "text/plain"}
   :body (str body)})

(defn- strip-evc-suffix [nm]
  (if (str/ends-with? nm ".evc") (subs nm 0 (- (count nm) 4)) nm))

(defn- split-path [path]
  (vec (remove str/blank? (str/split (or path "/") "/"))))

;; ── Request Dispatcher ──────────────────────────────────────────────────────

(defn handle-http [hub req]
  (try
    (let [method (str/upper-case (str (or (:method req) "GET")))
          raw-path (or (:path req) "/")
          path (first (str/split raw-path "\\?"))
          segs (split-path path)
          body (or (:body req) "")]
      (cond
        ;; GET / or GET /api/repos -> list repos
        (or (empty? segs) (= segs ["api" "repos"]))
        (json-resp 200 {:ok true :service "evchub" :repos (list-hub-repos (:root hub))})

        ;; POST /api/repos/:name -> create bare repo
        (and (= method "POST") (= 3 (count segs)) (= "api" (first segs)) (= "repos" (second segs)))
        (let [nm (strip-evc-suffix (nth segs 2))
              _ (get-or-open-repo! hub nm true)]
          (json-resp 201 {:ok true :repo nm :url (str "/" nm)}))

        ;; /:name/:action
        (= 2 (count segs))
        (let [nm (strip-evc-suffix (first segs))
              action (second segs)]
          (case action
            "refs"
            (let [{:keys [repo lock]} (get-or-open-repo! hub nm false)]
              (ec.system.process/with-lock lock
                (fn []
                  (let [database (d/db (:conn repo))
                        refs (proto/list-local-refs database)
                        proofs (count (d/q '[:find ?p :where [?p :proof/kind _]] database))]
                    (json-resp 200 {:ok true :repo nm :refs refs :proof-count proofs})))))

            "evc-upload-pack"
            (let [{:keys [repo lock]} (get-or-open-repo! hub nm false)
                  wire-req (proto/decode-packet body)]
              (ec.system.process/with-lock lock
                (fn []
                  (text-resp 200 (proto/encode-packet (proto/handle-upload-pack repo wire-req))))))

            "evc-receive-pack"
            (let [{:keys [repo lock]} (get-or-open-repo! hub nm (:auto-init? hub))
                  wire-req (proto/decode-packet body)]
              (ec.system.process/with-lock lock
                (fn []
                  (text-resp 200 (proto/encode-packet (proto/handle-receive-pack repo wire-req))))))

            "push-wave"
            (let [{:keys [repo lock]} (get-or-open-repo! hub nm (:auto-init? hub))
                  payload (ec.data.json/decode body)
                  bm (or (get payload "bookmark") "main")
                  raw-pushes (or (get payload "pushes") [])
                  pushes (mapv (fn [p]
                                 {:id (get p "id")
                                  :message (or (get p "message") "")
                                  :updates (into {} (map (fn [[k v]]
                                                           [k {:mode (or (get v "mode") "100644")
                                                               :content (get v "content")
                                                               :delete? (boolean (get v "delete"))}])
                                                         (seq (or (get p "updates") {}))))})
                               raw-pushes)]
              (ec.system.process/with-lock lock
                (fn []
                  (let [res (push/apply-push-wave! repo bm pushes)]
                    (json-resp 200 {:ok true
                                    :bookmark bm
                                    :commit-oid (:commit-oid res)
                                    :accepted (:accepted res)
                                    :rejected (mapv (fn [r] {"id" (:id r) "reason" (name (:reason r))}) (:rejected res))
                                    :auto-merged (:auto-merged res)})))))

            "export-git"
            (let [{:keys [repo lock]} (get-or-open-repo! hub nm false)]
              (ec.system.process/with-lock lock
                (fn []
                  (let [res (git-bridge/export-to-git! repo (:git-dir repo) {})]
                    (json-resp 200 {:ok true
                                    :git-dir (:git-dir repo)
                                    :exported-commits (:exported-commits res)
                                    :exported-refs (:exported-refs res)})))))

            (json-resp 404 {:ok false :error (str "Unknown hub endpoint: " path)})))

        :else
        (json-resp 404 {:ok false :error (str "Not found: " path)})))
    (catch e
      (let [st (or (when (map? e) (get-in e [:data :status])) 500)
            msg (if (map? e) (or (:message e) (pr-str e)) (str e))]
        (json-resp st {:ok false :error msg})))))

;; ── Server Lifecycle (`start!` / `stop!`) ───────────────────────────────────

(defn start!
  "Start an `evchub` HTTP server hosting repositories under `root-dir`."
  ([root-dir] (start! root-dir {}))
  ([root-dir {:keys [host port auto-init?] :or {host "127.0.0.1" port 8080 auto-init? true}}]
   (let [abs-root (str (ec.io.files/expand-path root-dir))]
     (ec.io.files/mkdir-p abs-root)
     (let [hub {:root abs-root
                :auto-init? (boolean auto-init?)
                :repos (atom {})
                :registry-lock (ec.system.process/lock)}
           srv (ec.http/serve! host port (fn [req] (handle-http hub req)))
           bound-port (ec.http/port srv)]
       (assoc hub :server srv :host host :port bound-port
              :url (str "http://" host ":" bound-port))))))

(defn stop!
  "Gracefully stop `evchub` and close all open Datom repositories."
  [hub]
  (when-let [srv (:server hub)]
    (try (ec.http/stop! srv) (catch _ nil)))
  (ec.system.process/with-lock (:registry-lock hub)
    (fn []
      (doseq [[_ {:keys [repo]}] (seq @(:repos hub))]
        (try (d/close! (:conn repo)) (catch _ nil)))
      (reset! (:repos hub) {})))
  :stopped)
