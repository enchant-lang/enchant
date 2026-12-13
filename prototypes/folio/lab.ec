(ns lab
  (:require [clojure.string :as str]
            [ui.render.session :as live]
            [enchant.editor.parts :as ui]
            [enchant.editor.view :as view]
            [ec.dev.source.history :as hist]
            [enchant.editor.views :as views]
            [enchant.editor :as ed]
            [ec.dev.source.syntax :as sx]
            [ui.components :as p]
            [ui.patterns :as motif]
            [enchant.notebook :as f]))

(ec.sys/load-file (ec.sys/env "FOLIO_EDITOR"))

(def path (or (ec.sys/env "FOLIO_FILE") "prototypes/folio/journey.ec.org"))
(def filename (last (str/split path #"/")))
(def sample (ec.io.fs/read path))
(ec.sys/load-file "prototypes/folio/lesson.ec.org")

(defn action [label term primary]
  (p/toolbar-action {:key (keyword (str (name (first term)) "-" (second term)))
                     :primary? primary :on-click term} label))

(defn context-lines [doc c]
  (let [prev (last (take-while #(< (:from %) (:from c)) (:cells doc)))
        heading (last (:path c))
        start (max (or (:to prev) 0) (if heading (inc (:from heading)) 0))]
    (subvec (:lines doc) start (:from c))))

(defn passage [s doc c]
  (let [selected (= (:id s) (:id c))
        path (:path c) heading (last path)
        body (context-lines doc c)]
    (p/element :card {:key (keyword (str "cell-" (:from c)))}
      (p/element :spread
        (p/element :cluster
          (p/fold-toggle {:key (keyword (str "fold-" (:from c))) :open? (not (contains? (:folds s) (:id c)))
                          :on-click [:fold (:id c)]})
          (p/element :heading (or (:title heading) (:id c))))
        (action (str (if selected "Resume " "Edit ") (:id c)) [:focus (:id c)] selected))
      (if (contains? (:folds s) (:id c))
        (p/element :caption (str "Line " (inc (:code-from c)) " · " (str/join ", " (:defs c))))
        (p/element :stack
          (p/element :prose (str/join " " body))
          (p/element :source-block (:code c)))))))

(defn notebook [s doc]
  (let [impact (when (= :impact (:lens s)) (f/impact doc (:id s)))
        visible (if (= :impact (:lens s)) (keep #(f/cell doc %) (mapcat identity impact)) (:cells doc))]
    (p/element :workspace-pane {:key :notebook}
      (p/element :spread
        (p/heading-text 2 filename)
        (p/segmented {:key :lens :value (:lens s)
                      :options [[:read "Read"] [:impact "Impact"] [:source "Source"]]
                      :on-pick (fn [v] [:lens v])}))
      (if (= :source (:lens s))
        (p/element :source-field {:key :source :id "source" :syntax :org :rows 25
                                  :aria-label "Notebook source" :value (:source s) :on-input [:source]})
        (p/element :scroll-pane {:key :reading}
          (when (= :impact (:lens s))
            (p/element :card
              (p/element :caption "Possible readers by symbol mention")
              (p/element :heading (str/join "  →  " (map #(str/join " + " %) impact)))))
          (into (p/element :stack) (mapv #(passage s doc %) visible)))))))

(defn current-doc [s]
  (or (:draft s) (:base s)))

(defn focus [s id]
  (let [doc (current-doc s) c (f/cell doc id)]
    (if (or (nil? c) (and (not= id (:id s)) (some? (:editor s)) (ed/dirty? (:editor s))))
      (assoc s :notice "Review or undo the current edit before switching cells.")
      (if (and (= id (:id s)) (or (= (:basis doc) (:basis (:base s))) (ed/dirty? (:editor s)))) (assoc s :page :editor :notice nil)
        (assoc s :base doc :draft nil :links (f/impact doc id) :id id :editor (assoc (ed/init (:code c) nil) :document-buffer? true)
               :page :editor :notice nil :tour nil :recording nil)))))

(defn fresh []
  (let [doc (f/document sample) first-cell (first (:cells doc))]
    (if first-cell (focus {:source sample :base doc :lens :read :folds #{}} (:id first-cell))
      (throw (ex-info "Choose an Org document with an Enchant cell" {:path path})))))
(def STATE
  (or (when-let [session (live/current-session)]
        (when (= :enchant-edit (:id session)) (:state session)))
      (atom (fresh))))

(defn seek [s n]
  (let [tour (:tour s)
        st (reduce (fn [st step] (ed/handle-event st [:ed/run (:command step)]))
                   (:origin tour) (take n (:script tour)))]
    (assoc s :editor st :tour (assoc tour :at n))))

(defn play-recording [s]
  (let [origin (:origin (:recording s)) script (:steps (:recording s))
        run (f/replay {:id (:id s) :code (:src origin)} script)]
    (seek (assoc s :recording nil :tour {:script script :restore (:editor s) :origin origin :run run})
          (or (:first-failure run) 1))))

(defn capture [s before after]
  ;; A recorded step must replay exactly as a command from the previous state.
  ;; Mouse selections, typing and prefixed counts may not have that property.
  (let [cmd (:last-cmd after)
        known (some #(= cmd %) f/commands)]
    (if (and known (= (f/observe after) (f/observe (ed/handle-event before [:ed/run cmd]))))
      (update-in s [:recording :steps] conj
                 {:command cmd :expect (select-keys (f/observe after) [:source :selection])
                  :hint (:doc (get ed/by-id cmd))})
      (assoc s :recording nil :notice "Recording stopped. This move needs more than a single structural command."))))

(defn rehearse [s fault?]
  (let [script (if fault? (assoc-in lesson/lesson [3 :expect :selection] "(* 2 km)") lesson/lesson)
        origin (:editor s)
        run (f/replay {:id (:id s) :code (:src origin)} script)]
    (seek (assoc s :tour {:script script :restore origin :origin (ed/select-span origin [0 (count (:src origin))])
                          :run run}) (or (:first-failure run) 1))))

(defn proposed [s]
  (let [st (:editor s)]
    (f/proposal (:base s) (:id s)
                {:verdict (cond (not (:balanced (f/observe st))) :refuted
                                (:tour s) (get-in s [:tour :run :verdict])
                                :else :balanced)
                 :final {:source (:src st)}})))

(defn accept [s]
  (let [result (f/apply-indexed (current-doc s) (:source s) (proposed s))
        st (:editor s)]
    (if (:error result) (assoc s :notice (:error result))
      (let [doc (f/refresh (current-doc s) (:source result))]
        (assoc s :source (:source result) :base doc :draft nil :links (f/impact doc (:id s))
             :editor (assoc st :saved-src (:src st) :saved-hash (hist/digest (:src st))
                               :views (views/mark-saved (:views st)))
             :page :editor :tour nil :recording nil :notice "Kept in the practice copy. Press u to undo.")))))

(declare event)
(defn event [s ev]
  (let [[tag x] (if (vector? ev) ev [ev nil])]
    (case tag
      :viewport (assoc s :viewport x)
      :keys (reduce (fn [state k] (event state [:ed/key k])) s x)
      :lens (assoc s :lens x)
      :page (if (and (= x :editor) (:draft s) (not (ed/dirty? (:editor s))))
              (focus s (if (f/cell (current-doc s) (:id s)) (:id s)
                         (:id (first (:cells (current-doc s))))))
              (assoc s :page x :notice nil))
      :fold (update s :folds (fn [fs] (if (contains? fs x) (disj fs x) (conj fs x))))
      :focus (focus s x)
      :source (assoc s :source x :draft (f/refresh (current-doc s) x) :folds #{} :notice nil)
      :record (let [origin (assoc (ed/init (get-in s [:editor :src]) nil) :document-buffer? true)]
                (assoc s :recording {:origin origin :steps [] :restore (:editor s)} :editor origin :notice nil))
      :stop (assoc s :recording nil :editor (get-in s [:recording :restore]))
      :replay (play-recording s)
      :tour (rehearse s x)
      :seek (seek s x)
      :back (assoc s :editor (get-in s [:tour :restore]) :tour nil)
      :branch (assoc s :tour nil)
      :apply (accept s)
      :reset (fresh)
      (let [_ (when (:viewport s) (reset! ed/viewport (:viewport s)))
            st (enchant-edit/on-event (:editor s) ev)
            changed? (not= (:src st) (:src (:editor s)))
            moved? (not= (:sel st) (:sel (:editor s)))
            tour (:tour s) next (when tour (get (:script tour) (:at tour)))
            follows? (and next (or changed? moved?) (= (:command next) (:last-cmd st))
                          (= (:selection (f/observe st)) (get-in next [:expect :selection])))]
        (cond-> (assoc s :editor (dissoc st :review-requested?))
          (and (:recording s) (or moved? changed? (not= :normal (:mode st)))) (capture (:editor s) st)
          follows? (assoc :tour (update tour :at inc))
          (and (or changed? moved?) tour (not follows?)) (assoc :tour nil :notice "Branched from the selected step.")
          (:review-requested? st) (assoc :page :review :notice nil))))))

(defn strip [s]
  (let [id (:id s) c (f/cell (:base s) id)
        {:keys [at script run]} (:tour s) bad (:first-failure run)
        demo? (and (= :normal (:mode (:editor s))) (= id "fare") (= (:src (:editor s)) "(defn fare [km] (inc (* 2 km)))"))
        pad (if (ui/web?) [6 12] 0)]
    (ui/col {:key :folio-strip :gap 4 :pad pad :surface :sunken}
      (ui/row {:key :tools :gap 8 :align :center}
        (ui/button "Notebook" [:page :book] {:tone :accent})
        (ui/caption "Practice copy")
        (ui/spacer)
        (when (and (nil? at) (not (:recording s)) (= :normal (:mode (:editor s))) (not (ed/dirty? (:editor s))))
          (ui/button "Record moves" [:record]))
        (when (:recording s)
          (ui/row {:gap 6}
            (ui/button "Cancel recording" [:stop])
            (when (seq (get-in s [:recording :steps]))
              (ui/button (str "Replay " (count (get-in s [:recording :steps]))) [:replay] {:tone :accent}))))
        (when (and demo? (nil? at) (not (:recording s)))
          (ui/row {:key :lessons :gap 6}
            (ui/button "Walk me through" [:tour false] {:tone :accent})
            (ui/button "Break a check" [:tour true])))
        (when-not (:recording s) (ui/button "Review" [:page :review])))
      (into (ui/row {:key :trail :gap 6 :align :center} (ui/caption "Impact"))
            (mapv (fn [other] (ui/button other [:focus other] {:active? (= id other)}))
                  (mapcat identity (:links s))))
      (when (and at (< at (count script)))
        (ui/row {:gap 8 :align :center}
          (ui/button "Next step" [:seek (inc at)] {:tone :accent})
          (ui/prose (str "Or press `" (first (:keys (get ed/by-id (:command (get script at))))) "` in the editor."))))
      (when at
        (ui/col {:gap 4}
          (into (ui/row {:key :timeline :gap 6 :align :center}
                  (ui/button "Cancel" [:back])
                  (ui/button "Branch here" [:branch]))
                (mapv (fn [step]
                        (ui/button (str (:i step) "  " (first (:keys (get ed/by-id (get-in step [:trace :command])))))
                                   [:seek (:i step)] {:active? (= at (:i step))})) (:steps run)))
          (ui/prose (or (:hint (get script (dec at))) "Choose a step to inspect its selection."))
          (when (= bad at)
            (let [v (:view (:evidence (first (filter #(= :refuted (:verdict %)) (:claims run)))))]
              (ui/prose (str "Expected `" (:expected v) "`   Saw `" (:actual v) "`") {:ink :danger})))))
      (when (and (ui/web?) (< (get-in s [:viewport :page] 160) 100))
        (ui/row {:key :mobile-keys :gap 4}
          (ui/button "Out" [:ed/run :nav/out]) (ui/button "In" [:ed/run :nav/in])
          (ui/button "Previous" [:ed/run :nav/prev]) (ui/button "Next" [:ed/run :nav/next])
          (if (= :insert (:mode (:editor s)))
            (ui/button "Done" [:ed/key {:key :esc}] {:tone :accent})
            (ui/button "Type" [:ed/run :ins/before] {:tone :accent}))))
      (when (:notice s) (ui/prose (:notice s) {:ink :warning})))))

(defn review [s]
  (let [p (proposed s) result (f/apply-indexed (current-doc s) (:source s) p)]
    (p/element :workspace-pane
      (p/heading-text 2 (str "Review · " (:id p)))
      (p/element :caption (str "Line " (:line p) " · " (str/join " / " (:path p))))
      (p/element :source-block (str "− " (:before p) "\n+ " (:after p)))
      (p/element :prose (str "Possible readers · " (str/join ", " (mapcat identity (rest (:impact p))))))
      (p/element :caption "This changes the practice copy in memory. No file is written.")
      (if (:error result)
        (p/element :prose (:error result))
        (when (not= (:before p) (:after p)) (action "Apply to notebook" [:apply] true))))))

(defn margin [s]
  (let [doc (:base s) c (f/cell doc (:id s)) body (context-lines doc c)]
    (ui/col {:key :context :pad [12 16] :gap 6}
      (ui/row {:gap 8 :align :center}
        (ui/tx {:type :title :ink :text} (or (:title (last (:path c))) (:id c)))
        (ui/caption (str "Cell " (:id c) "   /   line " (inc (:code-from c)))))
      (when (seq body)
        (ui/prose (ui/clip (str/join " " body) 200))))))

(defn outline [s]
  (into (ui/col {:gap 6 :key :book-outline} (ui/caption "Notebook"))
        (mapv (fn [c]
                (ui/nav-item {:glyph-k :other :nm (:id c) :detail (str "L" (inc (:code-from c)))
                              :key (keyword (str "goto-" (:from c))) :event [:focus (:id c)]
                              :here? (= (:id c) (:id s)) :title (:title (last (:path c))) :w 26}))
              (:cells (:base s)))))

(defn make-previews [s]
  (let [st (:editor s) doc (:base s) id (:id s)
        links (take 3 (mapcat identity (rest (:links s))))
        tree (ed/tree st)
        form (when (= :normal (:mode st)) (ed/sel-node st))
        definition? (and form (sx/def-name tree form))
        choices (when (and form (not (:scrub st)) (< (count (:src st)) 12000))
                  (keep (fn [[cmd label]]
                          (let [next ((:run (get ed/by-id cmd)) (assoc st :preview? true))]
                            (when (not= (:src st) (:src next))
                              (ui/row {:gap 10 :align :center}
                                (ui/button label [:ed/run cmd] {:tone :accent})
                                (ui/chip (first (:keys (get ed/by-id cmd))))
                                (ui/code (ui/clip (:src next) 48))))))
                        (if definition?
                          [[:struct/discard "Mute"]]
                          [[:struct/thread "Pipeline"] [:struct/raise "Lift"] [:struct/discard "Mute"]])))]
    (ui/col {:key :suggestions :pad [14 16] :gap 10 :surface :sunken}
      (when (seq choices)
        (into (ui/col {:key :moves :gap 6} (ui/caption "Preview a move")) choices))
      (when (seq links)
        (into (ui/col {:gap 6} (ui/caption "Elsewhere in this notebook"))
              (mapv (fn [other]
                      (let [c (f/cell doc other)]
                        (ui/col {:gap 4 :pad [8 10] :surface :base :rounded true
                                 :on-click [:focus other] :key (keyword (str "reader-" other))}
                          (ui/row {:align :center :gap 10}
                            (ui/tx {:ink :accent :type :heading} (or (:title (last (:path c))) (:id c)))
                            (ui/spacer) (ui/caption (str "L" (inc (:code-from c)))))
                          (ui/code (ui/clip (:code c) 60)))))
                    links))))))

;; Per-view, bounded to the current source. Hover and resize don't execute edits.
(defn cached [cache k compute]
  (if-let [entry (get @cache k)]
    entry
    (let [value (compute)]
      (swap! cache (fn [m] (assoc (if (>= (count m) 16) {} m) k value)))
      value)))

(defn navigation [tree]
  (ec.data.codec.json/encode
    (mapv (fn [node]
            [(:start node) (:end node) (or (:parent node) 0) (sx/forms tree (:id node))])
          (mapv #(sx/node tree %) (range (:count tree))))))

(defn screen [s]
  (if (= :editor (:page s))
    (let [target (or (:ui/target s) :tui) st (:editor s)
          cache (or (:render-cache s) (atom {}))
          basis [(:basis (:base s)) (:id s) (:src st)]
          tree (ed/tree st)
          eligible (and (= target :web) (= :normal (:mode st)) (not (:scrub st))
                        (not (:count st)) (empty? (:pending st)) (empty? (:extra st))
                        (<= (:count tree) 512))
          node (when eligible (sx/node tree (ed/sel-node st)))
          exact (and node (= (:sel st) [(:start node) (:end node)]))]
      (reset! ui/target target)
      (let [body (view/screen (assoc st :viewport (:viewport s) :buffer-title (str filename " / " (:id s))
                                      :document-strip (strip s)
                                      :document-prose (margin s)
                                      :document-outline (cached cache [:outline (:basis (:base s)) (:id s) target]
                                                                (fn [] (outline s)))
                                      :document-notes (cached cache [basis target (:sel st) (:mode st) (:scrub st)]
                                                              (fn [] (make-previews s)))) target)]
        (if (and exact (= target :web))
          (assoc body 1 (assoc (second body) :data-ec-lens (:id s) :data-form (:id node) :data-top (or (:top st) 0)
                              :data-lines (ec.data.codec.json/encode (:lines tree))
                              :data-tree (cached cache [:tree basis] (fn [] (navigation tree)))))
          body)))
    (p/element :workspace {:key :app-root}
      (p/element :bar
        (p/element :cluster (p/element :heading "Enchant Edit") (p/badge "Practice copy"))
        (when (:notice s) (p/element :prose (:notice s)))
        (p/element :cluster (action "Back to editor" [:page :editor] false)
                            (action "Reset copy" [:reset] false)))
      (motif/split-peek {:mode (if (= :review (:page s)) :split :edit)}
        (notebook s (current-doc s)) (when (= :review (:page s)) (review s))))))

(defn spec []
  (let [cache (atom {})]
    (assoc (enchant-edit/app-spec) :state-atom STATE
           :view (fn [s] (screen (assoc s :render-cache cache)))
           :on-event (fn [s ev] (event s ev)))))
