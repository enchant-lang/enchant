(ns calibre.db.interop
  "1:1 Interoperability with legacy Calibre libraries:
   - OPF 2/3 metadata serializer & parser (`metadata.opf`)
   - Legacy Calibre SQLite `metadata.db` + folder importer & exporter
   - Save-to-Disk template exporter (`S`)"
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [calibre.db.library :as lib]
            [calibre.db.template :as tmpl]))

(defn- xml-escape [s]
  (-> (str (or s ""))
      (str/replace "&" "&amp;")
      (str/replace "<" "&lt;")
      (str/replace ">" "&gt;")
      (str/replace "\"" "&quot;")))

(defn- xml-unescape [s]
  (-> (str (or s ""))
      (str/replace "&quot;" "\"")
      (str/replace "&gt;" ">")
      (str/replace "&lt;" "<")
      (str/replace "&amp;" "&")))

;; ── OPF2/OPF3 Metadata Serialization & Parsing ──────────────────────────────

(defn book->opf
  "Generate a standard Calibre `metadata.opf` XML document from canonical `book`."
  [book]
  (str "<?xml version='1.0' encoding='utf-8'?>\n"
       "<package xmlns=\"http://www.idpf.org/2007/opf\" unique-identifier=\"uuid_id\" version=\"2.0\">\n"
       "  <metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:opf=\"http://www.idpf.org/2007/opf\">\n"
       "    <dc:identifier opf:scheme=\"calibre\" id=\"calibre_id\">" (:id book) "</dc:identifier>\n"
       "    <dc:identifier opf:scheme=\"uuid\" id=\"uuid_id\">" (xml-escape (:uuid book)) "</dc:identifier>\n"
       "    <dc:title>" (xml-escape (:title book)) "</dc:title>\n"
       (apply str
              (map (fn [a]
                     (str "    <dc:creator opf:file-as=\"" (xml-escape (lib/author-sort-one a))
                          "\" opf:role=\"aut\">" (xml-escape a) "</dc:creator>\n"))
                   (or (:authors book) ["Unknown"])))
       (when (seq (:publisher book))
         (str "    <dc:publisher>" (xml-escape (:publisher book)) "</dc:publisher>\n"))
       (when (seq (:pubdate book))
         (str "    <dc:date>" (xml-escape (:pubdate book)) "</dc:date>\n"))
       (when (seq (:comments book))
         (str "    <dc:description>" (xml-escape (:comments book)) "</dc:description>\n"))
       (apply str (map (fn [l] (str "    <dc:language>" (xml-escape l) "</dc:language>\n"))
                       (or (:languages book) ["eng"])))
       (apply str (map (fn [t] (str "    <dc:subject>" (xml-escape t) "</dc:subject>\n"))
                       (or (:tags book) [])))
       (apply str (map (fn [[k v]]
                         (str "    <dc:identifier opf:scheme=\"" (xml-escape k) "\">" (xml-escape v) "</dc:identifier>\n"))
                       (or (:identifiers book) {})))
       (when (seq (:series book))
         (str "    <meta name=\"calibre:series\" content=\"" (xml-escape (:series book)) "\"/>\n"
              "    <meta name=\"calibre:series_index\" content=\"" (or (:series-index book) 1.0) "\"/>\n"))
       (when (and (:rating book) (> (:rating book) 0))
         (str "    <meta name=\"calibre:rating\" content=\"" (:rating book) "\"/>\n"))
       "    <meta name=\"calibre:title_sort\" content=\"" (xml-escape (:sort book)) "\"/>\n"
       "  </metadata>\n"
       "  <guide>\n"
       (when (:has-cover? book)
         "    <reference type=\"cover\" title=\"Cover\" href=\"cover.jpg\"/>\n")
       "  </guide>\n"
       "</package>\n"))

(defn parse-opf
  "Parse an OPF 2/3 XML string into a Calibre metadata map."
  [opf-xml]
  (let [s (str (or opf-xml ""))
        title (or (second (re-find #"(?s)<dc:title[^>]*>(.*?)</dc:title>" s)) "Unknown")
        authors (->> (re-seq #"(?s)<dc:creator[^>]*>(.*?)</dc:creator>" s)
                     (map #(str/trim (xml-unescape (second %))))
                     (remove str/blank?)
                     vec)
        tags (->> (re-seq #"(?s)<dc:subject[^>]*>(.*?)</dc:subject>" s)
                  (map #(str/trim (xml-unescape (second %))))
                  (remove str/blank?)
                  vec)
        langs (->> (re-seq #"(?s)<dc:language[^>]*>(.*?)</dc:language>" s)
                   (map #(str/trim (xml-unescape (second %))))
                   (remove str/blank?)
                   vec)
        pub (second (re-find #"(?s)<dc:publisher[^>]*>(.*?)</dc:publisher>" s))
        pubdate (second (re-find #"(?s)<dc:date[^>]*>(.*?)</dc:date>" s))
        desc (second (re-find #"(?s)<dc:description[^>]*>(.*?)</dc:description>" s))
        series (second (re-find #"name=\"calibre:series\"\s+content=\"([^\"]+)\"" s))
        sidx (when-let [v (second (re-find #"name=\"calibre:series_index\"\s+content=\"([^\"]+)\"" s))]
               (let [n (try (edn/read-string v) (catch _ 1.0))] (if (number? n) (double n) 1.0)))
        rating (when-let [v (second (re-find #"name=\"calibre:rating\"\s+content=\"([^\"]+)\"" s))]
                 (let [n (try (edn/read-string v) (catch _ 0))] (if (number? n) (long n) 0)))
        idents (into {}
                     (keep (fn [[_ scheme val]]
                             (let [sc (str/lower-case scheme)]
                               (when (and (not= sc "calibre") (not= sc "uuid"))
                                 [sc (xml-unescape (str/trim val))])))
                           (re-seq #"(?s)<dc:identifier[^>]*opf:scheme=\"([^\"]+)\"[^>]*>(.*?)</dc:identifier>" s)))]
    (cond-> {:title (str/trim (xml-unescape title))
             :authors (if (seq authors) authors ["Unknown"])
             :tags tags
             :languages (if (seq langs) langs ["eng"])
             :identifiers idents}
      pub     (assoc :publisher (str/trim (xml-unescape pub)))
      pubdate (assoc :pubdate (str/trim (xml-unescape pubdate)))
      desc    (assoc :comments (str/trim (xml-unescape desc)))
      series  (assoc :series (str/trim (xml-unescape series)) :series-index (or sidx 1.0))
      rating  (assoc :rating rating))))

;; ── Save to Disk (`S`) ──────────────────────────────────────────────────────

(defn save-to-disk!
  "Export `book-ids` from `library` to `out-dir` using Calibre Save-to-Disk template
   (writes format files, optional `cover.jpg`, and `metadata.opf`)."
  ([library book-ids out-dir] (save-to-disk! library book-ids out-dir {}))
  ([library book-ids out-dir opts]
   (let [tmpl-str (or (:template opts) "{author_sort}/{title}/{title} - {authors}")
         save-opf? (if (contains? opts :save-opf?) (:save-opf? opts) true)
         save-cov? (if (contains? opts :save-cover?) (:save-cover? opts) true)
         written   (atom [])]
     (doseq [bid book-ids]
       (when-let [b (lib/get-book library bid)]
         (let [b-eff (if-let [pb (:plugboard opts)] (tmpl/apply-plugboard b pb) b)
               fmts  (or (:formats opts) (:formats b-eff))]
           (doseq [fmt fmts]
             (when-let [bts (lib/get-format-bytes library bid fmt)]
               (let [rel (tmpl/format-save-path tmpl-str b-eff fmt)
                     dst (str out-dir "/" rel)
                     dir (str/join "/" (butlast (str/split dst #"/")))]
                 (ec.io.files/mkdir-p dir)
                 (ec.io.files/write dst bts)
                 (swap! written conj dst)
                 (when save-opf?
                   (ec.io.files/write (str dir "/metadata.opf") (book->opf b-eff)))
                 (when (and save-cov? (:has-cover? b))
                   (when-let [cb (lib/get-cover-bytes library bid)]
                     (ec.io.files/write (str dir "/cover.jpg") cb)))))))))
     {:ok true :exported (count @written) :files @written})))

;; ── 1:1 Legacy Calibre SQLite (`metadata.db`) Importer & Exporter ───────────

(def ^:private py-import-script
  "import sqlite3, json, os, sys
lib_dir = sys.argv[1]
db_path = os.path.join(lib_dir, 'metadata.db')
con = sqlite3.connect(db_path)
con.row_factory = sqlite3.Row
cur = con.cursor()
books = []
for row in cur.execute('SELECT * FROM books ORDER BY id').fetchall():
    bid = row['id']
    authors = [r[0] for r in cur.execute('SELECT a.name FROM authors a JOIN books_authors_link l ON a.id=l.author WHERE l.book=? ORDER BY l.id', (bid,))]
    tags = [r[0] for r in cur.execute('SELECT t.name FROM tags t JOIN books_tags_link l ON t.id=l.tag WHERE l.book=?', (bid,))]
    langs = [r[0] for r in cur.execute('SELECT g.lang_code FROM languages g JOIN books_languages_link l ON g.id=l.lang_code WHERE l.book=? ORDER BY l.item_order', (bid,))]
    pub = cur.execute('SELECT p.name FROM publishers p JOIN books_publishers_link l ON p.id=l.publisher WHERE l.book=?', (bid,)).fetchone()
    ser = cur.execute('SELECT s.name FROM series s JOIN books_series_link l ON s.id=l.series WHERE l.book=?', (bid,)).fetchone()
    rat = cur.execute('SELECT r.rating FROM ratings r JOIN books_ratings_link l ON r.id=l.rating WHERE l.book=?', (bid,)).fetchone()
    com = cur.execute('SELECT text FROM comments WHERE book=?', (bid,)).fetchone()
    idents = {r[0]: r[1] for r in cur.execute('SELECT type, val FROM identifiers WHERE book=?', (bid,))}
    fmts = [{'format': r[0], 'name': r[1], 'size': r[2]} for r in cur.execute('SELECT format, name, uncompressed_size FROM data WHERE book=?', (bid,))]
    books.append({
        'id': bid, 'title': row['title'], 'sort': row['sort'], 'author_sort': row['author_sort'],
        'uuid': row['uuid'], 'path': row['path'], 'pubdate': str(row['pubdate'] or ''),
        'series_index': row['series_index'], 'has_cover': bool(row['has_cover']),
        'authors': authors, 'tags': tags, 'languages': langs,
        'publisher': pub[0] if pub else None, 'series': ser[0] if ser else None,
        'rating': rat[0] if rat else 0, 'comments': com[0] if com else '',
        'identifiers': idents, 'formats': fmts
    })
print(json.dumps({'books': books}))
")

(defn import-calibre-library!
  "Import an existing legacy Calibre library directory (`metadata.db` + book files + `cover.jpg`)
   into Enchant Calibre Datom `library`."
  [library legacy-dir]
  (let [db-path (str legacy-dir "/metadata.db")]
    (if-not (ec.io.files/exists? db-path)
      {:ok false :error (str "metadata.db not found in " legacy-dir)}
      (let [[out code] (ec.sys/cmd "python3" ["-c" py-import-script (str legacy-dir)])]
        (if (not= 0 code)
          {:ok false :error (str "sqlite import failed: " out)}
          (let [parsed (ec.data.json/decode out)
                rows   (or (get parsed "books") [])
                imported (atom 0)]
            (doseq [r rows]
              (let [rel-dir (get r "path")
                    book-dir (str legacy-dir "/" rel-dir)
                    cov-path (str book-dir "/cover.jpg")
                    cov-bts  (when (and (get r "has_cover") (ec.io.files/exists? cov-path))
                               (ec.io.files/read cov-path))
                    fmt-map  (into {}
                                   (keep (fn [fm]
                                           (let [ext (str/upper-case (get fm "format"))
                                                 nm  (get fm "name")
                                                 p   (str book-dir "/" nm "." (str/lower-case ext))]
                                             (when (ec.io.files/exists? p)
                                               [ext (ec.io.files/read p)])))
                                         (get r "formats")))]
                (lib/add-book! library
                               {:title (get r "title")
                                :sort (get r "sort")
                                :author-sort (get r "author_sort")
                                :uuid (get r "uuid")
                                :pubdate (get r "pubdate")
                                :authors (get r "authors")
                                :tags (get r "tags")
                                :languages (get r "languages")
                                :publisher (get r "publisher")
                                :series (get r "series")
                                :series-index (or (get r "series_index") 1.0)
                                :rating (or (get r "rating") 0)
                                :comments (or (get r "comments") "")
                                :identifiers (or (get r "identifiers") {})}
                               (cond-> {:formats fmt-map}
                                 cov-bts (assoc :cover cov-bts)))
                (swap! imported inc)))
            {:ok true :imported @imported :source legacy-dir}))))))

(def ^:private py-export-script
  "import sqlite3, json, os, sys
dst_dir = sys.argv[1]
with open(sys.argv[2], 'r', encoding='utf-8') as f:
    payload = json.load(f)
os.makedirs(dst_dir, exist_ok=True)
db_path = os.path.join(dst_dir, 'metadata.db')
if os.path.exists(db_path): os.remove(db_path)
con = sqlite3.connect(db_path)
cur = con.cursor()
cur.executescript('''
CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT UNIQUE, sort TEXT, link TEXT DEFAULT '');
CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT UNIQUE, link TEXT DEFAULT '');
CREATE TABLE series (id INTEGER PRIMARY KEY, name TEXT UNIQUE, sort TEXT, link TEXT DEFAULT '');
CREATE TABLE publishers (id INTEGER PRIMARY KEY, name TEXT UNIQUE, sort TEXT, link TEXT DEFAULT '');
CREATE TABLE ratings (id INTEGER PRIMARY KEY, rating INTEGER UNIQUE, link TEXT DEFAULT '');
CREATE TABLE languages (id INTEGER PRIMARY KEY, lang_code TEXT UNIQUE, link TEXT DEFAULT '');
CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT, sort TEXT, timestamp TEXT, pubdate TEXT, series_index REAL, author_sort TEXT, path TEXT, uuid TEXT, has_cover BOOL, last_modified TEXT);
CREATE TABLE books_authors_link (id INTEGER PRIMARY KEY, book INTEGER, author INTEGER);
CREATE TABLE books_tags_link (id INTEGER PRIMARY KEY, book INTEGER, tag INTEGER);
CREATE TABLE books_series_link (id INTEGER PRIMARY KEY, book INTEGER, series INTEGER);
CREATE TABLE books_publishers_link (id INTEGER PRIMARY KEY, book INTEGER, publisher INTEGER);
CREATE TABLE books_ratings_link (id INTEGER PRIMARY KEY, book INTEGER, rating INTEGER);
CREATE TABLE books_languages_link (id INTEGER PRIMARY KEY, book INTEGER, lang_code INTEGER, item_order INTEGER DEFAULT 0);
CREATE TABLE comments (id INTEGER PRIMARY KEY, book INTEGER UNIQUE, text TEXT);
CREATE TABLE identifiers (id INTEGER PRIMARY KEY, book INTEGER, type TEXT, val TEXT);
CREATE TABLE data (id INTEGER PRIMARY KEY, book INTEGER, format TEXT, uncompressed_size INTEGER, name TEXT);
''')
def upsert(tbl, col, val, extra=None):
    row = cur.execute(f'SELECT id FROM {tbl} WHERE {col}=?', (val,)).fetchone()
    if row: return row[0]
    if extra:
        cur.execute(f'INSERT INTO {tbl} ({col}, sort) VALUES (?, ?)', (val, extra))
    else:
        cur.execute(f'INSERT INTO {tbl} ({col}) VALUES (?)', (val,))
    return cur.lastrowid

for b in payload['books']:
    bid = b['id']
    cur.execute('INSERT INTO books VALUES (?,?,?,?,?,?,?,?,?,?,?)',
        (bid, b['title'], b['sort'], str(b['timestamp']), b['pubdate'], b['series_index'],
         b['author_sort'], b['path'], b['uuid'], 1 if b['has_cover'] else 0, str(b['last_modified'])))
    for a in b['authors']:
        aid = upsert('authors', 'name', a, a)
        cur.execute('INSERT INTO books_authors_link (book, author) VALUES (?,?)', (bid, aid))
    for t in b['tags']:
        tid = upsert('tags', 'name', t)
        cur.execute('INSERT INTO books_tags_link (book, tag) VALUES (?,?)', (bid, tid))
    for idx, l in enumerate(b['languages']):
        lid = upsert('languages', 'lang_code', l)
        cur.execute('INSERT INTO books_languages_link (book, lang_code, item_order) VALUES (?,?,?)', (bid, lid, idx))
    if b['publisher']:
        pid = upsert('publishers', 'name', b['publisher'], b['publisher'])
        cur.execute('INSERT INTO books_publishers_link (book, publisher) VALUES (?,?)', (bid, pid))
    if b['series']:
        sid = upsert('series', 'name', b['series'], b['series'])
        cur.execute('INSERT INTO books_series_link (book, series) VALUES (?,?)', (bid, sid))
    if b['rating'] > 0:
        rid = upsert('ratings', 'rating', b['rating'])
        cur.execute('INSERT INTO books_ratings_link (book, rating) VALUES (?,?)', (bid, rid))
    if b['comments']:
        cur.execute('INSERT INTO comments (book, text) VALUES (?,?)', (bid, b['comments']))
    for k, v in b['identifiers'].items():
        cur.execute('INSERT INTO identifiers (book, type, val) VALUES (?,?,?)', (bid, k, v))
    for fm in b['formats']:
        cur.execute('INSERT INTO data (book, format, uncompressed_size, name) VALUES (?,?,?,?)',
            (bid, fm['format'], fm['size'], fm['name']))
con.commit()
con.close()
print('OK')
")

(defn export-calibre-library!
  "Materialize an Enchant Calibre Datom library into a 1:1 legacy Calibre folder
   (`metadata.db` + `Author/Title (id)/` + `metadata.opf` + `cover.jpg` + book formats)."
  [library dst-dir]
  (let [books (lib/list-books library)
        rows  (atom [])]
    (ec.io.files/mkdir-p (str dst-dir))
    (doseq [b books]
      (let [auth-dir (tmpl/sanitize-filename (or (first (:authors b)) "Unknown"))
            book-dir-name (str (tmpl/sanitize-filename (:title b)) " (" (:id b) ")")
            rel-path (str auth-dir "/" book-dir-name)
            abs-dir  (str dst-dir "/" rel-path)
            base-nm  (str (tmpl/sanitize-filename (:title b)) " - " auth-dir)
            fmts-meta (atom [])]
        (ec.io.files/mkdir-p abs-dir)
        (ec.io.files/write (str abs-dir "/metadata.opf") (book->opf b))
        (when (:has-cover? b)
          (when-let [cb (lib/get-cover-bytes library (:id b))]
            (ec.io.files/write (str abs-dir "/cover.jpg") cb)))
        (doseq [fmt (:formats b)]
          (when-let [fb (lib/get-format-bytes library (:id b) fmt)]
            (let [fpath (str abs-dir "/" base-nm "." (str/lower-case fmt))]
              (ec.io.files/write fpath fb)
              (swap! fmts-meta conj {"format" fmt "name" base-nm "size" (count (str fb))}))))
        (swap! rows conj {"id" (:id b) "title" (:title b) "sort" (:sort b)
                          "timestamp" (or (:timestamp b) 0) "pubdate" (or (:pubdate b) "")
                          "series_index" (or (:series-index b) 1.0)
                          "author_sort" (:author-sort b) "path" rel-path
                          "uuid" (:uuid b) "has_cover" (boolean (:has-cover? b))
                          "last_modified" (or (:last-modified b) 0)
                          "authors" (:authors b) "tags" (:tags b) "languages" (:languages b)
                          "publisher" (:publisher b) "series" (:series b)
                          "rating" (or (:rating b) 0) "comments" (or (:comments b) "")
                          "identifiers" (or (:identifiers b) {}) "formats" @fmts-meta})))
    (let [payload-json (ec.data.json/encode {"books" @rows})
          tmp-json (str dst-dir "/.export_payload.json")
          _ (ec.io.files/write tmp-json payload-json)
          [out code] (ec.sys/cmd "python3" ["-c" py-export-script (str dst-dir) tmp-json])
          _ (try (ec.io.files/rm-rf tmp-json) (catch _ nil))]
      (if (= 0 code)
        {:ok true :exported (count @rows) :dir (str dst-dir)}
        {:ok false :error out}))))
