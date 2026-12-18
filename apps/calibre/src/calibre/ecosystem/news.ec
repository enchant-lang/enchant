(ns calibre.ecosystem.news
  "Declarative Enchant News Recipe Engine (`BasicNewsRecipe` parity):
   parses RSS 2.0 & Atom XML feeds, applies tag filters, packages editions into
   EPUB/OEB books, and stores scheduled periodicals into the Calibre Datom library."
  (:require [clojure.string :as str]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.epub :as epub]
            [calibre.db.library :as lib]))

(defn- xml-unescape [s]
  (-> (str (or s ""))
      (str/replace "<![CDATA[" "")
      (str/replace "]]>" "")
      (str/replace "&lt;" "<")
      (str/replace "&gt;" ">")
      (str/replace "&quot;" "\"")
      (str/replace "&amp;" "&")))

(defn parse-rss-or-atom
  "Parse RSS 2.0 `<item>` or Atom `<entry>` XML into `[{:title :link :summary :pubdate}]`."
  [xml-str]
  (let [s (str (or xml-str ""))
        rss-items (re-seq #"(?is)<item\b[^>]*>(.*?)</item>" s)
        atom-items (when (empty? rss-items) (re-seq #"(?is)<entry\b[^>]*>(.*?)</entry>" s))
        raw (if (seq rss-items) rss-items atom-items)]
    (mapv (fn [[_ body]]
            (let [t (or (second (re-find #"(?is)<title[^>]*>(.*?)</title>" body)) "Untitled Article")
                  l (or (second (re-find #"(?is)<link[^>]*href=\"([^\"]+)\"" body))
                        (second (re-find #"(?is)<link[^>]*>(.*?)</link>" body))
                        "")
                  d (or (second (re-find #"(?is)<description[^>]*>(.*?)</description>" body))
                        (second (re-find #"(?is)<summary[^>]*>(.*?)</summary>" body))
                        (second (re-find #"(?is)<content[^>]*>(.*?)</content>" body))
                        "")
                  p (or (second (re-find #"(?is)<pubDate[^>]*>(.*?)</pubDate>" body))
                        (second (re-find #"(?is)<updated[^>]*>(.*?)</updated>" body))
                        "")]
              {:title (str/trim (oeb/html->plain-text (xml-unescape t)))
               :link (str/trim (xml-unescape l))
               :summary (xml-unescape d)
               :pubdate (str/trim p)}))
          raw)))

(defn recipe->oeb
  "Build an OEB newspaper/magazine edition from a declarative recipe spec:
   `{:title \"...\" :description \"...\" :language \"en\" :feeds [{:section \"World\" :xml \"...\" :url \"...\"}] :max-articles 20}`."
  [recipe]
  (let [title (or (:title recipe) "News Digest")
        max-a (or (:max-articles recipe) 20)
        spine (atom [])
        idx   (atom 0)]
    (doseq [feed (:feeds recipe)]
      (let [sec (or (:section feed) "Articles")
            xml (or (:xml feed)
                    (when-let [u (:url feed)]
                      (:body (ec.http/request {:method "GET" :url u :timeout-ms 10000})))
                    "")
            arts (take max-a (parse-rss-or-atom xml))]
        (doseq [a arts]
          (let [n (swap! idx inc)]
            (swap! spine conj
                   {:id (str "art" n)
                    :href (str "text/art" n ".xhtml")
                    :title (str "[" sec "] " (:title a))
                    :html (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                               "<html xmlns=\"http://www.w3.org/1999/xhtml\" lang=\"" (or (:language recipe) "en") "\">"
                               "<head><title>" (oeb/xml-escape (:title a)) "</title></head>"
                               "<body><p class=\"section\">" (oeb/xml-escape sec) "</p>"
                               "<h1>" (oeb/xml-escape (:title a)) "</h1>"
                               (when (seq (:pubdate a)) (str "<p class=\"date\">" (oeb/xml-escape (:pubdate a)) "</p>"))
                               "<div class=\"article-body\">" (:summary a) "</div>"
                               (when (seq (:link a)) (str "<p><a href=\"" (oeb/xml-escape (:link a)) "\">Source</a></p>"))
                               "</body></html>")})))))
    (oeb/make-book {:meta {:title title
                           :authors ["Enchant Calibre News"]
                           :tags ["News" title]
                           :publisher (or (:publisher recipe) "Calibre News")
                           :comments (or (:description recipe) (str "Downloaded edition of " title))}
                    :spine @spine})))

(defn fetch-recipe-to-library!
  "Execute a news recipe, package it as an EPUB3, add it to `library`, and index its FTS text."
  [library recipe]
  (let [oeb-book (recipe->oeb recipe)
        epub-bts (epub/oeb->epub-bytes oeb-book)
        ext      (oeb/extract-text-and-chunks oeb-book)
        book     (lib/add-book! library
                                (assoc (:meta oeb-book) :pages (:estimated-pages ext))
                                {:formats {"EPUB" epub-bts}})]
    (lib/index-book-text! library (:id book) "EPUB" (:text ext) (:chunks ext))
    {:ok true :book book :articles (count (:spine oeb-book))}))
