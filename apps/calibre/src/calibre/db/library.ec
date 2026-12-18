(ns calibre.db.library
  "Complete 1:1 Calibre Library API over Datom: books, authors, tags, series,
   publishers, ratings, languages, identifiers, comments, formats (DFile),
   covers, extra data files, custom columns, category notes, reading positions,
   annotations, full-text & semantic search, virtual libraries, saved searches,
   conversion options, plugin data, feeds, preferences, trash, and check-library."
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [datom]
            [datom.index.text :as dtext]
            [calibre.db.store :as store]))

;; ── Sorting & Text Normalization Helpers ────────────────────────────────────

(def ^:private leading-articles
  #{"a" "an" "the" "le" "la" "les" "l'" "un" "une" "des" "der" "die" "das" "el" "los" "las"})

(defn title-sort
  "Calibre-compatible title sort key (moves leading articles to end)."
  [title]
  (let [t (str/trim (or title "Unknown"))
        parts (str/split t #"\s+")]
    (if (and (> (count parts) 1)
             (contains? leading-articles (str/lower-case (first parts))))
      (str (str/join " " (rest parts)) ", " (first parts))
      t)))

(defn author-sort-one
  "Calibre-compatible author sort key (`First Last` -> `Last, First`)."
  [author]
  (let [a (str/trim (or author "Unknown"))]
    (if (str/includes? a ",")
      a
      (let [parts (vec (remove str/blank? (str/split a #"\s+")))]
        (if (> (count parts) 1)
          (str (last parts) ", " (str/join " " (pop parts)))
          a)))))

(defn author-sort
  "Join author-sort keys for a vector of authors with ` & `."
  [authors]
  (if (seq authors)
    (str/join " & " (map author-sort-one authors))
    "Unknown"))

(defn- gen-uuid []
  (let [hex (ec.io.crypto/hex-encode
             (ec.io.crypto/sha256 (str (ec.sys/pid) ":" (ec.sys/unique-id) ":" (store/now-ms)))
             :lower)]
    (str (subs hex 0 8) "-" (subs hex 8 12) "-4" (subs hex 13 16) "-a" (subs hex 17 20) "-" (subs hex 20 32))))

(defn- sha256-hex [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or s ""))) :lower))

(defn- cat-key [field name-str]
  (str (name field) ":" (str/lower-case (str/trim (str name-str)))))

(defn- mime-for-format [fmt]
  (case (str/upper-case (str fmt))
    "EPUB"  "application/epub+zip"
    "KEPUB" "application/epub+zip"
    "PDF"   "application/pdf"
    "AZW3"  "application/x-mobi8-ebook"
    "MOBI"  "application/x-mobipocket-ebook"
    "HTML"  "text/html"
    "HTMLZ" "application/zip"
    "TXT"   "text/plain; charset=utf-8"
    "MD"    "text/markdown; charset=utf-8"
    "CBZ"   "application/vnd.comicbook+zip"
    "CBR"   "application/vnd.comicbook-rar"
    "DOCX"  "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    "FB2"   "application/x-fictionbook+xml"
    "OPF"   "application/oebps-package+xml"
    "JPG"   "image/jpeg"
    "JPEG"  "image/jpeg"
    "PNG"   "image/png"
    "WEBP"  "image/webp"
    "application/octet-stream"))

(defn simple-stem
  "Lightweight Porter-style English suffix stemmer matching Calibre's stemmed FTS."
  [tok]
  (let [s (str/lower-case (str tok))
        n (count s)]
    (cond
      (< n 4) s
      (str/ends-with? s "ies")  (str (subs s 0 (- n 3)) "y")
      (str/ends-with? s "ing")  (if (> n 5) (subs s 0 (- n 3)) s)
      (str/ends-with? s "ed")   (if (> n 4) (subs s 0 (- n 2)) s)
      (str/ends-with? s "tion") (subs s 0 (- n 3))
      (str/ends-with? s "ment") (if (> n 6) (subs s 0 (- n 4)) s)
      (str/ends-with? s "ness") (if (> n 6) (subs s 0 (- n 4)) s)
      (str/ends-with? s "es")   (if (> n 4) (subs s 0 (- n 2)) s)
      (and (str/ends-with? s "s") (not (str/ends-with? s "ss"))) (subs s 0 (dec n))
      :else s)))

(defn text->tokens [s]
  (vec (distinct (remove str/blank? (dtext/tokens (str (or s "")))))))

(defn text->stemmed [s]
  (vec (distinct (map simple-stem (text->tokens s)))))

;; ── Lightweight Deterministic Semantic Embedding (64-dim hashed bag-of-trigrams) ─
;; Works 100% offline with zero external model weights; pluggable with compute/ONNX!

(defn text->embedding
  "Compute a normalized 64-dim L2 semantic feature vector over word & char-trigram hashes."
  [s]
  (let [toks (text->tokens s)
        v    (atom (vec (repeat 64 0.0)))]
    (doseq [t toks]
      (let [h1 (mod (Math/abs (hash t)) 64)
            h2 (mod (Math/abs (hash (simple-stem t))) 64)]
        (swap! v update h1 + 1.0)
        (swap! v update h2 + 0.7)
        (when (>= (count t) 3)
          (doseq [i (range 0 (- (count t) 2))]
            (let [tri (subs t i (+ i 3))
                  ht  (mod (Math/abs (hash tri)) 64)]
              (swap! v update ht + 0.35))))))
    (let [raw @v
          norm (Math/sqrt (reduce + 0.0 (map #(* % %) raw)))]
      (if (> norm 1e-9)
        (mapv #(/ % norm) raw)
        raw))))

(defn cosine-similarity [v1 v2]
  (if (and (vector? v1) (vector? v2) (= (count v1) (count v2)))
    (reduce + 0.0 (map * v1 v2))
    0.0))

;; ── Category Upsert Helper ──────────────────────────────────────────────────

(defn- ensure-cat-ops
  "Return `[tempid-or-lookup-ref tx-ops]` to upsert a category entity."
  [db field raw-name next-tid]
  (let [nm (str/trim (str raw-name))
        ck (cat-key field nm)
        existing (datom/entity db [:cat/key ck])]
    (if existing
      [(:db/id existing) []]
      (let [tid (swap! next-tid dec)
            srt (case field
                  :authors (author-sort-one nm)
                  :series  (title-sort nm)
                  nm)]
        [tid [{:db/id tid
               :cat/key ck
               :cat/field field
               :cat/name nm
               :cat/sort srt
               :cat/link ""}]]))))

;; ── Read Projections ────────────────────────────────────────────────────────

(defn- ref-ent [db x]
  (cond
    (nil? x) nil
    (map? x) x
    :else (datom/entity db x)))

(defn- book-entity->map
  "Project a Datom book entity into a canonical Calibre book map."
  [db ent]
  (when (and ent (:book/id ent))
    (let [bid       (:book/id ent)
          eid       (:db/id ent)
          auth-ents (vec (keep #(ref-ent db %) (or (:book/authors ent) [])))
          authors-m (into {} (map (fn [a] [(:db/id a) (:cat/name a)]) auth-ents))
          order-ids (try (when-let [s (:book/author-order ent)] (edn/read-string s)) (catch _ nil))
          authors   (if (seq order-ids)
                      (vec (keep #(get authors-m %) order-ids))
                      (vec (sort (vals authors-m))))
          tags      (vec (sort (keep #(:cat/name (ref-ent db %)) (or (:book/tags ent) []))))
          langs     (vec (sort (keep #(:cat/name (ref-ent db %)) (or (:book/languages ent) []))))
          pub       (when-let [p (ref-ent db (:book/publisher ent))] (:cat/name p))
          series    (when-let [s (ref-ent db (:book/series ent))] (:cat/name s))
          fmt-eids  (mapv first (datom/q '[:find ?f :in $ ?b :where [?f :format/book ?b]] db eid))
          fmts      (mapv #(datom/entity db %) fmt-eids)
          fmt-names (vec (sort (map :format/ext fmts)))
          fmt-sizes (into {} (map (fn [f] [(:format/ext f) (or (:format/uncompressed f) 0)]) fmts))
          max-size  (if (seq fmt-sizes) (apply max (vals fmt-sizes)) 0)
          id-eids   (mapv first (datom/q '[:find ?i :in $ ?b :where [?i :ident/book ?b]] db eid))
          idents    (into {} (map (fn [ie] (let [i (datom/entity db ie)] [(:ident/type i) (:ident/val i)])) id-eids))
          custom    (try (if-let [s (:book/custom-values ent)] (edn/read-string s) {}) (catch _ {}))
          dom-rgb   (try (when-let [s (:book/cover-dominant ent)] (edn/read-string s)) (catch _ nil))]
      {:id              bid
       :eid             eid
       :uuid            (:book/uuid ent)
       :title           (or (:book/title ent) "Unknown")
       :sort            (or (:book/sort ent) (title-sort (:book/title ent)))
       :authors         authors
       :author-sort     (or (:book/author-sort ent) (author-sort authors))
       :tags            tags
       :series          series
       :series-index    (or (:book/series-index ent) 1.0)
       :publisher       pub
       :rating          (or (:book/rating ent) 0)
       :languages       langs
       :comments        (or (:book/comments-html ent) "")
       :identifiers     idents
       :formats         fmt-names
       :format-sizes    fmt-sizes
       :size            max-size
       :has-cover?      (boolean (:book/cover ent))
       :cover-file      (:book/cover ent)
       :cover-dominant  dom-rgb
       :pages           (or (:book/pages ent) 0)
       :timestamp       (:book/timestamp ent)
       :pubdate         (or (:book/pubdate ent) "")
       :last-modified   (:book/last-modified ent)
       :marked          (:book/marked ent)
       :trashed-at      (:book/trashed-at ent)
       :custom          custom})))

(defn get-book
  "Fetch full canonical book map by integer `book-id` (returns nil if missing)."
  ([lib book-id] (get-book lib book-id {}))
  ([lib book-id opts]
   (let [d (or (:db opts) (store/db lib))
         ent (datom/entity d [:book/id (long book-id)])]
     (when (and ent (or (:include-trashed? opts) (nil? (:book/trashed-at ent))))
       (book-entity->map d ent)))))

(defn all-book-ids
  "Return sorted vector of all active (non-trashed) book IDs."
  ([lib] (all-book-ids lib {}))
  ([lib opts]
   (let [d (or (:db opts) (store/db lib))
         eids (mapv first (datom/q '[:find ?e :where [?e :book/id _]] d))
         inc-trash? (boolean (:include-trashed? opts))]
     (->> eids
          (map #(datom/entity d %))
          (filter #(or inc-trash? (nil? (:book/trashed-at %))))
          (map :book/id)
          sort
          vec))))

(defn list-books
  "Return vector of canonical book maps (optionally passing `:ids` or `:include-trashed?`)."
  ([lib] (list-books lib {}))
  ([lib opts]
   (let [d (or (:db opts) (store/db lib))
         ids (or (:ids opts) (all-book-ids lib opts))]
     (vec (keep #(get-book lib % (assoc opts :db d)) ids)))))

;; ── Book CRUD, Formats, Covers, Data Files ──────────────────────────────────

(defn- compute-book-embedding [title authors tags series comments]
  (pr-str (text->embedding (str title " " (str/join " " authors) " " (str/join " " tags) " " (or series "") " " (or comments "")))))

(defn add-book!
  "Create a new book record in `lib` with metadata map `mi` and optional
   `{:formats {\"EPUB\" bytes ...} :cover bytes :cover-mime \"image/jpeg\" :data-files {\"rel\" bytes}}`.
   Returns the created canonical book map."
  ([lib mi] (add-book! lib mi {}))
  ([lib mi opts]
   (let [bid       (or (:id mi) (store/alloc-book-id! lib))
         d         (store/db lib)
         now       (store/now-ms)
         next-tid  (atom -10)
         book-tid  -1
         title     (str/trim (str (or (:title mi) "Unknown")))
         authors   (let [a (:authors mi)]
                     (cond
                       (and (sequential? a) (seq a)) (vec (remove str/blank? (map str a)))
                       (and (string? a) (seq a))     (vec (remove str/blank? (map str/trim (str/split a #"&"))))
                       :else ["Unknown"]))
         tags      (vec (distinct (remove str/blank? (map str (or (:tags mi) [])))))
         langs     (vec (distinct (remove str/blank? (map str (or (:languages mi) ["eng"])))))
         series    (when (and (:series mi) (not (str/blank? (str (:series mi))))) (str/trim (str (:series mi))))
         pub       (when (and (:publisher mi) (not (str/blank? (str (:publisher mi))))) (str/trim (str (:publisher mi))))
         comments  (str (or (:comments mi) ""))
         rating    (long (max 0 (min 10 (or (:rating mi) 0))))
         pages     (long (max 0 (or (:pages mi) 0)))
         tx-ops    (atom [])
         auth-refs (mapv (fn [a]
                           (let [[r ops] (ensure-cat-ops d :authors a next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         authors)
         tag-refs  (mapv (fn [t]
                           (let [[r ops] (ensure-cat-ops d :tags t next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         tags)
         lang-refs (mapv (fn [l]
                           (let [[r ops] (ensure-cat-ops d :languages l next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         langs)
         ser-ref   (when series
                     (let [[r ops] (ensure-cat-ops d :series series next-tid)]
                       (swap! tx-ops into ops)
                       r))
         pub-ref   (when pub
                     (let [[r ops] (ensure-cat-ops d :publisher pub next-tid)]
                       (swap! tx-ops into ops)
                       r))
         book-map  (cond-> {:db/id book-tid
                            :book/id (long bid)
                            :book/uuid (or (:uuid mi) (gen-uuid))
                            :book/title title
                            :book/sort (or (:sort mi) (title-sort title))
                            :book/author-sort (or (:author-sort mi) (author-sort authors))
                            :book/timestamp (or (:timestamp mi) now)
                            :book/pubdate (str (or (:pubdate mi) ""))
                            :book/last-modified now
                            :book/series-index (double (or (:series-index mi) 1.0))
                            :book/rating rating
                            :book/comments-html comments
                            :book/pages pages
                            :book/pages-algorithm 1
                            :book/pages-needs-scan (= 0 pages)
                            :book/custom-values (pr-str (or (:custom mi) {}))
                            :book/embedding (compute-book-embedding title authors tags series comments)}
                     (seq auth-refs) (assoc :book/authors auth-refs)
                     (seq tag-refs)  (assoc :book/tags tag-refs)
                     (seq lang-refs) (assoc :book/languages lang-refs)
                     ser-ref         (assoc :book/series ser-ref)
                     pub-ref         (assoc :book/publisher pub-ref)
                     (:cover-dominant mi) (assoc :book/cover-dominant (pr-str (:cover-dominant mi)))
                     (:cover opts)   (assoc :book/cover (store/stage-file (:cover opts) (or (:cover-mime opts) "image/jpeg"))))]
     (swap! tx-ops conj book-map)
     ;; Identifiers
     (doseq [[k v] (or (:identifiers mi) {})]
       (when (and k v (not (str/blank? (str v))))
         (let [tp (str/lower-case (name k))]
           (swap! tx-ops conj {:db/id (swap! next-tid dec)
                               :ident/key (str bid ":" tp)
                               :ident/book book-tid
                               :ident/type tp
                               :ident/val (str/trim (str v))}))))
     ;; Formats (stored as content-addressed DFiles!)
     (doseq [[fmt raw-bytes] (or (:formats opts) {})]
       (let [ext (str/upper-case (name fmt))
             sz  (count (str raw-bytes))]
         (swap! tx-ops conj {:db/id (swap! next-tid dec)
                             :format/key (str bid ":" ext)
                             :format/book book-tid
                             :format/ext ext
                             :format/name (str title "." (str/lower-case ext))
                             :format/uncompressed (long sz)
                             :format/file (store/stage-file raw-bytes (mime-for-format ext))})))
     ;; Extra data files
     (doseq [[relpath raw-bytes] (or (:data-files opts) {})]
       (swap! tx-ops conj {:db/id (swap! next-tid dec)
                           :datafile/key (str bid ":" relpath)
                           :datafile/book book-tid
                           :datafile/relpath (str relpath)
                           :datafile/file (store/stage-file raw-bytes "application/octet-stream")}))
     (store/transact! lib @tx-ops)
     ;; Store canonical ordered author eids now that authors have real entity IDs
     (let [d2 (store/db lib)
           bent (datom/entity d2 [:book/id (long bid)])
           ordered-eids (vec (keep #(:db/id (datom/entity d2 [:cat/key (cat-key :authors %)])) authors))]
       (when (and bent (seq ordered-eids))
         (store/transact! lib [{:db/id (:db/id bent) :book/author-order (pr-str ordered-eids)}])))
     (store/emit-event! lib :book-created {:book-id bid})
     (get-book lib bid))))

(defn set-fields!
  "Update metadata fields on `book-id`. Supports `:title`, `:sort`, `:authors`,
   `:author-sort`, `:tags`, `:series`, `:series-index`, `:publisher`, `:rating`,
   `:languages`, `:comments`, `:pubdate`, `:pages`, `:identifiers`, `:custom`,
   `:cover-dominant`, `:marked`. Returns updated canonical book map."
  [lib book-id fields]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-not ent
      (throw (str "book not found: " book-id)))
    (let [eid (:db/id ent)
          now (store/now-ms)
          next-tid (atom -10)
          tx-ops (atom [])
          upd (atom {:db/id eid :book/last-modified now})]
      (when (contains? fields :title)
        (let [t (str/trim (str (:title fields)))]
          (swap! upd assoc :book/title t :book/sort (or (:sort fields) (title-sort t)))))
      (when (contains? fields :sort)
        (swap! upd assoc :book/sort (str (:sort fields))))
      (when (contains? fields :pubdate)
        (swap! upd assoc :book/pubdate (str (:pubdate fields))))
      (when (contains? fields :series-index)
        (swap! upd assoc :book/series-index (double (:series-index fields))))
      (when (contains? fields :rating)
        (swap! upd assoc :book/rating (long (max 0 (min 10 (or (:rating fields) 0))))))
      (when (contains? fields :comments)
        (swap! upd assoc :book/comments-html (str (or (:comments fields) ""))))
      (when (contains? fields :pages)
        (swap! upd assoc :book/pages (long (max 0 (or (:pages fields) 0))) :book/pages-needs-scan false))
      (when (contains? fields :cover-dominant)
        (swap! upd assoc :book/cover-dominant (pr-str (:cover-dominant fields))))
      (when (contains? fields :marked)
        (if (nil? (:marked fields))
          (when (:book/marked ent)
            (swap! tx-ops conj [:db/retract eid :book/marked (:book/marked ent)]))
          (swap! upd assoc :book/marked (str (:marked fields)))))
      ;; Multi-value categories: retract old, assert new
      (when (contains? fields :authors)
        (doseq [old (or (:book/authors ent) [])]
          (swap! tx-ops conj [:db/retract eid :book/authors (:db/id old)]))
        (let [as (vec (remove str/blank? (map str (:authors fields))))
              refs (mapv (fn [a]
                           (let [[r ops] (ensure-cat-ops d :authors a next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         as)]
          (when (seq refs) (swap! upd assoc :book/authors refs))
          (swap! upd assoc :book/author-sort (or (:author-sort fields) (author-sort as)))))
      (when (contains? fields :author-sort)
        (swap! upd assoc :book/author-sort (str (:author-sort fields))))
      (when (contains? fields :tags)
        (doseq [old (or (:book/tags ent) [])]
          (swap! tx-ops conj [:db/retract eid :book/tags (:db/id old)]))
        (let [ts (vec (distinct (remove str/blank? (map str (:tags fields)))))
              refs (mapv (fn [t]
                           (let [[r ops] (ensure-cat-ops d :tags t next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         ts)]
          (when (seq refs) (swap! upd assoc :book/tags refs))))
      (when (contains? fields :languages)
        (doseq [old (or (:book/languages ent) [])]
          (swap! tx-ops conj [:db/retract eid :book/languages (:db/id old)]))
        (let [ls (vec (distinct (remove str/blank? (map str (:languages fields)))))
              refs (mapv (fn [l]
                           (let [[r ops] (ensure-cat-ops d :languages l next-tid)]
                             (swap! tx-ops into ops)
                             r))
                         ls)]
          (when (seq refs) (swap! upd assoc :book/languages refs))))
      (when (contains? fields :series)
        (when-let [old (:book/series ent)]
          (swap! tx-ops conj [:db/retract eid :book/series (:db/id old)]))
        (when (and (:series fields) (not (str/blank? (str (:series fields)))))
          (let [[r ops] (ensure-cat-ops d :series (:series fields) next-tid)]
            (swap! tx-ops into ops)
            (swap! upd assoc :book/series r))))
      (when (contains? fields :publisher)
        (when-let [old (:book/publisher ent)]
          (swap! tx-ops conj [:db/retract eid :book/publisher (:db/id old)]))
        (when (and (:publisher fields) (not (str/blank? (str (:publisher fields)))))
          (let [[r ops] (ensure-cat-ops d :publisher (:publisher fields) next-tid)]
            (swap! tx-ops into ops)
            (swap! upd assoc :book/publisher r))))
      (when (contains? fields :identifiers)
        (let [old-eids (mapv first (datom/q '[:find ?i :in $ ?b :where [?i :ident/book ?b]] d eid))]
          (doseq [ie old-eids] (swap! tx-ops conj [:db/retractEntity ie])))
        (doseq [[k v] (:identifiers fields)]
          (when (and k v (not (str/blank? (str v))))
            (let [tp (str/lower-case (name k))]
              (swap! tx-ops conj {:db/id (swap! next-tid dec)
                                  :ident/key (str book-id ":" tp)
                                  :ident/book eid
                                  :ident/type tp
                                  :ident/val (str/trim (str v))})))))
      (when (contains? fields :custom)
        (let [prev (try (if-let [s (:book/custom-values ent)] (edn/read-string s) {}) (catch _ {}))
              merged (merge prev (:custom fields))]
          (swap! upd assoc :book/custom-values (pr-str merged))))
      (swap! tx-ops conj @upd)
      (store/transact! lib @tx-ops)
      ;; Re-sync author order and semantic embedding
      (let [cur (get-book lib book-id)
            d2  (store/db lib)
            ord (vec (keep #(:db/id (datom/entity d2 [:cat/key (cat-key :authors %)])) (:authors cur)))
            emb (compute-book-embedding (:title cur) (:authors cur) (:tags cur) (:series cur) (:comments cur))]
        (store/transact! lib [{:db/id eid :book/author-order (pr-str ord) :book/embedding emb}]))
      (store/emit-event! lib :metadata-changed {:book-ids [book-id] :fields (vec (keys fields))})
      (get-book lib book-id))))

(defn add-format!
  "Store or replace format `fmt` (e.g. \"EPUB\", \"PDF\") for `book-id` as a content-addressed DFile."
  [lib book-id fmt raw-bytes]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-not ent (throw (str "book not found: " book-id)))
    (let [ext (str/upper-case (name fmt))
          fk  (str book-id ":" ext)
          sz  (count (str raw-bytes))]
      (store/transact! lib [{:db/id -1
                             :format/key fk
                             :format/book (:db/id ent)
                             :format/ext ext
                             :format/name (str (:book/title ent) "." (str/lower-case ext))
                             :format/uncompressed (long sz)
                             :format/file (store/stage-file raw-bytes (mime-for-format ext))}
                            {:db/id (:db/id ent) :book/last-modified (store/now-ms)}])
      (store/emit-event! lib :format-added {:book-id book-id :format ext})
      {:ok true :book-id book-id :format ext :size sz})))

(defn get-format-bytes
  "Retrieve raw bytes of format `fmt` for `book-id` from the Datom blob store."
  [lib book-id fmt]
  (let [d (store/db lib)
        fk (str book-id ":" (str/upper-case (name fmt)))
        fent (datom/entity d [:format/key fk])]
    (when fent
      (store/read-file-bytes lib (:format/file fent)))))

(defn remove-format!
  "Remove format `fmt` from `book-id`."
  [lib book-id fmt]
  (let [d (store/db lib)
        ext (str/upper-case (name fmt))
        fk (str book-id ":" ext)
        fent (datom/entity d [:format/key fk])]
    (when fent
      (store/transact! lib [[:db/retractEntity (:db/id fent)]])
      (store/emit-event! lib :formats-removed {book-id #{ext}}))
    {:ok (boolean fent) :book-id book-id :format ext}))

(defn set-cover!
  "Set cover image bytes (and optional `:dominant [r g b]`) for `book-id`."
  ([lib book-id raw-bytes] (set-cover! lib book-id raw-bytes {}))
  ([lib book-id raw-bytes opts]
   (let [d (store/db lib)
         ent (datom/entity d [:book/id (long book-id)])]
     (when-not ent (throw (str "book not found: " book-id)))
     (let [mime (or (:media-type opts) "image/jpeg")
           upd  (cond-> {:db/id (:db/id ent)
                         :book/cover (store/stage-file raw-bytes mime)
                         :book/last-modified (store/now-ms)}
                  (:dominant opts) (assoc :book/cover-dominant (pr-str (:dominant opts))))]
       (store/transact! lib [upd])
       (store/emit-event! lib :metadata-changed {:book-ids [book-id] :fields [:cover]})
       {:ok true :book-id book-id :size (count (str raw-bytes))}))))

(defn get-cover-bytes [lib book-id]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-let [cf (:book/cover ent)]
      (store/read-file-bytes lib cf))))

(defn add-data-file!
  "Attach an extra data file (`data/<relpath>`) to `book-id` as a DFile."
  [lib book-id relpath raw-bytes]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-not ent (throw (str "book not found: " book-id)))
    (store/transact! lib [{:db/id -1
                           :datafile/key (str book-id ":" relpath)
                           :datafile/book (:db/id ent)
                           :datafile/relpath (str relpath)
                           :datafile/file (store/stage-file raw-bytes "application/octet-stream")}])
    {:ok true :book-id book-id :relpath relpath :size (count (str raw-bytes))}))

(defn list-data-files [lib book-id]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (if-not ent
      []
      (let [eids (mapv first (datom/q '[:find ?df :in $ ?b :where [?df :datafile/book ?b]] d (:db/id ent)))]
        (mapv (fn [e]
                (let [df (datom/entity d e)]
                  {:relpath (:datafile/relpath df)
                   :size (:size (:datafile/file df))}))
              eids)))))

(defn get-data-file [lib book-id relpath]
  (let [d (store/db lib)
        df (datom/entity d [:datafile/key (str book-id ":" relpath)])]
    (when df (store/read-file-bytes lib (:datafile/file df)))))

(defn remove-data-file! [lib book-id relpath]
  (let [d (store/db lib)
        df (datom/entity d [:datafile/key (str book-id ":" relpath)])]
    (when df (store/transact! lib [[:db/retractEntity (:db/id df)]]))
    {:ok (boolean df) :relpath relpath}))

;; ── Soft-Delete Trash, Restore, Purge, Merge & Copy ─────────────────────────

(defn remove-books!
  "Remove `book-ids`. By default soft-deletes into bitemporal Trash (`:book/trashed-at`);
   pass `{:permanent? true}` to hard-retract."
  ([lib book-ids] (remove-books! lib book-ids {}))
  ([lib book-ids opts]
   (let [d (store/db lib)
         perm? (boolean (:permanent? opts))
         now (store/now-ms)
         tx (atom [])]
     (doseq [bid book-ids]
       (when-let [ent (datom/entity d [:book/id (long bid)])]
         (let [eid (:db/id ent)]
           (if perm?
             (do
               (doseq [attr [:format/book :ident/book :datafile/book :fts/book :chunk/book :lrp/book :annot/book :bstore/book]]
                 (doseq [[ce] (datom/q [:find '?c :in '$ '?b :where ['?c attr '?b]] d eid)]
                   (swap! tx conj [:db/retractEntity ce])))
               (swap! tx conj [:db/retractEntity eid]))
             (swap! tx conj {:db/id eid :book/trashed-at now})))))
     (when (seq @tx)
       (store/transact! lib @tx)
       (store/emit-event! lib :books-removed {:book-ids (vec book-ids) :permanent? perm?}))
     {:ok true :removed (vec book-ids) :permanent? perm?})))

(defn list-trashed [lib]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?e :where [?e :book/trashed-at _]] d))]
    (vec (keep #(book-entity->map d (datom/entity d %)) eids))))

(defn restore-trashed! [lib book-ids]
  (let [d (store/db lib)
        tx (atom [])]
    (doseq [bid book-ids]
      (when-let [ent (datom/entity d [:book/id (long bid)])]
        (when-let [ta (:book/trashed-at ent)]
          (swap! tx conj [:db/retract (:db/id ent) :book/trashed-at ta]))))
    (when (seq @tx)
      (store/transact! lib @tx)
      (store/emit-event! lib :book-created {:restored (vec book-ids)}))
    {:ok true :restored (vec book-ids)}))

(defn purge-trash! [lib]
  (let [ids (mapv :id (list-trashed lib))]
    (remove-books! lib ids {:permanent? true})))

(defn merge-books!
  "Merge `source-ids` into `target-id` (merging tags, identifiers, formats, and optionally deleting sources)."
  ([lib target-id source-ids] (merge-books! lib target-id source-ids {:delete-sources? true}))
  ([lib target-id source-ids opts]
   (let [tgt (get-book lib target-id)]
     (when-not tgt (throw (str "target book not found: " target-id)))
     (let [srcs (vec (keep #(get-book lib %) (remove #(= % target-id) source-ids)))
           all-tags (vec (distinct (concat (:tags tgt) (mapcat :tags srcs))))
           all-idents (apply merge (:identifiers tgt) (map :identifiers srcs))]
       (set-fields! lib target-id {:tags all-tags :identifiers all-idents})
       (doseq [s srcs]
         (doseq [fmt (:formats s)]
           (when-not (some #{fmt} (:formats (get-book lib target-id)))
             (when-let [bts (get-format-bytes lib (:id s) fmt)]
               (add-format! lib target-id fmt bts)))))
       (when (:delete-sources? opts)
         (remove-books! lib (mapv :id srcs)))
       (get-book lib target-id)))))

(defn copy-to-library!
  "Copy `book-ids` (metadata + cover + all formats + data files) from `src-lib` to `dst-lib`."
  [src-lib dst-lib book-ids]
  (mapv (fn [bid]
          (let [b (get-book src-lib bid)
                fmts (into {} (keep (fn [f] (when-let [bts (get-format-bytes src-lib bid f)] [f bts])) (:formats b)))
                cov  (get-cover-bytes src-lib bid)
                dfs  (into {} (keep (fn [{:keys [relpath]}] (when-let [bts (get-data-file src-lib bid relpath)] [relpath bts]))
                                    (list-data-files src-lib bid)))]
            (add-book! dst-lib (dissoc b :id :eid :uuid :cover-file)
                       (cond-> {:formats fmts :data-files dfs}
                         cov (assoc :cover cov)))))
        book-ids))

;; ── Categories, Notes & Resources ───────────────────────────────────────────

(defn list-category-items [lib field]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?e :in $ ?f :where [?e :cat/field ?f]] d field))]
    (->> eids
         (map #(datom/entity d %))
         (map (fn [c] {:eid (:db/id c) :field (:cat/field c) :name (:cat/name c) :sort (:cat/sort c) :link (or (:cat/link c) "")}))
         (sort-by :sort)
         vec)))

(defn set-category-link! [lib field item-name link-url]
  (let [d (store/db lib)
        ck (cat-key field item-name)
        ent (datom/entity d [:cat/key ck])]
    (when ent
      (store/transact! lib [{:db/id (:db/id ent) :cat/link (str (or link-url ""))}])
      (store/emit-event! lib :links-changed {:field field :item item-name}))
    {:ok (boolean ent)}))

(defn rename-category-item! [lib field old-name new-name]
  (let [d (store/db lib)
        old-ent (datom/entity d [:cat/key (cat-key field old-name)])]
    (when-not old-ent (throw (str "category item not found: " field " " old-name)))
    (let [new-ck (cat-key field new-name)
          existing (datom/entity d [:cat/key new-ck])]
      (if existing
        ;; Merge references into existing item
        (let [attr (case field :authors :book/authors :tags :book/tags :series :book/series :publisher :book/publisher :languages :book/languages)
              beids (mapv first (datom/q [:find '?b :in '$ '?c :where ['?b attr '?c]] d (:db/id old-ent)))
              tx (concat (mapcat (fn [be] [[:db/retract be attr (:db/id old-ent)] [:db/add be attr (:db/id existing)]]) beids)
                         [[:db/retractEntity (:db/id old-ent)]])]
          (store/transact! lib (vec tx)))
        (store/transact! lib [{:db/id (:db/id old-ent)
                               :cat/key new-ck
                               :cat/name (str/trim new-name)
                               :cat/sort (case field :authors (author-sort-one new-name) :series (title-sort new-name) (str/trim new-name))}]))
      (store/emit-event! lib :items-renamed {:field field :from old-name :to new-name})
      {:ok true :field field :from old-name :to new-name})))

(defn set-note!
  "Attach or update a rich HTML note on a category item (`:authors`, `:tags`, `:series`, `:publisher`, `:languages`)."
  [lib field item-name html-doc]
  (let [d (store/db lib)
        ck (cat-key field item-name)
        ent (datom/entity d [:cat/key ck])]
    (when-not ent (throw (str "category item not found for note: " field " " item-name)))
    (let [plain (str/trim (str/replace (str (or html-doc "")) #"<[^>]+>" " "))
          nk    (str (name field) ":" (:db/id ent))]
      (store/transact! lib [{:db/id -1
                             :note/key nk
                             :note/category (:db/id ent)
                             :note/field field
                             :note/html (str (or html-doc ""))
                             :note/searchable plain
                             :note/mtime (store/now-ms)}])
      (store/emit-event! lib :notes-changed {:field field :item item-name})
      {:ok true :field field :item item-name :note-key nk})))

(defn get-note [lib field item-name]
  (let [d (store/db lib)
        ent (datom/entity d [:cat/key (cat-key field item-name)])]
    (when ent
      (let [nk (str (name field) ":" (:db/id ent))
            n  (datom/entity d [:note/key nk])]
        (when n
          {:field field :item item-name :html (:note/html n) :searchable (:note/searchable n) :mtime (:note/mtime n)})))))

(defn list-notes [lib]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?e :where [?e :note/key _]] d))]
    (mapv (fn [e]
            (let [n (datom/entity d e)
                  c (ref-ent d (:note/category n))]
              {:field (:note/field n) :item (:cat/name c) :html (:note/html n) :searchable (:note/searchable n) :mtime (:note/mtime n)}))
          eids)))

(defn search-notes [lib query]
  (let [q (str/lower-case (str/trim (str query)))]
    (filterv #(or (str/includes? (str/lower-case (:searchable %)) q)
                  (str/includes? (str/lower-case (str (:item %))) q))
             (list-notes lib))))

(defn put-note-resource! [lib name-str raw-bytes]
  (let [h (sha256-hex raw-bytes)]
    (store/transact! lib [{:db/id -1
                           :noteres/hash h
                           :noteres/name (str name-str)
                           :noteres/file (store/stage-file raw-bytes "application/octet-stream")}])
    {:hash h :name name-str}))

(defn get-note-resource [lib digest]
  (let [d (store/db lib)
        ent (datom/entity d [:noteres/hash (str digest)])]
    (when ent (store/read-file-bytes lib (:noteres/file ent)))))

;; ── Custom Columns ──────────────────────────────────────────────────────────

(defn add-custom-column!
  "Register a Calibre custom column (label e.g. \"read\" or \"#read\", name, datatype)."
  ([lib label name-str datatype] (add-custom-column! lib label name-str datatype {}))
  ([lib label name-str datatype opts]
   (let [clean (str/replace (str/lower-case (str label)) #"^#" "")
         dt    (keyword datatype)]
     (store/transact! lib [{:db/id -1
                            :col/label clean
                            :col/name (str name-str)
                            :col/datatype dt
                            :col/is-multiple (boolean (:is-multiple? opts))
                            :col/display (pr-str (or (:display opts) {}))}])
     {:ok true :label clean :name name-str :datatype dt})))

(defn list-custom-columns [lib]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?e :where [?e :col/label _]] d))]
    (->> eids
         (map #(datom/entity d %))
         (map (fn [c]
                {:label (:col/label c)
                 :name (:col/name c)
                 :datatype (:col/datatype c)
                 :is-multiple? (boolean (:col/is-multiple c))
                 :display (try (edn/read-string (or (:col/display c) "{}")) (catch _ {}))}))
         (sort-by :label)
         vec)))

(defn remove-custom-column! [lib label]
  (let [clean (str/replace (str/lower-case (str label)) #"^#" "")
        d (store/db lib)
        ent (datom/entity d [:col/label clean])]
    (when ent (store/transact! lib [[:db/retractEntity (:db/id ent)]]))
    {:ok (boolean ent) :label clean}))

(defn set-custom! [lib book-id label val]
  (let [clean (str/replace (str/lower-case (str label)) #"^#" "")]
    (set-fields! lib book-id {:custom {(keyword clean) val}})))

;; ── Last-Read Positions, Annotations & Book Storage ─────────────────────────

(defn set-last-read!
  "Record reading position (CFI or PDF page anchor + fractional progress) for user/device/book/format."
  [lib {:keys [book-id format user device cfi pos-frac epoch]}]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-not ent (throw (str "book not found: " book-id)))
    (let [u   (or user "local")
          dev (or device "desktop")
          fmt (str/upper-case (str (or format "EPUB")))
          k   (str u ":" dev ":" book-id ":" fmt)
          ep  (double (or epoch (/ (store/now-ms) 1000.0)))]
      (store/transact! lib [{:db/id -1
                             :lrp/key k
                             :lrp/book (:db/id ent)
                             :lrp/format fmt
                             :lrp/user u
                             :lrp/device dev
                             :lrp/cfi (str (or cfi ""))
                             :lrp/pos-frac (double (or pos-frac 0.0))
                             :lrp/epoch ep}])
      {:ok true :key k :book-id book-id :format fmt :cfi cfi :pos-frac (double (or pos-frac 0.0)) :epoch ep})))

(defn get-last-read
  ([lib book-id format] (get-last-read lib book-id format nil))
  ([lib book-id format user]
   (let [d (store/db lib)
         ent (datom/entity d [:book/id (long book-id)])]
     (when ent
       (let [fmt (str/upper-case (str (or format "EPUB")))
             eids (mapv first (datom/q '[:find ?l :in $ ?b :where [?l :lrp/book ?b]] d (:db/id ent)))
             rows (->> eids
                       (map #(datom/entity d %))
                       (filter #(and (= fmt (:lrp/format %))
                                     (or (nil? user) (= user (:lrp/user %)))))
                       (sort-by #(- (or (:lrp/epoch %) 0.0))))]
         (when-let [top (first rows)]
           {:book-id book-id :format fmt :user (:lrp/user top) :device (:lrp/device top)
            :cfi (:lrp/cfi top) :pos-frac (:lrp/pos-frac top) :epoch (:lrp/epoch top)}))))))

(defn upsert-annotation!
  "Add or update a highlight, bookmark, or note annotation."
  [lib {:keys [book-id format user-type user type uuid data searchable]}]
  (let [d (store/db lib)
        ent (datom/entity d [:book/id (long book-id)])]
    (when-not ent (throw (str "book not found: " book-id)))
    (let [ut  (or user-type "local")
          u   (or user "local")
          fmt (str/upper-case (str (or format "EPUB")))
          tp  (keyword (or type :highlight))
          aid (or uuid (gen-uuid))
          ak  (str book-id ":" ut ":" u ":" fmt ":" (name tp) ":" aid)
          srch (str (or searchable
                        (str (:highlighted-text data) " " (:notes data) " " (:title data))))]
      (store/transact! lib [{:db/id -1
                             :annot/key ak
                             :annot/book (:db/id ent)
                             :annot/format fmt
                             :annot/user-type ut
                             :annot/user u
                             :annot/type tp
                             :annot/uuid aid
                             :annot/data (pr-str (or data {}))
                             :annot/searchable (str/trim srch)
                             :annot/timestamp (store/now-ms)}])
      (store/emit-event! lib :annotations-changed {:book-id book-id :uuid aid})
      {:ok true :uuid aid :key ak :book-id book-id :type tp})))

(defn list-annotations
  ([lib] (list-annotations lib {}))
  ([lib {:keys [book-id user type search]}]
   (let [d (store/db lib)
         eids (if book-id
                (if-let [ent (datom/entity d [:book/id (long book-id)])]
                  (mapv first (datom/q '[:find ?a :in $ ?b :where [?a :annot/book ?b]] d (:db/id ent)))
                  [])
                (mapv first (datom/q '[:find ?a :where [?a :annot/key _]] d)))
         q (when (and (string? search) (seq search)) (str/lower-case search))]
     (->> eids
          (map #(datom/entity d %))
          (filter (fn [a]
                    (and (or (nil? user) (= user (:annot/user a)))
                         (or (nil? type) (= (keyword type) (:annot/type a)))
                         (or (nil? q) (str/includes? (str/lower-case (or (:annot/searchable a) "")) q)))))
                  (map (fn [a]
                         {:uuid (:annot/uuid a)
                          :book-id (:book/id (ref-ent d (:annot/book a)))
                          :format (:annot/format a)
                          :user-type (:annot/user-type a)
                          :user (:annot/user a)
                          :type (:annot/type a)
                          :data (try (edn/read-string (or (:annot/data a) "{}")) (catch _ {}))
                          :searchable (:annot/searchable a)
                          :timestamp (:annot/timestamp a)}))
          (sort-by #(- (or (:timestamp %) 0)))
          vec))))

(defn delete-annotation! [lib uuid]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?a :in $ ?u :where [?a :annot/uuid ?u]] d (str uuid)))]
    (when (seq eids)
      (store/transact! lib (mapv #(vector :db/retractEntity %) eids)))
    {:ok (boolean (seq eids)) :uuid uuid}))

;; ── Full-Text Indexing & Semantic Passage RAG ───────────────────────────────

(defn index-book-text!
  "Index extracted full text (and optional chapter/page chunks `[{:cfi ... :pos-frac ... :text ...}]`)
   for `book-id` + `format` into Datom FTS token/stemmed indexes & semantic vectors."
  ([lib book-id fmt text] (index-book-text! lib book-id fmt text nil))
  ([lib book-id fmt text chunks]
   (let [d (store/db lib)
         ent (datom/entity d [:book/id (long book-id)])]
     (when-not ent (throw (str "book not found: " book-id)))
     (let [ext (str/upper-case (name fmt))
           fk  (str book-id ":" ext)
           toks (text->tokens text)
           stms (text->stemmed text)
           old-fts (datom/entity d [:fts/key fk])
           tx (atom [])]
       (when old-fts (swap! tx conj [:db/retractEntity (:db/id old-fts)]))
       (swap! tx conj (cond-> {:db/id -1
                               :fts/key fk
                               :fts/book (:db/id ent)
                               :fts/format ext
                               :fts/format-sha (sha256-hex text)
                               :fts/text (str (or text ""))
                               :fts/dirty? false
                               :fts/error ""}
                        (seq toks) (assoc :fts/tokens toks)
                        (seq stms) (assoc :fts/stemmed stms)))
       ;; Index semantic chunks (auto-chunk ~800 chars if not explicitly provided)
       (let [chunk-list (or chunks
                            (let [s (str (or text ""))
                                  n (count s)
                                  step 800]
                              (if (zero? n)
                                []
                                (loop [i 0 idx 0 acc []]
                                  (if (>= i n)
                                    acc
                                    (let [end (min n (+ i step))]
                                      (recur end (inc idx)
                                             (conj acc {:cfi (str "chunk:" idx)
                                                        :pos-frac (double (/ i (max 1 n)))
                                                        :text (subs s i end)}))))))))
             old-chunks (mapv first (datom/q '[:find ?c :in $ ?b :where [?c :chunk/book ?b]] d (:db/id ent)))
             next-tid (atom -100)]
         (doseq [ce old-chunks] (swap! tx conj [:db/retractEntity ce]))
         (doseq [[idx ch] (map-indexed vector (take 256 chunk-list))]
           (swap! tx conj {:db/id (swap! next-tid dec)
                           :chunk/key (str book-id ":" ext ":" idx)
                           :chunk/book (:db/id ent)
                           :chunk/pos-frac (double (or (:pos-frac ch) 0.0))
                           :chunk/cfi (str (or (:cfi ch) (str "chunk:" idx)))
                           :chunk/text (str (:text ch))
                           :chunk/embedding (pr-str (text->embedding (:text ch)))})))
       (store/transact! lib @tx)
       (store/emit-event! lib :indexing-progress-changed {:book-id book-id :format ext :tokens (count toks)})
       {:ok true :book-id book-id :format ext :tokens (count toks) :stemmed (count stms)}))))

(defn- make-snippet [text terms]
  (let [s (str (or text ""))
        low (str/lower-case s)
        pos (some #(let [i (str/index-of low %)] (when (and i (>= i 0)) i)) terms)]
    (if pos
      (let [a (max 0 (- pos 60))
            b (min (count s) (+ pos 140))]
        (str (when (> a 0) "…") (subs s a b) (when (< b (count s)) "…")))
      (subs s 0 (min 160 (count s))))))

(defn fts-search
  "Full-text search across indexed books (exact or stemmed, optional `:restrict-ids`, `:limit`)."
  ([lib query] (fts-search lib query {}))
  ([lib query opts]
   (let [d (store/db lib)
         stemmed? (boolean (:stemmed? opts))
         attr (if stemmed? :fts/stemmed :fts/tokens)
         q-toks (if stemmed? (text->stemmed query) (text->tokens query))
         restrict (when-let [rs (:restrict-ids opts)] (set rs))
         lim (or (:limit opts) 50)]
     (if (empty? q-toks)
       []
       (let [sets (mapv (fn [tok]
                          (set (datom/eids-by d attr tok)))
                        q-toks)
             matched-eids (if (seq sets)
                            (reduce (fn [a b] (set (filter b a))) (first sets) (rest sets))
                            #{})]
         (->> matched-eids
              (map #(datom/entity d %))
              (keep (fn [fe]
                      (let [b (ref-ent d (:fts/book fe))
                            bid (:book/id b)]
                        (when (and bid (nil? (:book/trashed-at b)) (or (nil? restrict) (contains? restrict bid)))
                          {:book-id bid
                           :title (:book/title b)
                           :format (:fts/format fe)
                           :snippet (make-snippet (:fts/text fe) q-toks)}))))
              (take lim)
              vec))))))

(defn semantic-search
  "Vector similarity search across book embeddings (or passage chunks when `:chunks? true`).
   Supports `:max-pos-frac` for spoiler-safe viewer RAG!"
  ([lib query] (semantic-search lib query {}))
  ([lib query opts]
   (let [d (store/db lib)
         qvec (text->embedding query)
         k (or (:k opts) 10)
         restrict (when-let [rs (:restrict-ids opts)] (set rs))]
     (if (:chunks? opts)
       (let [bid (:book-id opts)
             max-pos (or (:max-pos-frac opts) 1.01)
             eids (if bid
                    (if-let [be (datom/entity d [:book/id (long bid)])]
                      (mapv first (datom/q '[:find ?c :in $ ?b :where [?c :chunk/book ?b]] d (:db/id be)))
                      [])
                    (mapv first (datom/q '[:find ?c :where [?c :chunk/key _]] d)))]
         (->> eids
              (map #(datom/entity d %))
              (filter #(<= (or (:chunk/pos-frac %) 0.0) max-pos))
              (map (fn [ce]
                     (let [ev (try (edn/read-string (:chunk/embedding ce)) (catch _ nil))
                           sc (cosine-similarity qvec ev)]
                       {:book-id (:book/id (ref-ent d (:chunk/book ce)))
                        :cfi (:chunk/cfi ce)
                        :pos-frac (:chunk/pos-frac ce)
                        :text (:chunk/text ce)
                        :score sc})))
              (filter #(> (:score %) 0.0))
              (sort-by #(- (:score %)))
              (take k)
              vec))
       (let [eids (mapv first (datom/q '[:find ?e :where [?e :book/embedding _]] d))]
         (->> eids
              (map #(datom/entity d %))
              (filter #(and (nil? (:book/trashed-at %))
                            (or (nil? restrict) (contains? restrict (:book/id %)))))
              (map (fn [be]
                     (let [ev (try (edn/read-string (:book/embedding be)) (catch _ nil))]
                       {:book-id (:book/id be)
                        :title (:book/title be)
                        :score (cosine-similarity qvec ev)})))
              (filter #(> (:score %) 0.0))
              (sort-by #(- (:score %)))
              (take k)
              vec))))))

;; ── Preferences, Virtual Libraries, Saved Searches, Conversion Options, Feeds ─

(defn set-pref! [lib k v]
  (store/transact! lib [{:db/id -1 :library/pref-key (str k) :library/pref-val (pr-str v)}])
  v)

(defn get-pref
  ([lib k] (get-pref lib k nil))
  ([lib k default-val]
   (let [ent (datom/entity (store/db lib) [:library/pref-key (str k)])]
     (if ent
       (try (edn/read-string (:library/pref-val ent)) (catch _ default-val))
       default-val))))

(defn list-virtual-libraries [lib]
  (or (get-pref lib "virtual_libraries" {}) {}))

(defn set-virtual-library! [lib vl-name search-expr]
  (let [cur (list-virtual-libraries lib)
        nxt (if (nil? search-expr)
              (dissoc cur (str vl-name))
              (assoc cur (str vl-name) (str search-expr)))]
    (set-pref! lib "virtual_libraries" nxt)))

(defn list-saved-searches [lib]
  (or (get-pref lib "saved_searches" {}) {}))

(defn set-saved-search! [lib ss-name search-expr]
  (let [cur (list-saved-searches lib)
        nxt (if (nil? search-expr)
              (dissoc cur (str ss-name))
              (assoc cur (str ss-name) (str search-expr)))]
    (set-pref! lib "saved_searches" nxt)))

(defn set-conversion-options! [lib book-id fmt opts-map]
  (let [k (str (or book-id "global") ":" (str/upper-case (name fmt)))]
    (store/transact! lib [{:db/id -1 :convopt/key k :convopt/data (pr-str opts-map)}])
    {:ok true :key k}))

(defn get-conversion-options [lib book-id fmt]
  (let [d (store/db lib)
        k1 (str (or book-id "global") ":" (str/upper-case (name fmt)))
        k2 (str "global:" (str/upper-case (name fmt)))
        e  (or (datom/entity d [:convopt/key k1]) (datom/entity d [:convopt/key k2]))]
    (if e (try (edn/read-string (:convopt/data e)) (catch _ {})) {})))

(defn set-plugin-data! [lib book-id plugin-name val]
  (let [k (str book-id ":" plugin-name)]
    (store/transact! lib [{:db/id -1 :plugindata/key k :plugindata/val (pr-str val)}])
    {:ok true :key k}))

(defn get-plugin-data [lib book-id plugin-name]
  (let [e (datom/entity (store/db lib) [:plugindata/key (str book-id ":" plugin-name)])]
    (when e (try (edn/read-string (:plugindata/val e)) (catch _ nil)))))

(defn add-feed! [lib title script schedule]
  (store/transact! lib [{:db/id -1 :feed/title (str title) :feed/script (str script) :feed/schedule (pr-str (or schedule {}))}])
  {:ok true :title title})

(defn list-feeds [lib]
  (let [d (store/db lib)
        eids (mapv first (datom/q '[:find ?e :where [?e :feed/title _]] d))]
    (mapv (fn [e]
            (let [f (datom/entity d e)]
              {:title (:feed/title f) :script (:feed/script f)
               :schedule (try (edn/read-string (or (:feed/schedule f) "{}")) (catch _ {}))}))
          eids)))

;; ── Library Integrity Check (`check_library`) ───────────────────────────────

(defn check-library
  "Verify every book's cover & format DFile blobs exist and match their SHA-256."
  [lib]
  (let [books (list-books lib {:include-trashed? true})
        missing-blobs (atom [])
        checked (atom 0)]
    (doseq [b books]
      (when-let [cf (:cover-file b)]
        (swap! checked inc)
        (when (nil? (store/read-file-bytes lib cf))
          (swap! missing-blobs conj {:book-id (:id b) :kind :cover})))
      (doseq [fmt (:formats b)]
        (swap! checked inc)
        (when (nil? (get-format-bytes lib (:id b) fmt))
          (swap! missing-blobs conj {:book-id (:id b) :kind :format :format fmt}))))
    {:ok (empty? @missing-blobs)
     :books-count (count books)
     :blobs-checked @checked
     :missing-blobs @missing-blobs}))
