(ns calibre.ui.state
  "Pure reactive UI state machine & event reducer for Enchant Calibre:
   - Main Library Manager (7 layout toggles, 4 views, 55 actions, shortcuts, calibre:// URLs)
   - E-Book & PDF Viewer (6 docks, Paged/Flow/PDF/Reflow, CFI highlights, TTS, AI)
   - E-Book Editor (10 docks, live preview, Check Book, Multiverse Checkpoints)"
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.db.views :as views]
            [calibre.db.search :as search]
            [calibre.db.template :as tmpl]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.epub :as epub]
            [calibre.formats.pdf :as pdf]
            [calibre.formats.codecs :as codecs]
            [calibre.formats.plumber :as plumber]
            [calibre.ecosystem.ai :as ai]
            [calibre.ecosystem.plugins :as plugins]
            [calibre.jobs :as jobs]))

;; ── All 55 Calibre InterfaceActions & Default Shortcuts ─────────────────────

(def action-catalog
  [{:id :add-books         :label "Add books"            :shortcut "A"          :group :library}
   {:id :edit-metadata     :label "Edit metadata"        :shortcut "E"          :group :metadata}
   {:id :convert           :label "Convert books"        :shortcut "C"          :group :convert}
   {:id :view              :label "View"                 :shortcut "V"          :group :read}
   {:id :send-to-device    :label "Send to device"       :shortcut "D"          :group :device}
   {:id :save-to-disk      :label "Save to disk"         :shortcut "S"          :group :library}
   {:id :connect-share     :label "Connect/share"        :shortcut nil          :group :device}
   {:id :remove-books      :label "Remove books"         :shortcut "Del"        :group :library}
   {:id :edit-book         :label "Edit book"            :shortcut "T"          :group :edit}
   {:id :polish            :label "Polish books"         :shortcut "P"          :group :edit}
   {:id :edit-toc          :label "Edit ToC"             :shortcut "K"          :group :edit}
   {:id :quickview         :label "Quickview"            :shortcut "Q"          :group :read}
   {:id :book-details      :label "Book details"         :shortcut "I"          :group :read}
   {:id :fts-search        :label "Search full text"     :shortcut "Ctrl+Shift+F" :group :read}
   {:id :preferences       :label "Preferences"          :shortcut "Ctrl+P"     :group :system}
   {:id :mark-books        :label "Mark books"           :shortcut "Ctrl+M"     :group :library}
   {:id :next-match        :label "Next match"           :shortcut "F3"         :group :read}
   {:id :ai-discuss        :label "Discuss book with AI" :shortcut "Ctrl+Alt+A" :group :ai}
   {:id :ai-cover          :label "AI generate cover"    :shortcut nil          :group :ai}
   {:id :cyoa              :label "Create your own adventure" :shortcut nil     :group :ai}
   {:id :fetch-news        :label "Fetch news"           :shortcut nil          :group :news}
   {:id :get-books         :label "Get books"            :shortcut nil          :group :store}
   {:id :browse-annots     :label "Browse annotations"   :shortcut nil          :group :metadata}
   {:id :browse-notes      :label "Browse notes"         :shortcut nil          :group :metadata}
   {:id :virtual-library   :label "Virtual library"      :shortcut nil          :group :read}
   {:id :saved-searches    :label "Saved searches"       :shortcut nil          :group :read}
   {:id :template-tester   :label "Template tester"      :shortcut nil          :group :metadata}
   {:id :pick-random       :label "Pick a random book"   :shortcut nil          :group :read}
   {:id :check-library     :label "Check library"        :shortcut nil          :group :library}
   {:id :manage-categories :label "Manage categories"    :shortcut nil          :group :metadata}
   {:id :author-mapper     :label "Author mapper"        :shortcut nil          :group :metadata}
   {:id :tag-mapper        :label "Tag mapper"           :shortcut nil          :group :metadata}
   {:id :catalog           :label "Create catalog"       :shortcut nil          :group :convert}
   {:id :embed-metadata    :label "Embed metadata"       :shortcut nil          :group :metadata}
   {:id :unpack-book       :label "Unpack book"          :shortcut "U"          :group :edit}
   {:id :similar-books     :label "Similar books"        :shortcut "Alt+A"      :group :read}
   {:id :open-folder       :label "Open book folder"     :shortcut "O"          :group :library}
   {:id :choose-library    :label "Choose library"       :shortcut nil          :group :library}
   {:id :copy-to-library   :label "Copy to library"      :shortcut nil          :group :library}
   {:id :sort-by           :label "Sort by"              :shortcut nil          :group :read}
   {:id :auto-scroll       :label "Auto scroll"          :shortcut nil          :group :read}
   {:id :column-tooltips   :label "Column tooltips"      :shortcut nil          :group :metadata}
   {:id :layout-actions    :label "Layout actions"       :shortcut nil          :group :system}
   {:id :plugin-updates    :label "Plugin updater"       :shortcut nil          :group :system}
   {:id :all-actions       :label "All actions"          :shortcut nil          :group :system}
   {:id :help              :label "Help"                 :shortcut "F1"         :group :system}
   {:id :restart           :label "Restart"              :shortcut "Ctrl+R"     :group :system}
   {:id :add-to-library    :label "Add books to library" :shortcut nil          :group :library}
   {:id :airdrop           :label "Share books"          :shortcut nil          :group :device}
   {:id :fetch-annotations :label "Fetch annotations"    :shortcut nil          :group :device}
   {:id :edit-collections  :label "Manage collections"   :shortcut nil          :group :device}
   {:id :match-books       :label "Match book to library" :shortcut nil         :group :device}
   {:id :show-matched      :label "Show matched book"    :shortcut nil          :group :device}
   {:id :template-fns      :label "Template functions"   :shortcut nil          :group :metadata}
   {:id :header-menu       :label "Book list header menu" :shortcut nil         :group :system}])

;; ── Initial Application State ───────────────────────────────────────────────

(defn refresh-projection
  "Recompute filtered books, sorted order, DBSP Tag Browser, and Quickview."
  [st]
  (let [library (:library st)
        raw-books (search/search-books library (:search-query st)
                                       (cond-> {}
                                         (:active-vl st) (assoc :virtual-library (:active-vl st))))
        ;; Apply Tag Browser tri-state includes/excludes
        tb-f (:tb-filters st)
        tb-filtered
        (if (empty? tb-f)
          raw-books
          (filterv (fn [b]
                     (every? (fn [[[cat val] mode]]
                               (let [vals (case cat
                                            :authors (set (:authors b))
                                            :tags    (set (:tags b))
                                            :formats (set (:formats b))
                                            :series  (if (:series b) #{(:series b)} #{})
                                            :publisher (if (:publisher b) #{(:publisher b)} #{})
                                            :languages (set (:languages b))
                                            #{})
                                     has? (contains? vals val)]
                                 (if (= mode :include) has? (not has?))))
                             tb-f))
                   raw-books))
        sorted (views/sort-books tb-filtered (:sort-spec st))
        sel-id (let [cur (:selected-id st)]
                 (if (some #(= cur (:id %)) sorted) cur (:id (first sorted))))
        sel-book (first (filter #(= sel-id (:id %)) sorted))
        tb (views/build-tag-browser library sorted {:sort-by (:tb-sort st)})
        qv (when (and (:qv (:panels st)) sel-book)
             (views/quickview-books sorted sel-book (:qv-field st)))]
    (assoc st
           :books sorted
           :selected-id sel-id
           :selected-book sel-book
           :tag-browser tb
           :quickview-books (or qv [])
           :virtual-libraries (lib/list-virtual-libraries library)
           :saved-searches (lib/list-saved-searches library))))

(defn init-state
  "Create initial Enchant Calibre app state bound to `library`."
  ([library] (init-state library {}))
  ([library opts]
   (let [base {:library library
               :jobs (jobs/create-job-manager)
               :plugins (plugins/create-registry)
               :screen :library ;; :library | :viewer | :editor
               :view-mode :table ;; :table | :grid | :bookshelf | :cover-browser
               :layout-mode :wide
               :panels {:sb true :tb true :cb false :bs false :gv false :qv false :bd true}
               :search-query ""
               :highlight-only? false
               :active-vl nil
               :tb-filters {}
               :tb-sort :name
               :qv-field :authors
               :sort-spec [[:timestamp :desc]]
               :selected-id nil
               :selected-book nil
               :modal nil ;; nil | {:kind :edit-metadata|:convert|:fts|:ai|:cyoa|:template|:prefs|:notes|:annots|:jobs|:multiverse ...}
               :status-msg "Ready"
               :theme (or (:theme opts) :loom)
               ;; E-Book & PDF Viewer State (6 docks)
               :viewer {:book-id nil :format nil :oeb nil :chapter-idx 0 :pdf-page 1 :pdf-pages []
                        :mode :paged ;; :paged | :flow | :pdf | :pdf-reflow
                        :font-size 18 :theme :night :reference-mode? false :tts-playing? false
                        :docks {:toc false :search false :bookmarks false :highlights false :lookup false :inspector false}
                        :search-q "" :search-hits [] :lookup-term "" :ai-reply nil :profile :default}
               ;; E-Book Editor State (10 docks)
               :editor {:book-id nil :oeb nil :active-href nil :buffer "" :dirty? false
                        :docks {:files true :preview true :live-css false :check-book false
                                :inspector false :toc false :text-search false :rewrite false
                                :checkpoints false :saved-searches false}
                        :check-report nil :checkpoints [] :search-q ""}}]
     (refresh-projection base))))

;; ── Viewer & Editor Launchers ───────────────────────────────────────────────

(defn open-viewer
  "Open `book-id` in the E-Book & PDF Viewer (restoring last-read position from Datom)."
  ([st book-id] (open-viewer st book-id nil))
  ([st book-id fmt]
   (let [library (:library st)
         b (lib/get-book library book-id)]
     (if-not b
       (assoc st :status-msg (str "Book not found: " book-id))
       (let [chosen (str/upper-case (str (or fmt (first (:formats b)) "EPUB")))
             raw    (lib/get-format-bytes library book-id chosen)
             oeb-bk (if raw
                      (codecs/decode-to-oeb chosen raw {:title (:title b) :meta b})
                      (oeb/make-book {:meta b :spine [{:id "ch1" :href "text/ch1.xhtml" :title (:title b)
                                                       :html (str "<html><body><h1>" (oeb/xml-escape (:title b)) "</h1>"
                                                                  (or (:comments b) "<p>No format bytes stored yet.</p>") "</body></html>")}]}))
             lrp    (lib/get-last-read library book-id chosen "local")
             sp-cnt (max 1 (count (:spine oeb-bk)))
             ch-idx (if lrp (min (dec sp-cnt) (max 0 (long (* (or (:pos-frac lrp) 0.0) sp-cnt)))) 0)]
         (-> st
             (assoc :screen :viewer
                    :status-msg (str "Viewing: " (:title b) " [" chosen "]"))
             (update :viewer merge
                     {:book-id book-id :format chosen :oeb oeb-bk :chapter-idx ch-idx
                      :mode (if (= chosen "PDF") :pdf :paged) :pdf-page (inc ch-idx)
                      :search-hits [] :ai-reply nil})))))))

(defn open-editor
  "Open `book-id` in the E-Book Editor (`ebook-edit` / `T`), creating an initial Multiverse checkpoint."
  [st book-id]
  (let [library (:library st)
        b (lib/get-book library book-id)]
    (if-not b
      (assoc st :status-msg (str "Book not found: " book-id))
      (let [raw (lib/get-format-bytes library book-id "EPUB")
            oeb-bk (if raw
                     (epub/read-epub-bytes raw)
                     (oeb/make-book {:meta b :spine [{:id "ch1" :href "text/ch1.xhtml" :title (:title b)
                                                      :html (str "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\" lang=\"en\"><head><title>"
                                                                 (oeb/xml-escape (:title b)) "</title></head><body><h1>" (oeb/xml-escape (:title b)) "</h1><p></p></body></html>")}]}))
            first-ch (first (:spine oeb-bk))]
        (-> st
            (assoc :screen :editor :status-msg (str "Editing: " (:title b)))
            (update :editor merge
                    {:book-id book-id :oeb oeb-bk
                     :active-href (:href first-ch)
                     :buffer (or (:html first-ch) "")
                     :dirty? false
                     :check-report (epub/check-epub oeb-bk)
                     :checkpoints [{:id "cp-0" :label "Initial open" :at (store/now-ms) :oeb oeb-bk}]}))))))

;; ── `calibre://` Deep-Link URL Router ───────────────────────────────────────

(defn handle-calibre-url
  "Route `calibre://` deep links (`show-book`, `book-details`, `view-book`, `search`, `show-note`)."
  [st url]
  (let [s (str (or url ""))]
    (if-not (str/starts-with? s "calibre://")
      st
      (let [rest-s (subs s 10)
            [path-part qs] (if-let [qi (str/index-of rest-s "?")]
                             [(subs rest-s 0 qi) (subs rest-s (inc qi))]
                             [rest-s ""])
            parts (vec (remove str/blank? (str/split path-part #"/")))
            action (first parts)
            qmap (into {} (keep (fn [kv]
                                  (when-let [ei (str/index-of kv "=")]
                                    [(subs kv 0 ei) (subs kv (inc ei))]))
                                (remove str/blank? (str/split qs #"&"))))]
        (case action
          "show-book"
          (let [bid (try (long (clojure.edn/read-string (nth parts 2 "0"))) (catch _ nil))]
            (if bid
              (-> st (assoc :selected-id bid :screen :library :status-msg (str "Selected book #" bid)) refresh-projection)
              st))
          "book-details"
          (let [bid (try (long (clojure.edn/read-string (nth parts 2 "0"))) (catch _ nil))]
            (if bid
              (-> st (assoc :selected-id bid :screen :library) (assoc-in [:panels :bd] true) refresh-projection)
              st))
          "view-book"
          (let [bid (try (long (clojure.edn/read-string (nth parts 2 "0"))) (catch _ nil))
                fmt (nth parts 3 "EPUB")]
            (if bid (open-viewer st bid fmt) st))
          "search"
          (-> st
              (assoc :search-query (or (get qmap "q") "")
                     :active-vl (get qmap "vl")
                     :screen :library)
              refresh-projection)
          st)))))

;; ── Master Pure Reducer `(state, event) -> state` ───────────────────────────

(defn handle-event [st ev]
  (let [op (if (vector? ev) (first ev) ev)
        arg (when (vector? ev) (second ev))
        arg2 (when (vector? ev) (nth ev 2 nil))
        library (:library st)]
    (case op
      ;; Layout panel toggles (`sb`, `tb`, `cb`, `bs`, `gv`, `qv`, `bd`)
      :toggle-panel
      (let [p (keyword arg)
            cur (get-in st [:panels p])
            nxt (not cur)
            st1 (assoc-in st [:panels p] nxt)
            st2 (cond
                  (and (= p :gv) nxt) (-> st1 (assoc :view-mode :grid) (assoc-in [:panels :bs] false))
                  (and (= p :bs) nxt) (-> st1 (assoc :view-mode :bookshelf) (assoc-in [:panels :gv] false))
                  (and (or (= p :gv) (= p :bs)) (not nxt)) (assoc st1 :view-mode :table)
                  :else st1)]
        (refresh-projection st2))

      :set-view-mode
      (let [m (keyword arg)]
        (-> st
            (assoc :view-mode m)
            (assoc-in [:panels :gv] (= m :grid))
            (assoc-in [:panels :bs] (= m :bookshelf))
            (assoc-in [:panels :cb] (= m :cover-browser))
            refresh-projection))

      :set-search
      (-> st (assoc :search-query (str (or arg ""))) refresh-projection)

      :set-vl
      (-> st (assoc :active-vl arg) refresh-projection)

      :toggle-tb-filter
      (let [k [arg arg2]
            cur (get-in st [:tb-filters k])
            nxt (case cur nil :include :include :exclude nil)]
        (-> st
            (update :tb-filters (if nxt #(assoc % k nxt) #(dissoc % k)))
            refresh-projection))

      :clear-filters
      (-> st (assoc :search-query "" :active-vl nil :tb-filters {}) refresh-projection)

      :sort-by
      (let [fld (keyword arg)
            cur (first (:sort-spec st))
            dir (if (and cur (= (first cur) fld) (= (second cur) :asc)) :desc :asc)]
        (-> st (assoc :sort-spec [[fld dir]]) refresh-projection))

      :select-book
      (-> st (assoc :selected-id arg) refresh-projection)

      :set-qv-field
      (-> st (assoc :qv-field (keyword arg)) refresh-projection)

      :calibre-url
      (handle-calibre-url st arg)

      ;; Core InterfaceActions
      :action/view
      (if-let [bid (or arg (:selected-id st))]
        (open-viewer st bid arg2)
        st)

      :action/edit-book
      (if-let [bid (or arg (:selected-id st))]
        (open-editor st bid)
        st)

      :action/edit-metadata
      (if-let [b (:selected-book st)]
        (assoc st :modal {:kind :edit-metadata :book-id (:id b)
                          :draft {:title (:title b)
                                  :authors (str/join " & " (:authors b))
                                  :tags (str/join ", " (:tags b))
                                  :series (or (:series b) "")
                                  :rating (:rating b)}})
        st)

      :modal/save-metadata
      (if-let [m (:modal st)]
        (let [d (:draft m)
              upd {:title (:title d)
                   :authors (mapv str/trim (remove str/blank? (str/split (str (:authors d)) #"&")))
                   :tags (mapv str/trim (remove str/blank? (str/split (str (:tags d)) #",")))
                   :series (when (seq (str/trim (str (:series d)))) (str/trim (str (:series d))))
                   :rating (or (:rating d) 0)}]
          (lib/set-fields! library (:book-id m) upd)
          (-> st (assoc :modal nil :status-msg "Metadata saved") refresh-projection))
        st)

      :modal/close
      (assoc st :modal nil)

      :action/polish
      (if-let [bid (or arg (:selected-id st))]
        (if-let [raw (lib/get-format-bytes library bid "EPUB")]
          (let [j (jobs/run-job! (:jobs st) (str "Polish #" bid)
                                 (fn [rep!]
                                   (rep! 0.4 "Smartening & pruning CSS")
                                   (let [r (plumber/polish-epub-bytes raw {:insert-jacket? true})]
                                     (lib/add-format! library bid "EPUB" (:bytes r))
                                     r)))]
            (-> st (assoc :status-msg (str "Polished book #" bid " (" (name (:status j)) ")")) refresh-projection))
          (assoc st :status-msg "Book has no EPUB format to polish"))
        st)

      :action/convert
      (if-let [bid (or arg (:selected-id st))]
        (let [b (lib/get-book library bid)
              in-f (or (first (:formats b)) "EPUB")
              out-f (or arg2 (if (= in-f "EPUB") "PDF" "EPUB"))
              raw (lib/get-format-bytes library bid in-f)]
          (if raw
            (let [j (jobs/run-job! (:jobs st) (str "Convert #" bid " " in-f "->" out-f)
                                   (fn [rep!]
                                     (let [r (plumber/convert-bytes in-f out-f raw {:on-progress rep!})]
                                       (lib/add-format! library bid out-f (:bytes r))
                                       r)))]
              (-> st (assoc :status-msg (str "Converted #" bid " to " out-f " (" (name (:status j)) ")")) refresh-projection))
            (assoc st :status-msg "No source format to convert")))
        st)

      :action/remove-books
      (if-let [bid (or arg (:selected-id st))]
        (do (lib/remove-books! library [bid])
            (-> st (assoc :status-msg (str "Moved book #" bid " to Trash")) refresh-projection))
        st)

      :action/mark-books
      (if-let [b (:selected-book st)]
        (do (lib/set-fields! library (:id b) {:marked (if (:marked b) nil "true")})
            (-> st (assoc :status-msg (if (:marked b) "Unmarked book" "Marked book")) refresh-projection))
        st)

      :action/ai-discuss
      (if-let [b (:selected-book st)]
        (let [q (or arg (str "Summarize the main themes of " (:title b)))
              r (ai/discuss-book library (:id b) q)]
          (assoc st :modal {:kind :ai :book-id (:id b) :question q :reply r}))
        st)

      :action/ai-cover
      (if-let [b (:selected-book st)]
        (let [svg (ai/generate-cover-svg b)]
          (lib/set-cover! library (:id b) svg {:media-type "image/svg+xml"})
          (-> st (assoc :status-msg (str "Generated cover for " (:title b))) refresh-projection))
        st)

      :action/cyoa
      (if-let [b (:selected-book st)]
        (assoc st :modal {:kind :cyoa :session (ai/start-cyoa b)})
        st)

      :cyoa/choose
      (if-let [sess (get-in st [:modal :session])]
        (assoc-in st [:modal :session] (ai/step-cyoa sess arg))
        st)

      :action/fts-modal
      (let [q (or arg "")
            hits (if (seq q) (lib/fts-search library q {:stemmed? true}) [])]
        (assoc st :modal {:kind :fts :query q :hits hits}))

      :action/jobs-modal
      (assoc st :modal {:kind :jobs :jobs (jobs/list-jobs (:jobs st))})

      :action/check-library
      (let [chk (lib/check-library library)]
        (assoc st :status-msg (str "Check Library: " (:blobs-checked chk) " blobs verified, ok=" (:ok chk))))

      ;; ── Viewer Events (6 docks + navigation + highlights + spoiler-safe AI) ─
      :viewer/close
      (-> st (assoc :screen :library) refresh-projection)

      :viewer/toggle-dock
      (update-in st [:viewer :docks (keyword arg)] not)

      :viewer/set-mode
      (assoc-in st [:viewer :mode] (keyword arg))

      :viewer/next-chapter
      (let [v (:viewer st)
            n (max 1 (count (get-in v [:oeb :spine])))
            nxt (min (dec n) (inc (:chapter-idx v)))]
        (when (:book-id v)
          (lib/set-last-read! library {:book-id (:book-id v) :format (:format v) :user "local"
                                       :device "desktop" :cfi (str "ch:" nxt) :pos-frac (double (/ nxt n))}))
        (assoc-in st [:viewer :chapter-idx] nxt))

      :viewer/prev-chapter
      (let [v (:viewer st)
            nxt (max 0 (dec (:chapter-idx v)))]
        (assoc-in st [:viewer :chapter-idx] nxt))

      :viewer/goto-chapter
      (assoc-in st [:viewer :chapter-idx] (max 0 (long arg)))

      :viewer/add-highlight
      (let [v (:viewer st)
            txt (str (or arg "Highlighted passage"))
            note (str (or arg2 ""))]
        (when (:book-id v)
          (lib/upsert-annotation! library {:book-id (:book-id v) :format (:format v)
                                           :type :highlight :user "local"
                                           :data {:highlighted-text txt :notes note :chapter (:chapter-idx v)}}))
        (assoc st :status-msg "Highlight saved to Datom"))

      :viewer/add-bookmark
      (let [v (:viewer st)
            title (str (or arg (str "Bookmark ch." (inc (:chapter-idx v)))))]
        (when (:book-id v)
          (lib/upsert-annotation! library {:book-id (:book-id v) :format (:format v)
                                           :type :bookmark :user "local"
                                           :data {:title title :chapter (:chapter-idx v)}}))
        (assoc st :status-msg (str "Bookmark saved: " title)))

      :viewer/search
      (let [v (:viewer st)
            q (str/lower-case (str (or arg "")))
            hits (if (str/blank? q)
                   []
                   (vec (keep-indexed
                         (fn [idx ch]
                           (let [txt (oeb/html->plain-text (:html ch))]
                             (when (str/includes? (str/lower-case txt) q)
                               {:chapter idx :title (:title ch) :snippet (subs txt 0 (min 120 (count txt)))})))
                         (get-in v [:oeb :spine]))))]
        (-> st (assoc-in [:viewer :search-q] (str (or arg ""))) (assoc-in [:viewer :search-hits] hits)))

      :viewer/toggle-tts
      (update-in st [:viewer :tts-playing?] not)

      :viewer/toggle-reference-mode
      (update-in st [:viewer :reference-mode?] not)

      :viewer/ask-ai
      (let [v (:viewer st)
            n (max 1 (count (get-in v [:oeb :spine])))
            pos (double (/ (inc (:chapter-idx v)) n))
            r (ai/discuss-book library (:book-id v) (str arg) {:max-pos-frac pos})]
        (assoc-in st [:viewer :ai-reply] r))

      ;; ── Editor Events (10 docks + edit + check-book + Multiverse checkpoints) ─
      :editor/close
      (-> st (assoc :screen :library) refresh-projection)

      :editor/toggle-dock
      (update-in st [:editor :docks (keyword arg)] not)

      :editor/select-file
      (let [href (str arg)
            ch (first (filter #(= href (:href %)) (get-in st [:editor :oeb :spine])))]
        (if ch
          (-> st (assoc-in [:editor :active-href] href) (assoc-in [:editor :buffer] (:html ch)))
          st))

      :editor/update-buffer
      (let [txt (str arg)
            href (get-in st [:editor :active-href])
            oeb1 (update-in (get-in st [:editor :oeb]) [:spine]
                            (fn [sp] (mapv #(if (= (:href %) href) (assoc % :html txt) %) sp)))]
        (-> st
            (assoc-in [:editor :buffer] txt)
            (assoc-in [:editor :oeb] oeb1)
            (assoc-in [:editor :dirty?] true)))

      :editor/checkpoint
      (let [ed (:editor st)
            cp {:id (str "cp-" (count (:checkpoints ed)))
                :label (or arg (str "Checkpoint #" (count (:checkpoints ed))))
                :at (store/now-ms)
                :oeb (:oeb ed)}]
        (-> st
            (update-in [:editor :checkpoints] conj cp)
            (assoc :status-msg (str "Saved checkpoint: " (:label cp)))))

      :editor/restore-checkpoint
      (let [cp (first (filter #(= arg (:id %)) (get-in st [:editor :checkpoints])))]
        (if cp
          (let [href (get-in st [:editor :active-href])
                ch (or (first (filter #(= href (:href %)) (get-in cp [:oeb :spine])))
                       (first (get-in cp [:oeb :spine])))]
            (-> st
                (assoc-in [:editor :oeb] (:oeb cp))
                (assoc-in [:editor :active-href] (:href ch))
                (assoc-in [:editor :buffer] (or (:html ch) ""))
                (assoc :status-msg (str "Restored checkpoint: " (:label cp)))))
          st))

      :editor/check-book
      (let [chk (epub/check-epub (get-in st [:editor :oeb]))]
        (-> st
            (assoc-in [:editor :check-report] chk)
            (assoc-in [:editor :docks :check-book] true)))

      :editor/save
      (let [ed (:editor st)
            raw (epub/oeb->epub-bytes (:oeb ed))]
        (lib/add-format! library (:book-id ed) "EPUB" raw)
        (-> st
            (assoc-in [:editor :dirty?] false)
            (assoc :status-msg "Saved EPUB changes to Datom blob store")
            refresh-projection))

      st)))
