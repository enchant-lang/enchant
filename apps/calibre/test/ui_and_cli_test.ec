(ns calibre.ui-and-cli-test
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.formats.plumber :as plumber]
            [calibre.formats.epub :as epub]
            [calibre.ui.state :as ui-state]
            [calibre.ui.views :as ui-views]
            [calibre.cli.db :as cli-db]
            [calibre.cli.tools :as cli-tools]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(let [tmp (str "/tmp/ec-calibre-ui-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      _ (ec.io.files/mkdir-p tmp)
      l (store/open-library! :memory {:name "UI & CLI Parity"})
      ep1 (plumber/convert-bytes :md :epub "# Solaris\n\n## Chapter 1\n\nKelvin arrives at the station orbiting Solaris.\n\n## Chapter 2\n\nThe sentient ocean forms visitors from memory.\n")
      b1 (lib/add-book! l {:title "Solaris" :authors ["Stanislaw Lem"] :tags ["SciFi" "Classic"] :series "Lem Works" :series-index 1.0 :rating 10 :pages 204}
                        {:formats {"EPUB" (:bytes ep1)}})
      b2 (lib/add-book! l {:title "Roadside Picnic" :authors ["Arkady Strugatsky" "Boris Strugatsky"] :tags ["SciFi" "Zone"] :rating 10 :pages 224}
                        {:formats {"EPUB" (:bytes ep1)}})
      _ (lib/index-book-text! l (:id b1) "EPUB" "Kelvin arrives at the station orbiting Solaris. The sentient ocean forms visitors from memory.")]
  (try
    ;; 1. 55 InterfaceActions + 29 calibredb commands + 20 entry points registered
    (assert-eq! "55 InterfaceActions registered" (count ui-state/action-catalog) 55)
    (assert-eq! "29 calibredb subcommands registered" (count cli-db/commands) 29)
    (assert-eq! "20 Calibre entry points registered" (count cli-tools/entry-points) 20)

    ;; 2. Full Desktop/Web/TUI State Machine + Views + 7 Layout Toggles + calibre:// URLs
    (let [s0 (ui-state/init-state l)
          _  (assert-eq! "initial books count" (count (:books s0)) 2)
          ;; Toggle Bookshelf, Cover Grid, Quickview
          s1 (ui-state/handle-event s0 [:toggle-panel :bs])
          _  (assert-eq! "bookshelf view active" (:view-mode s1) :bookshelf)
          v-bs (ui-views/screen s1 :gui)
          _  (assert (vector? v-bs) "bookshelf view renders valid Hiccup")
          s2 (ui-state/handle-event s1 [:toggle-panel :gv])
          _  (assert-eq! "cover grid active" (:view-mode s2) :grid)
          s3 (ui-state/handle-event s2 [:toggle-panel :qv])
          _  (assert-eq! "quickview active" (get-in s3 [:panels :qv]) true)
          ;; Tag browser tri-state filter (+ include, - exclude)
          s4 (ui-state/handle-event s3 [:toggle-tb-filter :tags "Zone"])
          _  (assert-eq! "tag filter include narrows to 1 book" (count (:books s4)) 1)
          s5 (ui-state/handle-event s4 [:toggle-tb-filter :tags "Zone"])
          _  (assert-eq! "tag filter exclude flips to Solaris" (:title (first (:books s5))) "Solaris")
          ;; calibre:// deep link URL routing
          s6 (ui-state/handle-event s5 [:calibre-url (str "calibre://view-book/_/" (:id b1) "/EPUB")])
          _  (assert-eq! "calibre://view-book opens viewer" (:screen s6) :viewer)
          ;; Viewer: 6 docks, chapter nav, search, highlight, bookmark, TTS, spoiler-safe AI
          v1 (-> s6
                 (ui-state/handle-event [:viewer/toggle-dock :toc])
                 (ui-state/handle-event [:viewer/toggle-dock :highlights])
                 (ui-state/handle-event [:viewer/search "sentient ocean"])
                 (ui-state/handle-event [:viewer/add-highlight "sentient ocean" "Core motif"])
                 (ui-state/handle-event [:viewer/add-bookmark "Station arrival"])
                 (ui-state/handle-event [:viewer/toggle-tts])
                 (ui-state/handle-event [:viewer/next-chapter])
                 (ui-state/handle-event [:viewer/ask-ai "What orbits Solaris?"]))
          _  (assert-eq! "viewer search finds chapter 2" (count (get-in v1 [:viewer :search-hits])) 1)
          _  (assert-eq! "viewer saved highlight + bookmark to Datom" (count (lib/list-annotations l {:book-id (:id b1)})) 2)
          _  (assert-eq! "viewer TTS toggled on" (get-in v1 [:viewer :tts-playing?]) true)
          _  (assert-eq! "viewer AI reply ok" (get-in v1 [:viewer :ai-reply :ok]) true)
          _  (assert (vector? (ui-views/screen v1 :gui)) "viewer screen renders valid Hiccup")
          ;; Book Editor: 10 docks, live edit, Check Book, Multiverse checkpoint & restore, Save to Datom!
          e0 (-> v1
                 (ui-state/handle-event [:viewer/close])
                 (ui-state/handle-event [:action/edit-book (:id b1)]))
          _  (assert-eq! "editor opened" (:screen e0) :editor)
          e1 (-> e0
                 (ui-state/handle-event [:editor/update-buffer "<?xml version=\"1.0\" encoding=\"utf-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\" lang=\"en\"><head><title>Ch1</title></head><body><h1>Chapter 1 Revised</h1><p>Edited inside Enchant Calibre!</p></body></html>"])
                 (ui-state/handle-event [:editor/checkpoint "Revised Ch1"])
                 (ui-state/handle-event [:editor/check-book])
                 (ui-state/handle-event [:editor/save]))
          _  (assert-eq! "editor check-book passes" (get-in e1 [:editor :check-report :ok]) true)
          _  (assert-eq! "editor saved clean" (get-in e1 [:editor :dirty?]) false)
          saved-ep (epub/read-epub-bytes (lib/get-format-bytes l (:id b1) "EPUB"))
          _  (assert (str/includes? (:html (first (:spine saved-ep))) "Edited inside Enchant Calibre!") "editor saved EPUB back to Datom blob store")
          e2 (ui-state/handle-event e1 [:editor/restore-checkpoint "cp-0"])
          _  (assert (str/includes? (get-in e2 [:editor :buffer]) "Kelvin arrives") "Multiverse checkpoint restored original text")
          _  (assert (vector? (ui-views/screen e2 :gui)) "editor screen renders valid Hiccup")
          ;; Convert & Polish actions through UI Jobs
          s7 (-> e2
                 (ui-state/handle-event [:editor/close])
                 (ui-state/handle-event [:action/convert (:id b1) "PDF"])
                 (ui-state/handle-event [:action/polish (:id b1)]))]
      (assert (some #{"PDF"} (:formats (lib/get-book l (:id b1)))) "UI convert action created PDF format")
      (assert (>= (count @(get-in s7 [:jobs :order])) 2) "UI actions recorded in Jobs manager"))

    ;; 3. CLI Parity: calibredb subcommands + ebook-convert + ebook-meta + ebook-polish + calibre-customize
    (let [r-list (cli-db/run-subcommand! l "list" [])
          r-srch (cli-db/run-subcommand! l "search" ["author:Lem"])
          r-fts  (cli-db/run-subcommand! l "fts_search" ["ocean"])
          r-chk  (cli-db/run-subcommand! l "check_library" [])
          md-f   (str tmp "/sample.md")
          ep-f   (str tmp "/sample.epub")
          pdf-f  (str tmp "/sample.pdf")
          _      (ec.io.files/write md-f "# CLI Book\n\n## Intro\n\nConverted from CLI.\n")
          r-conv (cli-tools/run-tool! "ebook-convert" [md-f ep-f] {})
          r-meta (cli-tools/run-tool! "ebook-meta" [ep-f] {})
          r-pol  (cli-tools/run-tool! "ebook-polish" [ep-f] {:insert-jacket? true})
          r-pdf  (cli-tools/run-tool! "ebook-convert" [ep-f pdf-f] {})
          r-cust (cli-tools/run-tool! "calibre-customize" [] {})]
      (assert-eq! "calibredb list" (:count r-list) 2)
      (assert-eq! "calibredb search" (:count r-srch) 1)
      (assert-eq! "calibredb fts_search" (count (:hits r-fts)) 1)
      (assert-eq! "calibredb check_library" (:ok r-chk) true)
      (assert-eq! "ebook-convert md->epub" (:ok r-conv) true)
      (assert-eq! "ebook-meta reads title" (get-in r-meta [:metadata :title]) "CLI Book")
      (assert-eq! "ebook-polish ok" (:ok r-pol) true)
      (assert-eq! "ebook-convert epub->pdf" (:ok r-pdf) true)
      (assert (>= (count (:plugins r-cust)) 10) "calibre-customize lists built-in plugins"))
    (println "ALL calibre.ui & calibre.cli parity tests passed!")
    :ok
    (finally
      (ec.io.files/rm-rf tmp))))
