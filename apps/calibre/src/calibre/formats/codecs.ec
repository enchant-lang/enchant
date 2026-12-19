(ns calibre.formats.codecs
  "Format readers, writers, and unified metadata extraction (`ebook-meta` parity)
   for EPUB, KEPUB, PDF, HTML, HTMLZ, TXT, Markdown, FB2, CBZ, and OPF."
  (:require [clojure.string :as str]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.epub :as epub]
            [calibre.formats.pdf :as pdf]))

;; ── Markdown / Plain Text <-> OEB ───────────────────────────────────────────

(defn txt-or-md->oeb
  "Decode plain text or Markdown into a canonical OEB book with heading-based chapters."
  ([text] (txt-or-md->oeb text {}))
  ([text opts]
   (let [lines (str/split-lines (str (or text "")))
         title (or (:title opts)
                   (some #(when (str/starts-with? (str/trim %) "# ")
                            (str/trim (subs (str/trim %) 2)))
                         lines)
                   "Untitled")
         ;; Split into chapters on `# ` or `## ` headings
         chapters (loop [ls lines cur-title title cur-lines [] acc []]
                    (if (empty? ls)
                      (conj acc {:title cur-title :lines cur-lines})
                      (let [l (first ls)
                            t (str/trim l)]
                        (if (or (str/starts-with? t "# ") (str/starts-with? t "## "))
                          (let [h (str/trim (str/replace t #"^#+\s+" ""))]
                            (if (some #(not (str/blank? %)) cur-lines)
                              (recur (rest ls) h [] (conj acc {:title cur-title :lines cur-lines}))
                              (recur (rest ls) h [] acc)))
                          (recur (rest ls) cur-title (conj cur-lines l) acc)))))
         render-md (fn [ch-title ls]
                     (let [body (apply str
                                       (map (fn [l]
                                              (let [t (str/trim l)]
                                                (cond
                                                  (str/blank? t) ""
                                                  (str/starts-with? t "### ") (str "<h3>" (oeb/xml-escape (subs t 4)) "</h3>\n")
                                                  (str/starts-with? t "- ")   (str "<p>&bull; " (oeb/xml-escape (subs t 2)) "</p>\n")
                                                  :else
                                                  (let [esc (-> (oeb/xml-escape t)
                                                                (str/replace #"\*\*([^*]+)\*\*" "<strong>$1</strong>")
                                                                (str/replace #"\*([^*]+)\*" "<em>$1</em>"))]
                                                    (str "<p>" esc "</p>\n")))))
                                            ls))]
                       (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                            "<html xmlns=\"http://www.w3.org/1999/xhtml\" lang=\"en\"><head><title>"
                            (oeb/xml-escape ch-title) "</title>"
                            "<link rel=\"stylesheet\" type=\"text/css\" href=\"../styles/main.css\"/></head>"
                            "<body><h1>" (oeb/xml-escape ch-title) "</h1>\n" body "</body></html>")))
         spine (mapv (fn [idx ch]
                       {:id (str "ch" (inc idx))
                        :href (str "text/ch" (inc idx) ".xhtml")
                        :title (:title ch)
                        :html (render-md (:title ch) (:lines ch))})
                     (range (count chapters)) chapters)]
     (oeb/make-book {:meta (merge {:title title :authors (or (:authors opts) ["Unknown"])} (:meta opts))
                     :spine spine}))))

(defn oeb->txt [oeb]
  (str "# " (get-in oeb [:meta :title]) "\n"
       "By " (str/join " & " (or (get-in oeb [:meta :authors]) ["Unknown"])) "\n\n"
       (str/join "\n\n---\n\n"
                 (map (fn [ch]
                        (str "## " (:title ch) "\n\n" (oeb/html->plain-text (:html ch))))
                      (:spine oeb)))))

;; ── HTML / HTMLZ <-> OEB ────────────────────────────────────────────────────

(defn html->oeb
  ([html] (html->oeb html {}))
  ([html opts]
   (let [s (str (or html ""))
         t (or (:title opts)
               (second (re-find #"(?is)<title[^>]*>(.*?)</title>" s))
               (second (re-find #"(?is)<h1[^>]*>(.*?)</h1>" s))
               "Untitled HTML")]
     (oeb/make-book {:meta (merge {:title (str/trim (oeb/html->plain-text t))} (:meta opts))
                     :spine [{:id "ch1" :href "text/ch1.xhtml" :title (str/trim (oeb/html->plain-text t)) :html s}]}))))

(defn oeb->html [oeb]
  (str "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"/><title>"
       (oeb/xml-escape (get-in oeb [:meta :title])) "</title>"
       "<style>" (str/join "\n" (map :css (:styles oeb))) "</style></head><body>\n"
       (str/join "\n<hr/>\n" (map (fn [ch]
                                    (if-let [[_ b] (re-find #"(?is)<body[^>]*>(.*)</body>" (:html ch))]
                                      b
                                      (:html ch)))
                                  (:spine oeb)))
       "\n</body></html>\n"))

;; ── FictionBook 2 (FB2) <-> OEB ─────────────────────────────────────────────

(defn fb2->oeb [xml-str]
  (let [s (str (or xml-str ""))
        title (or (second (re-find #"(?s)<book-title>(.*?)</book-title>" s)) "Untitled FB2")
        fname (or (second (re-find #"(?s)<first-name>(.*?)</first-name>" s)) "")
        lname (or (second (re-find #"(?s)<last-name>(.*?)</last-name>" s)) "")
        author (str/trim (str fname " " lname))
        sections (re-seq #"(?s)<section>(.*?)</section>" s)
        spine (if (seq sections)
                (mapv (fn [idx [_ body]]
                        (let [st (or (second (re-find #"(?s)<title>.*?<p>(.*?)</p>.*?</title>" body))
                                     (str "Section " (inc idx)))
                              ps (map second (re-seq #"(?s)<p>(.*?)</p>" body))]
                          {:id (str "sec" (inc idx))
                           :href (str "text/sec" (inc idx) ".xhtml")
                           :title st
                           :html (str "<?xml version=\"1.0\" encoding=\"utf-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\" lang=\"en\"><head><title>"
                                      (oeb/xml-escape st) "</title></head><body><h1>" (oeb/xml-escape st) "</h1>"
                                      (apply str (map #(str "<p>" (oeb/xml-escape %) "</p>") ps))
                                      "</body></html>")}))
                      (range (count sections)) sections)
                [{:id "sec1" :href "text/sec1.xhtml" :title title :html (str "<html><body><p>" (oeb/xml-escape (oeb/html->plain-text s)) "</p></body></html>")}])]
    (oeb/make-book {:meta {:title title :authors (if (seq author) [author] ["Unknown"])}
                    :spine spine})))

(defn oeb->fb2 [oeb]
  (let [meta (:meta oeb)
        aut  (or (first (:authors meta)) "Unknown")
        parts (str/split aut #"\s+")]
    (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
         "<FictionBook xmlns=\"http://www.gribuser.ru/xml/fictionbook/2.0\">\n"
         "  <description><title-info>\n"
         "    <author><first-name>" (oeb/xml-escape (first parts)) "</first-name><last-name>" (oeb/xml-escape (str/join " " (rest parts))) "</last-name></author>\n"
         "    <book-title>" (oeb/xml-escape (:title meta)) "</book-title>\n"
         "  </title-info></description>\n"
         "  <body>\n"
         (apply str (map (fn [ch]
                           (str "    <section><title><p>" (oeb/xml-escape (:title ch)) "</p></title>\n"
                                (apply str (map #(str "      <p>" (oeb/xml-escape %) "</p>\n")
                                                (remove str/blank? (str/split-lines (oeb/html->plain-text (:html ch))))))
                                "    </section>\n"))
                         (:spine oeb)))
         "  </body>\n</FictionBook>\n")))

;; ── CBZ Comic Book Archive ──────────────────────────────────────────────────

(defn cbz-bytes->oeb [raw-bytes]
  (let [r (epub/read-zip-bytes raw-bytes)]
    (if-not (:ok r)
      (throw (str "CBZ read failed: " (:error r)))
      (let [imgs (->> (:entries r)
                      (filter #(re-find #"(?i)\.(jpg|jpeg|png|webp|gif|avif)$" (:name %)))
                      (sort-by :name)
                      vec)
            spine (mapv (fn [idx im]
                          {:id (str "p" (inc idx))
                           :href (str "text/p" (inc idx) ".xhtml")
                           :title (str "Page " (inc idx))
                           :html (str "<html><body><img src=\"../images/" (:name im) "\" alt=\"Page " (inc idx) "\"/></body></html>")})
                        (range (count imgs)) imgs)]
        (oeb/make-book {:meta {:title "Comic Book" :pages (count imgs)}
                        :spine spine
                        :images (mapv #(assoc % :href (str "images/" (:name %)) :media-type "image/jpeg") imgs)})))))

;; ── Unified Decode / Encode / Metadata Dispatch ─────────────────────────────

(defn decode-to-oeb
  "Decode raw bytes of format `fmt` into a canonical OEB book."
  ([fmt raw-bytes] (decode-to-oeb fmt raw-bytes {}))
  ([fmt raw-bytes opts]
   (case (str/upper-case (name fmt))
     ("EPUB" "KEPUB") (epub/read-epub-bytes raw-bytes)
     "PDF"            (pdf/pdf-bytes->oeb raw-bytes opts)
     ("TXT" "MD" "MARKDOWN") (txt-or-md->oeb raw-bytes opts)
     ("HTML" "HTM" "XHTML")  (html->oeb raw-bytes opts)
     "HTMLZ"          (let [r (epub/read-zip-bytes raw-bytes)
                            idx (first (filter #(re-find #"(?i)\.html?$" (:name %)) (:entries r)))]
                        (html->oeb (or (:text idx) "") opts))
     "FB2"            (fb2->oeb raw-bytes)
     "CBZ"            (cbz-bytes->oeb raw-bytes)
     (txt-or-md->oeb raw-bytes opts))))

(defn encode-from-oeb
  "Encode a canonical OEB book into raw bytes of target format `fmt`."
  ([fmt oeb] (encode-from-oeb fmt oeb {}))
  ([fmt oeb opts]
   (case (str/upper-case (name fmt))
     "EPUB"  (epub/oeb->epub-bytes oeb opts)
     "KEPUB" (epub/oeb->epub-bytes oeb (assoc opts :kepub? true))
     "PDF"   (pdf/oeb->pdf-bytes oeb opts)
     ("TXT" "MD") (oeb->txt oeb)
     ("HTML" "HTM") (oeb->html oeb)
     "HTMLZ" (epub/write-zip-bytes [{:name "index.html" :text (oeb->html oeb)}])
     "FB2"   (oeb->fb2 oeb)
     (epub/oeb->epub-bytes oeb opts))))

(defn read-metadata
  "Read metadata directly from raw book bytes of format `fmt` (`ebook-meta` read)."
  [fmt raw-bytes]
  (let [oeb (decode-to-oeb fmt raw-bytes)
        ext (oeb/extract-text-and-chunks oeb)]
    (assoc (:meta oeb)
           :pages (or (get-in oeb [:meta :pages]) (:estimated-pages ext))
           :word-count (:word-count ext)
           :chapters (count (:spine oeb)))))
