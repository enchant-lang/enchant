(ns calibre.formats.oeb
  "Canonical Open E-Book (OEB) intermediate representation shared across all
   input decoders, transform passes, output encoders, Viewer, Editor, and Polish."
  (:require [clojure.string :as str]))

(defn xml-escape [s]
  (-> (str (or s ""))
      (str/replace "&" "&amp;")
      (str/replace "<" "&lt;")
      (str/replace ">" "&gt;")
      (str/replace "\"" "&quot;")))

(defn html->plain-text
  "Strip HTML tags and decode common entities for FTS indexing and word counts."
  [html]
  (-> (str (or html ""))
      (str/replace #"(?is)<(script|style)[^>]*>.*?</\1>" " ")
      (str/replace #"(?i)</(p|div|h[1-6]|li|br|tr)>" "\n")
      (str/replace #"<[^>]+>" " ")
      (str/replace "&nbsp;" " ")
      (str/replace "&amp;" "&")
      (str/replace "&lt;" "<")
      (str/replace "&gt;" ">")
      (str/replace "&quot;" "\"")
      (str/replace "&#39;" "'")
      (str/replace #"[ \t]+" " ")
      (str/replace #"\n{3,}" "\n\n")
      str/trim))

(defn smarten-punctuation
  "Convert straight quotes, double hyphens, and triple dots into typographic glyphs
   outside HTML tags."
  [html]
  (let [parts (str/split (str (or html "")) #"(?=<)|(?<=>)")]
    (apply str
           (map (fn [seg]
                  (if (str/starts-with? seg "<")
                    seg
                    (-> seg
                        (str/replace "---" "\u2014")
                        (str/replace "--" "\u2013")
                        (str/replace "..." "\u2026")
                        (str/replace #"(^|[\s(\[])\"" "$1\u201c")
                        (str/replace "\"" "\u201d")
                        (str/replace #"(^|[\s(\[])'" "$1\u2018")
                        (str/replace "'" "\u2019"))))
                parts))))

(defn make-book
  "Construct a canonical OEB book map."
  [{:keys [meta spine toc styles images cover]}]
  (let [sp (vec (map-indexed
                 (fn [i item]
                   {:id (or (:id item) (str "ch" (inc i)))
                    :href (or (:href item) (str "text/ch" (inc i) ".xhtml"))
                    :title (or (:title item) (str "Chapter " (inc i)))
                    :media-type (or (:media-type item) "application/xhtml+xml")
                    :html (str (or (:html item) ""))})
                 (or spine [])))
        tc (if (seq toc)
             (vec toc)
             (mapv (fn [item] {:title (:title item) :href (:href item) :children []}) sp))]
    {:meta   (merge {:title "Untitled" :authors ["Unknown"] :languages ["en"] :tags []} (or meta {}))
     :spine  sp
     :toc    tc
     :styles (vec (or styles [{:href "styles/main.css"
                               :css "body { font-family: serif; line-height: 1.6; margin: 1.2em; }\nh1, h2, h3 { font-family: sans-serif; }\np { text-indent: 1.2em; margin: 0.4em 0; }\n"}]))
     :images (vec (or images []))
     :cover  cover}))

(defn build-jacket-xhtml
  "Render a Calibre-style metadata book jacket XHTML page."
  [meta]
  (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
       "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Book Jacket</title>"
       "<link rel=\"stylesheet\" type=\"text/css\" href=\"../styles/main.css\"/></head>"
       "<body class=\"calibre-jacket\">"
       "<div class=\"jacket-header\">"
       "<h1>" (xml-escape (:title meta)) "</h1>"
       "<h2>" (xml-escape (str/join " & " (or (:authors meta) ["Unknown"]))) "</h2>"
       (when (seq (:series meta))
         (str "<p class=\"series\">" (xml-escape (:series meta))
              (when (:series-index meta) (str " #" (:series-index meta))) "</p>"))
       (when (seq (:tags meta))
         (str "<p class=\"tags\">Tags: " (xml-escape (str/join ", " (:tags meta))) "</p>"))
       "</div>"
       (when (seq (:comments meta))
         (str "<div class=\"jacket-comments\">" (:comments meta) "</div>"))
       "</body></html>"))

(defn prune-unused-css
  "Remove CSS class rules whose `.class-name` never appears in any spine XHTML."
  [oeb]
  (let [all-html (str/join "\n" (map :html (:spine oeb)))
        used-classes (set (mapcat (fn [[_ cls]] (remove str/blank? (str/split cls #"\s+")))
                                  (re-seq #"class\s*=\s*[\"']([^\"']+)[\"']" all-html)))
        prune-one (fn [css]
                    (let [rules (re-seq #"(?s)([^{}]+)\{([^{}]*)\}" (str (or css "")))]
                      (str/join "\n"
                                (keep (fn [[_ sel body]]
                                        (let [s (str/trim sel)
                                              cls-refs (map second (re-seq #"\.([a-zA-Z0-9_-]+)" s))]
                                          (when (or (empty? cls-refs) (some used-classes cls-refs))
                                            (str s " { " (str/trim body) " }"))))
                                      rules))))]
    (update oeb :styles (fn [ss] (mapv #(update % :css prune-one) ss)))))

(defn extract-text-and-chunks
  "Extract full plain text + CFI-anchored fractional chunks from an OEB book."
  [oeb]
  (let [sp (:spine oeb)
        n  (max 1 (count sp))
        chunks (mapv (fn [idx ch]
                       (let [txt (html->plain-text (:html ch))]
                         {:cfi (str "epubcfi(/6/" (* 2 (inc idx)) "!/4/2/1:0)")
                          :href (:href ch)
                          :title (:title ch)
                          :pos-frac (double (/ idx n))
                          :text txt}))
                     (range (count sp)) sp)
        full (str/join "\n\n" (map :text chunks))
        words (count (remove str/blank? (str/split full #"\s+")))
        est-pages (max 1 (quot (+ words 274) 275))]
    {:text full :chunks chunks :word-count words :estimated-pages est-pages}))
