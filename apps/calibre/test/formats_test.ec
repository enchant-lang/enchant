(ns calibre.formats-test
  (:require [clojure.string :as str]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.epub :as epub]
            [calibre.formats.pdf :as pdf]
            [calibre.formats.codecs :as codecs]
            [calibre.formats.plumber :as plumber]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(let [tmp (str "/tmp/ec-calibre-fmt-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      _ (ec.io.files/mkdir-p tmp)
      sample-md "# The Enchanted Library\n\n## Chapter 1: Arrival\n\n\"Welcome to the stacks,\" said the librarian -- a bright smile.\n\nIt was a *quiet* morning...\n\n## Chapter 2: The Archive\n\nEvery book is an immutable fact in **Datom**.\n"]
  (try
    ;; 1. Markdown -> EPUB3 conversion + real EPUB read + Check Book
    (let [r-epub (plumber/convert-bytes :md :epub sample-md
                                        {:metadata-override {:title "The Enchanted Library"
                                                             :authors ["Ada Lovelace"]
                                                             :tags ["Fiction" "Tech"]
                                                             :series "Datom Chronicles"
                                                             :series-index 1.0}
                                         :smarten-punctuation? true})
          _ (assert-eq! "md->epub ok" (:ok r-epub) true)
          _ (assert-eq! "md->epub chapters" (:chapters r-epub) 2)
          parsed (epub/read-epub-bytes (:bytes r-epub))
          chk (epub/check-epub parsed)]
      (assert-eq! "epub round-trip title" (get-in parsed [:meta :title]) "The Enchanted Library")
      (assert-eq! "epub round-trip author" (get-in parsed [:meta :authors]) ["Ada Lovelace"])
      (assert-eq! "epub check passes with 0 errors" (:ok chk) true)
      (assert (str/includes? (:html (first (:spine parsed))) "\u2013") "smartened en-dash present")
      (assert (str/includes? (:html (first (:spine parsed))) "\u2026") "smartened ellipsis present")

      ;; 2. EPUB -> KEPUB (Kobo spans)
      (let [r-kepub (plumber/convert-bytes :epub :kepub (:bytes r-epub))
            kp (epub/read-epub-bytes (:bytes r-kepub))]
        (assert (str/includes? (:html (first (:spine kp))) "koboSpan") "KEPUB injects koboSpan elements"))

      ;; 3. EPUB -> Real PDF 1.4 -> pdfinfo + pdftotext + pdftoppm PNG rasterization + PDF->EPUB reflow!
      (let [r-pdf (plumber/convert-bytes :epub :pdf (:bytes r-epub))
            pdf-path (str tmp "/enchanted.pdf")
            _ (ec.io.files/write pdf-path (:bytes r-pdf))
            info (pdf/inspect-pdf-file pdf-path)
            ext (pdf/extract-pdf-pages pdf-path)
            png-res (pdf/render-pdf-page-png! pdf-path 1 (str tmp "/page1") 96)
            reflow (plumber/convert-bytes :pdf :epub (:bytes r-pdf))]
        (assert-eq! "pdf info ok" (:ok info) true)
        (assert-eq! "pdf title preserved in Info dict" (:title info) "The Enchanted Library")
        (assert (>= (:pages info) 1) "pdf has >= 1 page")
        (assert (str/includes? (:text ext) "immutable fact") "pdftotext extracts chapter text")
        (assert-eq! "pdftoppm renders page PNG" (:ok png-res) true)
        (assert-eq! "pdf->epub reflow ok" (:ok reflow) true))

      ;; 4. EPUB -> FB2 -> HTML -> TXT conversions
      (let [r-fb2 (plumber/convert-bytes :epub :fb2 (:bytes r-epub))
            r-html (plumber/convert-bytes :fb2 :html (:bytes r-fb2))
            r-txt (plumber/convert-bytes :html :txt (:bytes r-html))]
        (assert (str/includes? (:bytes r-fb2) "<FictionBook") "valid FB2 XML")
        (assert (str/includes? (:bytes r-html) "<!DOCTYPE html>") "valid HTML")
        (assert (str/includes? (:bytes r-txt) "immutable fact") "plain text preserved across 3 conversions"))

      ;; 5. Non-Destructive Polish (`ebook-polish`: jacket + unused CSS removal + metadata update)
      (let [oeb-with-dead-css (update parsed :styles conj {:href "styles/extra.css" :css ".unused-cls { color: red; }\nbody { margin: 1em; }\n"})
            raw-epub (epub/oeb->epub-bytes oeb-with-dead-css)
            pol (plumber/polish-epub-bytes raw-epub {:insert-jacket? true
                                                     :remove-unused-css? true
                                                     :metadata-override {:publisher "Enchant Press"}})
            pol-parsed (epub/read-epub-bytes (:bytes pol))
            all-css (str/join "\n" (map :css (:styles pol-parsed)))]
        (assert-eq! "polish ok" (:ok pol) true)
        (assert-eq! "polish jacket inserted as first spine item" (:id (first (:spine pol-parsed))) "jacket")
        (assert-eq! "polish updated publisher" (get-in pol-parsed [:meta :publisher]) "Enchant Press")
        (assert (not (str/includes? all-css ".unused-cls")) "polish pruned unused CSS")))
    (println "ALL calibre.formats tests passed!")
    :ok
    (finally
      (ec.io.files/rm-rf tmp))))
