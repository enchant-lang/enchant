(ns calibre.db.schema
  "Canonical Datom schema for Enchant Calibre (1:1 parity with Calibre 9.21
   metadata.db + full-text-search.db + notes.db + content-addressed DFile blobs).")

(def base-schema
  [;; ── Library identity & preferences ──────────────────────────────────────
   {:db/ident :library/uuid          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :library/name          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :library/next-book-id  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :library/pref-key      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :library/pref-val      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}

   ;; ── Books (`books`, `comments`, `books_pages_link`) ─────────────────────
   {:db/ident :book/id               :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :book/uuid             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :book/title            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/sort             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/author-sort      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/timestamp        :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/pubdate          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/last-modified    :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/series           :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one}
   {:db/ident :book/series-index     :db/valueType :db.type/term  :db/cardinality :db.cardinality/one}
   {:db/ident :book/authors          :db/valueType :db.type/ref     :db/cardinality :db.cardinality/many}
   {:db/ident :book/author-order     :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :book/tags             :db/valueType :db.type/ref     :db/cardinality :db.cardinality/many}
   {:db/ident :book/publisher        :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one}
   {:db/ident :book/rating           :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/languages        :db/valueType :db.type/ref     :db/cardinality :db.cardinality/many}
   {:db/ident :book/comments-html    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :book/cover            :db/valueType :db.type/file    :db/cardinality :db.cardinality/one}
   {:db/ident :book/cover-dominant   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :book/pages            :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/pages-algorithm  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :book/pages-needs-scan :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/marked           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/trashed-at       :db/valueType :db.type/long    :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :book/custom-values    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :book/embedding        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}

   ;; ── Normalized Categories (`authors`, `tags`, `series`, `publishers`, `languages`) ─
   {:db/ident :cat/key               :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :cat/field             :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cat/name              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cat/sort              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cat/link              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}

   ;; ── Identifiers (`isbn`, `doi`, `amazon`, `goodreads`, `uri`, etc.) ─────
   {:db/ident :ident/key             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :ident/book            :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :ident/type            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :ident/val             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}

   ;; ── Book Formats & Extra Data Files (content-addressed `:db.type/file`) ─
   {:db/ident :format/key            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :format/book           :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :format/ext            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :format/file           :db/valueType :db.type/file    :db/cardinality :db.cardinality/one}
   {:db/ident :format/name           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :format/uncompressed   :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :datafile/key          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :datafile/book         :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :datafile/relpath      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :datafile/file         :db/valueType :db.type/file    :db/cardinality :db.cardinality/one}

   ;; ── Full-Text Extraction & Semantic Chunks (`fts_db`) ───────────────────
   {:db/ident :fts/key               :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :fts/book              :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :fts/format            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :fts/format-sha        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :fts/text              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :fts/tokens            :db/valueType :db.type/string  :db/cardinality :db.cardinality/many :db/index true}
   {:db/ident :fts/stemmed           :db/valueType :db.type/string  :db/cardinality :db.cardinality/many :db/index true}
   {:db/ident :fts/dirty?            :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :fts/error             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :chunk/key             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :chunk/book            :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :chunk/pos-frac        :db/valueType :db.type/term  :db/cardinality :db.cardinality/one}
   {:db/ident :chunk/cfi             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :chunk/text            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :chunk/embedding       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}

   ;; ── Category Notes & Embedded Resources (`notes_db`) ────────────────────
   {:db/ident :note/key              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :note/category         :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :note/field            :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :note/html             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :note/searchable       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :note/mtime            :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :noteres/hash          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :noteres/name          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :noteres/file          :db/valueType :db.type/file    :db/cardinality :db.cardinality/one}

   ;; ── Reading Positions, Annotations & Book Storage ───────────────────────
   {:db/ident :lrp/key               :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :lrp/book              :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lrp/format            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :lrp/user              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :lrp/device            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :lrp/cfi               :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :lrp/pos-frac          :db/valueType :db.type/term  :db/cardinality :db.cardinality/one}
   {:db/ident :lrp/epoch             :db/valueType :db.type/term  :db/cardinality :db.cardinality/one}

   {:db/ident :annot/key             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :annot/book            :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :annot/format          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :annot/user-type       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :annot/user            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :annot/type            :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :annot/uuid            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :annot/data            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :annot/searchable      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :annot/timestamp       :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}

   {:db/ident :bstore/key            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :bstore/book           :db/valueType :db.type/ref     :db/cardinality :db.cardinality/one}
   {:db/ident :bstore/data           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}

   ;; ── Custom Columns, Conversion Options, Plugin Data & News Feeds ────────
   {:db/ident :col/label             :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :col/name              :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :col/datatype          :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :col/is-multiple       :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :col/display           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :convopt/key           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :convopt/data          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :plugindata/key        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :plugindata/val        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :feed/title            :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :feed/script           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :feed/schedule         :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}])
