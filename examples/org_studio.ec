;; examples/org_studio.ec — Minimal Portable Org-Mode Editor with Live Preview.
;;
;; Written ONCE in pure Enchant Hiccup + Loom Parts & Motifs (`ec.ui.parts` /
;; `ec.ui.motifs`), freely movable across:
;;   ./bin/ec run examples/org_studio.ec -- --target gui --repl-port 7888
;;   ./bin/ec run examples/org_studio.ec -- --target tui --repl-port 7888
;;   ./bin/ec run examples/org_studio.ec -- --target web --port 4040 --repl-port 7888
;;   ./bin/ec run examples/org_studio.ec -- --target gui --file notes.org --repl-port 7888
;;
;; 100% REPL-driven (`gui/*` auto-aliased in the REPL):
;;   (gui/screenshot "/tmp/shot.png")
;;   (gui/click! :btn-cmd)
;;   (gui/type! "* TODO Try this\n")
;;   (gui/theme! :reactor)
;;   (defn brand-title [] "Enchant Live!")
(ns org-studio
  (:require [clojure.string  :as str]
            [ec.ui.layout    :as layout]
            [ec.ui.live      :as live]
            [ec.ui.motifs    :as motifs]
            [ec.ui.parts     :as p]
            [ec.ui.portable  :as portable]))

;; ── Sample Org-Mode Documents ───────────────────────────────────────────────

(def sample-welcome
  (str "#+title: Enchant Org Studio\n"
       "#+author: Portable Hiccup across GUI / TUI / Web\n\n"
       "* DONE Boot Vulkan SPIR-V + Wayland client\n"
       "One Hiccup tree rendered across GPU, interactive TUI, and Web.\n"
       "- [X] Shared Flexbox layout engine\n"
       "- [X] Loom perceptual themes (Loom / Ledger / Reactor)\n"
       "- [ ] Click this checkbox in the preview!\n\n"
       "* TODO Try live REPL mutation\n"
       "Click Eval Live below or eval in the bottom REPL bar:\n\n"
       "#+begin_src enchant\n"
       "(swap! STATE assoc :theme :reactor)\n"
       "#+end_src\n\n"
       "** Notes\n"
       "#+begin_quote\n"
       "Eval in REPL -> immediate UI update. Zero restart, zero hot-reload.\n"
       "#+end_quote\n"))

(def sample-tasks
  (str "#+title: Sprint Roadmap\n"
       "#+author: Portable Loom + Enchant Native\n\n"
       "* DONE Design Loom perceptual paint ladder\n"
       "- [X] 4.5:1 contrast floor for every tone\n"
       "- [X] Surface depth step-down\n\n"
       "* TODO Build Org-mode folding & agenda\n"
       "- [X] Click heading fold buttons (v / >)\n"
       "- [X] Filter preview by All / TODO / DONE\n"
       "- [ ] Add scheduled dates & agenda view\n\n"
       "* TODO Add FreeType / HarfBuzz glyph atlas\n"
       "#+begin_src enchant\n"
       "(+ 100 20 8)\n"
       "#+end_src\n"))

;; ── Pure-Enchant Org-Mode Parser ────────────────────────────────────────────

(defn- count-leading-stars [s]
  (let [n (count s)]
    (loop [i 0]
      (if (and (< i n) (= (subs s i (inc i)) "*"))
        (recur (inc i))
        i))))

(defn parse-org
  "Parse an Org-mode string into `{:meta {...} :blocks [...] :headings [...] :stats {...}}`."
  [src]
  (let [lines (layout/split-lines src)
        n     (count lines)]
    (loop [i 0 meta {} blocks [] headings [] cur-sec nil todos 0 dones 0 checks-done 0 checks-tot 0]
      (if (>= i n)
        {:meta meta
         :blocks blocks
         :headings headings
         :stats {:lines n
                 :words (count (remove str/blank? (str/split (str (or src "")) " ")))
                 :headings (count headings)
                 :todos todos
                 :dones dones
                 :checks-done checks-done
                 :checks-total checks-tot}}
        (let [ln  (nth lines i)
              tr  (str/trim ln)
              low (str/lower-case tr)]
          (cond
            (empty? tr)
            (recur (inc i) meta blocks headings cur-sec todos dones checks-done checks-tot)

            (str/starts-with? low "#+title:")
            (recur (inc i) (assoc meta :title (str/trim (subs tr 8)))
                   blocks headings cur-sec todos dones checks-done checks-tot)

            (str/starts-with? low "#+author:")
            (recur (inc i) (assoc meta :author (str/trim (subs tr 9)))
                   blocks headings cur-sec todos dones checks-done checks-tot)

            (str/starts-with? low "#+begin_src")
            (let [lang (let [r (str/trim (subs tr 11))] (if (empty? r) "text" r))
                  end-res (loop [j (inc i) acc []]
                            (if (>= j n)
                              [j acc]
                              (if (str/starts-with? (str/lower-case (str/trim (nth lines j))) "#+end_src")
                                [(inc j) acc]
                                (recur (inc j) (conj acc (nth lines j))))))]
              (recur (first end-res) meta
                     (conj blocks {:type :src :line i :section cur-sec :lang lang
                                   :code (str/join "\n" (second end-res))})
                     headings cur-sec todos dones checks-done checks-tot))

            (str/starts-with? low "#+begin_quote")
            (let [end-res (loop [j (inc i) acc []]
                            (if (>= j n)
                              [j acc]
                              (if (str/starts-with? (str/lower-case (str/trim (nth lines j))) "#+end_quote")
                                [(inc j) acc]
                                (recur (inc j) (conj acc (nth lines j))))))]
              (recur (first end-res) meta
                     (conj blocks {:type :quote :line i :section cur-sec
                                   :text (str/join "\n" (second end-res))})
                     headings cur-sec todos dones checks-done checks-tot))

            (str/starts-with? tr "-----")
            (recur (inc i) meta (conj blocks {:type :hr :line i :section cur-sec})
                   headings cur-sec todos dones checks-done checks-tot)

            (and (str/starts-with? ln "*")
                 (let [st (count-leading-stars ln)]
                   (and (< st (count ln)) (= (subs ln st (inc st)) " "))))
            (let [lvl  (count-leading-stars ln)
                  rest (str/trim (subs ln (inc lvl)))
                  todo (cond
                         (str/starts-with? rest "TODO ") "TODO"
                         (str/starts-with? rest "DONE ") "DONE"
                         :else nil)
                  ttl  (if todo (str/trim (subs rest 5)) rest)
                  h    {:type :heading :line i :level lvl :todo todo :title ttl :section i}]
              (recur (inc i) meta (conj blocks h) (conj headings h) i
                     (if (= todo "TODO") (inc todos) todos)
                     (if (= todo "DONE") (inc dones) dones)
                     checks-done checks-tot))

            (or (str/starts-with? tr "- [ ] ")
                (str/starts-with? tr "- [X] ")
                (str/starts-with? tr "- [x] "))
            (let [done? (not (str/starts-with? tr "- [ ] "))
                  txt   (subs tr 6)]
              (recur (inc i) meta
                     (conj blocks {:type :check :line i :section cur-sec :checked? done? :text txt})
                     headings cur-sec todos dones
                     (if done? (inc checks-done) checks-done)
                     (inc checks-tot)))

            (or (str/starts-with? tr "- ") (str/starts-with? tr "+ "))
            (recur (inc i) meta
                   (conj blocks {:type :bullet :line i :section cur-sec :text (subs tr 2)})
                   headings cur-sec todos dones checks-done checks-tot)

            :else
            (recur (inc i) meta
                   (conj blocks {:type :para :line i :section cur-sec :text tr})
                   headings cur-sec todos dones checks-done checks-tot)))))))

;; ── Bidirectional Source Mutations (Preview Clicks -> Exact Org Source Edits) ─

(defn toggle-todo-line
  "Cycle `TODO` <-> `DONE` on line `line-idx` directly inside the Org source."
  [src line-idx]
  (let [lines (layout/split-lines src)]
    (if (and (>= line-idx 0) (< line-idx (count lines)))
      (let [ln   (nth lines line-idx)
            lvl  (count-leading-stars ln)
            rest (if (< lvl (count ln)) (str/trim (subs ln lvl)) "")
            stars (apply str (repeat (max 1 lvl) "*"))
            nxt  (cond
                   (str/starts-with? rest "TODO ") (str stars " DONE " (subs rest 5))
                   (str/starts-with? rest "DONE ") (str stars " TODO " (subs rest 5))
                   :else (str stars " TODO " rest))]
        (str/join "\n" (assoc lines line-idx nxt)))
      src)))

(defn toggle-check-line
  "Toggle `- [ ]` <-> `- [X]` on line `line-idx` directly inside the Org source."
  [src line-idx]
  (let [lines (layout/split-lines src)]
    (if (and (>= line-idx 0) (< line-idx (count lines)))
      (let [ln  (nth lines line-idx)
            nxt (cond
                  (str/includes? ln "- [ ] ") (str/replace ln "- [ ] " "- [X] ")
                  (str/includes? ln "- [X] ") (str/replace ln "- [X] " "- [ ] ")
                  (str/includes? ln "- [x] ") (str/replace ln "- [x] " "- [ ] ")
                  :else ln)]
        (str/join "\n" (assoc lines line-idx nxt)))
      src)))

(defn mark-all-todos-done [src]
  (-> (str (or src ""))
      (str/replace "* TODO " "* DONE ")
      (str/replace "- [ ] " "- [X] ")))

;; ── Live REPL-Addressable State & Overridable View Helpers ──────────────────

(def STATE
  (or (when-let [s (live/current-session)]
        (when (= (:id s) :org-studio) (:state s)))
      (atom {:src sample-welcome
             :saved-src sample-welcome
             :file-path nil
             :save-msg nil
             :doc-id :welcome
             :mode :split
             :filter :all
             :folded #{}
             :theme :loom
             :style :modern
             :palette/open? false
             :palette/query ""
             :palette/cursor 0
             :repl/expr "(gui/theme! :reactor)"
             :repl/last nil
             :block-results {}})))

;; Redefine live in the REPL (`(defn brand-title [] "...")`) for instant update!
(defn brand-title [] "Org Studio")

(defn- cycle-theme [cur]
  (case cur :loom :ledger :ledger :reactor :loom))

(defn- cycle-mode [cur]
  (case cur :split :edit :edit :preview :split))

(defn commands-list []
  [{:key :ins-h1     :group "Insert" :label "Insert Heading (*)"        :hint "Append heading"   :term [:editor/append "\n* New Section\n"]}
   {:key :ins-todo   :group "Insert" :label "Insert TODO Item"          :hint "Append TODO"      :term [:editor/append "\n* TODO Ship portable UI\n- [ ] Verify GPU/TUI/Web\n"]}
   {:key :ins-code   :group "Insert" :label "Insert Enchant Code Block" :hint "Executable src"   :term [:editor/append "\n#+begin_src enchant\n(+ 40 2)\n#+end_src\n"]}
   {:key :file-save  :group "File"   :label "Save Org Document"         :hint "Ctrl-S"           :term [:file/save]}
   {:key :flt-all    :group "Filter" :label "Filter: Show All Blocks"   :hint "Reset filter"     :term [:filter/set :all]}
   {:key :flt-todo   :group "Filter" :label "Filter: Open TODOs Only"   :hint "Focus open tasks" :term [:filter/set :todo]}
   {:key :flt-done   :group "Filter" :label "Filter: Completed Only"    :hint "Review done"      :term [:filter/set :done]}
   {:key :mode-split :group "View"   :label "Layout: Split View"        :hint "Editor + Preview" :term [:mode/set :split]}
   {:key :mode-edit  :group "View"   :label "Layout: Editor Only"       :hint "Focus writing"    :term [:mode/set :edit]}
   {:key :mode-prev  :group "View"   :label "Layout: Preview Only"      :hint "Reading mode"     :term [:mode/set :preview]}
   {:key :th-loom    :group "Theme"  :label "Theme: Loom (Dark)"        :hint "Zinc dark"        :term [:theme/set :loom]}
   {:key :th-ledger  :group "Theme"  :label "Theme: Ledger (Light)"     :hint "Zinc light"       :term [:theme/set :ledger]}
   {:key :th-reactor :group "Theme"  :label "Theme: Reactor (Cyber)"    :hint "Neon phosphor"    :term [:theme/set :reactor]}
   {:key :st-modern  :group "Style"  :label "Style: Modern"             :hint "shadcn + TrueType" :term [:style/set :modern]}
   {:key :st-retro   :group "Style"  :label "Style: Retro (8x8 Pixel)"  :hint "Bitmap + SPIR-V"  :term [:style/set :retro]}
   {:key :done-all   :group "Org"    :label "Mark All TODOs Done"       :hint "Complete all"     :term [:org/done-all]}
   {:key :unfold-all :group "Org"    :label "Expand All Folded Sections" :hint "Unfold headings" :term [:org/unfold-all]}
   {:key :doc-tasks  :group "Sample" :label "Load Sprint Roadmap"       :hint "Sample doc"       :term [:doc/load :tasks]}
   {:key :doc-welc   :group "Sample" :label "Load Welcome Guide"        :hint "Sample doc"       :term [:doc/load :welcome]}])

;; ── Pure Event Reducer ──────────────────────────────────────────────────────

(defn on-event [state ev]
  (let [tag (if (vector? ev) (first ev) ev)
        arg (when (and (vector? ev) (> (count ev) 1)) (second ev))]
    (case tag
      :editor/set    (assoc state :src (str (or arg "")) :save-msg nil)
      :editor/append (assoc state :src (str (:src state) arg) :save-msg nil :palette/open? false)
      :editor/goto-line
      (let [line-idx arg
            folded   (or (:folded state) #{})]
        (assoc state
               :active-line line-idx
               :folded (disj folded line-idx)))

      :org/toggle-todo  (assoc state :src (toggle-todo-line (:src state) arg) :save-msg nil)
      :org/toggle-check (assoc state :src (toggle-check-line (:src state) arg) :save-msg nil)
      :org/toggle-fold
      (let [f (or (:folded state) #{})]
        (assoc state :folded (if (contains? f arg) (disj f arg) (conj f arg))))
      :org/unfold-all (assoc state :folded #{} :palette/open? false)
      :org/done-all   (assoc state :src (mark-all-todos-done (:src state)) :save-msg nil :palette/open? false)

      :file/save
      (let [path (or (:file-path state) "/tmp/enchant_org_studio.org")]
        (try
          (ec.fs/write path (str (or (:src state) "")))
          (assoc state :file-path path :saved-src (:src state)
                 :save-msg (str "Saved " path) :palette/open? false)
          (catch e
            (assoc state :save-msg (str "Save error: " e) :palette/open? false))))

      :file/open
      (let [path (str arg)]
        (try
          (let [content (ec.fs/read path)]
            (assoc state :file-path path :src content :saved-src content
                   :folded #{} :block-results {} :save-msg (str "Opened " path)
                   :palette/open? false))
          (catch e
            (assoc state :save-msg (str "Open error: " e) :palette/open? false))))

      :org/eval-block
      (let [line-idx arg
            code     (nth ev 2 "")
            sess     (live/current-session)
            res      (if sess
                       (live/eval-code! sess code)
                       (try {:ok true :text (pr-str (eval (read-string (str "(do " code "\n)"))))}
                            (catch e {:ok false :text (str e)})))]
        (let [latest (if sess @(:state sess) state)]
          (assoc-in latest [:block-results line-idx] res)))

      :filter/set  (assoc state :filter (or arg :all) :palette/open? false)
      :mode/set    (assoc state :mode arg :palette/open? false)
      :mode/cycle  (assoc state :mode (cycle-mode (:mode state)))
      :theme/set   (assoc state :theme arg :palette/open? false)
      :theme/cycle (assoc state :theme (cycle-theme (:theme state)))
      :style/set   (assoc state :style arg :palette/open? false)
      :style/toggle (assoc state :style (if (= (:style state) :retro) :modern :retro))

      :doc/load
      (let [src (if (= arg :tasks) sample-tasks sample-welcome)]
        (assoc state
               :doc-id arg
               :file-path nil
               :src src
               :saved-src src
               :save-msg nil
               :folded #{}
               :block-results {}
               :palette/open? false))

      :palette/toggle (assoc state :palette/open? (not (:palette/open? state)) :palette/query "" :palette/cursor 0)
      :palette/close  (assoc state :palette/open? false)
      :palette/query  (assoc state :palette/query (str (or arg "")) :palette/cursor 0)
      :palette/move
      (let [filtered (motifs/filter-commands (commands-list) (:palette/query state))
            n        (count filtered)]
        (if (zero? n)
          state
          (assoc state :palette/cursor (mod (+ (or (:palette/cursor state) 0) (or arg 1) n) n))))
      :palette/run-selected
      (let [filtered (motifs/filter-commands (commands-list) (:palette/query state))
            n        (count filtered)]
        (if (zero? n)
          (assoc state :palette/open? false)
          (let [idx (max 0 (min (dec n) (or (:palette/cursor state) 0)))
                cmd (nth filtered idx)]
            (on-event (assoc state :palette/open? false) (:term cmd)))))

      :repl/set-expr (assoc state :repl/expr (str (or arg "")))
      :repl/eval
      (let [sess (live/current-session)
            expr (:repl/expr state)
            res  (if sess
                   (live/eval-code! sess expr)
                   (try {:ok true :text (pr-str (eval (read-string (str "(do " expr "\n)"))))}
                        (catch e {:ok false :text (str e)})))]
        (let [latest (if sess @(:state sess) state)]
          (assoc latest :repl/last res)))

      state)))

;; ── Portable Hiccup View (Loom Parts + Motifs -> GUI / TUI / Web) ───────────

(defn- visible-blocks [blocks folded flt]
  (let [fset (or folded #{})]
    (vec (filter (fn [b]
                   (let [folded-out? (and (not= (:type b) :heading)
                                          (some? (:section b))
                                          (contains? fset (:section b)))
                         flt-ok? (case (or flt :all)
                                   :todo (or (and (= (:type b) :heading) (= (:todo b) "TODO"))
                                             (and (= (:type b) :check) (not (:checked? b))))
                                   :done (or (and (= (:type b) :heading) (= (:todo b) "DONE"))
                                             (and (= (:type b) :check) (:checked? b)))
                                   true)]
                     (and (not folded-out?) flt-ok?)))
                 blocks))))

(defn- render-org-block [b folded block-results]
  (case (:type b)
    :heading
    (let [lvl     (:level b)
          ty      (case lvl 1 :title 2 :heading :body)
          todo    (:todo b)
          folded? (contains? (or folded #{}) (:line b))
          tone    (cond (= todo "TODO") :warning (= todo "DONE") :success :else :accent)]
      [:row {:key (keyword (str "h-" (:line b)))
             :look [:row :align-center {:gap :tight :pad [:hair :none]}]}
       (p/disclosure {:key (keyword (str "fold-" (:line b)))
                      :open? (not folded?)
                      :on-click [:org/toggle-fold (:line b)]})
       (when todo
         (p/button {:key (keyword (str "todo-" (:line b)))
                    :tone tone :weight :soft
                    :on-click [:org/toggle-todo (:line b)]}
                   todo))
       [:span {:look {:type ty :ink :text :grow true}}
        (str (:title b)
             (when folded? " …"))]])

    :check
    (p/check {:key (keyword (str "chk-" (:line b)))
              :checked? (:checked? b)
              :label (:text b)
              :on-click [:org/toggle-check (:line b)]})

    :bullet
    [:row {:look [:row {:gap :tight}]}
     [:span {:look {:ink :accent :inline true}} "*"]
     [:span {:look {:type :body :ink :text :grow true}} (:text b)]]

    :src
    (p/code-block {:lang (:lang b)
                   :run-key (keyword (str "run-" (:line b)))
                   :on-run (when (= (:lang b) "enchant")
                             [:org/eval-block (:line b) (:code b)])
                   :result (get block-results (:line b))}
                  (:code b))

    :quote
    [:div {:data-part "blockquote"
           :look [:stack {:surface :sunken :border :subtle :radius :control :pad [:tight :related]}]}
     [:span {:look {:type :body :ink :text-2}} (:text b)]]

    :hr
    (p/divider)

    :para
    [:p {:look {:type :body :ink :text-2}} (:text b)]

    nil))

(defn view
  "Pure portable Hiccup view of the Org-Mode Studio.
   Redefine `(defn view [s] ...)` live in the REPL for instant UI updates!"
  [state]
  (let [parsed   (parse-org (:src state))
        meta-doc (:meta parsed)
        stats    (:stats parsed)
        tot-work (+ (:todos stats) (:dones stats) (:checks-total stats))
        done-wk  (+ (:dones stats) (:checks-done stats))
        dirty?   (not= (:src state) (:saved-src state))
        target-s (str/upper-case (name (or (:ui/target state) :tui)))
        vis-blks (visible-blocks (:blocks parsed) (:folded state) (:filter state))

        ;; Left Pane: Interactive Org Editor
        editor-pane
        (p/panel {:key :editor-panel}
          (p/spread
            (p/cluster {:gap :tight}
              (p/badge {:tone :neutral :weight :outline} "ORG")
              [:span {:look {:type :heading :ink :text :inline true}}
               (or (:file-path state) "Source")]
              (when dirty?
                (p/badge {:tone :warning :weight :soft} "*")))
            (p/cluster {:gap :hair}
              (p/button {:key :btn-h1 :variant :outline
                         :on-click [:editor/append "\n* New Heading\n"]} "+*")
              (p/button {:key :btn-todo :variant :outline
                         :on-click [:editor/append "\n* TODO Task\n- [ ] Step 1\n"]} "+TODO")
              (p/button {:key :btn-src :variant :outline
                         :on-click [:editor/append "\n#+begin_src enchant\n(+ 1 2)\n#+end_src\n"]} "+Src")
              (p/button {:key :btn-save :variant (if dirty? :primary :outline)
                         :on-click [:file/save]} "Save")))
          [:textarea {:key :org-editor
                      :id "org-editor"
                      :syntax :org
                      :value (:src state)
                      :rows 14
                      :on-input [:editor/set]}]
          (p/spread
            [:span {:look {:type :mono-label :ink :text-3 :inline true}}
             (or (:save-msg state)
                 (str (:lines stats) "L | " (:words stats) "W | " (:headings stats) "H"))]
            [:span {:look {:type :mono-label :ink :text-3 :inline true}}
             "Ctrl-K Cmds | Ctrl-S Save | Ctrl-Z Undo"]))

        ;; Right Pane: Live Rendered Org Preview (folding, filter, clickable TODOs/checks & Eval Live!)
        preview-pane
        (p/panel {:key :preview-panel}
          (p/spread
            (p/cluster {:gap :tight}
              (p/badge {:tone :neutral :weight :outline} "PREVIEW")
              [:span {:look {:type :heading :ink :text :inline true}}
               (or (:title meta-doc) "Untitled")])
            (p/cluster {:gap :tight}
              (p/segmented {:key :flt
                            :value (or (:filter state) :all)
                            :options [[:all "All"] [:todo "TODO"] [:done "DONE"]]
                            :on-pick (fn [v] [:filter/set v])})
              (when (pos? tot-work)
                (p/progress {:value done-wk :max tot-work :width 8 :bar-w 48 :tone :accent
                             :caption (str done-wk "/" tot-work)}))))
          (when (:author meta-doc)
            [:span {:look {:type :small :ink :text-3}} (:author meta-doc)])
          (p/divider)
          (into (p/scroll-pane {:key :preview-scroll})
                (if (empty? vis-blks)
                  [[:span {:look {:type :small :ink :text-3 :pad :tight}}
                    "No items match the current filter."]]
                  (mapv (fn [b] (render-org-block b (:folded state) (:block-results state)))
                        vis-blks))))]

    ;; Root Application Shell
    [:div {:key :app-root
           :look [:stack {:gap :tight :pad :tight :surface :base :grow true}]}
     ;; 1. Top Loom Bar
     (p/bar
       (p/cluster {:gap :tight}
         (p/badge {:tone :neutral :weight :soft} target-s)
         [:span {:look {:type :heading :ink :text :inline true}} (brand-title)]
         (p/segmented {:key :doc
                       :value (:doc-id state)
                       :options [[:welcome "Welcome"] [:tasks "Tasks"]]
                       :on-pick (fn [v] [:doc/load v])}))
       (p/cluster {:gap :tight}
         (p/segmented {:key :mode
                       :value (:mode state)
                       :options [[:split "Split"] [:edit "Edit"] [:preview "Preview"]]
                       :on-pick (fn [v] [:mode/set v])})
         (p/segmented {:key :theme
                       :value (:theme state)
                       :options [[:loom "Loom"] [:ledger "Ledger"] [:reactor "Reactor"]]
                       :on-pick (fn [v] [:theme/set v])})
         (p/segmented {:key :style
                       :value (or (:style state) :modern)
                       :options [[:modern "Modern"] [:retro "Retro"]]
                       :on-pick (fn [v] [:style/set v])})
         (motifs/history-bar {:cursor (:history/cursor state) :count (:history/count state)})
         (p/button {:key :btn-cmd :variant :outline :on-click [:palette/toggle]}
                   "Cmds")))

     ;; 2. Heading Outline Strip (Loom Browse Motif)
     (motifs/outline-strip {} (:headings parsed))

     ;; 3. Command Palette Overlay (Loom Command Motif, Ctrl-K)
     (motifs/command-palette
       {:open?    (:palette/open? state)
        :query    (:palette/query state)
        :cursor   (:palette/cursor state)
        :commands (commands-list)
        :on-query [:palette/query]
        :on-close [:palette/close]})

     ;; 4. Split-Pane Editor + Live Preview (Loom Peek Motif)
     (motifs/split-peek {:mode (:mode state)} editor-pane preview-pane)

     ;; 5. Live In-App Enchant REPL Strip (immediate eval -> instant UI update!)
     (motifs/repl-bar {:expr (:repl/expr state) :last-result (:repl/last state)})]))

;; ── App Specification & CLI Entry Point ─────────────────────────────────────

(defn app-spec []
  {:id :org-studio
   :ns 'org-studio
   :title (brand-title)
   :state-atom STATE
   :initial-focus :org-editor
   :view (fn [s] (view s))
   :on-event (fn [s ev] (on-event s ev))})

(defn start!
  "REPL helper: `(org-studio/start! {:target :web :port 4040 :non-blocking true})`."
  [opts]
  (when-let [fp (:file opts)]
    (when (ec.fs/exists? fp)
      (let [txt (ec.fs/read fp)]
        (swap! STATE assoc :file-path fp :src txt :saved-src txt :save-msg (str "Opened " fp)))))
  (portable/run! (app-spec) opts))

(when-not (or (= "1" (ec.sys/env "ORG_STUDIO_LIBRARY"))
              (some? (live/current-session)))
  (let [cli-args (or (ec.sys/argv) [])
        opts     (portable/parse-cli-args cli-args)]
    (start! opts)))
