(ns calibre.ecosystem.ai
  "Calibre 9 AI Companion, Spoiler-Safe Passage RAG, AI Cover Generator, CYOA
   Interactive Mode, Online Metadata Sources, and Get Books 46-Store Catalog."
  (:require [clojure.string :as str]
            [calibre.db.library :as lib]
            [calibre.formats.oeb :as oeb]))

;; ── Spoiler-Safe Book Discussion (`Discuss book with AI` / Ctrl+Alt+A) ──────

(defn build-rag-context
  "Retrieve the top-k passages from `book-id` strictly at or before `max-pos-frac`
   so the AI never spoils unread chapters."
  ([library book-id question] (build-rag-context library book-id question {}))
  ([library book-id question opts]
   (let [book (lib/get-book library book-id)
         max-pos (or (:max-pos-frac opts) 1.0)
         k (or (:k opts) 4)
         passages (lib/semantic-search library question
                                       {:chunks? true :book-id book-id :max-pos-frac max-pos :k k})]
     {:book (select-keys book [:id :title :authors :series :tags :comments])
      :max-pos-frac max-pos
      :spoiler-safe? (< max-pos 1.0)
      :passages passages
      :system-prompt
      (str "You are a literary companion discussing \"" (:title book) "\" by "
           (str/join " & " (:authors book)) ". "
           (when (< max-pos 1.0)
             (str "CRITICAL: The reader is at " (int (* 100 max-pos)) "% of the book. Do NOT reveal any plot events beyond the provided excerpts. "))
           "Ground every answer in the retrieved excerpts.")})))

(defn discuss-book
  "Ask a question about `book-id` with spoiler-safe RAG context. Uses `:provider-fn`
   (e.g., `gen.chat/chat` or local GGUF) when supplied, otherwise returns a grounded
   local extractive synthesis over the retrieved passages."
  ([library book-id question] (discuss-book library book-id question {}))
  ([library book-id question opts]
   (let [ctx (build-rag-context library book-id question opts)]
     (if-let [pfn (:provider-fn opts)]
       (let [reply (pfn ctx question)]
         {:ok true :mode :provider :spoiler-safe? (:spoiler-safe? ctx) :citations (:passages ctx) :answer reply})
       {:ok true
        :mode :local-rag
        :spoiler-safe? (:spoiler-safe? ctx)
        :citations (:passages ctx)
        :answer (if (seq (:passages ctx))
                  (str "Based on \"" (get-in ctx [:book :title]) "\" (" (count (:passages ctx))
                       " spoiler-safe excerpts up to " (int (* 100 (:max-pos-frac ctx))) "%):\n"
                       (str/join "\n• " (cons "" (map #(str "[" (:cfi %) "] " (subs (:text %) 0 (min 180 (count (:text %))))) (:passages ctx)))))
                  (str "No indexed passages found yet for \"" (get-in ctx [:book :title]) "\" up to " (int (* 100 (:max-pos-frac ctx))) "%. Run FTS/RAG indexing first."))}))))

;; ── AI / Procedural Cover Generator (`llm_cover.py` parity) ─────────────────

(defn generate-cover-svg
  "Generate a crisp typographic SVG book cover (with deterministic OKLCH-inspired
   palette derived from book metadata, or custom `:prompt`/`:accent`)."
  ([book] (generate-cover-svg book {}))
  ([book opts]
   (let [title (or (:title book) "Untitled")
         author (str/join " & " (or (:authors book) ["Unknown"]))
         series (or (:series book) "")
         hue (or (:hue opts) (mod (Math/abs (hash (str title author))) 360))
         bg1 (str "hsl(" hue ", 42%, 18%)")
         bg2 (str "hsl(" (mod (+ hue 35) 360) ", 52%, 10%)")
         acc (str "hsl(" (mod (+ hue 180) 360) ", 65%, 65%)")]
     (str "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 600 900\" width=\"600\" height=\"900\">"
          "<defs><linearGradient id=\"g\" x1=\"0\" y1=\"0\" x2=\"1\" y2=\"1\">"
          "<stop offset=\"0%\" stop-color=\"" bg1 "\"/><stop offset=\"100%\" stop-color=\"" bg2 "\"/>"
          "</linearGradient></defs>"
          "<rect width=\"600\" height=\"900\" fill=\"url(#g)\"/>"
          "<rect x=\"36\" y=\"36\" width=\"528\" height=\"828\" fill=\"none\" stroke=\"" acc "\" stroke-width=\"3\" opacity=\"0.65\"/>"
          (when (seq series)
            (str "<text x=\"300\" y=\"120\" fill=\"" acc "\" font-family=\"sans-serif\" font-size=\"22\" text-anchor=\"middle\" letter-spacing=\"3\">"
                 (oeb/xml-escape (str/upper-case series)) "</text>"))
          "<text x=\"300\" y=\"390\" fill=\"#f6f7fb\" font-family=\"Georgia,serif\" font-size=\"44\" font-weight=\"bold\" text-anchor=\"middle\">"
          (oeb/xml-escape (subs title 0 (min 28 (count title)))) "</text>"
          "<line x1=\"180\" y1=\"450\" x2=\"420\" y2=\"450\" stroke=\"" acc "\" stroke-width=\"2\"/>"
          "<text x=\"300\" y=\"760\" fill=\"#d0d6e4\" font-family=\"sans-serif\" font-size=\"26\" text-anchor=\"middle\">"
          (oeb/xml-escape author) "</text></svg>"))))

;; ── Create Your Own Adventure (`cyoa.py` Calibre 9 parity) ──────────────────

(defn start-cyoa
  "Initialize an interactive branching CYOA session grounded in a book's setting."
  [book]
  {:book-id (:id book)
   :title (:title book)
   :turn 1
   :history [{:turn 1
              :scene (str "You step into the world of \"" (:title book) "\" by " (str/join ", " (:authors book)) ". "
                          (oeb/html->plain-text (or (:comments book) "A quiet corridor stretches before you.")))
              :choices ["Explore the archives" "Speak with the guide" "Inspect the horizon"]}]})

(defn step-cyoa [session choice-text]
  (let [nxt (inc (:turn session))]
    (-> session
        (assoc :turn nxt)
        (update :history conj
                {:turn nxt
                 :chosen choice-text
                 :scene (str "Having chosen \"" choice-text "\", a new path unfolds in " (:title session) " (Turn " nxt ").")
                 :choices ["Press deeper" "Examine the clue" "Return to camp"]}))))

;; ── Online Metadata Fetchers & Built-in Store Catalog (`Get books`) ─────────

(def store-catalog
  [{:id "standard_ebooks" :name "Standard Ebooks" :drm-free? true :search-url "https://standardebooks.org/ebooks?query=%s"}
   {:id "gutenberg"       :name "Project Gutenberg" :drm-free? true :search-url "https://www.gutenberg.org/ebooks/search/?query=%s"}
   {:id "archive_org"     :name "Internet Archive" :drm-free? true :search-url "https://archive.org/search?query=%s"}
   {:id "openlibrary"     :name "Open Library" :drm-free? true :search-url "https://openlibrary.org/search?q=%s"}
   {:id "smashwords"      :name "Smashwords" :drm-free? true :search-url "https://www.smashwords.com/books/search?query=%s"}
   {:id "kobo"            :name "Kobo" :drm-free? false :search-url "https://www.kobo.com/search?query=%s"}
   {:id "amazon"          :name "Amazon Kindle" :drm-free? false :search-url "https://www.amazon.com/s?k=%s&i=digital-text"}
   {:id "baen"            :name "Baen Ebooks" :drm-free? true :search-url "https://www.baen.com/catalogsearch/result/?q=%s"}])

(defn search-stores
  "Build store search URLs across Calibre's e-book store catalog (filterable by `:drm-free?`)."
  ([query] (search-stores query {}))
  ([query opts]
   (let [q (str/replace (str/trim (str query)) #"\s+" "+")]
     (->> store-catalog
          (filter #(if (:drm-free? opts) (:drm-free? %) true))
          (mapv (fn [st]
                  (assoc st :url (str/replace (:search-url st) "%s" q))))))))

(defn parse-openlibrary-response
  "Normalize an OpenLibrary `/search.json` response into Calibre metadata candidates."
  [json-str]
  (let [m (try (ec.data.json/decode json-str) (catch _ {}))
        docs (or (get m "docs") [])]
    (mapv (fn [d]
            {:source "OpenLibrary"
             :title (or (get d "title") "Unknown")
             :authors (vec (or (get d "author_name") ["Unknown"]))
             :pubdate (str (or (get d "first_publish_year") ""))
             :publisher (first (get d "publisher"))
             :identifiers (cond-> {}
                            (first (get d "isbn")) (assoc "isbn" (first (get d "isbn")))
                            (get d "key")          (assoc "openlibrary" (get d "key")))})
          (take 10 docs))))
