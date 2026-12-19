(ns remarkable.atelier
  "Decluttered Companion Web / GUI / TUI Atelier for Enchant Paper & Bullet
   Journal, built 100% natively on `ui.render.portable` + durable Datom +
   O(Δ) Epistemic DBSP + `datom.world` speculative previews + Enchant Calibre.

   Zero raw HTML/JS template strings — one pure Enchant Hiccup view serves
   Web (live WebSocket DOM diffing), Desktop Wayland/GPU, and Terminal TUI!"
  (:require [clojure.string :as str]
            [remarkable.bujo :as bujo]
            [remarkable.rm-format :as rmf]
            [remarkable.store :as store]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

;; Reload-safe top-level state atom (reuses live session atom across REPL reloads)
(defonce STATE
  (or (when-let [s (live/current-session)] (when (= (:id s) :enchant-paper-atelier) (:state s)))
      (atom nil)))

;; ── Archival Paper Palette (APCA >= 75 Lc, matches Tablet `remarkable.eink`)

(def paper-css
  {:page      "#FAF8F4"
   :surface   "#F2EEE6"
   :ink       "#171615"
   :ink-soft  "#34322E"
   :muted     "#5C5851"
   :rule      "#D6D0C4"
   :rule-soft "#E6E1D7"
   :accent    "#223462"
   :accent-bg "#E6ECF6"
   :todo      "#9C4B18"
   :todo-bg   "#F7ECE3"
   :done      "#2F5B3F"
   :done-bg   "#E5EFE8"})

;; ── State Initialization & Event Reducer ─────────────────────────────────

(defn init-state
  ([store-h] (init-state store-h {}))
  ([store-h opts]
   {:store store-h
    :data-dir (:data-dir opts)
    :xochitl-dir (or (:xochitl-dir opts) (ec.sys/env "EC_RM_XOCHITL_DIR") "/home/root/.local/share/remarkable/xochitl")
    :tab :bujo
    :horizon :today
    :rapid-draft ""
    :rapid-prefix "• "
    :drop-draft ""
    :proposal nil
    :tame-expanded? false
    :toast nil
    :rev 0}))

(defn- bump [s]
  (update s :rev (fnil inc 0)))

(defn handle-event
  "Pure-ish event handler for the Portable Companion Atelier."
  [s ev]
  (let [st (:store s)
        op (if (vector? ev) (first ev) ev)]
    (case op
      :set-tab
      (assoc s :tab (second ev) :toast nil)

      :set-horizon
      (assoc s :horizon (second ev))

      :set-rapid-draft
      (assoc s :rapid-draft (str (or (second ev) "")))

      :set-rapid-prefix
      (let [pfx (second ev)
            cur (str/trim (or (:rapid-draft s) ""))
            stripped (str/replace cur #"^([•\-–o○h♡*!])\s+" "")]
        (assoc s :rapid-prefix pfx :rapid-draft (str pfx stripped)))

      :submit-rapid
      (let [raw (str/trim (or (:rapid-draft s) ""))]
        (if (str/blank? raw)
          s
          (let [added (bujo/rapid-add! st raw (if (= (:horizon s) :all) :today (:horizon s)) "Sanctuary")]
            (-> s
                (assoc :rapid-draft "" :toast (str "Logged " (:bujo/id added) " (" (bujo/signifier added) ")"))
                bump))))

      :bujo-cycle
      (let [b (bujo/cycle-state! st (second ev))]
        (-> s (assoc :toast (when b (str (:bujo/id b) " → " (bujo/signifier b)))) bump))

      :bujo-top3
      (do (bujo/toggle-top3! st (second ev))
          (bump s))

      :bujo-migrate
      (let [b (bujo/migrate-bullet! st (second ev))]
        (-> s (assoc :toast (when b (str "Migrated " (:bujo/id b) " → " (name (:bujo/horizon b))))) bump))

      :toggle-tame
      (update s :tame-expanded? not)

      :tame-act
      (let [[_ bid decision] ev]
        (bujo/tame-act! st bid decision)
        (-> s (assoc :toast (str "T.A.M.E. " bid " → " (name decision))) bump))

      :set-drop-draft
      (assoc s :drop-draft (str (or (second ev) "")))

      :prepare-drop
      (let [zone (second ev)
            text (str/trim (or (:drop-draft s) ""))]
        (if (str/blank? text)
          (assoc s :toast "Write or paste a thought first.")
          (let [prop (bujo/prepare-drop st zone text {:use-ai? (bujo/ai-available?)})]
            (assoc s :proposal prop :toast (str "Previewed " (name zone) " in datom.world sandbox")))))

      :cancel-drop
      (assoc s :proposal nil)

      :commit-drop
      (if-let [prop (:proposal s)]
        (let [res (bujo/commit-drop! st prop)]
          (-> s
              (assoc :proposal nil
                     :drop-draft ""
                     :tab (case (:zone prop) :interbeing :interbeing :bujo :bujo :drops)
                     :toast (str "Committed to " (name (:zone res)) " Datom"))
              bump))
        s)

      :generate-prism-pdf
      (let [pid (second ev)
            db (store/db st)
            eid (store/resolve-eid db :prism/id pid)]
        (if-not eid
          s
          (let [sess (store/entity-map db eid)
                slug (-> (or (:prism/title sess) pid)
                         str/lower-case
                         (str/replace #"[^a-z0-9]+" "-")
                         (str/replace #"^-|-$" ""))
                fname (str (if (str/blank? slug) pid slug) ".pdf")
                pdf-dir (str (or (:data-dir s) "/tmp/enchant-paper") "/pdfs")
                _ (ec.io.files/mkdir-p pdf-dir)
                dest (str pdf-dir "/" fname)
                _ (rmf/generate-brief-pdf! (:prism/title sess) (:prism/brief sess) dest)]
            (store/transact! st [{:db/id eid :prism/id pid :prism/status :done
                                  :prism/pdf-name fname :prism/pdf-path dest :prism/pdf-read? false}])
            (-> s (assoc :toast (str "Generated Calibre PDF: " fname)) bump))))

      :clear-toast
      (assoc s :toast nil)

      s)))

;; ── Decluttered Portable Hiccup Views ────────────────────────────────────

(defn- pill-btn [key active? label ev]
  [:button {:key key
            :on-click ev
            :style {:padding "6px 14px"
                    :border-radius 999
                    :border (str "1px solid " (if active? (:accent paper-css) (:rule paper-css)))
                    :background (if active? (:accent-bg paper-css) (:page paper-css))
                    :color (if active? (:accent paper-css) (:ink paper-css))
                    :font-weight (if active? 600 400)
                    :cursor :pointer}}
   label])

(defn- render-header [s vm]
  [:header {:key :atelier-header
            :style {:display :flex :justify-content :space-between :align-items :center
                    :padding "14px 28px" :border-bottom (str "1px solid " (:rule paper-css))
                    :background (:surface paper-css)}}
   [:div {:style {:display :flex :align-items :baseline :gap 14}}
    [:strong {:style {:font-size 20 :font-family "Georgia, serif" :color (:ink paper-css)}}
     "Enchant Paper"]
    [:span {:style {:font-size 13 :color (:muted paper-css)}}
     (str (:done-count vm) "/" (:total-actions vm) " done"
          (when (pos? (:tame-count vm)) (str " · " (:tame-count vm) " T.A.M.E.")))]]
   [:nav {:style {:display :flex :gap 8}}
    (pill-btn :nav-bujo       (= (:tab s) :bujo)       "Bullet Journal" [:set-tab :bujo])
    (pill-btn :nav-drops      (= (:tab s) :drops)      "Drop Zones"     [:set-tab :drops])
    (pill-btn :nav-interbeing (= (:tab s) :interbeing) "Interbeing"     [:set-tab :interbeing])
    (pill-btn :nav-library    (= (:tab s) :library)    "Library"        [:set-tab :library])]])

(defn- render-bujo-row [b top3?]
  (let [bid (:bujo/id b)
        sig (bujo/signifier b)
        done? (or (= (:bujo/state b) :done) (= (:bujo/state b) :irrelevant))]
    [:div {:key (str "bujo-" bid)
           :style {:display :flex :align-items :center :justify-content :space-between :gap 12
                   :padding "10px 14px"
                   :border-bottom (str "1px solid " (:rule-soft paper-css))
                   :border-left (if top3? (str "3px solid " (:accent paper-css)) "3px solid transparent")
                   :opacity (if done? 0.58 1.0)}}
     [:div {:style {:display :flex :align-items :center :gap 12 :flex 1}}
      [:button {:key (str "sig-" bid)
                :on-click [:bujo-cycle bid]
                :title "Tap to cycle • × > < ~"
                :style {:width 34 :height 34 :border-radius 8
                        :border (str "1px solid " (:rule paper-css))
                        :background (:surface paper-css)
                        :font-family "ui-monospace, monospace" :font-size 17 :font-weight 700
                        :color (if (= (:bujo/state b) :done) (:done paper-css) (:ink paper-css))
                        :cursor :pointer}}
       sig]
      [:div {:style {:display :flex :flex-direction :column :gap 2}}
       [:span {:style {:font-family "Georgia, serif" :font-size 16 :color (:ink paper-css)
                       :text-decoration (if (= (:bujo/state b) :irrelevant) "line-through" "none")}}
        (:bujo/text b)]
       [:span {:style {:font-size 12 :color (:muted paper-css)}}
        (str bid " · " (name (:bujo/horizon b)) " · " (:bujo/collection b)
             (when (pos? (or (:bujo/age-days b) 0)) (str " · " (:bujo/age-days b) "d")))]]]
     [:div {:style {:display :flex :gap 6}}
      [:button {:key (str "star-" bid) :on-click [:bujo-top3 bid]
                :title "Toggle * Top 3"
                :style {:padding "4px 9px" :border-radius 6
                        :border (str "1px solid " (:rule paper-css))
                        :background (if (= (:bujo/priority b) :top3) (:todo-bg paper-css) (:page paper-css))
                        :color (if (= (:bujo/priority b) :top3) (:todo paper-css) (:muted paper-css))
                        :cursor :pointer}}
       "*"]
      [:button {:key (str "mig-" bid) :on-click [:bujo-migrate bid]
                :title "Migrate to next horizon"
                :style {:padding "4px 9px" :border-radius 6
                        :border (str "1px solid " (:rule paper-css))
                        :background (:page paper-css) :color (:muted paper-css) :cursor :pointer}}
       ">"]]]))

(defn- render-bujo-tab [s vm]
  [:section {:key :tab-bujo :style {:max-width 860 :margin "0 auto" :padding "22px 24px"
                                    :display :flex :flex-direction :column :gap 18}}
   ;; Horizon pills
   [:div {:style {:display :flex :justify-content :space-between :align-items :center :flex-wrap :wrap :gap 8}}
    [:div {:style {:display :flex :gap 6}}
     (for [h bujo/horizons]
       (pill-btn (str "hz-" (name h)) (= (:horizon s) h) (get bujo/horizon-labels h) [:set-horizon h]))]
    (when (pos? (:tame-count vm))
      [:button {:key :btn-tame-toggle :on-click [:toggle-tame]
                :style {:padding "6px 12px" :border-radius 8
                        :border (str "1px solid " (:todo paper-css))
                        :background (:todo-bg paper-css) :color (:todo paper-css)
                        :font-weight 600 :cursor :pointer}}
       (str "✦ T.A.M.E. (" (:tame-count vm) " stale)")])]

   ;; Gentle inline T.A.M.E. review strip (only when expanded)
   (when (and (:tame-expanded? s) (seq (:tame-pressure vm)))
     [:div {:key :tame-panel
            :style {:padding "14px 16px" :border-radius 10
                    :border (str "1px solid " (:todo paper-css)) :background (:todo-bg paper-css)
                    :display :flex :flex-direction :column :gap 10}}
      [:strong {:style {:color (:todo paper-css) :font-size 14}}
       "T.A.M.E. Reflection — Tidy · Acknowledge · Migrate · Enact"]
      (for [it (:tame-pressure vm)]
        [:div {:key (str "tame-" (:id it))
               :style {:display :flex :justify-content :space-between :align-items :center :gap 10
                       :padding "8px 10px" :border-radius 8 :background (:page paper-css)}}
         [:span {:style {:font-family "Georgia, serif" :font-size 15}}
          (str (:id it) " (" (:age-days it) "d): " (:text it))]
         [:div {:style {:display :flex :gap 6}}
          [:button {:on-click [:tame-act (:id it) :done]} "× Done"]
          [:button {:on-click [:tame-act (:id it) :keep]} "• Today"]
          [:button {:on-click [:tame-act (:id it) :weekly]} "> Week"]
          [:button {:on-click [:tame-act (:id it) :drop]} "~ Drop"]]])])

   ;; Keyboard-first 1-second Rapid Log bar
   [:div {:key :rapid-bar
          :style {:display :flex :flex-direction :column :gap 8
                  :padding "12px 14px" :border-radius 10
                  :border (str "1px solid " (:rule paper-css)) :background (:surface paper-css)}}
    [:div {:style {:display :flex :gap 8 :align-items :center}}
     [:input {:key :rapid-input
              :value (:rapid-draft s)
              :placeholder "Rapid log… (* top3 · - note · o event · h mood · @week · #Tag)"
              :on-change [:set-rapid-draft]
              :style {:flex 1 :padding "10px 12px" :border-radius 8
                      :border (str "1px solid " (:rule paper-css)) :background (:page paper-css)
                      :font-family "Georgia, serif" :font-size 16 :color (:ink paper-css)}}]
     [:button {:key :btn-rapid-add :on-click [:submit-rapid]
               :style {:padding "10px 18px" :border-radius 8 :border "none"
                       :background (:accent paper-css) :color "#FFFFFF" :font-weight 600 :cursor :pointer}}
      "Log"]]
    [:div {:style {:display :flex :gap 6 :align-items :center :font-size 12 :color (:muted paper-css)}}
     [:span "Quick signifier:"]
     (for [[pfx lbl] [["• " "• Action"] ["* " "* Top 3"] ["- " "– Note"] ["o " "○ Event"] ["h " "♡ Mood"]]]
       [:button {:key (str "pfx-" pfx) :on-click [:set-rapid-prefix pfx]
                 :style {:padding "3px 9px" :border-radius 6
                         :border (str "1px solid " (:rule paper-css)) :background (:page paper-css)
                         :font-size 12 :cursor :pointer}}
        lbl])]]

   ;; Top-3 Focus Band + Rapid Log List
   (when (seq (:top3 vm))
     [:div {:key :top3-list :style {:display :flex :flex-direction :column}}
      [:span {:style {:font-size 12 :text-transform :uppercase :letter-spacing "0.08em"
                      :color (:accent paper-css) :margin-bottom 4}}
       "Top 3 Focus"]
      (for [b (:top3 vm)] (render-bujo-row b true))])

   [:div {:key :bujo-list :style {:display :flex :flex-direction :column}}
    (if (empty? (:all-items vm))
      [:p {:style {:font-family "Georgia, serif" :font-style :italic :color (:muted paper-css)}}
       "Quiet page. Rapid-log a thought above."]
      (for [b (:items vm)] (render-bujo-row b false)))]])

(defn- render-drops-tab [s]
  (let [prisms (sort-by :prism/created > (store/entities-with (store/db (:store s)) :prism/id))
        prop (:proposal s)
        spec (:speculation prop)]
    [:section {:key :tab-drops :style {:max-width 880 :margin "0 auto" :padding "22px 24px"
                                       :display :flex :flex-direction :column :gap 18}}
     [:div {:style {:display :flex :flex-direction :column :gap 10}}
      [:strong {:style {:font-family "Georgia, serif" :font-size 22}} "Pre-Drop Zones"]
      [:span {:style {:font-size 13 :color (:muted paper-css)}}
       "Write or paste any thought, then preview its exact datom.world blast radius before confirming."]
      [:textarea {:key :drop-input :value (:drop-draft s) :rows 4
                  :placeholder "Drop a task, research question for Prism, or philosophical seed for Interbeing…"
                  :on-change [:set-drop-draft]
                  :style {:width "100%" :padding 12 :border-radius 10
                          :border (str "1px solid " (:rule paper-css)) :background (:page paper-css)
                          :font-family "Georgia, serif" :font-size 15}}]
      [:div {:style {:display :flex :gap 10}}
       [:button {:key :drop-prism :on-click [:prepare-drop :prism]
                 :style {:flex 1 :padding "12px 14px" :border-radius 10
                         :border (str "1.5px solid " (:accent paper-css)) :background (:accent-bg paper-css)
                         :color (:accent paper-css) :font-weight 600 :cursor :pointer}}
        "1. Prism · Agent -> PDF"]
       [:button {:key :drop-bujo :on-click [:prepare-drop :bujo]
                 :style {:flex 1 :padding "12px 14px" :border-radius 10
                         :border (str "1.5px solid " (:todo paper-css)) :background (:todo-bg paper-css)
                         :color (:todo paper-css) :font-weight 600 :cursor :pointer}}
        "2. Bullet Journal"]
       [:button {:key :drop-inter :on-click [:prepare-drop :interbeing]
                 :style {:flex 1 :padding "12px 14px" :border-radius 10
                         :border (str "1.5px solid " (:done paper-css)) :background (:done-bg paper-css)
                         :color (:done paper-css) :font-weight 600 :cursor :pointer}}
        "3. Interbeing Graph"]]]

     ;; Human Gate with `datom.world/speculate` Forward Blast Radius
     (when prop
       [:div {:key :human-gate
              :style {:padding 16 :border-radius 12 :border (str "2px solid " (:accent paper-css))
                      :background (:surface paper-css) :display :flex :flex-direction :column :gap 10}}
        [:div {:style {:display :flex :justify-content :space-between :align-items :center}}
         [:strong (str "Human Gate · " (str/upper-case (name (:zone prop))))]
         [:span {:style {:font-size 12 :padding "3px 10px" :border-radius 999
                         :background (if (:safe? spec) (:done-bg paper-css) (:todo-bg paper-css))
                         :color (if (:safe? spec) (:done paper-css) (:todo paper-css))}}
          (str "datom.world sandbox: +" (:total-added spec) " / -" (:total-removed spec)
               " · " (:views-affected spec) " view(s) affected")]]
        [:div {:style {:font-family "Georgia, serif" :font-size 15}}
         (or (:title prop) (:text prop) (:selection prop))]
        (when (:koan prop)
          [:div {:style {:font-style :italic :color (:done paper-css) :font-size 13}}
           (str "Koan: " (:koan prop))])
        [:div {:style {:display :flex :gap 8 :justify-content :flex-end}}
         [:button {:key :btn-cancel-drop :on-click [:cancel-drop]} "Cancel"]
         [:button {:key :btn-commit-drop :on-click [:commit-drop]
                   :style {:padding "8px 16px" :border-radius 8 :border "none"
                           :background (:accent paper-css) :color "#FFFFFF" :font-weight 600 :cursor :pointer}}
          "Confirm & Commit"]]])

     ;; Linked Prism Sessions & Calibre PDF Generation
     (when (seq prisms)
       [:div {:key :prism-list :style {:display :flex :flex-direction :column :gap 8}}
        [:strong {:style {:font-size 14 :color (:muted paper-css)}} "Linked Prism Sessions"]
        (for [p prisms]
          [:div {:key (:prism/id p)
                 :style {:padding "10px 14px" :border-radius 10 :border (str "1px solid " (:rule paper-css))
                         :display :flex :justify-content :space-between :align-items :center}}
           [:div
            [:strong (str (:prism/id p) " · " (:prism/title p))]
            [:div {:style {:font-size 12 :color (:muted paper-css)}}
             (str (name (:prism/status p)) " · " (:prism/workflow p)
                  (when-not (str/blank? (:prism/pdf-name p)) (str " · PDF: " (:prism/pdf-name p))))]]
           (when (str/blank? (or (:prism/pdf-name p) ""))
             [:button {:key (str "pdf-" (:prism/id p))
                       :on-click [:generate-prism-pdf (:prism/id p)]}
              "Build Calibre PDF"])])])]))

(defn- render-interbeing-tab [s vm]
  (let [ded (:deductions vm)
        nodes (sort-by :graph/id (store/entities-with (store/db (:store s)) :graph/id))]
    [:section {:key :tab-interbeing :style {:max-width 880 :margin "0 auto" :padding "22px 24px"
                                            :display :flex :flex-direction :column :gap 16}}
     [:strong {:style {:font-family "Georgia, serif" :font-size 22}}
      "Interbeing · O(Δ) Epistemic Deductions"]
     [:div {:style {:display :grid :grid-template-columns "1fr 1fr" :gap 12}}
      [:div {:style {:padding 14 :border-radius 10 :border (str "1px solid " (:rule paper-css)) :background (:surface paper-css)}}
       [:strong {:style {:color (:done paper-css)}} (str "2-Hop Bridges (" (count (:bridges ded)) ")")]
       (for [b (take 5 (:bridges ded))]
         [:div {:key (str (:a b) "-" (:b b) "-" (:via b)) :style {:margin-top 6 :font-size 13}}
          (str (:a-title b) " ↔ " (:b-title b) " (via " (:via b) ")")])]
      [:div {:style {:padding 14 :border-radius 10 :border (str "1px solid " (:rule paper-css)) :background (:todo-bg paper-css)}}
       [:strong {:style {:color (:todo paper-css)}} (str "Held Paradoxes (" (count (:paradoxes ded)) ")")]
       (for [p (take 5 (:paradoxes ded))]
         [:div {:key (str (:a p) "-" (:b p)) :style {:margin-top 6 :font-size 13}}
          (str (:a-title p) " ⇄ " (:b-title p) " [" (:rel p) " · held open]")])]
      [:div {:style {:padding 14 :border-radius 10 :border (str "1px solid " (:rule paper-css)) :background (:accent-bg paper-css)}}
       [:strong {:style {:color (:accent paper-css)}} (str "Story Echoes (" (count (:story-echoes ded)) ")")]
       (for [e (take 5 (:story-echoes ded))]
         [:div {:key (str (:story e) "-" (:insight e) "-" (:motif e)) :style {:margin-top 6 :font-size 13}}
          (str (:story-title e) " ← " (:insight-title e) " (" (:motif e) ")")])]
      [:div {:style {:padding 14 :border-radius 10 :border (str "1px solid " (:rule paper-css)) :background (:page paper-css)}}
       [:strong (str "Open Triad Gaps (" (count (:triad-gaps ded)) ")")]
       (for [g (take 5 (:triad-gaps ded))]
         [:div {:key (str (:a g) "-" (:c g)) :style {:margin-top 6 :font-size 13}}
          (str (:a-title g) " ? " (:c-title g) " (via " (:via-title g) ")")])]]
     [:div {:style {:display :flex :flex-direction :column :gap 8}}
      [:strong {:style {:font-size 14 :color (:muted paper-css)}} (str "Thoughts & Story Seeds (" (count nodes) ")")]
      (for [n nodes]
        [:div {:key (:graph/id n) :style {:padding "10px 14px" :border-bottom (str "1px solid " (:rule-soft paper-css))}}
         [:strong (str (:graph/id n) " · " (:graph/title n))]
         [:div {:style {:font-size 12 :color (:muted paper-css)}}
          (str (name (:graph/kind n)) " · " (:graph/domain n) " · " (name (:graph/stance n)) " · " (:graph/motifs n))]
         [:p {:style {:margin "4px 0 0" :font-family "Georgia, serif" :font-size 14}} (:graph/text n)]])]]))

(defn- render-library-tab [s]
  (let [xdocs (rmf/scan-xochitl-library (:xochitl-dir s))
        pdfs (filterv #(not (str/blank? (or (:prism/pdf-name %) "")))
                      (store/entities-with (store/db (:store s)) :prism/id))]
    [:section {:key :tab-library :style {:max-width 860 :margin "0 auto" :padding "22px 24px"
                                         :display :flex :flex-direction :column :gap 16}}
     [:strong {:style {:font-family "Georgia, serif" :font-size 22}}
      "Unified Library · Xochitl & Calibre PDFs"]
     [:div {:style {:display :flex :flex-direction :column :gap 8}}
      [:strong {:style {:font-size 14 :color (:muted paper-css)}}
       (str "Reading List PDFs (" (count pdfs) ")")]
      (if (empty? pdfs)
        [:span {:style {:font-size 13 :color (:muted paper-css)}}
         "Generate a PDF from any Prism Drop Zone to add it here."]
        (for [p pdfs]
          [:div {:key (:prism/id p) :style {:padding "10px 14px" :border (str "1px solid " (:rule paper-css)) :border-radius 8}}
           [:strong (:prism/pdf-name p)]
           [:div {:style {:font-size 12 :color (:muted paper-css)}} (:prism/pdf-path p)]]))]
     [:div {:style {:display :flex :flex-direction :column :gap 8}}
      [:strong {:style {:font-size 14 :color (:muted paper-css)}}
       (str "Xochitl Native Documents (" (count xdocs) ")")]
      (if (empty? xdocs)
        [:span {:style {:font-size 13 :color (:muted paper-css)}}
         (str "Point EC_RM_XOCHITL_DIR to a tablet backup or run on reMarkable (" (:xochitl-dir s) ").")]
        (for [d (take 20 xdocs)]
          [:div {:key (:id d) :style {:padding "8px 12px" :border-bottom (str "1px solid " (:rule-soft paper-css))}}
           [:strong (:title d)]
           [:span {:style {:margin-left 10 :font-size 12 :color (:muted paper-css)}}
            (str (str/upper-case (name (:format d))) " · " (:pages d) "p")]]))]]))

(defn screen
  "Top-level Portable Hiccup view for Enchant Paper Atelier."
  [s _target]
  (let [vm (bujo/view-model (:store s) (or (:horizon s) :today))]
    [:div {:key :atelier-root
           :style {:min-height "100vh" :background (:page paper-css) :color (:ink paper-css)
                   :font-family "ui-sans-serif, system-ui, sans-serif"}}
     (render-header s vm)
     (case (:tab s)
       :bujo       (render-bujo-tab s vm)
       :drops      (render-drops-tab s)
       :interbeing (render-interbeing-tab s vm)
       :library    (render-library-tab s)
       (render-bujo-tab s vm))
     (when-let [msg (:toast s)]
       [:div {:key :toast :on-click [:clear-toast]
              :style {:position :fixed :bottom 16 :right 20 :padding "9px 16px" :border-radius 999
                      :background (:ink paper-css) :color (:page paper-css) :font-size 13 :cursor :pointer}}
        msg])]))

(defn app-spec []
  {:id :enchant-paper-atelier
   :ns 'remarkable.atelier
   :title "Enchant Paper Atelier"
   :state-atom STATE
   :view (fn [s] (screen s (or (:ui/target s) :web)))
   :on-event (fn [s ev] (handle-event s ev))})

(defn start!
  "Launch Enchant Paper Atelier on `:web`, `:gui`, or `:tui` via `ui.render.portable`."
  [opts]
  (let [data-dir (or (:data-dir opts) (str (or (ec.sys/env "HOME") "/tmp") "/.local/share/enchant-paper"))
        st (or (:store opts) (store/open! data-dir))]
    (reset! STATE (init-state st (assoc opts :data-dir data-dir)))
    (portable/run! (app-spec) (merge {:target :web :port 8788} opts))))
