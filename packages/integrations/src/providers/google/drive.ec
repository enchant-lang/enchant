(ns integrations.providers.google.drive
  (:require [integrations.provider :as provider]
            [integrations.domains.schema :as schema]
            [integrations :as conn] [integrations.providers.http] [credential :as cred] [auth.access.acl :as acl]))

(def ^:private DRIVE-ROLES
  {"reader" :read "commenter" :read "writer" :write "fileOrganizer" :write
   "owner" :owner "organizer" :owner})

(defn drive-role
  "Drive role string → :read | :write | :owner | nil (reader/commenter→:read,
   writer/fileOrganizer→:write, owner/organizer→:owner)."
  [role]
  (get DRIVE-ROLES role))

(def ^:private descriptor
  "What Drive IS. One `files.list` answers full metadata — no N+1, which is why
   Drive is the EASIER of the two and the wrong one to build a cursor fold
   against: a fold with a bug passes on it.

   `:fields` is not an optimisation to skip. Drive's default projection omits
   almost everything, and asking for a field the projection did not name returns
   an object that is missing a key rather than an error — a difference that
   surfaces much later as a nil where a value should be."
  {:service :google
   :id :gdrive
   :base-url "https://www.googleapis.com/drive/v3"
   :scopes ["https://www.googleapis.com/auth/drive.readonly"]
   :resources
   {:files
    {:list {:path "/files"
            :query [["pageSize" 100]
                    ["fields" "incompleteSearch,nextPageToken,files(id,name,mimeType,modifiedTime,size,md5Checksum,owners(displayName))"]]
            :items "files"
            :next "nextPageToken"
            :as {:relation :~file/files :mode :ff}}
     :get  {:path "/files/{id}"
            :query [["fields" "id,name,mimeType,modifiedTime,size,md5Checksum,parents,trashed"]]
            :as {:relation :~file/files :mode :bf}}}}})

(def millis schema/millis)

(defn entity
  "`[:gdrive namespace file-id]` — identity is the provider's NAMESPACE, not the
   account that saw it (docs/connectors/entities-and-projections.md §2). For My
   Drive the namespace is the account's subject; a shared drive would be its
   drive id (not supported yet — refused by the keep)."
  [namespace f]
  [:gdrive namespace (get f "id")])

(defn file-map
  "A Drive file resource → `{:key :name :mime :folder? :modified :size :md5
   :parents :trashed :rev}`. `:rev` is what re-owes a projection: the content
   checksum when Drive has one (binary files), else the modifiedTime (Google
   Docs, whose bytes are an export and carry no checksum)."
  [namespace f]
  (let [mime (get f "mimeType")
        md5 (get f "md5Checksum")
        mod (get f "modifiedTime")]
    {:key (entity namespace f)
     :id (get f "id")
     :name (get f "name")
     :mime mime
     :folder? (= mime "application/vnd.google-apps.folder")
     :modified (millis mod)
     :size (let [s (get f "size")] (if (nil? s) nil (String/to_integer s)))
     :md5 md5
     :parents (into [] (or (get f "parents") []))
     :trashed (= true (get f "trashed"))
     :rev (or md5 mod)}))

(def FILE-FIELDS
  "The fields every listing asks for — one place, so the keep, the browser and
   the fetch cannot drift apart on what a file IS."
  "id,name,mimeType,modifiedTime,size,md5Checksum,parents,trashed")

(defn fetch
  "Files from one connection, as `file-map`s. → {:ok [map …]} | {:error …}.
   ONE request per page — the metadata is in the listing."
  [c {:keys [limit query]}]
  (let [r (conn/walk c (str (:base-url descriptor) "/files")
                     (concat [["fields" (str "incompleteSearch,nextPageToken,files(" FILE-FIELDS ")")]]
                             (if (nil? query) [] [["q" query]]))
                     "files" "nextPageToken" {:limit limit})]
    (if (= :error (first (keys r)))
      r
      {:ok (mapv (fn [f] (file-map (:account-id c) f)) (to-list (get r :ok)))})))

;; ── the feed: what connector.keep needs from Drive ──────────────────────────
;;
;; A FEED is data + four pure functions; `connector.keep` owns the algorithm
;; (cursor first, root closure, seed, commit last) and knows no provider. Every
;; request goes through `get` — `(fn [url] → {:ok json} | {:error …})` — so a
;; test or a fake serves the exact URLs below and nothing else changes.
;;
;; Verified against the Drive v3 reference, 2026-09-28: changes.list returns
;; `changes`, `nextPageToken` (absent at the end) and `newStartPageToken`
;; (present only at the end); page tokens do not expire; pageSize max 1000;
;; `includeRemoved` reports deletions and loss of access as `removed: true`.

(def ^:private BASE "https://www.googleapis.com/drive/v3")

(defn start-token-url [] (str BASE "/changes/startPageToken"))

(defn changes-url [token]
  (conn/with-query (str BASE "/changes")
    [["pageToken" token] ["pageSize" 1000] ["includeRemoved" "true"]
     ["restrictToMyDrive" "true"] ["spaces" "drive"]
     ["fields" (str "nextPageToken,newStartPageToken,changes(fileId,removed,file(" FILE-FIELDS "))")]]))

(defn children-url [folder-id page-token]
  (conn/with-query (str BASE "/files")
    [["q" (str "'" folder-id "' in parents and trashed = false")]
     ["pageSize" 1000] ["pageToken" page-token]
     ["fields" (str "incompleteSearch,nextPageToken,files(" FILE-FIELDS ")")]]))

(defn file-url [file-id]
  (conn/with-query (str BASE "/files/" file-id) [["fields" FILE-FIELDS]]))

;; ── permissions → grants (docs/connectors/rights-as-relations.md §1, §6) ────

(def PERMISSION-FIELDS "permissions(id,type,role,emailAddress,domain,displayName),nextPageToken")

(defn permissions-url [file-id page-token]
  (conn/with-query (str BASE "/files/" file-id "/permissions")
    [["fields" PERMISSION-FIELDS] ["pageSize" 100] ["pageToken" page-token]]))

(defn permission-grants
  "Drive `permissions` → {:grants [{:grantee g :role r} …] :complete? true}.

   Identity: Drive has NO stable cross-API user id without the directory, so a
   person is keyed by LOWERCASED EMAIL (`[:gdrive ns :person email]`) and a
   group by its email (`:group`). A rename of the address is a different
   identity until the directory is wired. type domain → `:audience :domain d`,
   anyone → `:audience :anyone`. Roles per doc §2 (reader/commenter→:read …);
   an unmapped role or a typeless entry becomes a nil-role grant, which
   connector.acl records as an INCOMPLETE ACL rather than dropping it.

   :complete? is true: `permissions.list` returns every permission the caller
   may see and the keep's caller is the drive owner. NOT verified for a caller
   with read-only access to a file shared with them (Drive may then omit
   sharing data) — such a feed answers an error, which writes nothing."
  [namespace perms]
  {:grants
   (into []
     (map (fn [p]
            (let [t (get p "type") role (drive-role (get p "role"))
                  email (let [e (get p "emailAddress")] (if (nil? e) nil (String/downcase e)))
                  g (cond
                      (and (= t "user") (some? email))
                        {:key (acl/identity-key :gdrive namespace :person email) :kind :person
                         :email email :name (get p "displayName")}
                      (and (= t "group") (some? email))
                        {:key (acl/identity-key :gdrive namespace :group email) :kind :group
                         :email email :name (get p "displayName")}
                      (and (= t "domain") (some? (get p "domain")))
                        {:key (acl/identity-key :gdrive namespace :audience (str "domain:" (String/downcase (get p "domain"))))
                         :kind :audience :audience :domain :domain (get p "domain")}
                      (= t "anyone")
                        {:key (acl/identity-key :gdrive namespace :audience "anyone") :kind :audience :audience :anyone}
                      :else nil)]
              {:grantee g :role (if (nil? g) nil role)}))
          perms))
   :complete? true})

(defn acl-fn
  "`:acl` of the feed: GET /files/{id}/permissions, paged → {:ok {:grants :complete?}} | {:error …}."
  [namespace]
  (fn [http-get item-key]
    (loop [page nil out []]
      (let [r (http-get (permissions-url (nth item-key 2) page))]
        (if (contains? r :error) r
          (let [out (into out (into [] (or (get-in r [:ok "permissions"]) [])))
                nxt (get-in r [:ok "nextPageToken"])]
            (if (nil? nxt) {:ok (permission-grants namespace out)} (recur nxt out))))))))

(defn members-fn
  "`:members` of the feed: Google groups need the Admin SDK Directory API
   (domain-wide), not Drive → never expanded: {:members [] :complete? false}, so
   a check reads a group grant as :group-unresolved, not as 'nobody'."
  []
  (fn [http-get group-key] {:ok {:members [] :complete? false}}))

(def DIRECTORY-FIELDS "users(id,primaryEmail,name(fullName),suspended,archived,isAdmin,organizations(title)),nextPageToken")

(defn users-url
  "Admin SDK users.list for `domain`, public profiles only (any domain user may read them)."
  [domain page-token]
  (conn/with-query "https://admin.googleapis.com/admin/directory/v1/users"
    [["domain" domain] ["viewType" "domain_public"] ["maxResults" 500]
     ["fields" DIRECTORY-FIELDS] ["pageToken" page-token]]))

(defn directory-fn
  "`:directory` of the feed: `(fn [http-get opts] → {:ok {:people [{:id :key :email :name :title
   :enabled? :guest?} …] :next nil}} | {:error …})`. Admin SDK users.list
   (scope admin.directory.user.readonly) for `(:domain opts)` (default: the domain of
   the namespace's email). A person is keyed by lowercased email, like grants."
  [namespace default-domain]
  (fn [http-get opts]
    (let [domain (or (:domain opts) default-domain)]
      (loop [page nil out []]
        (let [r (http-get (users-url domain page))]
          (if (contains? r :error) r
            (let [out (into out (into [] (or (get-in r [:ok "users"]) [])))
                  nxt (get-in r [:ok "nextPageToken"])]
              (if (some? nxt) (recur nxt out)
                {:ok {:people (mapv (fn [u] (let [e (String/downcase (get u "primaryEmail"))]
                                              {:id (get u "id") :key (acl/identity-key :gdrive namespace :person e)
                                               :email e :name (get-in u ["name" "fullName"])
                                               :title (get-in u ["organizations" 0 "title"])
                                               :enabled? (not (or (= true (get u "suspended")) (= true (get u "archived"))))
                                               :guest? false}))
                                    out)
                      :next nil}}))))))))

(defn- base-feed
  [namespace]
  {:provider :gdrive
   :namespace namespace
   :start-token (fn [http-get] (let [r (http-get (start-token-url))]
                            (if (contains? r :ok)
                              (let [token (get-in r [:ok "startPageToken"])]
                                (if (and (string? token) (seq token)) {:ok token} {:error :invalid-cursor}))
                              r)))
   :changes (fn [http-get token]
              (let [r (http-get (changes-url token))]
                (if (contains? r :ok)
                  (let [b (:ok r) changes (get b "changes")]
                    (if-not (and (vector? changes)
                                 (every? (fn [ch]
                                           (let [id (get ch "fileId")]
                                             (and (string? id) (seq id)
                                                  (or (= true (get ch "removed"))
                                                      (and (= id (get-in ch ["file" "id"]))
                                                           (string? (get-in ch ["file" "mimeType"])))))))
                                         changes))
                      {:error :incomplete-changes}
                      {:ok {:items (mapv (fn [ch]
                                           (if (= true (get ch "removed"))
                                             {:key [:gdrive namespace (get ch "fileId")] :removed true}
                                             (file-map namespace (get ch "file")))) changes)
                            :next (get b "nextPageToken")
                            :cursor (get b "newStartPageToken")}}))
                  r)))
   :children (fn [http-get parent-key page]
               (let [r (http-get (children-url (nth parent-key 2) page))]
                 (if (contains? r :ok)
                   (let [files (get-in r [:ok "files"])]
                     (if (or (get-in r [:ok "incompleteSearch"]) (not (vector? files))
                             (not (every? #(and (string? (get % "id")) (seq (get % "id"))
                                                (string? (get % "mimeType"))) files)))
                       {:error :incomplete-listing}
                       {:ok {:items (mapv (fn [f] (file-map namespace f)) files)
                             :next (get-in r [:ok "nextPageToken"])}}))
                   r)))
   :item (fn [http-get key]
           (let [r (http-get (file-url (nth key 2)))]
             (if (contains? r :ok) {:ok (file-map namespace (:ok r))} r)))
   :parent-key (fn [item] (let [ps (:parents item)]
                            (if (empty? ps) nil [:gdrive namespace (first ps)])))})

(defn feed
  "The Drive feed for the My Drive of the account whose subject is `namespace`.
   `(feed namespace {:acl? true})` adds `:acl` and `:members` (see `acl-fn`);
   `{:domain d}` adds `:directory` (see `directory-fn`)."
  ([namespace] (feed namespace nil))
  ([namespace opts]
   (cond-> (base-feed namespace)
     (= true (:acl? opts)) (assoc :acl (acl-fn namespace) :members (members-fn))
     (some? (:domain opts)) (assoc :directory (directory-fn namespace (:domain opts))))))

;; ── content: download a binary file, export a Google Doc ────────────────────
;;
;; Verified against the Drive v3 reference, 2026-09-28: files.export returns
;; the converted bytes and "the exported content is limited to 10 MB";
;; `mimeType` is required. A binary file is read with `alt=media`.

(def EXPORT-LIMIT (* 10 1024 1024))

(def EXPORTS
  "What a Google-native type is exported AS, for ingestion. Text-first: the
   formats a reader can index without a converter. Sheets/Slides/Drawings are
   not ingested here (a CSV of one sheet or a PDF of slides loses too much to
   pretend it is the document) — they are refused by name."
  {"application/vnd.google-apps.document" "text/markdown"})

(defn content-request
  "How to read `item`'s bytes: {:url u :limit n :as mime} | {:refused reason}."
  [item max-bytes]
  (let [mime (:mime item)
        native? (starts-with? (or mime "") "application/vnd.google-apps.")]
    (cond
      (:folder? item) {:refused :folder}
      (and native? (contains? EXPORTS mime))
        {:url (conn/with-query (str BASE "/files/" (nth (:key item) 2) "/export")
                [["mimeType" (get EXPORTS mime)]])
         :limit (min max-bytes EXPORT-LIMIT) :as (get EXPORTS mime) :export true}
      native? {:refused :unsupported-google-type}
      (and (some? (:size item)) (> (:size item) max-bytes)) {:refused :too-large}
      :else {:url (conn/with-query (str BASE "/files/" (nth (:key item) 2)) [["alt" "media"]])
             :limit max-bytes :as mime})))

(defn content!
  "The bytes of `item` through connection `c`. → {:ok bin :mime m} |
   {:refused reason} (terminal: record and move on) | {:error …} (transient:
   retry). A 10 MB export overflow is `:export-too-large`, by name."
  [c item max-bytes]
  (let [req (content-request item max-bytes)]
    (if (contains? req :refused) req
      (let [a (conn/access! c)]
        (if-not (cred/good? a) a
          (let [r (integrations.providers.http/get-bytes (:url req) (cred/bearer (cred/ok a)) (:limit req))]
            (cond
              (contains? r :ok) {:ok (:ok r) :mime (:as req)}
              (= :too-large (get-in r [:error :reason]))
                {:refused (if (:export req) :export-too-large :too-large)}
              (contains? #{403 404} (get-in r [:error :status])) {:refused :no-access}
              :else r)))))))

;; ── browse: a folder's children, NOW, writing nothing ───────────────────────

(defn browse
  "The children of folder `folder-id` (\"root\" for My Drive) as file maps,
   folders first then by name. A live call — nothing is written anywhere, so
   browsing never puts a folder name into a store (docs/connectors/
   entities-and-projections.md R2). `get` as in `feed`."
  [http-get namespace folder-id]
  (loop [page nil out []]
    (let [r (http-get (children-url folder-id page))]
      (if (contains? r :error) r
        (let [out (into out (map (fn [f] (file-map namespace f)) (or (get-in r [:ok "files"]) [])))
              nxt (get-in r [:ok "nextPageToken"])]
          (if (nil? nxt)
            {:ok (into [] (sort-by (fn [f] [(if (:folder? f) 0 1) (String/downcase (or (:name f) ""))]) out))}
            (recur nxt out)))))))

(defn get-via
  "The `get` a keep or a browse uses for a real connection: renews the grant
   (once on 401) through `connector/get!`."
  [c] (fn [url] (conn/get! c url)))

(def spec (provider/implement descriptor schema/files fetch))
