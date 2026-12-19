(ns calibre.server.opds
  "OPDS 1.2 Atom XML catalog & Legacy /mobile HTML renderer (`calibre/srv/opds.py`
   and `calibre/srv/legacy.py` parity)."
  (:require [clojure.string :as str]
            [calibre.formats.oeb :as oeb]))

(defn- atom-entry [b]
  (let [bid (:id b)]
    (str "  <entry>\n"
         "    <title>" (oeb/xml-escape (:title b)) "</title>\n"
         "    <id>urn:uuid:" (oeb/xml-escape (or (:uuid b) (str "book-" bid))) "</id>\n"
         "    <updated>2026-12-18T00:00:00Z</updated>\n"
         (apply str (map (fn [a] (str "    <author><name>" (oeb/xml-escape a) "</name></author>\n"))
                         (or (:authors b) ["Unknown"])))
         (when (seq (:comments b))
           (str "    <summary type=\"html\">" (oeb/xml-escape (:comments b)) "</summary>\n"))
         (when (:has-cover? b)
           (str "    <link rel=\"http://opds-spec.org/image\" href=\"/get/cover/" bid "\" type=\"image/jpeg\"/>\n"
                "    <link rel=\"http://opds-spec.org/image/thumbnail\" href=\"/get/thumb/" bid "\" type=\"image/jpeg\"/>\n"))
         (apply str
                (map (fn [fmt]
                       (str "    <link rel=\"http://opds-spec.org/acquisition\" href=\"/get/"
                            (str/lower-case fmt) "/" bid "\" type=\""
                            (case (str/upper-case fmt)
                              "EPUB" "application/epub+zip"
                              "PDF"  "application/pdf"
                              "application/octet-stream")
                            "\"/>\n"))
                     (or (:formats b) [])))
         "  </entry>\n")))

(defn render-opds-root
  "Render the root OPDS 1.2 Navigation Feed (`/opds`)."
  [lib-name]
  (str "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
       "<feed xmlns=\"http://www.w3.org/2005/Atom\" xmlns:opds=\"http://opds-spec.org/2010/catalog\">\n"
       "  <id>urn:calibre:opds:root</id>\n"
       "  <title>" (oeb/xml-escape (or lib-name "Enchant Calibre")) "</title>\n"
       "  <updated>2026-12-18T00:00:00Z</updated>\n"
       "  <link rel=\"self\" href=\"/opds\" type=\"application/atom+xml;profile=opds-catalog;kind=navigation\"/>\n"
       "  <link rel=\"search\" href=\"/opds/search/{searchTerms}\" type=\"application/atom+xml\"/>\n"
       "  <entry><title>Newest</title><id>urn:calibre:newest</id><link rel=\"subsection\" href=\"/opds/navcatalog/newest\" type=\"application/atom+xml;profile=opds-catalog;kind=acquisition\"/></entry>\n"
       "  <entry><title>By Title</title><id>urn:calibre:title</id><link rel=\"subsection\" href=\"/opds/navcatalog/title\" type=\"application/atom+xml;profile=opds-catalog;kind=acquisition\"/></entry>\n"
       "  <entry><title>By Authors</title><id>urn:calibre:authors</id><link rel=\"subsection\" href=\"/opds/category/authors\" type=\"application/atom+xml;profile=opds-catalog;kind=navigation\"/></entry>\n"
       "  <entry><title>By Tags</title><id>urn:calibre:tags</id><link rel=\"subsection\" href=\"/opds/category/tags\" type=\"application/atom+xml;profile=opds-catalog;kind=navigation\"/></entry>\n"
       "  <entry><title>By Series</title><id>urn:calibre:series</id><link rel=\"subsection\" href=\"/opds/category/series\" type=\"application/atom+xml;profile=opds-catalog;kind=navigation\"/></entry>\n"
       "</feed>\n"))

(defn render-opds-acquisition
  "Render an OPDS 1.2 Acquisition Feed for a list of books."
  [title self-href books]
  (str "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
       "<feed xmlns=\"http://www.w3.org/2005/Atom\" xmlns:opds=\"http://opds-spec.org/2010/catalog\">\n"
       "  <id>urn:calibre:opds:" (oeb/xml-escape self-href) "</id>\n"
       "  <title>" (oeb/xml-escape title) "</title>\n"
       "  <updated>2026-12-18T00:00:00Z</updated>\n"
       "  <link rel=\"self\" href=\"" (oeb/xml-escape self-href) "\" type=\"application/atom+xml;profile=opds-catalog;kind=acquisition\"/>\n"
       (apply str (map atom-entry books))
       "</feed>\n"))

(defn render-mobile-html
  "Render zero-JS `/mobile` HTML page for legacy e-ink browsers (Kindle/Kobo web)."
  [lib-name books query]
  (str "<!DOCTYPE html><html><head><meta charset=\"utf-8\"/><title>" (oeb/xml-escape lib-name) " (Mobile)</title>"
       "<style>body{font-family:sans-serif;max-width:720px;margin:12px auto;padding:0 12px;} .book{border-bottom:1px solid #ccc;padding:8px 0;}</style></head><body>"
       "<h1>" (oeb/xml-escape lib-name) "</h1>"
       "<form method=\"GET\" action=\"/mobile\"><input name=\"search\" value=\"" (oeb/xml-escape (or query "")) "\"/><button>Search</button></form>"
       (apply str
              (map (fn [b]
                     (str "<div class=\"book\"><strong>" (oeb/xml-escape (:title b)) "</strong> — "
                          (oeb/xml-escape (str/join ", " (:authors b))) "<br/>"
                          (str/join " | " (map (fn [f] (str "<a href=\"/get/" (str/lower-case f) "/" (:id b) "\">" f "</a>")) (:formats b)))
                          "</div>"))
                   books))
       "</body></html>"))
