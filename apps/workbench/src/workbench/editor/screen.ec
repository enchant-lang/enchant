;; workbench.editor.screen — the editor's screen, one portable tree for TUI, GUI and Web.
;;
;;   ┌ file · dirty ───────────────────────────────────── edits · history ┐
;;   │ definitions │ code (the selected form lit, its parent's delimiters │
;;   │  by kind,   │ marked, errors, matches, carets; the  │ inspector:    │
;;   │  arguments, │ form under the mouse tinted, with a   │ what it is,   │
;;   │  changes    │ card about it floating by)            │ its doc, what │
;;   │             │                                       │ to do with it │
;;   └ MODE  path › to › form            message           keys · L:C ────┘
;;
;; The code is drawn by a `:code-surface` part: rows of runs the view styles
;; itself (syntax roles, selection fills), so every target paints the same
;; thing and nothing is left to a text widget's own idea of an editor.
(ns ^:native workbench.editor.screen
  (:require [clojure.string :as str]
            [ui.render.engine.layout :as layout]
            [dev.source.syntax :as sx]
            [dev.source.ops :as ops]
            [dev.source.history :as hist]
            [workbench.editor.analysis :as views]
            [workbench.editor.lessons :as lessons]
            [workbench.editor :as ed]
            [workbench.editor.parts :as p]))

;; ── small parts ─────────────────────────────────────────────────────────
;; (the reusable ones are in workbench.editor.parts)

(def ^:private tx p/tx)
(def ^:private row p/row)
(def ^:private col p/col)
(def ^:private spacer p/spacer)
(def ^:private clip p/clip)
(def ^:private glyph p/glyph)
(def ^:private key-label p/key-label)
(defn- clip-left [s n] (let [s (str s) e (glyph :ell)] (if (> (count s) n) (str e (subs s (- (count s) (- n (count e))))) s)))
(defn- kbd ([k] (p/chip k)) ([k w] (p/chip k w)))

(def ^:private mode-paint
  {:normal [:accent :solid] :insert [:success :solid] :select [:info :solid]
   :prompt [:warning :solid] :history [:warning :solid] :balance [:danger :solid]})

(defn- mode-name [st]
  (case (:mode st)
    :prompt (if (= :palette (get-in st [:prompt :kind])) "COMMAND" "SEARCH")
    :balance "PAIR"
    (str/upper-case (name (:mode st)))))

;; ── code rows ───────────────────────────────────────────────────────────

(defn- cuts-in [ls le spans]
  (reduce (fn [acc [a b]] (cond-> acc (< ls a le) (conj a) (< ls b le) (conj b))) #{ls le} spans))

(defn- covering
  "The last of `spans` ([a b x]) that covers offset `p`."
  [spans p]
  (reduce (fn [found [a b x]] (if (and (<= a p) (< p b)) x found)) nil spans))

(defonce ^:private saved-lines-memo (atom nil))

(defn- saved-lines
  "The lines of the file as last saved, as a set (read once per save)."
  [st]
  (let [s (or (:saved-src st) "") m @saved-lines-memo]
    (if (and m (identical? (:src m) s)) (:lines m)
      (let [ls (set (map str/trimr (str/split s #"\n")))] (reset! saved-lines-memo {:src s :lines ls}) ls))))

(defn code-rows
  "Rows for the code surface: lines `top`..`top`+`h` of `src`, styled."
  [st src t top h]
  (let [n-lines (sx/line-count t)
        ;; the lines on screen: all from `top`, or only the visible ones when Org sections are folded
        vis (ed/visible-lines st t)
        lns (if vis
              (let [i (loop [i 0] (if (and (< i (count vis)) (< (nth vis i) top)) (recur (inc i)) i))]
                (vec (take h (drop i vis))))
              (vec (range top (inc (min (dec n-lines) (+ top h -1))))))
        top (or (first lns) top)
        last-ln (or (peek lns) top)
        a (sx/line-start t top) b (sx/line-end t (max top last-ln))
        toks (sx/paint t a b)
        insert? (or (= :insert (:mode st)) (and (= :balance (:mode st)) (seq (:carets st))))
        past? (some? (:scrub st))
        sel (when-not (or insert? past?) (:sel st))
        sel-id (when sel (:id (ops/unit t sel)))
        sel-n (when sel-id (sx/node t sel-id))
        parent (when sel-n (let [p (:parent sel-n)] (when (and p (not (sx/root? (sx/node t p)))) (sx/node t p))))
        ;; fills, lowest priority first
        fills (vec (concat
                     (for [e (sx/errors t)] (let [n (sx/node t (:id e))]
                                              [(:start n) (if (sx/coll-node? n) (:open-end n) (:end n)) :error]))
                     (when-let [q (and (not past?) (get-in st [:search :q]))]
                       (when-not (str/blank? q) (map (fn [[x y]] [x y :match]) (ops/search t q))))
                     (when-let [f (and (not past?) (:flash st))] [[(first f) (second f) :flash]])
                     (when-not past? (map (fn [[x y]] [x y :extra]) (:extra st)))
                     (when-let [hid (and (not insert?) (not past?) (get-in st [:hover :id]))]
                       (when-let [hn (sx/node t hid)]
                         (when-not (and sel (<= (first sel) (:start hn)) (>= (second sel) (:end hn)))
                           [[(:start hn) (:end hn) :hover]])))
                     (when sel [[(first sel) (second sel) :sel]])
                     (when insert? (map (fn [p] [p (inc p) :caret]) (:carets st)))))
        ;; bold delimiters: the selection's own, and its parent's in accent
        strong (vec (concat
                      (when (and sel-n (or (sx/coll-node? sel-n) (sx/prefix? sel-n)))
                        (cond-> [[(:start sel-n) (:open-end sel-n) :strong]]
                          (:close-start sel-n) (conj [(:close-start sel-n) (:end sel-n) :strong])))
                      (when (and parent (sx/coll-node? parent))
                        (cond-> [[(:start parent) (:open-end parent) :prefix]]
                          (:close-start parent) (conj [(:close-start parent) (:end parent) :prefix])))
                      ;; the form under the mouse shows where it opens and closes
                      (when-let [hn (and (not insert?) (not past?) (some->> (get-in st [:hover :id]) (sx/node t)))]
                        (when (sx/coll-node? hn)
                          (cond-> [[(:start hn) (:open-end hn) :strong]]
                            (:close-start hn) (conj [(:close-start hn) (:end hn) :strong]))))))
        saved (when-not past? (saved-lines st))
        err-lines (set (map (fn [e] (sx/line-of t (:start e))) (sx/errors t)))
        toks (vec toks)
        n-toks (count toks)
        cur-ln (sx/line-of t (if insert? (or (first (:carets st)) 0) (or (first (:sel st)) 0)))
        carets (set (when insert? (:carets st)))
        overlapping (fn [spans ls le] (filterv (fn [[x y]] (and (< x le) (> y ls))) spans))]
    ;; tokens are sorted and disjoint: one pointer walks them line by line
    (loop [k 0 i 0 out []]
      (if (>= k (count lns))
        out
        (let [ln (nth lns k)
              ls (sx/line-start t ln) le (sx/line-end t ln)
              i (loop [i i] (if (and (< i n-toks) (<= (nth (nth toks i) 1) ls)) (recur (inc i)) i))
              line-toks (loop [j i acc []] (if (and (< j n-toks) (< (first (nth toks j)) le))
                                              (recur (inc j) (conj acc (nth toks j))) acc))
              line-fills (overlapping fills ls le)
              line-strong (overlapping strong ls le)
              line (str/replace (subs src ls le) "\t" " ")
              ;; a selection does not paint the indentation of the lines it continues on
              indent-end (+ ls (count (or (re-find #"^[ \t]*" line) "")))
              cs (sort (conj (cuts-in ls le (concat line-toks line-fills line-strong)) indent-end))
              runs (loop [cs cs acc []]
                     (if (empty? (rest cs)) acc
                       (let [x (first cs) y (second cs)
                             fill (covering line-fills x)
                             fill (if (and (contains? #{:sel :extra :flash :hover} fill) (< x indent-end)) nil fill)
                             bold (covering line-strong x)
                             ink (cond (= fill :caret) :caret bold bold :else (or (covering line-toks x) :plain))]
                         (recur (rest cs) (if (< x y) (conj acc [(subs line (- x ls) (- y ls)) ink fill (boolean bold)]) acc)))))
              runs (cond-> runs
                     (contains? carets le) (conj [" " :caret :caret false])
                     (ed/folded-line? st t ln) (conj [" …" :dim nil false]))]
          (recur (inc k) i
                 (conj out {:n (str (inc ln)) :cur? (= ln cur-ln) :runs runs
                            :mark (cond (contains? err-lines ln) :error
                                        (and saved (not (str/blank? line)) (not (contains? saved (str/trimr line)))) :changed
                                        :else nil)
                            :fill (cond past? :past (= ln cur-ln) :line :else nil)})))))))

;; ── definitions ───────────────────────────────────────────────────────

(defn- def-card
  "A definition, as a card: what it is, how it is called, its doc, what the
   compiler knows of it and who uses it. Shown in the inspector and by the
   mouse."
  [st t top w & [{:keys [compact? note]}]]
  (let [info (lessons/def-info t top)
        row-info (some (fn [r] (when (= (:id r) top) r)) (:rows (:views st)))
        nm (:name info)
        facts (when (and row-info (not= :insert (:mode st))) (views/facts (:views st) t row-info))
        callers (views/callers (:views st) nm)
        change (get (views/changes (:views st)) nm)
        live (when (not (ed/dirty? st)) (hist/live-since (:hist st) (hist/digest (:src st))))
        ret (when (and (:ret-tag facts) (not= "Unknown" (:ret-tag facts))) (:ret-tag facts))]
    (col {:gap (if compact? 6 10)}
      (row {:gap 8 :align :center}
        (p/tag (:role info) (if (= "Value" (:role info)) :info :accent))
        (tx {:ink :text-3 :type :small} (str "line " (:line info)))
        (spacer)
        (case change
          :new (tx {:ink :success :type :small} "new")
          :changed (tx {:ink :warning :type :small} "changed")
          (when-not compact?
            (if live (tx {:ink :success :type :small} (str "live " (hist/ago live))) (tx {:ink :text-3 :type :small} "saved")))))
      (tx {:ink :text :type :title} (clip nm (- w 2)))
      (when (seq (:arglists info))
        (apply col {:gap 2}
          (for [a (:arglists info)] (p/code (clip (lessons/call-shape nm a) w) {:ink :accent}))))
      (when-let [v (:value info)] (p/code (clip (str "= " v) w)))
      (when-let [d (:doc info)] (p/prose d {:ink :text-2}))
      (when (or (seq facts) (:pure? info) ret)
        (row {:gap 6 :align :center}
          (if (or (:pure facts) (:pure? info)) (p/tag "pure" :success) (when (seq facts) (p/tag "effects" :warning)))
          (when ret (tx {:ink :text-2 :type :small} (str "returns " ret)))))
      (if (seq callers)
        (p/prose (str "Used by " (str/join ", " (map (fn [c] (str "`" c "`")) callers))) {:ink :text-2})
        (when-not compact? (tx {:ink :text-3 :type :small} (if (:document-buffer? st) "No other uses in this cell" "Not used elsewhere in this file"))))
      (when note (tx {:ink :text-3 :type :small} note)))))

(def ^:private role-words
  {:list "List" :vector "Vector" :map "Map" :set "Set" :fn "Function literal" :symbol "Symbol"
   :keyword "Keyword" :string "String" :regex "Pattern" :number "Number" :char "Character"
   :literal "Literal" :comment "Comment" :discard "Turned off" :quote "Quoted" :syntax-quote "Template"
   :deref "Deref" :meta "Metadata" :error "Unpaired" :root "File"})

(defn- ns-title
  "The name an `(ns …)` form gives, without its metadata."
  [t id]
  (when-let [f (second (sx/forms t id))]
    (let [f (if (= :meta (:kind (sx/node t f))) (last (sx/forms t f)) f)]
      (when f (sx/text t f)))))

(defn- ns-requires
  "What an `(ns …)` form requires: [[lib alias-or-nil] …]."
  [t id]
  (vec (for [c (sx/forms t id)
             :when (and (= :list (:kind (sx/node t c)))
                        (= ":require" (some->> (first (sx/forms t c)) (sx/text t))))
             spec (rest (sx/forms t c))
             :let [k (:kind (sx/node t spec))
                   parts (if (= :vector k) (mapv (fn [f] (sx/text t f)) (sx/forms t spec)) [(sx/text t spec)])
                   i (sx/position parts ":as")]]
         [(first parts) (when i (get parts (inc i)))])))

(defn- form-role
  "What the selected form is, in a word, and its title: [role title mono?]."
  [t id c]
  (let [n (sx/node t id) h (:head c)]
    (cond
      (= "ns" h) ["Namespace" (or (ns-title t id) "ns") false]
      (and h (sx/def-name t id)) [(:role (lessons/def-info t id)) (sx/def-name t id) false]
      (and h (contains? sx/special-heads h)) ["Form" (str "(" h " …)") true]
      h ["Call" (str "(" h " …)") true]
      :else [(get role-words (:kind c) (str/capitalize (name (:kind c)))) (:title c) true])))

(defn- inspector
  "The selected form: what it is, where it sits, what it means here, and
   what can be done with it."
  [st t w]
  (let [id (ed/sel-node st)
        c (lessons/card t id)
        u (ed/sel-unit st)
        run? (and (:i u) (not= (:i u) (:j u)))
        top (sx/top-level t id)
        ;; the definition itself, its head or its name: the definition's card
        own? (and (not= id top) (= (:parent (sx/node t id)) top) (= :symbol (:kind c))
                  (let [txt (sx/text t id)] (or (= txt (sx/head-text t top)) (= txt (sx/def-name t top)))))
        top-def? (and (or (= id top) own?) (sx/def-name t top) (not= "ns" (sx/head-text t top)))
        [role title mono?] (form-role t id c)
        ;; a name in a definition, or a use of one in this file: its card
        ref (when-let [nm (cond (= :symbol (:kind c)) (sx/text t id)
                                (and (:head c) (not (contains? sx/special-heads (:head c)))) (:head c))]
              (some (fn [f] (when (and (= nm (sx/def-name t f)) (not= "ns" (sx/head-text t f))) f)) (sx/forms t 0)))]
    (col {:gap 18}
      (if top-def?
        (def-card st t top w)
        (col {:gap 8}
          (row {:gap 8 :align :center}
            (p/tag (if run? "Forms" role) :accent)
            (when (:place c) (p/prose (clip (:place c) (- w 12)) {:ink :text-3 :type :small})))
          (if mono?
            (p/code (clip (if run? (str (inc (- (:j u) (:i u))) " forms") title) w) {:ink :text :type :mono})
            (tx {:ink :text :type :title} (clip title w)))
          (when (:lesson c) (p/prose (:lesson c)))
          (when (= "Namespace" role)
            (let [reqs (ns-requires t id)]
              (when (seq reqs)
                (col {:gap 4}
                  (p/caption "Requires")
                  (apply col {:gap 2}
                    (for [[lib alias] reqs]
                      (row {:gap 8 :align :center}
                        (p/code (clip lib (- w 10)) {:ink :text})
                        (when alias (tx {:ink :text-3 :type :small} (str "as " alias))))))))))))
      (when (and ref (not top-def?))
        (col {:gap 8} (p/caption "Defined here") (def-card st t ref w {:compact? true})))
      (when-let [e (:eval st)]
        (col {:gap 6}
          (p/caption (if (:ok e) "Result" "Error"))
          (p/code (clip (str/trim (:text e)) (* 3 w)) {:ink (if (:ok e) :success :danger)})))
      (col {:gap 2}
        (p/caption "Actions")
        (apply col {:gap 1}
          (for [cmd (take 6 (ed/applicable st))] (p/action cmd {:w w})))))))

(defn- menu-card
  "What the right-click offers: every command that fits the form, by group."
  [st t]
  (let [id (ed/sel-node st) c (lessons/card t id)
        cmds (concat (ed/applicable st)
                     (keep ed/by-id [:edit/yank :edit/duplicate :struct/wrap-paren :struct/discard]))
        cmds (vals (into (array-map) (map (fn [c] [(:id c) c]) cmds)))]
    (col {:gap 4}
      (row {:pad [2 6] :gap 8 :align :center}
        (p/code (clip (:title c) 30) {:ink :text-2}))
      (apply col {:gap 0}
        (for [cmd cmds] (p/action cmd {:w 34}))))))

(def ^:private prefix-names
  {"m" "match and surround" "m s" "surround with" "m r" "change delimiters to"
   "g" "go" "space" "menu"})

(defn- which-key [st w]
  (let [pend (:pending st) here (str/join " " pend)]
    (col {:gap 10}
      (row {:gap 8 :align :center}
        (kbd here)
        (tx {:ink :text :type :heading} (get prefix-names here "then")))
      (apply col {:gap 1}
        (for [[k label] (ed/continuations pend (:lang st))
              :let [sub (str here " " k)]]
          (row {:gap 10 :align :center :pad (if (p/web?) [2 6] 0)} (kbd k 4)
               (tx {:ink (if (contains? prefix-names sub) :accent :text-2)}
                   (clip (if (contains? prefix-names sub) (str (get prefix-names sub) " " (glyph :ell)) label) (- w 7)))))))))

(defn- help-panel [st w]
  (apply col {:gap 16}
    (tx {:ink :text :type :title} "Every key")
    (for [[g title] ed/groups
          :let [cs (filter (fn [c] (= g (:group c))) (ed/commands-for (:lang st)))]
          :when (seq cs)]
      (col {:gap 2}
        (p/caption title)
        (apply col {:gap 1}
          (for [c cs] (p/action c {:w w})))))))

(defn- history-panel [st w]
  (let [rs (:records (:hist st)) n (count rs) k (or (:scrub st) n)]
    (col {:gap 10}
      (row {:gap 8} (tx {:ink :text :type :title} "History") (spacer)
           (tx {:ink :text-3 :type :small} (str n " edit" (when (not= 1 n) "s"))))
      (p/prose (cond (= k n) "This is now. `k` steps back through time; Enter restores the file as it was then, as a new edit."
                     (zero? k) "As the file was opened. Enter restores it (as a new edit); Esc returns to now."
                     :else (str "As it was after #" k ". Enter restores it (as a new edit); Esc returns to now."))
               {:ink :text-3})
      (apply col {:gap 1}
        (for [i (range (dec n) (max -1 (- n 30)) -1)
              :let [r (nth rs i) here? (= (inc i) k)]]
          (row {:gap 8 :surface (when here? :selected) :pad (if (p/web?) [2 6] 0) :rounded true
                :on-click [:ed/scrub (inc i)] :key (keyword (str "hist-" (inc i))) :title (:typed r)}
            (tx {:ink (if here? :accent :text-3) :type :mono} (str (if here? (glyph :here) " ") (inc i)))
            (tx {:ink (case (:kind r) :live :success :undo :warning :redo :warning :text)} (clip (:label r) (- w 18)))
            (spacer)
            (tx {:ink :text-3 :type :small} (hist/ago (:at r))))))
      (row {:gap 8 :surface (when (zero? k) :selected) :pad (if (p/web?) [2 6] 0) :rounded true
            :on-click [:ed/scrub 0] :key :hist-0}
        (tx {:ink (if (zero? k) :accent :text-3) :type :mono} (str (if (zero? k) (glyph :here) " ") "0"))
        (tx {:ink :text-3} "As opened"))
      (when (and (p/web?) (< k n))
        (row {:gap 8}
          (p/button "Restore this version" [:ed/restore] {:tone :accent :hint "Enter"})
          (p/button "Back to now" [:ed/key {:key :esc}] {:hint "Esc"}))))))

(defn- palette-panel [st w]
  (let [pr (:prompt st) hits (ed/palette-hits (:text pr) (:lang st)) cur (min (or (:cursor pr) 0) (max 0 (dec (count hits))))]
    (col {:gap 10}
      (row {:gap 8} (tx {:ink :text :type :title} "Commands") (spacer) (tx {:ink :text-3 :type :small} (str (count hits))))
      (apply col {:gap 1}
        (for [[i c] (map-indexed vector (take 18 hits))]
          (row {:gap 8 :surface (when (= i cur) :selected) :pad (if (p/web?) [3 6] 0) :rounded true :align :center
                :on-click [:ed/run (:id c)] :title (:doc c)}
            (tx {:ink (if (= i cur) :accent :text)} (clip (:label c) (- w 10)))
            (spacer)
            (kbd (first (:keys c)))))))))

(defn- balance-panel
  "Typing (or the file) left a delimiter unpaired: the problem, and the ways
   to pair it, best first."
  [st w]
  (let [b (:balance st) pr (:problem b) fs (:fixes b) leave? (= :leave (:then b))]
    (col {:gap 14}
      (row {:gap 8 :align :center}
        (p/tag "Unpaired" :danger)
        (when (> (:count b) 1) (tx {:ink :text-3 :type :small} (str (:count b) " delimiters"))))
      (p/prose (:what pr) {:ink :text})
      (when (seq fs)
        (col {:gap 4}
          (p/caption "Fix it")
          (apply col {:gap 2}
            (concat
              (map-indexed (fn [i f] (p/choice i (:label f) {:w w :best? (zero? i)
                                                              :hint (when (pos? (:left f)) (str (:left f) " still unpaired after"))}))
                           fs)
              (when (> (:count b) 1)
                [(row {:gap 10 :pad (if (p/web?) [4 6] 0) :align :center :rounded true :on-click [:ed/choose :all] :key :choice-all}
                   (kbd "a") (tx {:ink :text-2} "Pair them all, best fix first"))])))))
      (col {:gap 2}
        (row {:gap 10 :pad (if (p/web?) [3 6] 0) :align :center :rounded true :on-click [:ed/keep-typing] :key :choice-keep}
          (kbd "esc") (tx {:ink :text-2} (if leave? "Keep typing" "Don't save yet")))
        (row {:gap 10 :pad (if (p/web?) [3 6] 0) :align :center :rounded true :on-click [:ed/leave-as-is] :key :choice-as-is}
          (kbd "!") (tx {:ink :text-3} (if leave? "Leave it unpaired" "Save it as it is")))))))

(defn- tip-box [st w]
  (when-let [k (:tip st)]
    (when-let [s (get lessons/tips k)]
      (row {:gap 8 :surface :inset :pad [8 8] :rounded true}
        (tx {:ink :warning} (glyph :tip))
        (p/prose s {:ink :text})))))

;; ── the card by the mouse ───────────────────────────────────────────────

(defn hover-card
  "What the form under the mouse means, as a small card: the function a
   `defn` (or a use of a name) defines, a local's binding, a core
   function's doc. Nil for forms that need no words."
  [st t w]
  (when-let [h (:hover st)]
    (let [id (:id h) n (sx/node t id)]
      (when (and n (= :symbol (:kind n)))
        (let [nm (sx/text t id)
              par (:parent n) top (sx/top-level t id)
              head? (and par (= id (first (sx/forms t par))))
              ;; `defn` itself, or the name it defines: the function, not the macro
              def-here (when (and (= par top) (sx/def-name t top) (not= "ns" (sx/head-text t top))
                                  (or head? (= nm (sx/def-name t top))))
                         top)
              local (when-not def-here (lessons/binding-of t id))
              def-there (when-not (or def-here local)
                          (some (fn [f] (when (and (= nm (sx/def-name t f)) (not= "ns" (sx/head-text t f))) f)) (sx/forms t 0)))
              rt (when-not (or def-here local def-there) (lessons/runtime-doc nm))
              special (get lessons/heads nm)]
          (cond
            def-here (def-card st t def-here w {:compact? true
                                                :note (when head? (str/replace (or (get lessons/heads (sx/head-text t top)) "") "`" ""))})
            def-there (def-card st t def-there w {:compact? true})
            local (col {:gap 6}
                    (row {:gap 8 :align :center} (p/tag (if (= :param (:how local)) "Parameter" "Local") :info)
                         (tx {:ink :text-3 :type :small} (str "line " (:line local))))
                    (p/code nm {:ink :text})
                    (p/prose (if (= :param (:how local))
                               (str "What a caller passes to `" (or (:owner local) (:head local)) "`.")
                               (str "Bound by `" (:head local) "`; it exists only inside that form."))))
            (or rt special)
            (col {:gap 6}
              (row {:gap 8 :align :center}
                (p/tag (if (contains? sx/special-heads nm) "Form" "Core") :neutral)
                (when-let [al (:arglists rt)] (p/code (clip (pr-str al) (- w 10)) {:ink :text-3})))
              (p/code nm {:ink :accent})
              (p/prose (or special (first (str/split (str (:doc rt)) #"\n\n")))))
            :else nil))))))

;; ── outline ─────────────────────────────────────────────────────────────

(defn- def-glyph [head]
  (cond (contains? #{"defn" "defn-"} head) [:fn :accent]
        (= "defmacro" head) [:macro :warning]
        (contains? #{"def" "defonce"} head) [:val :info]
        (= "comment" head) [:note :text-3]
        :else [:other :text-3]))

(defn- outline [st t w h]
  (let [rows (remove (fn [r] (= "ns" (:head r))) (views/rows t))
        changes (views/changes (:views st))
        here (sx/top-level t (ed/sel-node st))
        errs (set (keep (fn [e] (sx/top-level t (:id e))) (sx/errors t)))
        idx (or (sx/position (mapv :id rows) here) 0)
        start (max 0 (min (- idx (quot h 2)) (- (count rows) h)))
        shown (take h (drop start rows))]
    (apply col {:gap (if (p/web?) 1 0)}
      (for [r shown
            :let [here? (= (:id r) here)
                  ch (get changes (:name r))
                  info (when (and (:head r) (str/starts-with? (:head r) "def")) (lessons/def-info t (:id r)))
                  args (:arglists info)
                  detail (cond (= 1 (count args)) (first args)
                               (seq args) (str (count args) " arities")
                               :else nil)
                  mark (cond (contains? errs (:id r)) [(glyph :warn) :danger] (= ch :new) ["+" :success]
                             (= ch :changed) [(glyph :dot) :warning] :else nil)
                  [g tone] (def-glyph (:head r))]]
        (p/nav-item {:glyph-k g :tone tone :nm (cond (= "comment" (:head r)) "comment"
                                (:level r) (str (apply str (repeat (dec (:level r)) " ")) (when (:todo r) (str (:todo r) " ")) (:name r))
                                :else (:name r)) :detail detail
                     :here? here? :mark mark :w w
                     :event [:ed/goto (:start r)] :key (keyword (str "def-" (:id r)))
                     :title (or (:doc info) (when info (str (:role info) " · line " (:line info))))})))))

;; ── bars ────────────────────────────────────────────────────────────────

(defn- crumb-items
  "The selection's ancestry, outermost first: [[label [start end]] …]."
  [t st]
  (if (= :insert (:mode st)) []
    (let [id (ed/sel-node st)
          chain (reverse (cons id (sx/ancestors-of t (:parent (sx/node t id)))))]
      (vec (for [i (filter pos? chain) :let [n (sx/node t i)]]
             [(case (:kind n)
                :list (let [h (sx/head-text t i) nm (sx/def-name t i)
                            hd (or h (some-> (first (sx/forms t i)) (as-> f (when (contains? sx/leaf-kinds (:kind (sx/node t f))) (sx/text t f)))))]
                        (cond nm (str h " " nm) hd (str "(" (clip hd 14) ")") :else (str "(" (glyph :ell) ")")))
                :vector (str "[" (glyph :ell) "]") :map (str "{" (glyph :ell) "}") :set (str "#{" (glyph :ell) "}") :fn (str "#(" (glyph :ell) ")")
                :section (clip (str (apply str (repeat (:level n) "*")) " " (:title n)) 22)
                (clip (sx/text t i) 18))
              [(:start n) (:end n)]])))))

(defn- crumbs [t st]
  (if (= :insert (:mode st)) ""
    (let [id (ed/sel-node st)
          chain (reverse (cons id (sx/ancestors-of t (:parent (sx/node t id)))))]
      (str/join (str " " (glyph :sep) " ")
                (for [i (filter pos? chain) :let [n (sx/node t i)]]
                  (case (:kind n)
                    :list (let [h (sx/head-text t i) nm (sx/def-name t i)
                                hd (or h (some-> (first (sx/forms t i)) (as-> f (when (contains? sx/leaf-kinds (:kind (sx/node t f))) (sx/text t f)))))]
                            (cond nm (str h " " nm) hd (str "(" (clip hd 14) ")") :else (str "(" (glyph :ell) ")")))
                    :vector (str "[" (glyph :ell) "]") :map (str "{" (glyph :ell) "}") :set (str "#{" (glyph :ell) "}") :fn (str "#(" (glyph :ell) ")")
                    :section (clip (str (apply str (repeat (:level n) "*")) " " (:title n)) 22)
                    (clip (sx/text t i) 18)))))))

(defn- top-bar [st t narrow?]
  (let [n-edits (count (filter (fn [r] (= :edit (:kind r))) (:records (:hist st))))
        btn (fn [label ev opts] (p/button label ev (assoc opts :compact? narrow?)))]
    (row {:key :toolbar :gap 8 :surface :inset :pad [0 8]}
      (tx {:ink :accent :type :heading} (glyph :brand))
      (let [p (or (:buffer-title st) (:path st) "scratch") i (str/last-index-of p "/")]
        (row {:gap 0}
          (when (and i (not narrow?)) (tx {:ink :text-3} (subs p 0 (inc i))))
          (tx {:ink :text :type :heading} (if i (subs p (inc i)) p))))
      (when (ed/dirty? st) (tx {:ink :warning} (str (glyph :dot) " unsaved")))
      (when-let [nm (and (not narrow?) (some (fn [f] (when (= "ns" (sx/head-text t f)) (ns-title t f))) (sx/forms t 0)))] (tx {:ink :text-3 :nowrap true} (str "ns " nm)))
      (spacer)
      (when (seq (sx/errors t)) (tx {:ink :danger} (str (count (sx/errors t)) " unbalanced")))
      (when (seq (:extra st)) (tx {:ink :info} (str (inc (count (:extra st))) " selections")))
      (if (p/web?)
        (row {:gap 2 :align :center}
          (btn "Undo" [:ed/run :hist/undo] {:hint "u" :glyph "↶" :off? (empty? (:undo (:hist st)))})
          (btn "Redo" [:ed/run :hist/redo] {:hint "U" :glyph "↷" :off? (empty? (:redo (:hist st)))})
          (btn "History" [:ed/run :hist/open]
                    {:hint (str "space h · " n-edits " edit" (when (not= 1 n-edits) "s") (when (:durable? (:hist st)) ", kept on disk")) :glyph "≡" :active? (= :history (:panel st))})
          (btn "Keys" [:ed/run :help/keys] {:hint "?" :glyph "⌨" :active? (= :help (:panel st))})
          (btn "Commands" [:ed/run :help/palette] {:hint ": or space space" :glyph "⌘"})
          (btn "Save" [:ed/run :file/save] {:hint "space w · ctrl-s" :tone (if (ed/dirty? st) :accent :neutral) :off? (not (ed/dirty? st))}))
        (tx {:ink :text-3} (str n-edits " edit" (when (not= 1 n-edits) "s")
                               (when (:durable? (:hist st)) " · history kept")))))))

(defn- status-bar [st t]
  (let [p (if (= :insert (:mode st)) (or (first (:carets st)) 0) (first (:sel st)))
        ln (sx/line-of t (min p (:len t))) cl (- p (sx/line-start t ln))
        msg (:msg st)
        prompt (:prompt st)]
    (row {:key :status :gap 8 :surface :inset :pad [0 8] :align :center}
      (when-not (p/web?) (tx {:paint (get mode-paint (:mode st) [:accent :solid]) :type :heading} (str " " (mode-name st) " ")))
      (if prompt
        (row {:gap 0}
          (tx {:ink :accent} (if (= :palette (:kind prompt)) ": " "/ "))
          (tx {:ink :text} (:text prompt))
          (tx {:paint [:accent :solid]} " "))
        (if (p/web?)
          (let [items (take-last 7 (crumb-items t st)) n (count items)]
            (apply row {:gap 2 :align :center}
              (map-indexed (fn [i [label span]]
                             (row {:gap 2 :align :center}
                               (when (pos? i) (tx {:ink :text-3} (glyph :sep)))
                               (row {:pad [0 5] :rounded true :on-click [:ed/select span] :key (keyword (str "crumb-" i))
                                     :title "Select this form"}
                                 (tx {:ink (if (= i (dec n)) :text :text-3) :type :mono :nowrap true} label))))
                           items)))
          (tx {:ink :text-3} (clip-left (crumbs t st) 60))))
      (spacer)
      (when (and msg (not prompt))
        (p/prose (clip (:text msg) 90) {:ink (case (:tone msg) :warn :warning :done :success :quiet :text-3 :text-2) :nowrap true}))
      (when (seq (:pending st)) (tx {:ink :accent} (str/join " " (map key-label (:pending st)))))
      (when (:count st) (tx {:ink :accent} (str (:count st) "×")))
      (tx {:ink :text-3} (str (inc ln) ":" (inc cl)))
      ;; on the Web the mode sits at the right: the left corner is the dev pin's
      (when (p/web?) [:span {:pill true :paint (get mode-paint (:mode st) [:accent :solid])} (mode-name st)]))))

;; ── the screen ──────────────────────────────────────────────────────────

(defonce screen-cols
  ;; The width the screen was last laid out at, in cells (TUI) — set by the
  ;; terminal, or by a headless driver.
  (atom nil))

(defn- terminal-cols [target]
  (or @screen-cols
      (when (= target :tui) (try (:cols (ec.tty/size)) (catch _ nil)))
      140))

(defn- truncate-rows
  "Cut rows to `cols` columns, ending a cut line with a dim marker."
  [rows cols]
  (mapv (fn [r]
          (let [len (reduce + 0 (map (fn [run] (count (first run))) (:runs r)))]
            (if (<= len cols) r
              (assoc r :runs
                     (loop [runs (:runs r) used 0 acc []]
                       (let [[txt ink fill b] (first runs) n (count (str txt))]
                         (cond
                           (empty? runs) acc
                           (< (+ used n) cols) (recur (rest runs) (+ used n) (conj acc (first runs)))
                           :else (conj (if (> (- cols 1 used) 0) (conj acc [(subs txt 0 (- cols 1 used)) ink fill b]) acc)
                                       [(glyph :more) :dim nil false]))))))))
        rows))

(defn screen
  "The whole editor for state `st` on `target` (:tui, :gui or :web)."
  [st target]
  (reset! p/target target)
  (let [web? (= target :web)
        past? (some? (:scrub st))
        src (if past? (hist/source-as-of (:hist st) (:src st) (:scrub st)) (:src st))
        t (ed/tree-of src)
        vp (or (:viewport st) (get @layout/code-viewports :code {:rows 40 :cols 100}))
        _ (reset! ed/viewport vp)
        h (:rows vp)
        top (min (or (:top st) 0) (max 0 (dec (sx/line-count t))))
        gutter (+ 2 (count (str (sx/line-count t))))
        cols (cond (= target :tui) (terminal-cols target) web? (or (:page vp) 160) :else 160)
        ;; narrow screens give the code the room: the outline goes first, then
        ;; (on a phone) the inspector; a panel that wants an answer stacks below
        narrow? (and web? (< cols 100))
        outline? (>= cols 118)
        side-w (cond web? 40 (>= cols 150) 42 (>= cols 118) 38 :else 34)
        outline-w (if web? 30 24)
        px (fn [n] (if (= target :tui) n (* n 9)))
        live-t (ed/tree st)
        cw (- side-w 2)
        inspecting? (not (or (contains? #{:balance} (:mode st))
                             (and (= :prompt (:mode st)) (= :palette (get-in st [:prompt :kind])))
                             (seq (:pending st))
                             (contains? #{:history :help} (:panel st))))
        side (cond
               (= :balance (:mode st)) (balance-panel st cw)
               (= :prompt (:mode st)) (if (= :palette (get-in st [:prompt :kind])) (palette-panel st cw) (inspector st live-t cw))
               (seq (:pending st)) (which-key st cw)
               (= :history (:panel st)) (history-panel st cw)
               (= :help (:panel st)) (help-panel st cw)
               :else (inspector st live-t cw))
        menu (when (and web? (:menu st) (= :normal (:mode st)))
               {:row (:row (:menu st)) :col (:col (:menu st)) :rows h :interactive? true :body (menu-card st live-t)})
        pop (when (and web? (not past?) (not menu) (contains? #{:normal :select} (:mode st)) (:hover st))
              (when-let [body (hover-card st live-t 44)]
                {:row (:row (:hover st)) :col (:col (:hover st)) :rows h :body body}))
        ns-name (some (fn [f] (when (= "ns" (sx/head-text live-t f)) (ns-title live-t f))) (sx/forms live-t 0))]
    (col {:key :editor-root :surface :frame :grow 1 :height :full}
      (top-bar st live-t narrow?)
      (:document-strip st)
      ((if narrow? col row) {:key :panes :grow 1 :gap (px 1) :align :stretch}
        (when outline?
          (col {:width (px outline-w) :surface :sunken :pad (if web? [12 8] [0 1]) :gap (if web? 10 0) :overflow :auto}
            (:document-outline st)
            (row {:gap 8 :pad (if web? [0 8] 0) :align :center}
              (if ns-name
                (col {:gap 0} (p/caption "Namespace") (tx {:ink :text :type :heading} (clip ns-name (- outline-w 4))))
                (p/caption (if (ed/org? st) "Outline" "Definitions")))
              (spacer)
              (tx {:ink :text-3 :type :small} (str (count (remove (fn [r] (= "ns" (:head r))) (:rows (:views st)))))))
            ;; on the Web an outline row is taller than a code row
            (outline st live-t (- outline-w 2) (max 4 (if web? (int (* 0.68 (- h 4))) (- h 2))))))
        (let [surface
        [:code-surface (cond-> {:key :code :rows (truncate-rows (code-rows st src t top h) (max 10 (:cols vp))) :gutter gutter :grow 1 :look {:type :mono}
                                :surface (if past? :sunken :base)
                                :on-key [:ed/key] :on-click-cell [:ed/click]
                                :on-hover-cell [:ed/hover] :on-scroll [:ed/scroll] :on-paste [:ed/paste]
                                :on-menu-cell [:ed/menu] :on-double-cell [:ed/double]}
                         (or menu pop) (assoc :popover (or menu pop)))]]
          (if (:document-notes st)
            (col {:grow 1 :gap 0 :key :writing}
              (:document-prose st) surface
              (:document-notes st))
            surface))
        (cond
          (not narrow?)
          (col {:width (px side-w) :surface :sunken :pad (if web? [14 12] [0 1]) :gap 16 :overflow :auto}
            side
            (spacer)
            (tip-box st cw))
          (not inspecting?)
          (col {:surface :sunken :pad [12 12] :gap 12 :overflow :auto :max-height 45} side)))
      (status-bar st live-t))))
