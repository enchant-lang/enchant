;; enchant.editor — a modal, structural editor for Enchant, as data.
;;
;; It edits Org documents (.org, .ec.org, .bl.org) as structure too: the tree
;; then comes from ec.dev.source.org, sections are the forms, and Org commands
;; (Tab folds, t TODO, , priority, < > promote/demote, J K move a subtree,
;; o new headline, x checkbox) replace the Lisp-only ones. `:lang` in the
;; state says which.
;;
;; The selection is always a form (or a run of sibling forms). Normal mode
;; moves it through the tree and changes the tree; insert mode types text and
;; keeps every delimiter paired, so the file stays balanced at every step.
;;
;; Keys are Helix-shaped: select first, then act. `u`/`U` undo and redo,
;; `m` is match/surround, `space` opens the menu, Alt-o/i/n/p walk the tree as
;; Helix's tree-sitter keys do; hjkl and the arrows walk it too (out, in,
;; previous, next), so a first-time user can move with the arrows alone.
;;
;; Every command is data — {:id :keys :label :doc :group :run} — so the help
;; screen, the which-key strip, the command palette and the form card read the
;; same list. Every change goes through `ec.dev.source.ops` (so it is structural),
;; is committed to `ec.dev.source.history` (so it is a bitemporal transaction) and
;; flows into `enchant.editor.views` as a delta.
(ns ^:native enchant.editor
  (:require [clojure.string :as str]
            [ec.dev.source.syntax :as sx]
            [ec.dev.source.ops :as ops]
            [ec.dev.source.history :as hist]
            [enchant.editor.views :as views]
            [enchant.editor.lessons :as lessons]
            [ec.dev.source.deduce :as deduce]
            [ec.dev.source.org :as org]))

;; ── the tree of the current text ────────────────────────────────────────

(declare search-step palette-hits)

(defonce ^:private tree-cache (atom nil))

(defn- lang-of [t] (or (:lang t) :enchant))

(defn tree-of
  "The tree of `src` in `lang` (:enchant or :org), read once per distinct
   text. Without `lang`, the language of the tree read last."
  ([src] (tree-of src (if-let [c @tree-cache] (lang-of c) :enchant)))
  ([src lang]
   (let [c @tree-cache]
     (if (and c (= (:src c) src) (= (lang-of c) lang))
       c
       (let [t (if (= lang :org) (org/read-tree src) (sx/read-tree src))] (reset! tree-cache t) t)))))

(defn tree [st] (tree-of (:src st) (or (:lang st) :enchant)))
(defn org? [st] (= :org (:lang st)))

(defn tree-after
  "The tree of `new-src`, made from `old-src`'s tree and the `change`
   between them: only the top-level form the change touched is read again."
  [old-src ch new-src]
  (let [c @tree-cache]
    (if (and c (= (:src c) old-src) (seq ch) (not= :org (lang-of c)))
      (let [t (sx/reread c new-src ch)] (reset! tree-cache t) t)
      (tree-of new-src))))

(defonce viewport (atom {:rows 40 :cols 100}))

;; ── state ───────────────────────────────────────────────────────────────

(defn- first-form-span [t]
  (if-let [f (first (sx/forms t 0))]
    (let [n (sx/node t f)] [(:start n) (:end n)])
    [0 0]))

(defn init
  "Editor state for `src` read from `path` (nil for a scratch buffer).
   `opts`: :lang (:enchant or :org; by default from the path) and
   :history? (false keeps the edit history in memory only)."
  ([src path] (init src path {}))
  ([src path opts]
  (let [lang (or (:lang opts) (if (org/org-path? path) :org :enchant))
        t (tree-of src lang)]
    {:src src :path path :saved-hash (hist/digest src) :saved-src src :lang lang :folds #{}
     :sel (first-form-span t) :extra [] :mode :normal :carets [] :insert nil
     :pending [] :count nil :register ""
     :msg {:text (if (= lang :org)
                   "Arrows walk the sections · Tab folds · t cycles TODO · space opens the menu · ? shows every key"
                   "Arrows or h j k l walk the forms · space opens the menu · ? shows every key") :tone :quiet}
     :tip nil :tips-shown #{} :flash nil
     :prompt nil :search nil :jumps [] :eval nil :panel :card :scrub nil :top 0
     :streak nil :last-cmd nil
     :hist (hist/open (when-not (false? (:history? opts)) path) src)
     :views (views/mark-saved (views/step (views/empty-views) t))})))

(defn dirty? [st] (not= (hist/digest (:src st)) (:saved-hash st)))

(defn- say [st text & [tone]] (assoc st :msg {:text text :tone (or tone :info)}))
(defn- warn [st text] (say st text :warn))

(defn- tip
  "Show a teaching note once per session."
  [st k]
  (if (contains? (:tips-shown st) k) st
    (assoc st :tip k :tips-shown (conj (:tips-shown st) k))))

(defn snap
  "Make `sel` select a whole form (or run of forms) of `t`."
  [t [a b]]
  (let [len (:len t) a (max 0 (min a len)) b (max a (min b len))
        a (if (and (= a b) (= a len) (pos? len)) (dec a) a)
        u (ops/unit t [a (if (= a b) (min len (inc a)) b)])]
    (if (and (nil? (:parent u)) (seq (sx/forms t 0)))
      (let [p (some (fn [f] (let [n (sx/node t f)] (when (<= a (:end n)) f))) (sx/forms t 0))
            n (sx/node t (or p (peek (sx/forms t 0))))]
        [(:start n) (:end n)])
      [(:a u) (:b u)])))

(defn sel-unit [st] (ops/unit (tree st) (:sel st)))

(defn sel-node
  "The id of the selected node (the first form of a run)."
  [st]
  (let [t (tree st) u (sel-unit st)]
    (or (:id u) (get (sx/forms t (:parent u)) (:i u)))))

;; ── committing changes ──────────────────────────────────────────────────

(defn- touched-spans [ch]
  (mapv (fn [[f t x]] (let [nf (ops/map-pos ch f :left)] [nf (+ nf (count x))])) ch))

(defn- names-touched [t spans]
  (distinct (keep (fn [[a b]] (let [id (sx/deepest t (min a (max 0 (dec (:len t)))) (min (:len t) (max (inc a) b)))]
                                (when (pos? id) (sx/def-name t (sx/top-level t id)))))
                  spans)))

(defn- advance-views [st]
  (assoc st :views (views/step (:views st) (tree st))))

(defn commit
  "Apply an operation's result as one transaction: the change, then the
   layout of every top-level form it touched, then history and views."
  [st result {:keys [op label]}]
  (if (:error result)
    (warn st (:error result))
    (let [src0 (:src st)
          ch (ops/normalize (:change result))
          _ (tree-of src0)
          src1 (ops/apply-change src0 ch)
          t1 (if (:preview? st) (sx/reread (tree st) src1 ch) (tree-after src0 ch src1))
          spans (touched-spans ch)
          lay (if (org? st) [] (ops/reindent-forms t1 spans))
          src2 (if (seq lay) (ops/apply-change src1 lay) src1)
          t2 (if (and (seq lay) (not (:preview? st))) (tree-after src1 lay src2) t1)
          steps (filterv seq [ch lay])
          sel (when-let [s (:sel result)] (ops/map-span lay s))
          flash (when-let [f (:flash result)] (ops/map-span lay f))
          forms (concat (names-touched t2 (mapv (fn [s] (ops/map-span lay s)) spans)))]
      (if (:preview? st) (assoc st :src src2)
        (-> st
          (assoc :folds (set (map (fn [p] (ops/map-pos ch p :left)) (:folds st))))
          (assoc :src src2
                 :sel (if sel (snap t2 sel) (snap t2 [0 0]))
                 :extra [] :flash flash
                 :hist (hist/commit (:hist st) {:op op :label label :steps steps :before src0 :after src2
                                                :sel-before (:sel st) :sel-after sel :forms forms}))
          (advance-views)
          (say label :done))))))

;; ── moving ──────────────────────────────────────────────────────────────

(defn- select-id [st id]
  (let [n (sx/node (tree st) id)] (assoc st :sel [(:start n) (:end n)] :extra [])))

(defn- nav-sibling [st delta]
  (let [t (tree st) u (sel-unit st)
        from (if (pos? delta) (get (sx/forms t (:parent u)) (:j u)) (get (sx/forms t (:parent u)) (:i u)))
        to (when from (sx/sibling t from delta))]
    (if to (select-id st to)
      (let [p (:parent u) pn (when p (sx/node t p))]
        (say st (if (and pn (sx/root? pn))
                  (if (pos? delta) "That was the last form in the file." "That was the first form in the file.")
                  (str (if (pos? delta) "Last" "First") " form inside " (:title (lessons/card t p)) ". `k` goes out to it."))
             :quiet)))))

(defn- nav-out [st]
  (let [t (tree st) u (sel-unit st) p (:parent u)]
    (cond
      (and (:i u) (not= (:i u) (:j u))) (select-id st (if (:id u) (:id u) p))
      (or (nil? p) (sx/root? (sx/node t p))) (say st "Already at the top level. `[` and `]` step between definitions." :quiet)
      :else (select-id st p))))

(defn- nav-in [st]
  (let [t (tree st) id (sel-node st) fs (sx/forms t id)]
    (if (seq fs) (select-id st (first fs))
      (say st (str (:title (lessons/card t id)) " has no forms inside. `j` goes in only to lists, vectors and maps.") :quiet))))

(defn- preorder-next [t id]
  (let [fs (sx/forms t id)]
    (if (seq fs) (first fs)
      (loop [id id]
        (let [n (sx/node t id)]
          (when-not (sx/root? n)
            (or (sx/sibling t id 1) (recur (:parent n)))))))))

(defn- preorder-prev [t id]
  (if-let [s (sx/sibling t id -1)]
    (loop [s s] (let [fs (sx/forms t s)] (if (seq fs) (recur (peek fs)) s)))
    (let [p (:parent (sx/node t id))] (when (and p (not (sx/root? (sx/node t p)))) p))))

(defn- nav-walk [st delta]
  (let [t (tree st) id (sel-node st)
        to (if (pos? delta) (preorder-next t id) (preorder-prev t id))]
    (if to (select-id st to) (say st "End of the file." :quiet))))

(defn- nav-def [st delta]
  (let [t (tree st) id (sel-node st) top (sx/top-level t id)
        n (sx/node t id) tn (sx/node t top)]
    (cond
      ;; inside a definition, `[` first goes to its start
      (and (neg? delta) (not= id top)) (select-id st top)
      :else (if-let [to (sx/sibling t top delta)] (select-id st to)
              (say st (if (pos? delta) "That was the last definition." "That was the first definition.") :quiet)))))

(defn- nav-edge [st last?]
  (let [fs (sx/forms (tree st) 0)]
    (if (empty? fs) st (select-id st (if last? (peek fs) (first fs))))))

(defn- outermost-starting-at [t q]
  (loop [id (sx/deepest t q (inc q))]
    (let [n (sx/node t id) p (:parent n)]
      (if (and p (not (sx/root? (sx/node t p))) (= q (:start (sx/node t p)))) (recur p) id))))

(defn select-line
  "Select the outermost form that starts the first non-blank line at or
   after (delta > 0) / before (delta < 0) line `ln`."
  [st ln delta]
  (let [t (tree st) last-ln (dec (sx/line-count t))]
    (loop [l ln]
      (if (or (< l 0) (> l last-ln))
        st
        (let [txt (sx/line-text t l) ws (count (or (re-find #"^[ \t]*" txt) ""))]
          (if (or (= ws (count txt)) (str/starts-with? (subs txt ws) ";"))
            (recur (+ l (if (neg? delta) -1 1)))
            (let [q (+ (sx/line-start t l) ws) id (outermost-starting-at t q)]
              (if (pos? id) (select-id st id) (recur (+ l (if (neg? delta) -1 1)))))))))))

(defn- nav-line [st delta]
  (let [t (tree st) ln (sx/line-of t (first (:sel st)))
        end-ln (sx/line-of t (max (first (:sel st)) (dec (second (:sel st)))))]
    (select-line st (if (pos? delta) (inc end-ln) (dec ln)) delta)))

(defn- nav-page [st delta]
  (let [t (tree st) ln (sx/line-of t (first (:sel st))) h (max 4 (quot (:rows @viewport) 2))]
    (select-line st (max 0 (min (dec (sx/line-count t)) (+ ln (* delta h)))) delta)))

(defn click
  "Select the form under a click at (line, column) of the file."
  [st line col]
  (let [t (tree st) line (max 0 (min line (dec (sx/line-count t))))
        ls (sx/line-start t line) le (sx/line-end t line)
        p (min le (+ ls (max 0 col)))
        id (or (sx/node-at t p) (when (> p ls) (sx/node-at t (dec p))))]
    (cond
      ;; while typing, a click moves the caret
      (= :insert (:mode st)) (assoc st :carets [p])
      (and id (pos? id))
      (let [n (sx/node t id)
            ;; clicking the selection again widens it to the form around
            id (if (and (= [(:start n) (:end n)] (:sel st)) (:parent n) (not (sx/root? (sx/node t (:parent n)))))
                 (:parent n) id)]
        (assoc (select-id st id) :mode (if (= :select (:mode st)) :normal (:mode st)) :msg nil))
      :else (select-line st line 1))))

(defn- jump [st span]
  (if span (assoc st :sel span :jumps (conj (vec (take-last 50 (:jumps st))) (:sel st)) :extra []) st))

;; ── insert mode ─────────────────────────────────────────────────────────

(defn- enter-insert
  "Start typing at `carets` (after applying `result`'s change, if any)."
  [st result carets label]
  (if (:error result) (warn st (:error result))
    (let [src0 (:src st)
          ch (when result (ops/normalize (:change result)))
          src1 (if (seq ch) (ops/apply-change src0 ch) src0)]
      (assoc st :src src1 :mode :insert :carets (vec carets) :pending [] :count nil :flash nil
             :insert {:before src0 :steps (if (seq ch) [ch] []) :sel-before (:sel st) :label label}
             :msg {:text "Typing. Delimiters stay paired; Esc returns to the form you typed." :tone :quiet}))))

(defn- caret-context
  "What the caret at `p` is inside: {:in :string|:comment|nil, :node id}."
  [t p]
  (let [id (when (pos? (:len t)) (sx/deepest t (max 0 (dec p)) (max 1 p)))
        n (when id (sx/node t id))]
    (cond
      (and n (contains? #{:string :regex} (:kind n)) (< (:start n) p)
           (or (< p (:end n)) (:error n))) {:in :string :node id}
      (and n (= :comment (:kind n)) (< (:start n) p) (<= p (:end n))) {:in :comment :node id}
      :else {:node id})))

(defn- char-at [src p] (when (< -1 p (count src)) (subs src p (inc p))))

(def ^:private pairs {"(" ")" "[" "]" "{" "}"})

(defn- type-at
  "The splice and new caret offset (relative to `p`) for typing `c` at `p`,
   or {:move n} to step over, or {:refuse tip}."
  [t src p c]
  (if (org/org-tree? t) {:splice [p p c] :caret (count c)}
  (let [ctx (caret-context t p)]
    (case (:in ctx)
      :comment {:splice [p p c] :caret (count c)}
      :string (cond
                (and (= c "\"") (= "\"" (char-at src p))
                     (= p (dec (:end (sx/node t (:node ctx)))))) {:move 1}
                (= c "\"") {:splice [p p "\\\""] :caret 2}
                :else {:splice [p p c] :caret (count c)})
      (cond
        (contains? pairs c) {:splice [p p (str c (get pairs c))] :caret 1}
        (= c "\"") {:splice [p p "\"\""] :caret 1}
        (contains? #{")" "]" "}"} c)
        (let [cid (loop [id (sx/deepest t p (min (:len t) (max p (inc p))))]
                    (let [n (sx/node t id)]
                      (cond (nil? n) nil
                            (and (sx/coll-node? n) (:close-start n) (<= (:open-end n) p (:close-start n))
                                 (= c (subs src (:close-start n) (:end n)))) id
                            (sx/root? n) nil
                            :else (recur (:parent n)))))]
          (if cid
            (let [cn (sx/node t cid) gap (subs src p (:close-start cn))]
              (if (str/blank? gap)
                {:splice [p (:close-start cn) ""] :caret 1 :skip true}
                {:move (- (:end cn) p) :skip true}))
            {:splice [p p c] :caret 1 :stray true}))
        :else {:splice [p p c] :caret (count c)})))))

(defn- backspace-at [t src p]
  (cond (<= p 0) {:refuse nil}
        (org/org-tree? t) {:splice [(dec p) p ""] :caret 0 :at (dec p)}
        :else
    (let [id (sx/deepest t (dec p) p) n (sx/node t id) k (:kind n)]
      (cond
        (and (or (sx/coll-node? n) (sx/prefix? n)) (< (dec p) (:open-end n)) (>= (dec p) (:start n)))
        (if (and (sx/coll-node? n) (= (:open-end n) (:close-start n)))
          {:splice [(:start n) (:end n) ""] :caret 0 :at (:start n)}
          {:splice [(:start n) (:open-end n) ""] :caret 0 :at (:start n)})
        (and (sx/coll-node? n) (:close-start n) (>= (dec p) (:close-start n)))
        {:move -1}
        (contains? #{:string :regex} k)
        (cond
          (= (- (:end n) (:start n)) (if (= :regex k) 3 2)) {:splice [(:start n) (:end n) ""] :caret 0 :at (:start n)}
          (= (dec p) (:start n)) {:refuse :closer-refused}
          (and (= p (:end n)) (not (:error n))) {:move -1}
          :else {:splice [(dec p) p ""] :caret 0 :at (dec p)})
        :else {:splice [(dec p) p ""] :caret 0 :at (dec p)}))))

(defn- apply-at-carets
  "Run `f` (tree src caret → action) at every caret, applying the splices as
   one change and moving each caret."
  [st f]
  (let [t (tree st) src (:src st)
        acts (mapv (fn [p] (assoc (f t src p) :p p)) (:carets st))
        refused (some :refuse acts)
        splices (keep :splice acts)
        ch (ops/normalize splices)
        src1 (if (seq ch) (ops/apply-change src ch) src)
        _ (when (seq ch) (tree-after src ch src1))
        carets (mapv (fn [a]
                       (cond
                         (:splice a) (+ (ops/map-pos ch (or (:at a) (:p a)) :left) (:caret a))
                         (:move a) (ops/map-pos ch (+ (:p a) (:move a)) :left)
                         :else (ops/map-pos ch (:p a) :left)))
                     acts)
        st (assoc st :src src1 :carets carets)
        st (if (seq ch) (-> st (update-in [:insert :steps] conj ch) (assoc-in [:insert :typed?] true)) st)]
    (cond-> st
      (and refused (keyword? refused)) (tip refused)
      (some :skip acts) (tip :closer-skipped)
      (some :stray acts) (tip :closer-stray))))

(defn- org-newline-at
  ;; Org: a newline that keeps the line's indentation, and continues a list
  ;; item with a new bullet of the same kind
  [st]
  (let [src (:src st)
        ch (ops/normalize (mapv (fn [p] (let [ls (inc (or (str/last-index-of src "\n" (max 0 (dec p))) -1))
                                              ls (if (and (pos? p) (= "\n" (subs src (dec p) p))) p ls)
                                              line (subs src ls p)
                                              bullet (re-find #"^(\s*)([-+]|\d+[.)])\s+(\[[ X-]\]\s+)?" line)
                                              ind (or (re-find #"^[ \t]*" line) "")]
                                          [p p (str "\n" (if bullet (str (nth bullet 1) (nth bullet 2) " " (when (nth bullet 3) "[ ] ")) ind))]))
                                (:carets st)))
        src1 (ops/apply-change src ch)]
    (tree-after src ch src1)
    (-> st
        (assoc :src src1 :carets (mapv (fn [p] (ops/map-pos ch p :right)) (:carets st)))
        (assoc-in [:insert :typed?] true)
        (update-in [:insert :steps] conj ch))))

(defn- newline-at [st]
  ;; a newline, then the indentation the new line belongs at
  (if (org? st) (org-newline-at st)
  (let [src (:src st) t (tree st)
        ch1 (ops/normalize (mapv (fn [p] (let [ws (count (or (re-find #"^[ \t]*" (subs src p (min (count src) (+ p 200)))) ""))]
                                           [p (+ p ws) "\n"]))
                                 (:carets st)))
        src1 (ops/apply-change src ch1)
        carets1 (mapv (fn [p] (+ 1 (ops/map-pos ch1 p :left))) (:carets st))
        t1 (tree-after src ch1 src1)
        ch2 (ops/normalize (keep (fn [q] (let [w (ops/indent-for t1 q (fn [x] (sx/col-of t1 x)))]
                                           (when (and w (pos? w)) [q q (apply str (repeat w " "))])))
                                 carets1))
        src2 (if (seq ch2) (ops/apply-change src1 ch2) src1)
        _ (when (seq ch2) (tree-after src1 ch2 src2))]
    (-> st
        (assoc :src src2 :carets (mapv (fn [q] (ops/map-pos ch2 q :right)) carets1))
        (assoc-in [:insert :typed?] true)
        (update-in [:insert :steps] (fn [s] (filterv seq (conj s ch1 ch2))))))))

(declare leave-insert*)

(declare balance-or-leave)

(defn- leave-insert [st]
  (if (and (not (get-in st [:insert :typed?])) (not= (:src st) (get-in st [:insert :before]))
           (not (str/starts-with? (str (get-in st [:insert :label])) "Change")))
    ;; opened a place to type and typed nothing: leave no trace
    (-> st (assoc :src (get-in st [:insert :before]) :mode :normal :carets [] :sel (get-in st [:insert :sel-before])
                  :insert nil :msg nil))
    (if (org? st) (leave-insert* st) (balance-or-leave st))))

(defn- leave-insert* [st]
  (let [ins (:insert st) t (tree st)
        steps (:steps ins)
        caret (first (:carets st))
        ;; the form just typed: the one ending at the caret, else around it
        id (when (and caret (pos? caret)) (sx/deepest t (dec caret) caret))
        spans (mapcat (fn [ch] (touched-spans ch)) steps)
        lay (when (and (seq steps) (not (org? st))) (ops/reindent-forms t [[(max 0 (dec (or caret 0))) (or caret 0)]]))
        src2 (if (seq lay) (ops/apply-change (:src st) lay) (:src st))
        t2 (if (seq lay) (tree-after (:src st) lay src2) t)
        sel (if (and id (pos? id))
              (let [n (sx/node t id)] (ops/map-span (or lay []) [(:start n) (:end n)]))
              (ops/map-span (or lay []) [(or caret 0) (or caret 0)]))
        all-steps (filterv seq (conj (vec steps) lay))
        why (if (and (seq all-steps) (not (org? st))) (deduce/explain (:before ins) src2) {:op :insert :label (:label ins) :steps []})
        why (if (= :none (:op why)) {:op :insert :label (:label ins) :steps []} why)
        folds (reduce (fn [fs ch] (set (map (fn [p] (ops/map-pos ch p :left)) fs))) (:folds st) all-steps)
        st (assoc st :src src2 :mode :normal :carets [] :insert nil :sel (snap t2 sel) :extra [] :balance nil :folds folds
                  :msg (when (seq all-steps) {:text (str (if (:found? why) "Recorded as: " "") (:label why)) :tone (if (:found? why) :done :quiet)}))]
    (if (or (empty? all-steps) (= (:before ins) src2))
      (cond-> (advance-views st) (seq all-steps) (assoc :msg {:text "Nothing changed." :tone :quiet}))
      (-> st
          (assoc :hist (hist/commit (:hist st) {:op (:op why) :label (:label why) :steps all-steps
                                               :typed (:label ins) :deduced (mapv (fn [x] (dissoc x :sel)) (:steps why))
                                               :before (:before ins) :after src2
                                               :sel-before (:sel-before ins) :sel-after (:sel st)
                                               :forms (names-touched t2 [(:sel st)])}))
          (advance-views)))))

(defn- apply-in-insert
  "Apply `change` to the text being typed, as one more step of it."
  [st change]
  (let [src (:src st) ch (ops/normalize change) src1 (ops/apply-change src ch)]
    (tree-after src ch src1)
    (-> st (assoc :src src1 :carets (mapv (fn [p] (ops/map-pos ch p :right)) (:carets st)))
        (update-in [:insert :steps] conj ch)
        (assoc-in [:insert :typed?] true))))

;; ── pairing delimiters ──────────────────────────────────────────────────
;;
;; Typing may leave a delimiter unpaired. On the way back to normal mode (or
;; on save) the editor pairs it: when one fix pairs everything and keeps
;; every form, it is taken and said; otherwise the fixes are offered, best
;; first, and `1`–`4` or a click picks one.

(defn- balance-choices [st then]
  (let [probs (deduce/problems (:src st))
        fs (deduce/fixes (:src st) (first (:carets st)))]
    (assoc st :mode :balance :pending [] :count nil
           :balance {:then then :fixes (vec fs) :problem (first probs) :count (count probs)}
           :msg {:text (:what (first probs)) :tone :warn})))

(defn- balance-or-leave [st]
  (let [before-n (count (deduce/problems (get-in st [:insert :before])))
        now-n (count (deduce/problems (:src st)))]
    (if (<= now-n before-n)
      (leave-insert* st)
      (let [f (first (deduce/fixes (:src st) (first (:carets st))))]
        (if (and f (:sure? f))
          (let [st2 (leave-insert* (apply-in-insert st (:change f)))]
            (assoc st2 :msg {:text (str "Paired: " (str/replace (:label f) "`" "") " · " (get-in st2 [:msg :text])) :tone :done}))
          (balance-choices st :leave))))))

(declare save*)

(defn- choose-fix [st i]
  (let [b (:balance st) f (get (:fixes b) i)]
    (cond
      (nil? f) st
      (= :leave (:then b)) (balance-or-leave (assoc (apply-in-insert st (:change f)) :mode :insert :balance nil))
      :else
      (let [st2 (commit (assoc st :mode :normal :balance nil) {:change (:change f) :sel (:sel st)}
                        {:op :balance :label (str/replace (:label f) "`" "")})]
        (if (seq (deduce/problems (:src st2))) (balance-choices st2 (:then b)) (save* st2))))))

(defn- balance-all [st]
  (let [b (:balance st) r (deduce/auto-balance (:src st) (first (:carets st)))]
    (if (empty? (:changes r)) (warn st "No fix pairs these delimiters. Edit them by hand: Esc keeps typing.")
      (if (= :leave (:then b))
        (balance-or-leave (assoc (reduce apply-in-insert st (:changes r)) :mode :insert :balance nil))
        (let [st2 (commit (assoc st :mode :normal :balance nil)
                          {:change [[0 (count (:src st)) (:src r)]] :sel (:sel st)}
                          {:op :balance :label (str "Pair " (count (:changes r)) " delimiters")})]
          (if (seq (deduce/problems (:src st2))) (balance-choices st2 (:then b)) (save* st2)))))))

(defn- balance-key [st ch]
  (let [b (:balance st)]
    (cond
      (re-matches #"[1-9]" ch) (choose-fix st (dec (read-string ch)))
      (= ch "a") (balance-all st)
      (= ch "!") (if (= :leave (:then b)) (leave-insert* (assoc st :mode :insert :balance nil))
                   (save* (assoc st :mode :normal :balance nil)))
      (contains? #{"esc" "i"} ch)
      (if (= :leave (:then b))
        (assoc st :mode :insert :balance nil :msg {:text "Typing again. Esc offers the fixes once more." :tone :quiet})
        (assoc st :mode :normal :balance nil :msg {:text "Not saved." :tone :quiet}))
      :else st)))

(defn insert-key
  "One key in insert mode."
  [st chord]
  (cond
    (= chord "esc") (let [s2 (leave-insert st)] (if (= :normal (:mode s2)) (tip s2 :insert-exit) s2))
    (= chord "enter") (newline-at st)
    (= chord "backspace") (apply-at-carets st (fn [t src p] (backspace-at t src p)))
    (= chord "tab") (apply-at-carets st (fn [_ _ p] {:splice [p p "  "] :caret 2}))
    (= chord "left") (assoc st :carets (mapv (fn [p] (max 0 (dec p))) (:carets st)))
    (= chord "right") (assoc st :carets (mapv (fn [p] (min (count (:src st)) (inc p))) (:carets st)))
    (= chord "space") (apply-at-carets st (fn [t src p] (type-at t src p " ")))
    (= 1 (count chord)) (apply-at-carets st (fn [t src p] (type-at t src p chord)))
    (str/starts-with? chord "shift-") (insert-key st (subs chord 6))
    :else st))

;; ── edits ───────────────────────────────────────────────────────────────

(defn- op! [st f label op]
  (commit st (f (tree st) (:sel st)) {:op op :label label}))

(defn- span-text [st [a b]] (subs (:src st) a b))

(defn- all-sels [st] (vec (sort (distinct (cons (:sel st) (:extra st))))))

(defn- cut [st]
  (let [t (tree st) sels (all-sels st)]
    (if (> (count sels) 1)
      (let [ch (ops/normalize (mapv (fn [[a b]] (:splice (ops/delete-span t (ops/unit t [a b])))) sels))]
        (commit (assoc st :register (span-text st (:sel st)))
                {:change ch :sel (let [p (ops/map-pos ch (first (:sel st)))] [p p])}
                {:op :delete :label (str "Delete " (count sels) " forms")}))
      (let [r (ops/delete t (:sel st))]
        (commit (if (:error r) st (assoc st :register (:removed r))) r {:op :delete :label "Delete"})))))

(defn- change [st]
  (let [t (tree st) sels (all-sels st)
        ch (ops/normalize (mapv (fn [[a b]] [a b ""]) sels))
        carets (mapv (fn [[a _]] (ops/map-pos ch a :left)) sels)]
    (enter-insert (assoc st :register (span-text st (:sel st)))
                  {:change ch} carets (if (> (count sels) 1) (str "Change " (count sels) " places") "Change"))))

(defn- insert-around [st where]
  (let [t (tree st) u (sel-unit st) id (sel-node st) n (sx/node t id)
        sels (all-sels st)]
    (case where
      :before (enter-insert st nil (mapv first sels) "Insert")
      :after (enter-insert st nil (mapv second sels) "Append")
      :head (if (sx/coll-node? n) (enter-insert st nil [(:open-end n)] "Insert at the start")
              (enter-insert st nil [(:a u)] "Insert"))
      :tail (if (and (sx/coll-node? n) (:close-start n)) (enter-insert st nil [(:close-start n)] "Insert at the end")
              (enter-insert st nil [(:b u)] "Append"))
      :below (let [sep (ops/separator t u)]
               (enter-insert st {:change [[(:b u) (:b u) sep]]} [(+ (:b u) (count sep))] "Open below"))
      :above (let [sep (ops/separator t u)]
               (enter-insert st {:change [[(:a u) (:a u) sep]]} [(:a u)] "Open above"))
      :wrap-call (enter-insert st {:change [[(:a u) (:a u) "( "] [(:b u) (:b u) ")"]]} [(inc (:a u))] "Wrap in a call"))))

(defn- yank [st]
  (say (assoc st :register (span-text st (:sel st))) (str "Copied " (count (span-text st (:sel st))) " characters. `p` pastes after, `P` before.")))

(defn- occurrences [st]
  (let [t (tree st) spans (ops/occurrences t (:sel st))]
    (if (empty? spans) (warn st "`*` selects every use of a symbol or keyword. Select one first.")
      (say (assoc st :extra (vec (remove #(= % (:sel st)) spans)))
           (str (count spans) " places spell `" (span-text st (:sel st)) "`. `c` changes them all at once, Esc keeps one.")))))

(defn- goto-def [st]
  (let [t (tree st) span (ops/definition t (:sel st))]
    (if span (say (jump st span) (str "Definition of `" (span-text st (:sel st)) "`. Ctrl-o goes back."))
      (warn st "No definition of that name in this file."))))

(defn- jump-back [st]
  (if-let [s (peek (:jumps st))] (assoc st :sel (snap (tree st) s) :jumps (pop (:jumps st))) (say st "No earlier place." :quiet)))

(defn- retree
  "Prime the tree cache along `steps` from `src` (each step read locally)."
  [src steps]
  (reduce (fn [s ch] (let [s2 (ops/apply-change s ch)] (tree-after s ch s2) s2)) src steps))

(defn- do-undo [st]
  (if-let [r (do (tree-of (:src st)) (hist/undo (:hist st) (:src st)))]
    (if (:error r) (warn (assoc st :hist (:hist r)) (:error r))
      (-> st (assoc :src (retree (:src st) (:inverse (:record r))) :hist (:hist r) :extra [] :flash nil)
          (as-> s (assoc s :sel (snap (tree s) (or (:sel r) (:sel s)))))
          (advance-views)
          (say (str "Undid: " (:label (:record r))) :done)))
    (say st "Nothing to undo." :quiet)))

(defn- do-redo [st]
  (if-let [r (do (tree-of (:src st)) (hist/redo (:hist st) (:src st)))]
    (-> st (assoc :src (retree (:src st) (:steps (:record r))) :hist (:hist r) :extra [] :flash nil)
        (as-> s (assoc s :sel (snap (tree s) (or (:sel r) (:sel s)))))
        (advance-views)
        (say (str "Redid: " (:label (:record r))) :done))
    (say st "Nothing to redo." :quiet)))

;; ── running code ────────────────────────────────────────────────────────

(defn- require-code
  "The file's `(ns … (:require …))` as a `(require …)` to evaluate inside
   that namespace. (Evaluating the `ns` form itself would switch the whole
   runtime's current namespace.)"
  [t]
  (when-let [nsid (some (fn [id] (when (= "ns" (sx/head-text t id)) id)) (sx/forms t 0))]
    (let [specs (mapcat (fn [c] (when (and (= :list (:kind (sx/node t c)))
                                           (= ":require" (some-> (first (sx/forms t c)) (as-> f (sx/text t f)))))
                                  (map (fn [s] (str "'" (sx/text t s))) (rest (sx/forms t c)))))
                        (sx/forms t nsid))]
      (when (seq specs) (str "(require " (str/join " " specs) ")")))))

(defn- eval-text [st code]
  (let [t (tree st) ns-name (or (sx/ns-name-of t) "user")
        req (require-code t)
        st (if (and req (not (contains? (or (:loaded-ns st) #{}) ns-name)))
             (do (try (ec.eval/eval-captured ns-name req) (catch _ nil))
                 (assoc st :loaded-ns (conj (or (:loaded-ns st) #{}) ns-name)))
             st)
        r (if (re-find #"^\(\s*(ns|in-ns)\s" (str/triml code))
            {:ok true :value (symbol ns-name) :out ""}
            (try (ec.eval/eval-captured ns-name code) (catch e {:ok false :error (str e)})))]
    [st r]))

(defn- eval-off? [] (= "1" (ec.sys/env "ENCHANT_EDIT_NO_EVAL")))

(defn- eval-selection [st]
  (if (eval-off?) (warn st "Evaluation is off here: this page is shared over the network. Use the terminal editor to run code.")
  (let [t (tree st) id (sel-node st) code (span-text st (:sel st))
        nm (sx/def-name t (sx/top-level t id))
        [st r] (eval-text st code)]
    (cond-> (assoc st :eval {:ok (:ok r) :code code
                             :text (if (:ok r) (str (:out r) (pr-str (:value r))) (str (:out r) (:error r)))})
      (:ok r) (update :hist (fn [h] (hist/mark-live h (:src st) :eval (if nm [nm] []))))
      true (say (if (:ok r) "Evaluated. The result is in the card." "Evaluation failed: the error is in the card.")
                (if (:ok r) :done :warn))))))

(defn- eval-file [st]
  (if (eval-off?) (warn st "Evaluation is off here: this page is shared over the network. Use the terminal editor to run code.")
  (let [t (tree st)
        forms (remove (fn [id] (= "ns" (sx/head-text t id))) (sx/forms t 0))
        [st r] (reduce (fn [[st last] id]
                         (if (and last (not (:ok last))) [st last]
                           (eval-text st (sx/text t id))))
                       [st nil] forms)
        r (or r {:ok true :value nil :out ""})]
    (-> (assoc st :eval {:ok (:ok r) :code "the whole file"
                         :text (if (:ok r) (str (:out r) (pr-str (:value r))) (str (:out r) (:error r)))})
        (cond-> (:ok r) (update :hist (fn [h] (hist/mark-live h (:src st) :eval (keep :name (:rows (:views st)))))))
        (say (if (:ok r) (str "Loaded " (count forms) " forms into the running image.") "Loading stopped at an error: it is in the card.")
             (if (:ok r) :done :warn))))))

(defn save
  "Write the file, first offering to pair any unpaired delimiter."
  [st]
  (if (seq (deduce/problems (:src st)))
    (balance-choices st :save)
    (save* st)))

(defn save* [st]
  (if-let [p (:path st)]
    (try
      (ec.io.fs/write p (:src st))
      (-> st (assoc :saved-hash (hist/digest (:src st)) :saved-src (:src st))
          (update :views (fn [v] (views/mark-saved v)))
          (update :hist (fn [h] (hist/mark-live h (:src st) :save (keep :name (:rows (:views st))))))
          (say (str "Saved " p) :done))
      (catch e (warn st (str "Could not save: " e))))
    (if (:document-buffer? st)
      (assoc st :review-requested? true)
      (warn st "This buffer has no file. Start the editor with --file PATH."))))

(defn- quit [st force?]
  (if (and (dirty? st) (not force?) (not= :quit-armed (:last-cmd st)))
    (assoc (warn st "Unsaved changes. `space w` saves; `space Q` (or Ctrl-q again) quits without saving.") :last-cmd :quit-armed)
    (assoc st :app/quit? true)))

;; ── Org ─────────────────────────────────────────────────────────────────

(defn- org-op! [st f op]
  (let [r (f (tree st) (:sel st))]
    (commit st r {:op op :label (or (:label r) (name op))})))

(defn- org-new-heading [st]
  (let [r (org/new-heading (tree st) (:sel st))]
    (enter-insert st {:change (:change r)} [(:caret r)] "New headline")))

(defn- org-fold [st]
  (let [t (tree st) sid (org/fold-target t (:sel st))]
    (if (nil? sid)
      (say st "Select a headline (or anything under one) to fold it." :quiet)
      (let [n (sx/node t sid) p (:start n) folded? (contains? (:folds st) p)]
        (-> st
            (assoc :folds (if folded? (disj (:folds st) p) (conj (:folds st) p)) :sel [(:start n) (:end n)] :extra [])
            (say (if folded? "Unfolded." "Folded. Tab opens it again; Shift-Tab folds or opens everything.") :quiet))))))

(defn- org-fold-all [st]
  (let [t (tree st)
        foldable (filter (fn [n] (some (fn [c] (not= :heading (:kind (sx/node t c)))) (:children n))) (org/sections t))]
    (if (seq (:folds st))
      (say (assoc st :folds #{}) "Everything unfolded." :quiet)
      (say (assoc st :folds (set (map :start foldable))) "Every section folded: Tab opens one, Shift-Tab opens all." :quiet))))

(def org-commands
  "The commands of Org documents."
  [{:id :org/fold :keys ["tab"] :group :structure :label "Fold / unfold section" :langs #{:org}
    :doc "Hide or show what is under the selected headline." :run org-fold}
   {:id :org/fold-all :keys ["shift-tab" "z"] :group :structure :label "Fold / unfold everything" :langs #{:org}
    :doc "Fold every section to its headline, or open them all again." :run org-fold-all}
   {:id :org/todo :keys ["t"] :group :edit :label "Cycle TODO state" :langs #{:org} :repeat true
    :doc "Step the headline through the states #+TODO declares, then back to none." :run (fn [st] (org-op! st org/cycle-todo :todo))}
   {:id :org/priority :keys [","] :group :edit :label "Cycle priority" :langs #{:org} :repeat true
    :doc "Step the headline's priority through A, B, C and none." :run (fn [st] (org-op! st org/cycle-priority :priority))}
   {:id :org/promote :keys ["<" "alt-left"] :group :structure :label "Promote subtree" :langs #{:org} :repeat true
    :doc "Take a star off the headline and every headline under it." :run (fn [st] (org-op! st (fn [t sel] (org/shift-level t sel -1)) :promote))}
   {:id :org/demote :keys [">" "alt-right"] :group :structure :label "Demote subtree" :langs #{:org} :repeat true
    :doc "Add a star to the headline and every headline under it." :run (fn [st] (org-op! st (fn [t sel] (org/shift-level t sel 1)) :demote))}
   {:id :org/move-up :keys ["K" "alt-up"] :group :edit :label "Move section up" :langs #{:org} :repeat true
    :doc "Swap the section, with everything under it, with the one before." :run (fn [st] (org-op! st (fn [t sel] (org/move-section t sel -1)) :move))}
   {:id :org/move-down :keys ["J" "alt-down"] :group :edit :label "Move section down" :langs #{:org} :repeat true
    :doc "Swap the section, with everything under it, with the one after." :run (fn [st] (org-op! st (fn [t sel] (org/move-section t sel 1)) :move))}
   {:id :org/new-heading :keys ["o" "alt-enter"] :group :insert :label "New headline" :langs #{:org}
    :doc "Open a headline at the same level after this section and type its title." :run org-new-heading}
   {:id :org/checkbox :keys ["x"] :group :edit :label "Tick checkbox" :langs #{:org}
    :doc "Tick or untick the list item's checkbox (adds one when it has none)." :run (fn [st] (org-op! st org/toggle-checkbox :checkbox))}])

(def enchant-only
  "Commands that only make sense on Enchant code."
  #{:nav/definition :sel/all-uses :ins/head :ins/tail :ins/below :ins/above :edit/wrap-call
    :edit/drag-down :edit/drag-up :struct/slurp :struct/barf :struct/slurp-back :struct/barf-back
    :struct/raise :struct/wrap-paren :struct/wrap-bracket :struct/wrap-brace :struct/splice
    :struct/to-paren :struct/to-bracket :struct/to-brace :struct/discard :struct/thread
    :struct/thread-last :run/eval :run/load})

;; ── commands, as data ───────────────────────────────────────────────────

(def base-commands
  [{:id :nav/next :keys ["l" "right" "alt-n"] :group :move :label "Next form" :repeat true
    :doc "Select the next form at the same level." :run (fn [st] (nav-sibling st 1))}
   {:id :nav/prev :keys ["h" "left" "alt-p"] :group :move :label "Previous form" :repeat true
    :doc "Select the previous form at the same level." :run (fn [st] (nav-sibling st -1))}
   {:id :nav/out :keys ["k" "up" "alt-o"] :group :move :label "Out to the enclosing form" :repeat true
    :doc "Select the form around this one." :run nav-out}
   {:id :nav/in :keys ["j" "down" "alt-i"] :group :move :label "Into its first item" :repeat true
    :doc "Select the first form inside this one." :run nav-in}
   {:id :nav/walk :keys ["w"] :group :move :label "Next in reading order" :repeat true
    :doc "Walk every form, at any depth, as you would read them." :run (fn [st] (nav-walk st 1))}
   {:id :nav/walk-back :keys ["b"] :group :move :label "Previous in reading order" :repeat true
    :doc "Walk back through every form, at any depth." :run (fn [st] (nav-walk st -1))}
   {:id :nav/next-def :keys ["]"] :group :move :label "Next definition" :repeat true
    :doc "Jump to the next top-level form." :run (fn [st] (nav-def st 1))}
   {:id :nav/prev-def :keys ["["] :group :move :label "Previous definition" :repeat true
    :doc "Jump to the start of this definition, then to the one before." :run (fn [st] (nav-def st -1))}
   {:id :nav/line-down :keys ["g j" "ctrl-n"] :group :move :label "Line below" :repeat true
    :doc "Select the form that starts the next line." :run (fn [st] (nav-line st 1))}
   {:id :nav/line-up :keys ["g k" "ctrl-p"] :group :move :label "Line above" :repeat true
    :doc "Select the form that starts the line above." :run (fn [st] (nav-line st -1))}
   {:id :nav/page-down :keys ["ctrl-d" "pgdn"] :group :move :label "Half page down"
    :doc "Move half a screen down." :run (fn [st] (nav-page st 1))}
   {:id :nav/page-up :keys ["ctrl-u" "pgup"] :group :move :label "Half page up"
    :doc "Move half a screen up." :run (fn [st] (nav-page st -1))}
   {:id :nav/first :keys ["g g"] :group :move :label "First definition" :doc "Go to the top of the file." :run (fn [st] (nav-edge st false))}
   {:id :nav/last :keys ["g e"] :group :move :label "Last definition" :doc "Go to the end of the file." :run (fn [st] (nav-edge st true))}
   {:id :nav/definition :keys ["g d"] :group :move :label "Go to definition"
    :doc "Jump to where the selected name is defined in this file." :run goto-def}
   {:id :nav/back :keys ["ctrl-o"] :group :move :label "Jump back" :doc "Return to where you were before a jump." :run jump-back}
   {:id :sel/extend :keys ["v"] :group :select :label "Extend selection"
    :doc "Select mode: `h` and `l` grow the selection over neighbouring forms."
    :run (fn [st] (assoc st :mode :select :anchor (:sel st) :msg {:text "Select mode: `h`/`l` take in neighbours, Esc keeps the selection." :tone :quiet}))}
   {:id :sel/all-uses :keys ["*"] :group :select :label "Select every use"
    :doc "Select every place this symbol or keyword is spelled the same, to change them together." :run occurrences}
   {:id :sel/search :keys ["/"] :group :select :label "Search"
    :doc "Find forms by their text." :run (fn [st] (assoc st :mode :prompt :prompt {:kind :search :text ""}))}
   {:id :sel/search-next :keys ["n"] :group :select :label "Next match" :repeat true
    :doc "Select the next search match." :run (fn [st] (search-step st 1))}
   {:id :sel/search-prev :keys ["N"] :group :select :label "Previous match" :repeat true
    :doc "Select the previous search match." :run (fn [st] (search-step st -1))}

   {:id :ins/before :keys ["i"] :group :insert :label "Insert before" :doc "Type before the selection." :run (fn [st] (insert-around st :before))}
   {:id :ins/after :keys ["a"] :group :insert :label "Append after" :doc "Type after the selection." :run (fn [st] (insert-around st :after))}
   {:id :ins/head :keys ["I"] :group :insert :label "Insert at start" :doc "Type just inside the opening delimiter." :run (fn [st] (insert-around st :head))}
   {:id :ins/tail :keys ["A"] :group :insert :label "Insert at end" :doc "Type just inside the closing delimiter." :run (fn [st] (insert-around st :tail))}
   {:id :ins/below :keys ["o"] :group :insert :label "New form after" :doc "Start a new form after this one." :run (fn [st] (insert-around st :below))}
   {:id :ins/above :keys ["O"] :group :insert :label "New form before" :doc "Start a new form before this one." :run (fn [st] (insert-around st :above))}
   {:id :edit/change :keys ["c"] :group :edit :label "Change" :doc "Replace the selection by typing (every selection, after `*`)." :run change}
   {:id :edit/wrap-call :keys ["W"] :group :edit :label "Wrap in a call" :doc "Put the selection in a new list and type its head: x → (f x)." :run (fn [st] (insert-around st :wrap-call))}

   {:id :edit/delete :keys ["d"] :group :edit :label "Delete" :doc "Cut the selection, with the space around it." :run cut}
   {:id :edit/yank :keys ["y"] :group :edit :label "Copy" :doc "Copy the selection." :run yank}
   {:id :edit/paste-after :keys ["p"] :group :edit :label "Paste after" :doc "Paste what was copied as the next form."
    :run (fn [st] (commit st (ops/paste (tree st) (:sel st) (:register st) :after) {:op :paste :label "Paste"}))}
   {:id :edit/paste-before :keys ["P"] :group :edit :label "Paste before" :doc "Paste what was copied before the selection."
    :run (fn [st] (commit st (ops/paste (tree st) (:sel st) (:register st) :before) {:op :paste :label "Paste"}))}
   {:id :edit/replace :keys ["R"] :group :edit :label "Replace with copied" :doc "Replace the selection with what was copied."
    :run (fn [st] (commit st (ops/replace-with (tree st) (:sel st) (:register st)) {:op :replace :label "Replace"}))}
   {:id :edit/duplicate :keys ["+"] :group :edit :label "Duplicate" :doc "Copy the selection right after itself." :run (fn [st] (op! st ops/duplicate "Duplicate" :duplicate))}
   {:id :edit/drag-down :keys ["J"] :group :edit :label "Move later" :repeat true :doc "Swap the selection with the form after it." :run (fn [st] (commit st (ops/drag (tree st) (:sel st) 1) {:op :drag :label "Move later"}))}
   {:id :edit/drag-up :keys ["K"] :group :edit :label "Move earlier" :repeat true :doc "Swap the selection with the form before it." :run (fn [st] (commit st (ops/drag (tree st) (:sel st) -1) {:op :drag :label "Move earlier"}))}

   {:id :struct/slurp :keys [">" "ctrl-right"] :group :structure :label "Pull in next form" :repeat true
    :doc "Move the closing bracket past the next form, taking it inside: (a b) c → (a b c). Also called slurp." :run (fn [st] (op! st ops/slurp-forward "Pull in next form" :slurp))}
   {:id :struct/barf :keys ["<" "ctrl-left"] :group :structure :label "Push out last form" :repeat true
    :doc "Move the closing bracket back before the last form, leaving it outside: (a b c) → (a b) c. Also called barf." :run (fn [st] (op! st ops/barf-forward "Push out last form" :barf))}
   {:id :struct/slurp-back :keys ["g <"] :group :structure :label "Pull in previous form" :repeat true
    :doc "Move the opening bracket before the previous form: a (b c) → (a b c)." :run (fn [st] (op! st ops/slurp-backward "Pull in previous form" :slurp-back))}
   {:id :struct/barf-back :keys ["g >"] :group :structure :label "Push out first form" :repeat true
    :doc "Move the opening bracket past the first form, leaving it before: (a b c) → a (b c)." :run (fn [st] (op! st ops/barf-backward "Push out first form" :barf-back))}
   {:id :struct/raise :keys ["r"] :group :structure :label "Replace parent with this"
    :doc "Keep only the selection in place of the form around it: (f (g x)) → (g x). Also called raise." :run (fn [st] (op! st ops/raise "Replace parent with this form" :raise))}
   {:id :struct/wrap-paren :keys ["m s (" "m s )"] :group :structure :label "Surround with ( )" :doc "Wrap the selection in a list." :run (fn [st] (commit st (ops/wrap (tree st) (:sel st) "(" ")") {:op :wrap :label "Wrap in ( )"}))}
   {:id :struct/wrap-bracket :keys ["m s [" "m s ]"] :group :structure :label "Surround with [ ]" :doc "Wrap the selection in a vector." :run (fn [st] (commit st (ops/wrap (tree st) (:sel st) "[" "]") {:op :wrap :label "Wrap in [ ]"}))}
   {:id :struct/wrap-brace :keys ["m s {" "m s }"] :group :structure :label "Surround with { }" :doc "Wrap the selection in a map." :run (fn [st] (commit st (ops/wrap (tree st) (:sel st) "{" "}") {:op :wrap :label "Wrap in { }"}))}
   {:id :struct/splice :keys ["m d"] :group :structure :label "Unwrap"
    :doc "Remove the brackets around the selection, keeping what is inside: (f (g x)) → (f g x). Also called splice." :run (fn [st] (op! st ops/splice "Unwrap" :splice))}
   {:id :struct/to-paren :keys ["m r ("] :group :structure :label "Make it a list" :doc "Change the delimiters to ( )." :run (fn [st] (commit st (ops/change-delimiter (tree st) (:sel st) "(" ")") {:op :redelimit :label "Make it a list"}))}
   {:id :struct/to-bracket :keys ["m r ["] :group :structure :label "Make it a vector" :doc "Change the delimiters to [ ]." :run (fn [st] (commit st (ops/change-delimiter (tree st) (:sel st) "[" "]") {:op :redelimit :label "Make it a vector"}))}
   {:id :struct/to-brace :keys ["m r {"] :group :structure :label "Make it a map" :doc "Change the delimiters to { }." :run (fn [st] (commit st (ops/change-delimiter (tree st) (:sel st) "{" "}") {:op :redelimit :label "Make it a map"}))}
   {:id :struct/discard :keys ["#"] :group :structure :label "Turn off / on (#_)"
    :doc "Keep the form on the page but skip it when the code is read (#_), or turn it back on." :run (fn [st] (op! st ops/toggle-discard "Turn off / on (#_)" :discard))}
   {:id :struct/thread :keys ["T"] :group :structure :label "Pipeline ⇄ nested calls"
    :doc "Rewrite nested calls as a pipeline that reads top to bottom, (-> x f g), or turn a pipeline back into nested calls."
    :run (fn [st] (let [t (tree st) id (sel-node st)]
                    (if (contains? #{"->" "->>"} (sx/head-text t id))
                      (op! st ops/unthread "Rewrite as nested calls" :unthread)
                      (let [a (ops/thread t (:sel st) "->") b (ops/thread t (:sel st) "->>")
                            ;; the arrow whose chain reads further wins
                            depth (fn [r] (if (:error r) 0 (count (re-seq #"\n|\) \(| [a-z]" (str (get-in r [:change 0 2]))))))
                            pick (cond (:error a) [b "Rewrite as a pipeline (->>)"] (:error b) [a "Rewrite as a pipeline (->)"]
                                       (> (depth b) (depth a)) [b "Rewrite as a pipeline (->>)"] :else [a "Rewrite as a pipeline (->)"])]
                        (commit st (first pick) {:op :thread :label (second pick)})))))}
   {:id :struct/thread-last :keys ["alt-t"] :group :structure :label "Pipeline through last argument (->>)"
    :doc "Rewrite nested calls as a pipeline through their last argument: (->> xs (map f) (filter g))."
    :run (fn [st] (commit st (ops/thread (tree st) (:sel st) "->>") {:op :thread :label "Rewrite as a pipeline (->>)"}))}

   {:id :hist/undo :keys ["u"] :group :history :label "Undo" :doc "Undo the last edit (as a new, recorded transaction)." :run do-undo}
   {:id :hist/redo :keys ["U"] :group :history :label "Redo" :doc "Redo what was undone." :run do-redo}
   {:id :hist/open :keys ["space h"] :group :history :label "History"
    :doc "Browse every edit; step back in time to see the file as it was."
    :run (fn [st] (let [n (count (:records (:hist st)))]
                    (if (zero? n) (say st "No edits yet. Every change you make will be listed here." :quiet)
                      (assoc st :mode :history :scrub n :panel :history))))}

   {:id :run/eval :keys ["e"] :group :run :label "Evaluate" :doc "Run the selected form and show its value." :run eval-selection}
   {:id :run/load :keys ["E"] :group :run :label "Load file" :doc "Run the whole file in the live image." :run eval-file}
   {:id :file/save :keys ["space w" "ctrl-s"] :group :file :label "Save" :doc "Write the file." :run save}
   {:id :file/quit :keys ["space q" "ctrl-q" "ctrl-c"] :group :file :label "Quit" :doc "Leave the editor (asks first if unsaved)." :run (fn [st] (quit st false))}
   {:id :file/force-quit :keys ["space Q"] :group :file :label "Quit without saving" :doc "Leave, dropping unsaved edits." :run (fn [st] (quit st true))}
   {:id :help/keys :keys ["?"] :group :help :label "All keys" :doc "Show every key, grouped by what it does." :run (fn [st] (assoc st :panel (if (= :help (:panel st)) :card :help)))}
   {:id :help/palette :keys ["space space" ":"] :group :help :label "Command palette" :doc "Find any command by name."
    :run (fn [st] (assoc st :mode :prompt :prompt {:kind :palette :text "" :cursor 0}))}])

(def groups
  [[:move "Move"] [:select "Select"] [:insert "Type"] [:edit "Edit"] [:structure "Structure"]
   [:history "History"] [:run "Run"] [:file "File"] [:help "Help"]])

(def commands
  "Every command, each tagged with the languages it applies to (:langs, nil
   for all)."
  (vec (concat (map (fn [c] (if (contains? enchant-only (:id c)) (assoc c :langs #{:enchant}) c)) base-commands)
               org-commands)))

(defn commands-for [lang]
  (filterv (fn [c] (or (nil? (:langs c)) (contains? (:langs c) (or lang :enchant)))) commands))

(def by-id (into {} (map (fn [c] [(:id c) c]) commands)))

(defn- keymap-of [lang] (into {} (for [c (commands-for lang) k (:keys c)] [k (:id c)])))

(def keymaps {:enchant (keymap-of :enchant) :org (keymap-of :org)})

(def keymap
  "Key sequence (keys joined by spaces) → command id, for normal mode (Enchant)."
  (:enchant keymaps))

(defn keymap-for [lang] (get keymaps (or lang :enchant) keymap))

(defn keys-for [id] (:keys (get by-id id)))

(defn continuations
  "The commands reachable after the keys pressed so far: [[next-key label] …]."
  ([pending] (continuations pending :enchant))
  ([pending lang]
  (let [pre (str (str/join " " pending) " ")]
    (vec (distinct
           (keep (fn [[k id]]
                   (when (str/starts-with? k pre)
                     (let [rest-k (subs k (count pre)) nxt (first (str/split rest-k #" "))]
                       [nxt (if (= nxt rest-k) (:label (get by-id id)) (str (str/join " " (conj pending nxt)) " …"))])))
                 (sort-by key (keymap-for lang))))))))

(defn search-step [st delta]
  (let [q (get-in st [:search :q])
        hits (when q (ops/search (tree st) q))]
    (if (empty? hits) (say st (if q (str "No form contains “" q "”.") "Search first with `/`.") :quiet)
      (let [a (first (:sel st))
            nxt (if (pos? delta)
                  (or (first (filter (fn [[x _]] (> x a)) hits)) (first hits))
                  (or (last (filter (fn [[x _]] (< x a)) hits)) (last hits)))
            i (inc (sx/position hits nxt))]
        (say (jump st nxt) (str "Match " i " of " (count hits) " for “" q "”.") :quiet)))))

(defn applicable
  "The commands worth suggesting for the selection, by what it is."
  [st]
  (if (org? st)
    (let [k (:kind (sx/node (tree st) (sel-node st)))]
      (vec (keep by-id (concat (when (contains? #{:section :heading :todo :priority :title :tags} k)
                                 [:org/fold :org/todo :org/priority :org/promote :org/demote :org/move-down :org/new-heading])
                               (when (contains? #{:item :list} k) [:org/checkbox])
                               [:edit/change :edit/delete]))))
  (let [t (tree st) id (sel-node st) n (sx/node t id) k (:kind n)
        h (sx/head-text t id)
        nested? (and (= :list k) (not (contains? sx/special-heads h))
                     (some (fn [c] (= :list (:kind (sx/node t c)))) (rest (sx/forms t id))))]
    (vec (keep by-id
               (concat
                 (when (contains? #{"->" "->>"} h) [:struct/thread])
                 (when (and nested? (not (contains? #{"->" "->>"} h))) [:struct/thread])
                 (if (sx/coll-node? n) [:nav/in :struct/slurp :struct/barf :struct/splice :ins/head]
                   (when (contains? #{:symbol :keyword} k) [:sel/all-uses :nav/definition :edit/change]))
                 [:struct/raise :edit/wrap-call :edit/drag-down :run/eval :edit/delete]))))))

;; ── keys ────────────────────────────────────────────────────────────────

(defn chord
  "A key event as the editor names it: \"j\", \"J\", \"alt-o\", \"ctrl-s\",
   \"esc\", \"space\", \"enter\"."
  [ev]
  (let [k (:key ev) ch (:ch ev)
        base (cond (and (= k :char) (= ch " ")) "space"
                   (= k :char) ch
                   :else (name k))]
    (str (when (:ctrl? ev) "ctrl-") (when (:alt? ev) "alt-") base)))

(defn- run-command [st id n]
  (let [c (get by-id id)
        times (if (:repeat c) (max 1 (or n 1)) 1)
        st (assoc st :msg nil :tip nil :flash nil)
        st (loop [i 0 s st] (if (>= i times) s (recur (inc i) ((:run c) s))))
        streak (if (= id (:id (:streak st))) (inc (:n (:streak st))) 1)
        st (assoc st :streak {:id id :n streak})
        st (cond-> st
             (and (contains? #{:nav/next :nav/prev} id) (>= streak 5)) (tip :many-sibling-steps)
             (and (= id :edit/paste-after) (= :edit/delete (:last-cmd st))) (tip :delete-then-paste))]
    (assoc st :last-cmd (if (= :quit-armed (:last-cmd st)) :quit-armed id))))

(defn- normal-key [st ch]
  (cond
    (and (empty? (:pending st)) (re-matches #"[1-9]" ch))
    (assoc st :count (+ (* 10 (or (:count st) 0)) (read-string ch)))
    (and (:count st) (empty? (:pending st)) (= ch "0"))
    (assoc st :count (* 10 (:count st)))
    (= ch "esc")
    (assoc st :pending [] :count nil :extra [] :msg nil :tip nil :flash nil :panel (if (= :help (:panel st)) :card (:panel st)))
    :else
    (let [seq-keys (conj (:pending st) ch)
          k (str/join " " seq-keys)]
      (if-let [id (get (keymap-for (:lang st)) k)]
        (run-command (assoc st :pending [] :count nil) id (:count st))
        (if (seq (continuations seq-keys (:lang st)))
          (assoc st :pending seq-keys)
          (-> st (assoc :pending [] :count nil)
              (say (str "Nothing on `" k "` here.") :quiet)
              (tip :unbound)))))))

(defn- select-key [st ch]
  (let [t (tree st) anchor (or (:anchor st) (:sel st))
        u (ops/unit t (:sel st)) au (ops/unit t anchor)
        p (:parent au) fs (when p (sx/forms t p))]
    (case ch
      ("l" "right") (if-let [nx (get fs (inc (:j u)))]
                      (let [n (sx/node t nx)] (assoc st :sel [(min (:a au) (:a u)) (:end n)]))
                      (say st "No more forms after." :quiet))
      ("h" "left") (if-let [pv (and (pos? (:i u)) (get fs (dec (:i u))))]
                     (let [n (sx/node t pv)] (assoc st :sel [(:start n) (max (:b au) (:b u))]))
                     (say st "No more forms before." :quiet))
      ("esc" "v") (assoc st :mode :normal :anchor nil :msg nil)
      ;; anything else acts on the extended selection
      (normal-key (assoc st :mode :normal :anchor nil) ch))))

(defn- prompt-key [st ch]
  (let [pr (:prompt st) txt (:text pr)]
    (case ch
      "esc" (assoc st :mode :normal :prompt nil)
      "backspace" (assoc-in st [:prompt :text] (if (empty? txt) txt (subs txt 0 (dec (count txt)))))
      "enter" (case (:kind pr)
                :search (search-step (assoc st :mode :normal :prompt nil :search {:q txt}) 1)
                :palette (let [hits (palette-hits txt (:lang st)) c (get hits (min (or (:cursor pr) 0) (dec (count hits))))]
                           (if c (run-command (assoc st :mode :normal :prompt nil) (:id c) nil)
                             (assoc st :mode :normal :prompt nil))))
      ("down" "ctrl-n" "tab") (update-in st [:prompt :cursor] (fn [c] (inc (or c 0))))
      ("up" "ctrl-p" "shift-tab") (update-in st [:prompt :cursor] (fn [c] (max 0 (dec (or c 0)))))
      (cond
        (= ch "space") (assoc st :prompt (assoc pr :text (str txt " ") :cursor 0))
        (= 1 (count ch)) (assoc st :prompt (assoc pr :text (str txt ch) :cursor 0))
        :else st))))

(defn palette-hits
  "Commands whose label or doc mention every word of `q`."
  ([q] (palette-hits q :enchant))
  ([q lang]
  (let [ws (remove str/blank? (str/split (str/lower-case (str q)) #" "))]
    (vec (filter (fn [c] (let [hay (str/lower-case (str (:label c) " " (:doc c) " " (name (:group c))))]
                           (every? (fn [w] (str/includes? hay w)) ws)))
                 (commands-for lang))))))

(defn- history-key [st ch]
  (let [n (count (:records (:hist st))) k (or (:scrub st) n)]
    (case ch
      ("k" "up" "[" "h" "left") (assoc st :scrub (max 0 (dec k)))
      ("j" "down" "]" "l" "right") (assoc st :scrub (min n (inc k)))
      ("g g") st
      "enter" (if (= k n) (assoc st :mode :normal :scrub nil :panel :card)
                (let [past (hist/source-as-of (:hist st) (:src st) k)]
                  (-> (assoc st :mode :normal :scrub nil :panel :card)
                      (commit {:change [[0 (count (:src st)) past]] :sel (:sel st)}
                              {:op :restore :label (str "Restore the file as it was after edit " k)}))))
      ("esc" "q" "space") (assoc st :mode :normal :scrub nil :panel :card :msg nil)
      st)))

;; ── folding: which lines show ───────────────────────────────────────────
;;
;; `:folds` holds the start offsets of folded Org sections. With folds, the
;; screen shows only the visible lines; `:top` stays a real line number and
;; rows map to lines through `visible-lines`.

(defonce ^:private visible-memo (atom nil))

(defn visible-lines
  "The line numbers on screen, in order, or nil when every line shows."
  [st t]
  (when (and (org? st) (seq (:folds st)))
    (let [k [(:src t) (:folds st)] m @visible-memo]
      (if (and m (= (:k m) k)) (:v m)
        (let [hidden (org/hidden-lines t (:folds st))
              v (filterv (fn [l] (not (contains? hidden l))) (range (sx/line-count t)))]
          (reset! visible-memo {:k k :v v}) v)))))

(defn folded-line?
  "Does line `ln` hold the headline of a folded section?"
  [st t ln]
  (and (seq (:folds st)) (contains? (:folds st) (sx/line-start t ln))))

(defn- vis-index
  "Where line `ln` falls among the visible lines `vis` (the nearest visible
   line at or before it)."
  [vis ln]
  (loop [lo 0 hi (dec (count vis))]
    (if (>= lo hi) lo
      (let [mid (quot (+ lo hi 1) 2)]
        (if (<= (nth vis mid) ln) (recur mid hi) (recur lo (dec mid)))))))

(defn row-line
  "The line shown at screen row `row`."
  [st t row]
  (if-let [vis (visible-lines st t)]
    (nth vis (min (dec (count vis)) (+ (vis-index vis (or (:top st) 0)) row)) nil)
    (+ (or (:top st) 0) row)))

(defn- reveal
  "Unfold the sections that hide the selection or the caret."
  [st]
  (if (empty? (:folds st)) st
    (let [t (tree st)
          p (if (= :insert (:mode st)) (or (first (:carets st)) 0) (first (:sel st)))
          ln (sx/line-of t (min p (:len t)))
          keep (set (filter (fn [f] (not (contains? (org/hidden-lines t #{f}) ln))) (:folds st)))]
      (if (= keep (:folds st)) st (assoc st :folds keep)))))

(defn- keep-visible
  "Scroll so the selection (or the caret) stays on screen."
  [st]
  (let [st (reveal st)
        t (tree st)
        vis (visible-lines st t)
        p (if (= :insert (:mode st)) (or (first (:carets st)) 0) (first (:sel st)))
        ln (sx/line-of t (min p (:len t)))
        h (max 5 (:rows @viewport))
        ;; work in row space: indexes into the visible lines
        n (if vis (count vis) (sx/line-count t))
        idx (fn [l] (if vis (vis-index vis l) l))
        at (fn [i] (if vis (nth vis (max 0 (min (dec n) i))) i))
        r (idx ln)
        top (idx (or (:top st) 0))
        margin (min 3 (quot h 4))
        top (cond (< r (+ top margin)) (max 0 (- r margin))
                  (> r (- (+ top h) margin 1)) (max 0 (- (+ r margin 1) h))
                  :else top)]
    (assoc st :top (at (max 0 (min top (max 0 (- n 3))))))))

(defn handle-key
  "One key event, in whatever mode the editor is in."
  [st ev]
  (let [ch (chord ev)
        st (if (:tip st) (assoc st :tip nil) st)
        st (case (:mode st)
             :insert (insert-key st ch)
             :select (select-key st ch)
             :prompt (prompt-key st ch)
             :history (history-key st ch)
             :balance (balance-key st ch)
             (normal-key st ch))]
    (keep-visible st)))

(defn handle-click [st {:keys [row col]}]
  (keep-visible (click st (row-line st (tree st) row) col)))

;; ── the mouse ───────────────────────────────────────────────────────────

(defn offset-at
  "The file offset under (row, col) of the visible code, or nil past the end."
  [st row col]
  (let [t (tree st) line (when (>= row 0) (row-line st t row))]
    (when (and line (>= row 0) (< line (sx/line-count t)))
      (let [ls (sx/line-start t line) le (sx/line-end t line) p (+ ls (max 0 col))]
        (when (< p le) p)))))

(defn hover
  "Remember what the mouse is over (nil when it leaves the code)."
  [st {:keys [row col]}]
  (let [p (when (and row (>= row 0)) (offset-at st row col))
        id (when p (sx/node-at (tree st) p))
        h (when (and id (pos? id)) {:id id :row row :col col :p p})]
    (if (= (:id h) (:id (:hover st))) st (assoc st :hover h))))

(defn scroll
  "Scroll the code by `dy` lines, leaving the selection where it is."
  [st dy]
  (let [t (tree st) vis (visible-lines st t)]
    (if vis
      (let [i (max 0 (min (max 0 (- (count vis) 3)) (+ (vis-index vis (or (:top st) 0)) dy)))]
        (assoc st :top (nth vis i) :hover nil))
      (let [n (sx/line-count t)]
        (assoc st :top (max 0 (min (max 0 (- n 3)) (+ (or (:top st) 0) dy))) :hover nil)))))

(defn paste-text
  "Text from the clipboard: typed in at the carets, or a new form after the selection."
  [st text]
  (case (:mode st)
    :insert (apply-in-insert st (mapv (fn [p] [p p text]) (:carets st)))
    :normal (commit st (ops/paste (tree st) (:sel st) text :after) {:op :paste :label "Paste"})
    st))

(defn goto
  "Select the top-level form starting at `p` and bring it near the top."
  [st p]
  (let [t (tree st) sel (snap t [p (inc p)]) ln (sx/line-of t (first sel))
        h (max 5 (:rows @viewport)) top (or (:top st) 0)
        n (sx/line-count t)
        end-ln (sx/line-of t (max (first sel) (dec (second sel))))
        ;; scroll only when the definition is not already in view
        top (cond (<= n h) 0
                  (and (>= ln top) (< end-ln (+ top h))) top
                  :else (max 0 (- ln 2)))]
    (assoc st :sel sel :mode :normal :pending [] :msg nil :extra [] :top top)))

(declare open-menu type-here select-span scrub-to)

(defn handle-event
  "Every event the editor's screen sends: keys, clicks, the mouse, commands."
  [st ev]
  (let [[k x] (if (vector? ev) ev [ev nil])
        st (if (and (:menu st) (not (contains? #{:ed/hover :ed/menu} k))) (assoc st :menu nil) st)]
    (case k
      :ed/menu (open-menu st x)
      :ed/double (keep-visible (type-here st x))
      :ed/select (select-span st x)
      :ed/scrub (scrub-to st x)
      :ed/restore (if (= :history (:mode st)) (keep-visible (handle-key st {:key :enter})) st)
      :ed/key (handle-key st x)
      :ed/click (if (= :balance (:mode st)) st (handle-click st x))
      :ed/hover (if (:menu st) st (hover st x))
      :ed/scroll (scroll st (or (:dy x) 0))
      :ed/goto (if (contains? #{:normal :select} (:mode st)) (goto st x) st)
      :ed/run (if (and (= :normal (:mode st)) (get by-id x)
                       (let [ls (:langs (get by-id x))] (or (nil? ls) (contains? ls (or (:lang st) :enchant)))))
                (keep-visible (run-command (assoc st :pending [] :count nil :panel :card) x nil)) st)
      :ed/choose (if (= :balance (:mode st)) (keep-visible (if (= x :all) (balance-all st) (choose-fix st x))) st)
      :ed/keep-typing (if (= :balance (:mode st)) (balance-key st "esc") st)
      :ed/leave-as-is (if (= :balance (:mode st)) (balance-key st "!") st)
      :ed/paste (keep-visible (paste-text st (str x)))
      st)))

(defn- point-at
  "The file offset at (row, col) of the visible code, clamped to its line."
  [st row col]
  (let [t (tree st) line (max 0 (min (+ (or (:top st) 0) row) (dec (sx/line-count t))))
        ls (sx/line-start t line) le (sx/line-end t line)]
    (min le (+ ls (max 0 col)))))

(defn open-menu
  "Right-click: select the form under the mouse and offer what fits it."
  [st {:keys [row col]}]
  (if (not= :normal (:mode st)) st
    (let [t (tree st) p (point-at st row col)
          id (or (sx/node-at t p) (when (pos? p) (sx/node-at t (dec p))))]
      (if (and id (pos? id))
        (assoc (select-id st id) :menu {:row row :col col} :hover nil :msg nil)
        st))))

(defn type-here
  "Double-click: start typing at that spot."
  [st {:keys [row col]}]
  (if (not= :normal (:mode st)) st
    (let [p (point-at st row col)]
      (assoc (enter-insert st nil [p] "Type") :menu nil :hover nil))))

(defn select-span
  "Select the form spanning [a b] (a breadcrumb, a search hit)."
  [st [a b]]
  (if (contains? #{:normal :select} (:mode st))
    (assoc st :sel (snap (tree st) [a b]) :extra [] :mode :normal :msg nil)
    st))

(defn scrub-to
  "Show the file as it was after edit `k` of the history."
  [st k]
  (let [n (count (:records (:hist st)))]
    (if (zero? n) st (assoc st :mode :history :panel :history :scrub (max 0 (min n k))))))
