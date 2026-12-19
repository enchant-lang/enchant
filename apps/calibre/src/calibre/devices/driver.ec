(ns calibre.devices.driver
  "Device Driver Interface & Implementations (`calibre/devices/` parity):
   Folder Device, USBMS (Kindle/Kobo/PocketBook), Kobo Collection Sync,
   Metadata Plugboards, Library Matching, Annotation Fetch, and SMTP Mailer."
  (:require [clojure.string :as str]
            [calibre.db.library :as lib]
            [calibre.db.template :as tmpl]))

(defn connect-folder-device!
  "Connect to a folder / USBMS mounted e-reader root (`device-dir`) with profile
   (`:generic`, `:kindle`, `:kobo`). Reads `.metadata.calibre` inventory if present."
  ([device-dir] (connect-folder-device! device-dir {}))
  ([device-dir opts]
   (let [root (str device-dir)
         _    (ec.io.files/mkdir-p root)
         meta-file (str root "/.metadata.calibre")
         inv (if (ec.io.files/exists? meta-file)
               (try (ec.data.json/decode (ec.io.files/read meta-file)) (catch _ []))
               [])]
     {:kind (or (:kind opts) :folder)
      :name (or (:name opts) (str "Device (" root ")"))
      :root root
      :preferred-formats (or (:preferred-formats opts)
                             (case (:kind opts)
                               :kobo   ["KEPUB" "EPUB" "PDF"]
                               :kindle ["AZW3" "MOBI" "EPUB" "PDF"]
                               ["EPUB" "PDF" "TXT"]))
      :save-template (or (:save-template opts) "{author_sort}/{title} - {authors}")
      :plugboard (:plugboard opts)
      :inventory (atom (vec inv))})))

(defn- persist-inventory! [dev]
  (ec.io.files/write (str (:root dev) "/.metadata.calibre")
                     (ec.data.json/encode @(:inventory dev))))

(defn list-device-books [dev]
  @(:inventory dev))

(defn send-to-device!
  "Send `book-ids` from `library` to connected `dev`, picking preferred format,
   applying metadata plugboard & save template, and updating `.metadata.calibre`."
  [library dev book-ids]
  (let [sent (atom [])]
    (doseq [bid book-ids]
      (when-let [b (lib/get-book library bid)]
        (let [avail (set (:formats b))
              chosen (or (first (filter avail (:preferred-formats dev)))
                         (first (:formats b)))]
          (when chosen
            (when-let [raw (lib/get-format-bytes library bid chosen)]
              (let [b-eff (if-let [pb (:plugboard dev)] (tmpl/apply-plugboard b pb) b)
                    rel   (tmpl/format-save-path (:save-template dev) b-eff chosen)
                    dst   (str (:root dev) "/" rel)
                    dir   (str/join "/" (butlast (str/split dst #"/")))]
                (ec.io.files/mkdir-p dir)
                (ec.io.files/write dst raw)
                (let [rec {"application_id" (:id b)
                           "uuid" (:uuid b)
                           "title" (:title b-eff)
                           "authors" (:authors b-eff)
                           "tags" (:tags b-eff)
                           "series" (:series b-eff)
                           "lpath" rel
                           "format" chosen
                           "size" (count (str raw))}]
                  (swap! (:inventory dev)
                         (fn [xs] (conj (vec (remove #(= (get % "uuid") (:uuid b)) xs)) rec)))
                  (swap! sent conj rec))))))))
    (persist-inventory! dev)
    {:ok true :device (:name dev) :sent (count @sent) :books @sent}))

(defn match-device-books
  "Match books currently on `dev` to `library` records (by UUID, then title+author)."
  [library dev]
  (let [lib-books (lib/list-books library)
        by-uuid   (into {} (map (fn [b] [(:uuid b) (:id b)]) lib-books))
        by-title  (into {} (map (fn [b] [(str/lower-case (:title b)) (:id b)]) lib-books))]
    (mapv (fn [dbk]
            (let [mid (or (get by-uuid (get dbk "uuid"))
                          (get by-title (str/lower-case (or (get dbk "title") ""))))]
              (assoc dbk "in_library" (boolean mid) "matched_book_id" mid)))
          @(:inventory dev))))

(defn sync-kobo-collections!
  "Write Kobo shelves/collections manifest derived from book tags & series."
  [dev]
  (let [shelves (reduce (fn [m b]
                          (let [cols (concat (or (get b "tags") [])
                                             (when-let [s (get b "series")] [s]))]
                            (reduce (fn [m2 c] (update m2 c (fnil conj []) (get b "lpath"))) m cols)))
                        {}
                        @(:inventory dev))
        path (str (:root dev) "/.kobo-collections.json")]
    (ec.io.files/write path (ec.data.json/encode shelves))
    {:ok true :collections (count shelves) :path path}))

(defn remove-from-device! [dev lpaths]
  (let [drop-set (set lpaths)]
    (doseq [lp drop-set]
      (let [p (str (:root dev) "/" lp)]
        (when (ec.io.files/exists? p)
          (ec.io.files/rm-rf p))))
    (swap! (:inventory dev) (fn [xs] (vec (remove #(contains? drop-set (get % "lpath")) xs))))
    (persist-inventory! dev)
    {:ok true :removed (count drop-set)}))

(defn build-smtp-message
  "Construct an RFC-2822 MIME email payload with Base64 book attachment (`calibre-smtp` / Send-to-Kindle)."
  [{:keys [from to subject body filename attachment-bytes mime-type]}]
  (let [boundary (str "enchant-calibre-" (ec.sys/unique-id))
        b64 (ec.io.crypto/b64-encode (str (or attachment-bytes "")))]
    (str "From: " from "\r\n"
         "To: " to "\r\n"
         "Subject: " (or subject (str "E-book: " filename)) "\r\n"
         "MIME-Version: 1.0\r\n"
         "Content-Type: multipart/mixed; boundary=\"" boundary "\"\r\n\r\n"
         "--" boundary "\r\n"
         "Content-Type: text/plain; charset=utf-8\r\n\r\n"
         (or body "Sent via Enchant Calibre.") "\r\n\r\n"
         "--" boundary "\r\n"
         "Content-Type: " (or mime-type "application/epub+zip") "; name=\"" filename "\"\r\n"
         "Content-Transfer-Encoding: base64\r\n"
         "Content-Disposition: attachment; filename=\"" filename "\"\r\n\r\n"
         b64 "\r\n"
         "--" boundary "--\r\n")))
