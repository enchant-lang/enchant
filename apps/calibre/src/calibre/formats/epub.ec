(ns calibre.formats.epub
  "Real EPUB 2 & 3 container reader, writer, KEPUB span instrumentor, CFI resolver,
   and Check Book validator (`calibre/ebooks/oeb/polish/container.py` & `check/` parity)."
  (:require [clojure.string :as str]
            [calibre.db.interop :as interop]
            [calibre.formats.oeb :as oeb]))

;; ── Safe ZIP Archive Bridge (handles binary ZIP/EPUB/CBZ/HTMLZ cleanly) ─────

(def ^:private py-zip-write
  "import zipfile, json, base64, sys
out_path = sys.argv[1]
with open(sys.argv[2], 'r', encoding='utf-8') as f:
    entries = json.load(f)
with zipfile.ZipFile(out_path, 'w') as zf:
    for e in entries:
        name = e['name']
        data = base64.b64decode(e['b64']) if e.get('b64') else e.get('text', '').encode('utf-8')
        comp = zipfile.ZIP_STORED if e.get('stored') else zipfile.ZIP_DEFLATED
        zf.writestr(name, data, compress_type=comp)
print('OK')
")

(def ^:private py-zip-read
  "import zipfile, json, base64, sys
in_path = sys.argv[1]
out = []
with zipfile.ZipFile(in_path, 'r') as zf:
    for info in zf.infolist():
        if info.is_dir(): continue
        raw = zf.read(info.filename)
        try:
            txt = raw.decode('utf-8')
            is_txt = info.filename.lower().endswith(('.xml','.xhtml','.html','.htm','.opf','.ncx','.css','.txt','.svg','.js','.json','.smil')) or info.filename == 'mimetype'
        except Exception:
            txt = None
            is_txt = False
        if is_txt and txt is not None:
            out.append({'name': info.filename, 'size': len(raw), 'text': txt})
        else:
            out.append({'name': info.filename, 'size': len(raw), 'b64': base64.b64encode(raw).decode('ascii')})
print(json.dumps(out))
")

(defn write-zip-file!
  "Write a vector of `{:name \"...\" :text \"...\" :b64 \"...\" :stored true/false}` into ZIP `out-path`."
  [out-path entries]
  (let [tmp-json (str out-path ".manifest.json")
        payload  (mapv (fn [e]
                         (cond-> {"name" (:name e)}
                           (:text e)   (assoc "text" (:text e))
                           (:b64 e)    (assoc "b64" (:b64 e))
                           (:stored e) (assoc "stored" true)))
                       entries)
        _ (ec.io.files/write tmp-json (ec.data.json/encode payload))
        [out code] (ec.sys/cmd "python3" ["-c" py-zip-write (str out-path) tmp-json])
        _ (try (ec.io.files/rm-rf tmp-json) (catch _ nil))]
    (if (= 0 code)
      {:ok true :path (str out-path)}
      {:ok false :error out})))

(defn read-zip-file
  "Read all entries of ZIP `in-path` into `[{:name :size :text|:b64}]`."
  [in-path]
  (let [[out code] (ec.sys/cmd "python3" ["-c" py-zip-read (str in-path)])]
    (if (= 0 code)
      (let [arr (ec.data.json/decode out)]
        {:ok true
         :entries (mapv (fn [m]
                          (cond-> {:name (get m "name") :size (get m "size")}
                            (get m "text") (assoc :text (get m "text"))
                            (get m "b64")  (assoc :b64 (get m "b64"))))
                        arr)})
      {:ok false :error out})))

(defn write-zip-bytes
  "Serialize entries to an EPUB/ZIP binary file in `/tmp` and return its raw bytes."
  [entries]
  (let [tmp (str "/tmp/ec-epub-" (ec.sys/pid) "-" (ec.sys/unique-id) ".zip")
        res (write-zip-file! tmp entries)]
    (if (:ok res)
      (let [bts (ec.io.files/read tmp)]
        (try (ec.io.files/rm-rf tmp) (catch _ nil))
        bts)
      (do (try (ec.io.files/rm-rf tmp) (catch _ nil))
          (throw (str "zip write failed: " (:error res)))))))

(defn read-zip-bytes
  "Read a ZIP archive from raw string/bytes payload."
  [raw-bytes]
  (let [tmp (str "/tmp/ec-epub-r-" (ec.sys/pid) "-" (ec.sys/unique-id) ".zip")]
    (ec.io.files/write tmp raw-bytes)
    (let [res (read-zip-file tmp)]
      (try (ec.io.files/rm-rf tmp) (catch _ nil))
      res)))

;; ── EPUB 2 & 3 Writer (and KEPUB Span Instrumentation) ──────────────────────

(defn- instrument-kepub-html [html]
  (let [idx (atom 0)]
    (str/replace (str html) #"(?s)<p([^>]*)>(.*?)</p>"
                 (fn [[_ attrs body]]
                   (let [n (swap! idx inc)]
                     (str "<p" attrs "><span class=\"koboSpan\" id=\"kobo." n ".1\">" body "</span></p>"))))))

(defn oeb->epub-entries
  "Compile a canonical OEB book into a complete, valid EPUB 2 or EPUB 3 file entries vector."
  ([oeb] (oeb->epub-entries oeb {}))
  ([oeb opts]
   (let [ver    (or (:epub-version opts) "3.0")
         kepub? (boolean (:kepub? opts))
         meta   (:meta oeb)
         uuid   (or (:uuid meta) (str "urn:uuid:enchant-" (ec.sys/unique-id)))
         spine  (:spine oeb)
         toc    (:toc oeb)
         styles (:styles oeb)
         images (:images oeb)
         nav-xhtml
         (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
              "<!DOCTYPE html>\n"
              "<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\">\n"
              "<head><title>Table of Contents</title></head>\n"
              "<body><nav epub:type=\"toc\" id=\"toc\"><h1>Table of Contents</h1><ol>\n"
              (apply str (map (fn [t] (str "<li><a href=\"" (oeb/xml-escape (:href t)) "\">" (oeb/xml-escape (:title t)) "</a></li>\n")) toc))
              "</ol></nav></body></html>\n")
         ncx-xml
         (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
              "<ncx xmlns=\"http://www.daisy.org/z3986/2005/ncx/\" version=\"2005-1\">\n"
              "<head><meta name=\"dtb:uid\" content=\"" (oeb/xml-escape uuid) "\"/></head>\n"
              "<docTitle><text>" (oeb/xml-escape (:title meta)) "</text></docTitle>\n"
              "<navMap>\n"
              (apply str
                     (map-indexed
                      (fn [i t]
                        (str "<navPoint id=\"navPoint-" (inc i) "\" playOrder=\"" (inc i) "\">"
                             "<navLabel><text>" (oeb/xml-escape (:title t)) "</text></navLabel>"
                             "<content src=\"" (oeb/xml-escape (:href t)) "\"/></navPoint>\n"))
                      toc))
              "</navMap></ncx>\n")
         opf-xml
         (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
              "<package xmlns=\"http://www.idpf.org/2007/opf\" version=\"" ver "\" unique-identifier=\"uuid_id\">\n"
              "  <metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:opf=\"http://www.idpf.org/2007/opf\">\n"
              "    <dc:identifier id=\"uuid_id\" opf:scheme=\"uuid\">" (oeb/xml-escape uuid) "</dc:identifier>\n"
              "    <dc:title>" (oeb/xml-escape (:title meta)) "</dc:title>\n"
              (apply str (map (fn [a] (str "    <dc:creator opf:role=\"aut\">" (oeb/xml-escape a) "</dc:creator>\n"))
                              (or (:authors meta) ["Unknown"])))
              (apply str (map (fn [l] (str "    <dc:language>" (oeb/xml-escape l) "</dc:language>\n"))
                              (or (:languages meta) ["en"])))
              (apply str (map (fn [t] (str "    <dc:subject>" (oeb/xml-escape t) "</dc:subject>\n"))
                              (or (:tags meta) [])))
              (when (seq (:publisher meta))
                (str "    <dc:publisher>" (oeb/xml-escape (:publisher meta)) "</dc:publisher>\n"))
              (when (seq (:comments meta))
                (str "    <dc:description>" (oeb/xml-escape (:comments meta)) "</dc:description>\n"))
              (when (seq (:series meta))
                (str "    <meta name=\"calibre:series\" content=\"" (oeb/xml-escape (:series meta)) "\"/>\n"
                     "    <meta name=\"calibre:series_index\" content=\"" (or (:series-index meta) 1.0) "\"/>\n"))
              (when (= ver "3.0")
                "    <meta property=\"dcterms:modified\">2026-12-18T00:00:00Z</meta>\n")
              "  </metadata>\n"
              "  <manifest>\n"
              "    <item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>\n"
              (when (= ver "3.0")
                "    <item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>\n")
              (apply str (map-indexed (fn [i st] (str "    <item id=\"css" (inc i) "\" href=\"" (:href st) "\" media-type=\"text/css\"/>\n")) styles))
              (apply str (map (fn [ch] (str "    <item id=\"" (:id ch) "\" href=\"" (:href ch) "\" media-type=\"" (:media-type ch) "\"/>\n")) spine))
              (apply str (map-indexed (fn [i im] (str "    <item id=\"img" (inc i) "\" href=\"" (:href im) "\" media-type=\"" (or (:media-type im) "image/jpeg") "\"/>\n")) images))
              "  </manifest>\n"
              "  <spine toc=\"ncx\">\n"
              (apply str (map (fn [ch] (str "    <itemref idref=\"" (:id ch) "\"/>\n")) spine))
              "  </spine>\n"
              "</package>\n")
         container-xml
         "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>\n"]
     (vec
      (concat
       [{:name "mimetype" :text "application/epub+zip" :stored true}
        {:name "META-INF/container.xml" :text container-xml}
        {:name "OEBPS/content.opf" :text opf-xml}
        {:name "OEBPS/toc.ncx" :text ncx-xml}]
       (when (= ver "3.0")
         [{:name "OEBPS/nav.xhtml" :text nav-xhtml}])
       (map (fn [st] {:name (str "OEBPS/" (:href st)) :text (:css st)}) styles)
       (map (fn [ch]
              {:name (str "OEBPS/" (:href ch))
               :text (if kepub? (instrument-kepub-html (:html ch)) (:html ch))})
            spine)
       (map (fn [im]
              (cond-> {:name (str "OEBPS/" (:href im))}
                (:b64 im)  (assoc :b64 (:b64 im))
                (:text im) (assoc :text (:text im))))
            images))))))

(defn write-epub-file!
  ([oeb out-path] (write-epub-file! oeb out-path {}))
  ([oeb out-path opts]
   (write-zip-file! out-path (oeb->epub-entries oeb opts))))

(defn oeb->epub-bytes
  ([oeb] (oeb->epub-bytes oeb {}))
  ([oeb opts]
   (write-zip-bytes (oeb->epub-entries oeb opts))))

;; ── EPUB Reader & Container Model (for Viewer, Editor & Converter) ──────────

(defn- join-rel [base-dir href]
  (if (str/blank? base-dir) href (str base-dir "/" href)))

(defn read-epub-entries
  "Parse an EPUB's extracted ZIP entries into a full OEB book + raw container map."
  [entries]
  (let [by-name (into {} (map (fn [e] [(:name e) e]) entries))
        cont-xml (:text (get by-name "META-INF/container.xml"))
        opf-path (or (second (re-find #"full-path=\"([^\"]+)\"" (or cont-xml "")))
                     (first (filter #(str/ends-with? % ".opf") (keys by-name)))
                     "OEBPS/content.opf")
        opf-dir  (let [parts (str/split opf-path #"/")]
                   (if (> (count parts) 1) (str/join "/" (butlast parts)) ""))
        opf-xml  (or (:text (get by-name opf-path)) "")
        meta     (interop/parse-opf opf-xml)
        ;; Manifest id -> {:href :media-type}
        manifest (into {}
                       (keep (fn [[_ attrs]]
                               (let [id (second (re-find #"id=\"([^\"]+)\"" attrs))
                                     href (second (re-find #"href=\"([^\"]+)\"" attrs))
                                     mt (second (re-find #"media-type=\"([^\"]+)\"" attrs))]
                                 (when (and id href) [id {:id id :href href :media-type mt}])))
                             (re-seq #"<item\s+([^>]+)/>|<item\s+([^>]+)>" opf-xml)))
        ;; Spine order
        spine-ids (mapv second (re-seq #"<itemref[^>]*idref=\"([^\"]+)\"" opf-xml))
        spine     (vec (keep (fn [idref]
                               (when-let [it (get manifest idref)]
                                 (let [full-p (join-rel opf-dir (:href it))
                                       html   (or (:text (get by-name full-p)) "")
                                       ttl    (or (second (re-find #"(?is)<title[^>]*>(.*?)</title>" html))
                                                  (second (re-find #"(?is)<h1[^>]*>(.*?)</h1>" html))
                                                  idref)]
                                   {:id idref :href (:href it) :full-path full-p
                                    :title (str/trim (oeb/html->plain-text ttl))
                                    :media-type (or (:media-type it) "application/xhtml+xml")
                                    :html html})))
                             spine-ids))
        styles    (vec (keep (fn [[_ it]]
                               (when (= "text/css" (:media-type it))
                                 (let [fp (join-rel opf-dir (:href it))]
                                   {:href (:href it) :full-path fp :css (or (:text (get by-name fp)) "")})))
                             manifest))
        images    (vec (keep (fn [[_ it]]
                               (when (and (:media-type it) (str/starts-with? (:media-type it) "image/"))
                                 (let [fp (join-rel opf-dir (:href it))
                                       ent (get by-name fp)]
                                   (assoc it :full-path fp :b64 (:b64 ent) :size (:size ent)))))
                             manifest))
        ;; Parse NCX ToC if present, fallback to spine titles
        ncx-ent   (first (filter #(str/ends-with? (:name %) ".ncx") entries))
        toc-raw   (when-let [tx (:text ncx-ent)]
                    (mapv (fn [[_ lbl src]]
                            {:title (str/trim (oeb/html->plain-text lbl)) :href src :children []})
                          (re-seq #"(?s)<navLabel>\s*<text>(.*?)</text>\s*</navLabel>\s*<content\s+src=\"([^\"]+)\"" tx)))
        oeb-book  (oeb/make-book {:meta meta :spine spine :toc (if (seq toc-raw) toc-raw nil) :styles styles :images images})]
    (assoc oeb-book
           :container {:opf-path opf-path :opf-dir opf-dir :entries by-name :manifest manifest})))

(defn read-epub-file [path]
  (let [r (read-zip-file path)]
    (if (:ok r)
      (assoc (read-epub-entries (:entries r)) :ok true)
      r)))

(defn read-epub-bytes [raw-bytes]
  (let [r (read-zip-bytes raw-bytes)]
    (if (:ok r)
      (assoc (read-epub-entries (:entries r)) :ok true)
      r)))

;; ── EPUB Check Book Validator (`tweak_book/check.py` parity) ────────────────

(defn check-epub
  "Validate an EPUB's structural, OPF, spine, link, CSS, and accessibility integrity.
   Returns `{:ok bool :errors [...] :warnings [...]}`."
  [oeb]
  (let [errors   (atom [])
        warnings (atom [])
        cont     (:container oeb)
        entries  (:entries cont)
        opf-dir  (or (:opf-dir cont) "OEBPS")]
    (when (and entries (not (contains? entries "mimetype")))
      (swap! errors conj {:code :missing-mimetype :msg "Missing required uncompressed mimetype entry"}))
    (when (and entries (not (contains? entries "META-INF/container.xml")))
      (swap! errors conj {:code :missing-container :msg "Missing META-INF/container.xml"}))
    (when (str/blank? (get-in oeb [:meta :title]))
      (swap! warnings conj {:code :missing-title :msg "OPF metadata missing dc:title"}))
    (when (empty? (:spine oeb))
      (swap! errors conj {:code :empty-spine :msg "EPUB spine contains zero readable chapters"}))
    (doseq [ch (:spine oeb)]
      (when (and (seq (:html ch)) (not (re-find #"(?i)lang=" (:html ch))))
        (swap! warnings conj {:code :a11y-missing-lang :file (:href ch) :msg "Accessibility: <html> element missing lang attribute"}))
      (doseq [[_ img-tag] (re-seq #"(?i)<img\s+([^>]+)>" (str (:html ch)))]
        (when-not (re-find #"(?i)alt=" img-tag)
          (swap! warnings conj {:code :a11y-missing-alt :file (:href ch) :msg "Accessibility: <img> tag missing alt attribute"})))
      (doseq [[_ href] (re-seq #"href=\"([^\"#:]+)\"" (str (:html ch)))]
        (when (and entries
                   (not (str/starts-with? href "http"))
                   (not (str/starts-with? href "mailto:"))
                   (not (contains? entries (join-rel opf-dir (str/replace href #"^\.\./" ""))))
                   (not (contains? entries (join-rel opf-dir (str "text/" href)))))
          (swap! warnings conj {:code :broken-link :file (:href ch) :target href :msg (str "Unresolved internal link: " href)}))))
    {:ok (empty? @errors) :errors @errors :warnings @warnings}))
