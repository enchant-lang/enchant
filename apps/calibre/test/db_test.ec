(ns calibre.db-test
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.db.views :as views]
            [calibre.db.search :as search]
            [calibre.db.template :as tmpl]
            [calibre.db.interop :as interop]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(let [tmp (str "/tmp/ec-calibre-db-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      lib-dir (str tmp "/lib")
      legacy-dir (str tmp "/legacy")
      save-dir (str tmp "/saved")
      l (store/open-library! lib-dir {:name "Test Library"})]
  (try
    ;; 1. Add books with DFile formats, covers, custom columns, identifiers
    (let [b1 (lib/add-book! l
                            {:title "The Left Hand of Darkness"
                             :authors ["Ursula K. Le Guin"]
                             :tags ["SciFi" "SciFi.Classic" "Hugo"]
                             :series "Hainish Cycle"
                             :series-index 4.0
                             :publisher "Ace Books"
                             :rating 10
                             :pages 304
                             :pubdate "1969-03-01"
                             :identifiers {"isbn" "9780441478125"}
                             :comments "<p>A masterwork on Winter (Gethen) and Ekumen diplomacy.</p>"}
                            {:formats {"EPUB" "FAKE_EPUB_BYTES_LHOD" "PDF" "%PDF-1.4\nFAKE_PDF"}
                             :cover "JPEG_COVER_BYTES"
                             :data-files {"notes/map.txt" "Gethen Karhide Orgoreyn"}})
          b2 (lib/add-book! l
                            {:title "Dune"
                             :authors ["Frank Herbert"]
                             :tags ["SciFi" "SciFi.Epic" "Desert"]
                             :series "Dune Chronicles"
                             :series-index 1.0
                             :publisher "Chilton Books"
                             :rating 8
                             :pages 688
                             :pubdate "1965-08-01"
                             :identifiers {"isbn" "9780441172719"}
                             :comments "<p>Arrakis spice melange sandworms Bene Gesserit.</p>"}
                            {:formats {"EPUB" "FAKE_EPUB_BYTES_DUNE"}})
          b3 (lib/add-book! l
                            {:title "The Dispossessed"
                             :authors ["Ursula K. Le Guin"]
                             :tags ["SciFi" "SciFi.Classic" "Philosophy"]
                             :series "Hainish Cycle"
                             :series-index 5.0
                             :publisher "Harper & Row"
                             :rating 10
                             :pages 387
                             :pubdate "1974-05-01"
                             :comments "<p>Anarres and Urras: an ambiguous utopia of temporal physics.</p>"}
                            {:formats {"PDF" "%PDF-1.4\nDISPOSSESSED"}})]
      (assert-eq! "title-sort strips leading article" (:sort b1) "Left Hand of Darkness, The")
      (assert-eq! "author-sort flips name" (:author-sort b1) "Guin, Ursula K. Le")
      (assert-eq! "format DFile bytes round-trip" (lib/get-format-bytes l (:id b1) "EPUB") "FAKE_EPUB_BYTES_LHOD")
      (assert-eq! "cover DFile bytes round-trip" (lib/get-cover-bytes l (:id b1)) "JPEG_COVER_BYTES")
      (assert-eq! "data-file DFile round-trip" (lib/get-data-file l (:id b1) "notes/map.txt") "Gethen Karhide Orgoreyn")

      ;; 2. Custom columns, notes, annotations, reading positions
      (lib/add-custom-column! l "#read" "Read" :bool)
      (lib/set-custom! l (:id b1) "#read" true)
      (lib/set-custom! l (:id b2) "#read" false)
      (assert-eq! "custom column read" (get-in (lib/get-book l (:id b1)) [:custom :read]) true)

      (lib/set-note! l :authors "Ursula K. Le Guin" "<p>Winner of Hugo, Nebula, and National Book Award.</p>")
      (assert (str/includes? (:searchable (lib/get-note l :authors "Ursula K. Le Guin")) "Nebula") "category note stored")
      (assert-eq! "search-notes finds Nebula" (count (lib/search-notes l "nebula")) 1)

      (lib/set-last-read! l {:book-id (:id b1) :format "EPUB" :user "alice" :device "desktop" :cfi "epubcfi(/6/4!/4/2/1:0)" :pos-frac 0.35})
      (assert-eq! "last-read pos-frac" (:pos-frac (lib/get-last-read l (:id b1) "EPUB" "alice")) 0.35)

      (lib/upsert-annotation! l {:book-id (:id b1) :format "EPUB" :user "alice" :type :highlight
                                 :data {:highlighted-text "Light is the left hand of darkness" :notes "Key epigraph"}})
      (assert-eq! "annotation search" (count (lib/list-annotations l {:search "epigraph"})) 1)

      ;; 3. Full-text search + Spoiler-safe semantic passage RAG
      (lib/index-book-text! l (:id b1) "EPUB"
                            "Genly Ai arrived in Karhide on the frozen planet Gethen during winter."
                            [{:cfi "ch1" :pos-frac 0.1 :text "Genly Ai arrived in Karhide as envoy of the Ekumen."}
                             {:cfi "ch9" :pos-frac 0.9 :text "Estraven sacrificed himself crossing the Gobrin Ice."}])
      (assert-eq! "FTS exact match" (count (lib/fts-search l "karhide")) 1)
      (assert-eq! "FTS stemmed match" (count (lib/fts-search l "arriving" {:stemmed? true})) 1)
      (let [early-rag (lib/semantic-search l "Gobrin Ice Estraven" {:chunks? true :book-id (:id b1) :max-pos-frac 0.5})
            full-rag  (lib/semantic-search l "Gobrin Ice Estraven" {:chunks? true :book-id (:id b1) :max-pos-frac 1.0})]
        (assert (not-any? #(= "ch9" (:cfi %)) early-rag) "spoiler-safe RAG hides ch9 past reading position")
        (assert (some #(= "ch9" (:cfi %)) full-rag) "full RAG finds ch9 once reached"))

      ;; 4. DBSP Tag Browser & Hierarchical Tags & Virtual Libraries
      (let [tb (views/build-tag-browser l)
            leguin (first (filter #(= "Ursula K. Le Guin" (:name %)) (:authors tb)))
            htags (views/build-hierarchical-tags (:tags tb))
            scifi-node (first (filter #(= "SciFi" (:name %)) htags))]
        (assert-eq! "DBSP author count" (:count leguin) 2)
        (assert-eq! "DBSP author avg rating" (:avg-rating leguin) 10.0)
        (assert-eq! "DBSP author has-note?" (:has-note? leguin) true)
        (assert-eq! "hierarchical SciFi children" (count (:children scifi-node)) 2))

      ;; 5. Calibre Search Grammar + Virtual Libraries + Saved Searches + Semantic query
      (lib/set-virtual-library! l "Le Guin Works" "author:\"Le Guin\"")
      (lib/set-saved-search! l "FiveStar" "rating:>=5")
      (assert-eq! "boolean AND + exact tag" (count (search/search-books l "tags:=SciFi.Classic and formats:PDF")) 2)
      (assert-eq! "NOT exclusion" (count (search/search-books l "tags:SciFi and not author:Herbert")) 2)
      (assert-eq! "custom column bool search" (count (search/search-books l "#read:true")) 1)
      (assert-eq! "saved search macro" (count (search/search-books l "search:FiveStar")) 2)
      (assert-eq! "virtual library restriction" (count (search/search-books l "pages:>350" {:virtual-library "Le Guin Works"})) 1)
      (assert-eq! "semantic ~?= query" (:id (first (search/search-books l "~?=\"Arrakis spice sandworms\""))) (:id b2))
      (assert-eq! "Quickview series" (count (views/quickview-books (lib/list-books l) b1 :series)) 2)

      ;; 6. Calibre Template Language (Single-Function, TPM, GPM, Enchant mode) + Plugboards
      (assert-eq! "template single-fn"
                  (tmpl/eval-template "{series} [{series_index}] - {title}" b1)
                  "Hainish Cycle [4.0] - The Left Hand of Darkness")
      (assert-eq! "template TPM ifempty"
                  (tmpl/eval-template "{series:'ifempty($, \"Standalone\")'}" (assoc b2 :series nil))
                  "Standalone")
      (assert-eq! "template GPM uppercase"
                  (tmpl/eval-template "program: uppercase(field(\"title\"))" b2)
                  "DUNE")
      (assert-eq! "template native enchant mode"
                  (tmpl/eval-template "enchant: (str (:title book) \" (\" (:pages book) \"p)\")" b2)
                  "Dune (688p)")
      (assert-eq! "plugboard transforms title"
                  (:title (tmpl/apply-plugboard b1 {:title "{series} #{series_index}: {title}"}))
                  "Hainish Cycle #4.0: The Left Hand of Darkness")

      ;; 7. Multiverse Speculative Branching (stage, diff, commit)
      (store/fork-branch! l "bulk-tag" "Add Award Winner tag")
      (store/branch-stage! l "bulk-tag"
                           {:op :add-tag :book-id (:id b2)
                            :before {:rating 8} :after {:rating 10}
                            :tx-data [{:db/id (:eid b2) :book/rating 10}]})
      (assert-eq! "before commit live DB untouched" (:rating (lib/get-book l (:id b2))) 8)
      (assert-eq! "branch diff shows 1 change" (:ops-count (store/diff-branch l "bulk-tag")) 1)
      (store/commit-branch! l "bulk-tag")
      (assert-eq! "after commit live DB updated" (:rating (lib/get-book l (:id b2))) 10)

      ;; 8. Soft-Delete Trash & Restore + Integrity Check
      (lib/remove-books! l [(:id b3)])
      (assert-eq! "active count drops to 2" (count (lib/all-book-ids l)) 2)
      (assert-eq! "trash holds 1 book" (count (lib/list-trashed l)) 1)
      (lib/restore-trashed! l [(:id b3)])
      (assert-eq! "restored back to 3" (count (lib/all-book-ids l)) 3)
      (assert-eq! "check-library passes" (:ok (lib/check-library l)) true)

      ;; 9. OPF round-trip, Save-to-Disk, and Legacy Calibre SQLite Export -> Import round-trip!
      (let [opf (interop/book->opf b1)
            parsed (interop/parse-opf opf)]
        (assert-eq! "OPF title round-trip" (:title parsed) "The Left Hand of Darkness")
        (assert-eq! "OPF series round-trip" (:series parsed) "Hainish Cycle")
        (assert-eq! "OPF isbn round-trip" (get (:identifiers parsed) "isbn") "9780441478125"))

      (let [sv (interop/save-to-disk! l [(:id b1)] save-dir)]
        (assert-eq! "save-to-disk exported 2 formats" (:exported sv) 2))

      (let [ex (interop/export-calibre-library! l legacy-dir)
            l2 (store/open-library! :memory {:name "Imported Copy"})
            im (interop/import-calibre-library! l2 legacy-dir)]
        (assert-eq! "legacy SQLite export ok" (:ok ex) true)
        (assert-eq! "legacy SQLite import ok" (:ok im) true)
        (assert-eq! "imported 3 books" (:imported im) 3)
        (let [b1-copy (first (filter #(= "The Left Hand of Darkness" (:title %)) (lib/list-books l2)))]
          (assert-eq! "imported EPUB bytes match" (lib/get-format-bytes l2 (:id b1-copy) "EPUB") "FAKE_EPUB_BYTES_LHOD")
          (assert-eq! "imported cover matches" (lib/get-cover-bytes l2 (:id b1-copy)) "JPEG_COVER_BYTES"))))
    (println "ALL calibre.db tests passed!")
    :ok
    (finally
      (store/close-library! l)
      (ec.io.files/rm-rf tmp))))
