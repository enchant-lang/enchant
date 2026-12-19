(ns calibre.ui.views
  "Portable Enchant UI views for Enchant Calibre (Desktop Wayland/GPU, Web, TUI):
   - Main Library Manager (Toolbar, VL tabs, Search Bar, Tag Browser, Table/Grid/
     Bookshelf/Cover-Browser, Quickview, Book Details, Status Bar + 7 toggles)
   - E-Book & PDF Viewer (6 docks, Paged/Flow/PDF canvas, highlights, TTS, AI)
   - E-Book Editor (10 docks, code buffer, live preview, Check Book, checkpoints)"
  (:require [clojure.string :as str]
            [calibre.db.library :as lib]
            [calibre.formats.oeb :as oeb]))

(defn- stars [rating]
  (let [n (quot (or rating 0) 2)]
    (if (pos? n) (apply str (repeat n "★")) "—")))

(defn- render-toolbar [st]
  [:div {:key :toolbar :style {:display :flex :gap 8 :padding "6px 12px" :border-bottom "1px solid #272d3d"}}
   [:button {:key :btn-view    :on-click [:action/view]} "View (V)"]
   [:button {:key :btn-meta    :on-click [:action/edit-metadata]} "Edit Metadata (E)"]
   [:button {:key :btn-convert :on-click [:action/convert]} "Convert (C)"]
   [:button {:key :btn-polish  :on-click [:action/polish]} "Polish (P)"]
   [:button {:key :btn-edit    :on-click [:action/edit-book]} "Edit Book (T)"]
   [:button {:key :btn-fts     :on-click [:action/fts-modal ""]} "Full-Text Search"]
   [:button {:key :btn-ai      :on-click [:action/ai-discuss]} "Ask AI"]
   [:button {:key :btn-cover   :on-click [:action/ai-cover]} "AI Cover"]
   [:button {:key :btn-cyoa    :on-click [:action/cyoa]} "CYOA"]
   [:button {:key :btn-check   :on-click [:action/check-library]} "Check Library"]
   [:button {:key :btn-remove  :on-click [:action/remove-books]} "Remove (Del)"]])

(defn- render-search-bar [st]
  [:div {:key :search-bar :style {:display :flex :gap 8 :padding "6px 12px" :align-items :center}}
   [:span "VL:"]
   [:button {:key :vl-all :on-click [:set-vl nil]} (if (nil? (:active-vl st)) "[All Books]" "All Books")]
   (for [[vl-name _] (:virtual-libraries st)]
     [:button {:key (str "vl-" vl-name) :on-click [:set-vl vl-name]}
      (if (= vl-name (:active-vl st)) (str "[" vl-name "]") vl-name)])
   [:input {:key :search-input :value (:search-query st)
            :placeholder "Search (author:, tags:=, rating:>=4, ~?=\"semantic\")"
            :on-change [:set-search]}]
   [:button {:key :btn-clear :on-click [:clear-filters]} "Clear"]])

(defn- render-tag-browser [st]
  (let [tb (:tag-browser st)]
    [:aside {:key :tag-browser :style {:width 220 :padding 10 :border-right "1px solid #272d3d"}}
     [:h3 "Tag Browser"]
     (for [cat [:authors :series :tags :formats :publisher :languages]]
       (when-let [items (seq (get tb cat))]
         [:div {:key (str "tb-" (name cat)) :style {:margin-bottom 10}}
          [:strong (str/capitalize (name cat))]
          [:ul {:style {:list-style :none :padding-left 6 :margin "4px 0"}}
           (for [it (take 25 items)]
             (let [fmode (get-in st [:tb-filters [cat (:name it)]])
                   pfx   (case fmode :include "+ " :exclude "- " "")]
               [:li {:key (str (name cat) "-" (:name it))}
                [:button {:on-click [:toggle-tb-filter cat (:name it)]}
                 (str pfx (:name it) " (" (:count it) ")" (when (:has-note? it) " [N]"))]]))]]))]))

(defn- render-book-table [st]
  [:div {:key :book-table :style {:flex 1 :overflow :auto :padding 8}}
   [:table {:style {:width "100%"}}
    [:thead
     [:tr
      [:th [:button {:on-click [:sort-by :title]} "Title"]]
      [:th [:button {:on-click [:sort-by :authors]} "Authors"]]
      [:th [:button {:on-click [:sort-by :series]} "Series"]]
      [:th [:button {:on-click [:sort-by :rating]} "Rating"]]
      [:th [:button {:on-click [:sort-by :pages]} "Pages"]]
      [:th [:button {:on-click [:sort-by :formats]} "Formats"]]
      [:th "Tags"]]]
    [:tbody
     (for [b (:books st)]
       [:tr {:key (str "row-" (:id b))
             :data-selected (= (:id b) (:selected-id st))
             :on-click [:select-book (:id b)]}
        [:td (str (when (:marked b) "★ ") (:title b))]
        [:td (str/join " & " (:authors b))]
        [:td (if (:series b) (str (:series b) " [" (:series-index b) "]") "")]
        [:td (stars (:rating b))]
        [:td (str (or (:pages b) 0))]
        [:td (str/join ", " (:formats b))]
        [:td (str/join ", " (:tags b))]])]]])

(defn- render-cover-grid [st]
  [:div {:key :cover-grid :style {:flex 1 :display :grid :gap 12 :padding 12}}
   (for [b (:books st)]
     [:div {:key (str "grid-" (:id b)) :on-click [:select-book (:id b)]
            :style {:border "1px solid #272d3d" :padding 10 :border-radius 8}}
      [:strong (:title b)]
      [:div (str/join ", " (:authors b))]
      [:div (str (stars (:rating b)) " · " (str/join "/" (:formats b)))]])])

(defn- render-bookshelf [st]
  [:div {:key :bookshelf-view :style {:flex 1 :display :flex :gap 6 :padding 16 :align-items :flex-end}}
   (for [b (:books st)]
     (let [w (max 28 (min 68 (+ 24 (long (* 6 (Math/log (+ 2 (or (:pages b) 150))))))))]
       [:div {:key (str "spine-" (:id b)) :on-click [:select-book (:id b)]
              :style {:width w :height 180 :padding 6 :border "1px solid #444" :border-radius 4}}
        [:span (:title b)]]))])

(defn- render-book-details [st]
  (let [b (:selected-book st)]
    [:aside {:key :book-details :style {:width 300 :padding 12 :border-left "1px solid #272d3d"}}
     (if-not b
       [:p "Select a book to inspect details."]
       [:div
        [:h2 (:title b)]
        [:p (str "By " (str/join " & " (:authors b)))]
        (when (:series b) [:p (str "Series: " (:series b) " #" (:series-index b))])
        [:p (str "Rating: " (stars (:rating b)) " · Pages: " (:pages b))]
        [:p (str "Formats: " (str/join ", " (:formats b)))]
        (when (seq (:tags b)) [:p (str "Tags: " (str/join ", " (:tags b)))])
        (when (seq (:identifiers b))
          [:p (str "IDs: " (str/join ", " (map (fn [[k v]] (str k ":" v)) (:identifiers b))))])
        [:div (oeb/html->plain-text (:comments b))]
        [:div {:style {:display :flex :gap 6 :margin-top 10}}
         [:button {:on-click [:action/view (:id b)]} "Open Reader"]
         [:button {:on-click [:action/edit-book (:id b)]} "Edit EPUB"]]])]))

(defn- render-status-bar [st]
  (let [p (:panels st)]
    [:footer {:key :status-bar :style {:display :flex :justify-content :space-between :padding "6px 12px" :border-top "1px solid #272d3d"}}
     [:span (str (count (:books st)) " books · " (:status-msg st))]
     [:div {:style {:display :flex :gap 6}}
      [:button {:key :btn-jobs :on-click [:action/jobs-modal]} (str "Jobs (" (count @(:order (:jobs st))) ")")]
      [:button {:key :tog-sb :on-click [:toggle-panel :sb]} (str "Search" (when (:sb p) "*"))]
      [:button {:key :tog-tb :on-click [:toggle-panel :tb]} (str "Tags" (when (:tb p) "*"))]
      [:button {:key :tog-cb :on-click [:toggle-panel :cb]} (str "CoverFlow" (when (:cb p) "*"))]
      [:button {:key :tog-bs :on-click [:toggle-panel :bs]} (str "Bookshelf" (when (:bs p) "*"))]
      [:button {:key :tog-gv :on-click [:toggle-panel :gv]} (str "Grid" (when (:gv p) "*"))]
      [:button {:key :tog-qv :on-click [:toggle-panel :qv]} (str "Quickview" (when (:qv p) "*"))]
      [:button {:key :tog-bd :on-click [:toggle-panel :bd]} (str "Details" (when (:bd p) "*"))]]]))

;; ── Viewer & Editor Screens ─────────────────────────────────────────────────

(defn- render-viewer-screen [st]
  (let [v (:viewer st)
        sp (get-in v [:oeb :spine])
        ch (nth sp (:chapter-idx v) nil)
        docks (:docks v)]
    [:div {:key :viewer-screen :style {:display :flex :flex-direction :column :height "100vh"}}
     [:header {:style {:display :flex :gap 8 :padding "8px 12px" :border-bottom "1px solid #272d3d"}}
      [:button {:key :v-back :on-click [:viewer/close]} "← Library"]
      [:strong (str (get-in v [:oeb :meta :title]) " [" (:format v) "]")]
      [:button {:on-click [:viewer/toggle-dock :toc]} "ToC"]
      [:button {:on-click [:viewer/toggle-dock :search]} "Search"]
      [:button {:on-click [:viewer/toggle-dock :bookmarks]} "Bookmarks"]
      [:button {:on-click [:viewer/toggle-dock :highlights]} "Highlights"]
      [:button {:on-click [:viewer/toggle-dock :lookup]} "Lookup"]
      [:button {:on-click [:viewer/toggle-dock :inspector]} "Inspector"]
      [:button {:on-click [:viewer/toggle-tts]} (if (:tts-playing? v) "Stop TTS" "Read Aloud")]
      [:button {:on-click [:viewer/toggle-reference-mode]} (if (:reference-mode? v) "RefMode ON" "RefMode")]
      [:button {:on-click [:viewer/prev-chapter]} "Prev"]
      [:button {:on-click [:viewer/next-chapter]} "Next"]]
     [:div {:style {:display :flex :flex 1 :min-height 0}}
      (when (:toc docks)
        [:aside {:key :v-dock-toc :style {:width 220 :padding 10 :border-right "1px solid #272d3d"}}
         [:h4 "Table of Contents"]
         (for [[idx item] (map-indexed vector sp)]
           [:button {:key (str "toc-" idx) :on-click [:viewer/goto-chapter idx]} (:title item)])])
      [:main {:key :v-canvas :style {:flex 1 :padding 24 :overflow :auto}}
       [:h2 (or (:title ch) "Chapter")]
       [:div (oeb/html->plain-text (or (:html ch) ""))]]
      (when (:highlights docks)
        [:aside {:key :v-dock-hl :style {:width 240 :padding 10 :border-left "1px solid #272d3d"}}
         [:h4 "Highlights & Bookmarks"]
         (for [a (lib/list-annotations (:library st) {:book-id (:book-id v)})]
           [:div {:key (:uuid a)} (str "[" (name (:type a)) "] " (:searchable a))])])]
     [:footer {:style {:padding "6px 12px" :border-top "1px solid #272d3d"}}
      (str "Mode: " (name (:mode v)) " · Section " (inc (:chapter-idx v)) "/" (max 1 (count sp)))]]))

(defn- render-editor-screen [st]
  (let [ed (:editor st)
        docks (:docks ed)
        sp (get-in ed [:oeb :spine])]
    [:div {:key :editor-screen :style {:display :flex :flex-direction :column :height "100vh"}}
     [:header {:style {:display :flex :gap 8 :padding "8px 12px" :border-bottom "1px solid #272d3d"}}
      [:button {:key :e-back :on-click [:editor/close]} "← Library"]
      [:strong (str "Edit Book: " (get-in ed [:oeb :meta :title]) (when (:dirty? ed) " *"))]
      [:button {:on-click [:editor/checkpoint "Manual checkpoint"]} "Checkpoint"]
      [:button {:on-click [:editor/check-book]} "Check Book"]
      [:button {:on-click [:editor/save]} "Save EPUB"]
      [:button {:on-click [:editor/toggle-dock :preview]} "Preview"]
      [:button {:on-click [:editor/toggle-dock :live-css]} "Live CSS"]
      [:button {:on-click [:editor/toggle-dock :checkpoints]} "Checkpoints"]]
     [:div {:style {:display :flex :flex 1 :min-height 0}}
      (when (:files docks)
        [:aside {:key :e-dock-files :style {:width 200 :padding 10 :border-right "1px solid #272d3d"}}
         [:h4 "Files"]
         (for [ch sp]
           [:button {:key (:href ch) :on-click [:editor/select-file (:href ch)]} (:href ch)])])
      [:main {:key :e-code :style {:flex 1 :padding 12}}
       [:textarea {:value (:buffer ed) :on-change [:editor/update-buffer]}]]
      (when (:preview docks)
        [:aside {:key :e-dock-preview :style {:width 320 :padding 12 :border-left "1px solid #272d3d"}}
         [:h4 "Live Preview"]
         [:div (oeb/html->plain-text (:buffer ed))]])]]))

(defn screen
  "Top-level pure view projection `(state, target) -> Hiccup`."
  ([st] (screen st :gui))
  ([st _target]
   (case (:screen st)
     :viewer (render-viewer-screen st)
     :editor (render-editor-screen st)
     (let [p (:panels st)]
       [:div {:key :calibre-root :style {:display :flex :flex-direction :column :height "100vh"}}
        (render-toolbar st)
        (when (:sb p) (render-search-bar st))
        [:div {:style {:display :flex :flex 1 :min-height 0}}
         (when (:tb p) (render-tag-browser st))
         (case (:view-mode st)
           :grid      (render-cover-grid st)
           :bookshelf (render-bookshelf st)
           (render-book-table st))
         (when (:bd p) (render-book-details st))]
        (when (:qv p)
          [:section {:key :quickview-dock :style {:padding 8 :border-top "1px solid #272d3d"}}
           [:strong (str "Quickview (" (name (:qv-field st)) "): " (count (:quickview-books st)) " books")]])
        (render-status-bar st)]))))
