;; ec.code.view — the editor's screen, one portable tree for TUI, GUI and Web.
;;
;;   ┌ file · dirty ───────────────────────────────────── edits · history ┐
;;   │ definitions │ code (the selected form lit, its parent's delimiters │
;;   │  outline    │ marked, errors, matches, carets)      │ form card:    │
;;   │  + changes  │                                       │ what it is,   │
;;   │             │                                       │ where it sits,│
;;   │             │                                       │ what to try   │
;;   └ MODE  path › to › form            message           keys · L:C ────┘
;;
;; The code is drawn by a `:code-surface` part: rows of runs the view styles
;; itself (syntax roles, selection fills), so every target paints the same
;; thing and nothing is left to a text widget's own idea of an editor.
(ns ^:native ec.code.view
  (:require [clojure.string :as str]
            [ec.ui.layout :as layout]
            [ec.code.syntax :as sx]
            [ec.code.ops :as ops]
            [ec.code.history :as hist]
            [ec.code.views :as views]
            [ec.code.lessons :as lessons]
            [ec.code.editor :as ed]))

;; ── small parts ─────────────────────────────────────────────────────────

(defonce ^:private target-a (atom :tui))
(defn- glyph
  "A symbol the target's font can draw (the GPU font is ASCII only)."
  [k]
  (if (= :gui @target-a)
    (get {:brand ">" :dot "*" :ell "..." :sep ">" :tip "*" :more ">" :here ">"} k "?")
    (get {:brand "◆" :dot "●" :ell "…" :sep "›" :tip "✦" :more "›" :here "▸"} k "?")))

(defn- tx [opts & body] (into [:span opts] body))
(defn- row [opts & kids] (into [:row (merge {:gap 0} opts)] (remove nil? kids)))
(defn- col
  "A column. Bare spans become rows: a column of inline spans would otherwise
   flow together as one paragraph."
  [opts & kids]
  (into [:stack (merge {:gap 0} opts)]
        (map (fn [k] (if (and (vector? k) (= :span (first k))) [:row {} k] k)) (remove nil? kids))))
(defn- spacer [] [:row {:grow 1} ""])

(defn- clip [s n] (let [s (str s) e (glyph :ell)] (if (> (count s) n) (str (subs s 0 (max 0 (- n (count e)))) e) s)))
(defn- clip-left [s n] (let [s (str s) e (glyph :ell)] (if (> (count s) n) (str e (subs s (- (count s) (- n (count e))))) s)))

(defn- key-label [k]
  (-> k (str/replace "space" "␣") (str/replace "alt-" "⌥") (str/replace "ctrl-" "^")
      (str/replace "right" "→") (str/replace "left" "←") (str/replace "up" "↑") (str/replace "down" "↓")))

(defn- kbd
  "A key, as a chip. `w` pads it so labels after chips line up."
  ([k] (tx {:paint [:neutral :soft]} (str " " (key-label k) " ")))
  ([k w] (let [l (key-label k)] (tx {:paint [:neutral :soft]} (str " " l (apply str (repeat (max 0 (- w (count l) 1)) " ")))))))

(def ^:private mode-paint
  {:normal [:accent :solid] :insert [:success :solid] :select [:info :solid]
   :prompt [:warning :solid] :history [:warning :solid]})

(defn- mode-name [st]
  (case (:mode st)
    :prompt (if (= :palette (get-in st [:prompt :kind])) "COMMAND" "SEARCH")
    (str/upper-case (name (:mode st)))))

;; ── code rows ───────────────────────────────────────────────────────────

(defn- cuts-in [ls le spans]
  (reduce (fn [acc [a b]] (cond-> acc (< ls a le) (conj a) (< ls b le) (conj b))) #{ls le} spans))

(defn- covering
  "The last of `spans` ([a b x]) that covers offset `p`."
  [spans p]
  (reduce (fn [found [a b x]] (if (and (<= a p) (< p b)) x found)) nil spans))

(defn code-rows
  "Rows for the code surface: lines `top`..`top`+`h` of `src`, styled."
  [st src t top h]
  (let [n-lines (sx/line-count t)
        last-ln (min (dec n-lines) (+ top h -1))
        a (sx/line-start t top) b (sx/line-end t (max top last-ln))
        toks (sx/paint t a b)
        insert? (= :insert (:mode st))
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
                     (when sel [[(first sel) (second sel) :sel]])
                     (when insert? (map (fn [p] [p (inc p) :caret]) (:carets st)))))
        ;; bold delimiters: the selection's own, and its parent's in accent
        strong (vec (concat
                      (when (and sel-n (or (sx/coll-node? sel-n) (sx/prefix? sel-n)))
                        (cond-> [[(:start sel-n) (:open-end sel-n) :strong]]
                          (:close-start sel-n) (conj [(:close-start sel-n) (:end sel-n) :strong])))
                      (when (and parent (sx/coll-node? parent))
                        (cond-> [[(:start parent) (:open-end parent) :prefix]]
                          (:close-start parent) (conj [(:close-start parent) (:end parent) :prefix])))))
        toks (vec toks)
        n-toks (count toks)
        cur-ln (sx/line-of t (if insert? (or (first (:carets st)) 0) (or (first (:sel st)) 0)))
        carets (set (when insert? (:carets st)))
        overlapping (fn [spans ls le] (filterv (fn [[x y]] (and (< x le) (> y ls))) spans))]
    ;; tokens are sorted and disjoint: one pointer walks them line by line
    (loop [ln top i 0 out []]
      (if (> ln last-ln)
        out
        (let [ls (sx/line-start t ln) le (sx/line-end t ln)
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
                             fill (if (and (contains? #{:sel :extra :flash} fill) (< x indent-end)) nil fill)
                             bold (covering line-strong x)
                             ink (cond (= fill :caret) :caret bold bold :else (or (covering line-toks x) :plain))]
                         (recur (rest cs) (if (< x y) (conj acc [(subs line (- x ls) (- y ls)) ink fill (boolean bold)]) acc)))))
              runs (cond-> runs
                     (contains? carets le) (conj [" " :caret :caret false]))]
          (recur (inc ln) i
                 (conj out {:n (str (inc ln)) :cur? (= ln cur-ln) :runs runs
                            :fill (cond past? :past (= ln cur-ln) :line :else nil)})))))))

;; ── side panels ─────────────────────────────────────────────────────────

(defn- section [title & kids]
  (apply col {:gap 0} (tx {:ink :text-3 :fade true} title) kids))

(defn- para [s w & [opts]]
  ;; one span: layout wraps it to whatever width the panel really has
  [:stack {} [:span (merge {:ink :text-2} opts) (str s)]])

(defn- form-card [st t w]
  (let [id (ed/sel-node st)
        c (lessons/card t id)
        u (ed/sel-unit st)
        run? (and (:i u) (not= (:i u) (:j u)))
        top (sx/top-level t id)
        row-info (some (fn [r] (when (= (:id r) top) r)) (:rows (:views st)))
        nm (when row-info (sx/def-name t top))
        facts (when (and row-info nm (= id top) (not= :insert (:mode st))) (views/facts (:views st) t row-info))
        callers (when nm (views/callers (:views st) nm))
        sym (when (= :symbol (:kind c)) (sx/text t id))
        users (when sym (views/callers (:views st) sym))
        change (when nm (get (views/changes (:views st)) nm))
        live (when (and nm (not (ed/dirty? st))) (hist/live-since (:hist st) (hist/digest (:src st))))]
    (col {:gap 16}
      (col {}
        (row {:gap 8}
          (tx {:paint [:accent :soft]} (str " " (str/upper-case (name (if run? :forms (:kind c)))) " "))
          (tx {:ink :text :type :heading} (clip (if run? (str (inc (- (:j u) (:i u))) " forms") (:title c)) (- w 12))))
        (when (:place c) (tx {:ink :text-3} (clip (:place c) w))))
      (when (:lesson c) (para (:lesson c) w))
      (when (or facts nm)
        (section "DEFINITION"
          (when nm
            (row {:gap 8}
              (tx {:ink :text} (clip nm (- w 14)))
              (case change
                :new (tx {:ink :success} "new")
                :changed (tx {:ink :warning} "changed")
                (if live (tx {:ink :success} (str "live " (hist/ago live))) (tx {:ink :text-3} "saved")))))
          (when (seq facts)
            (row {:gap 8}
              (if (:pure facts) (tx {:ink :success} "pure ✓") (tx {:ink :text-3} "effects"))
              (when (and (:ret-tag facts) (not= "Unknown" (:ret-tag facts)))
                (tx {:ink :text-2} (str "returns " (:ret-tag facts))))))
          (when (seq callers)
            (tx {:ink :text-2} (clip (str "used by " (str/join ", " callers)) w)))))
      (when (and sym (seq users) (not= sym nm))
        (section "USED IN" (tx {:ink :text-2} (clip (str/join ", " users) w))))
      (when-let [e (:eval st)]
        (section (if (:ok e) "RESULT" "ERROR")
          (para (clip (str/trim (:text e)) (* 3 w)) w {:ink (if (:ok e) :success :danger)})))
      (section "TRY"
        (apply col {}
          (for [cmd (take 5 (ed/applicable st))]
            (row {:gap 8} (kbd (first (:keys cmd)) 4) (tx {:ink :text-2} (clip (:label cmd) (- w 7))))))))))

(def ^:private prefix-names
  {"m" "match and surround" "m s" "surround with" "m r" "change delimiters to"
   "g" "go" "space" "menu"})

(defn- which-key [st w]
  (let [pend (:pending st) here (str/join " " pend)]
    (col {:gap 8}
      (row {:gap 8}
        (tx {:paint [:accent :solid]} (str " " (str/join " " (map key-label pend)) " "))
        (tx {:ink :text :type :heading} (get prefix-names here "then")))
      (apply col {}
        (for [[k label] (ed/continuations pend)
              :let [sub (str here " " k)]]
          (row {:gap 8} (kbd k 4)
               (tx {:ink (if (contains? prefix-names sub) :accent :text-2)}
                   (clip (if (contains? prefix-names sub) (str (get prefix-names sub) " " (glyph :ell)) label) (- w 7)))))))))

(defn- help-panel [st w]
  (apply col {:gap 16}
    (tx {:ink :text :type :heading} "Every key")
    (for [[g title] ed/groups
          :let [cs (filter (fn [c] (= g (:group c))) ed/commands)]
          :when (seq cs)]
      (section (str/upper-case title)
        (apply col {}
          (for [c cs]
            (row {:gap 8}
              (tx {:ink :accent} (clip (str/join " " (map key-label (take 2 (:keys c)))) 11))
              (spacer)
              (tx {:ink :text-2} (clip (:label c) (- w 13))))))))))

(defn- history-panel [st w]
  (let [rs (:records (:hist st)) n (count rs) k (or (:scrub st) n)]
    (col {:gap 8}
      (row {:gap 8} (tx {:ink :text :type :heading} "History") (spacer)
           (tx {:ink :text-3} (str n " transaction" (when (not= 1 n) "s"))))
      (para (cond (= k n) "This is now. `k` steps back through time; Enter restores the file as it was then, as a new edit."
                  (zero? k) "As the file was opened. Enter restores it (as a new edit); Esc returns to now."
                  :else (str "As it was after #" k ". Enter restores it (as a new edit); Esc returns to now."))
            w {:ink :text-3})
      (apply col {}
        (for [i (range (dec n) (max -1 (- n 30)) -1)
              :let [r (nth rs i) here? (= (inc i) k)]]
          (row {:gap 8 :surface (when here? :selected)}
            (tx {:ink (if here? :accent :text-3)} (str (if here? (glyph :here) " ") (inc i)))
            (tx {:ink (case (:kind r) :live :success :undo :warning :redo :warning :text)} (clip (:label r) (- w 18)))
            (spacer)
            (tx {:ink :text-3} (hist/ago (:at r))))))
      (row {:gap 8 :surface (when (zero? k) :selected)}
        (tx {:ink (if (zero? k) :accent :text-3)} (str (if (zero? k) (glyph :here) " ") "0"))
        (tx {:ink :text-3} "As opened")))))

(defn- palette-panel [st w]
  (let [pr (:prompt st) hits (ed/palette-hits (:text pr)) cur (min (or (:cursor pr) 0) (max 0 (dec (count hits))))]
    (col {:gap 8}
      (row {:gap 8} (tx {:ink :text :type :heading} "Commands") (spacer) (tx {:ink :text-3} (str (count hits))))
      (apply col {}
        (for [[i c] (map-indexed vector (take 18 hits))]
          (row {:gap 8 :surface (when (= i cur) :selected)}
            (tx {:ink (if (= i cur) :accent :text)} (clip (:label c) (- w 10)))
            (spacer)
            (tx {:ink :text-3} (key-label (first (:keys c))))))))))

(defn- tip-box [st w]
  (when-let [k (:tip st)]
    (when-let [s (get lessons/tips k)]
      (row {:gap 8 :surface :inset :pad [8 8]}
        (tx {:ink :warning} "✦")
        (para s (- w 4) {:ink :text})))))

;; ── outline ─────────────────────────────────────────────────────────────

(defn- outline [st t w h]
  (let [rows (:rows (:views st))
        changes (views/changes (:views st))
        here (sx/top-level t (ed/sel-node st))
        errs (set (keep (fn [e] (sx/top-level t (:id e))) (sx/errors t)))
        idx (or (sx/position (mapv :id rows) here) 0)
        start (max 0 (min (- idx (quot h 2)) (- (count rows) h)))
        shown (take h (drop start rows))]
    (apply col {:gap 0}
      (for [r shown
            :let [here? (= (:id r) here)
                  ch (get changes (:name r))
                  mark (cond (contains? errs (:id r)) ["!" :danger] (= ch :new) ["+" :success]
                             (= ch :changed) ["●" :warning] :else [" " :text-3])]]
        (row {:gap 8 :surface (when here? :selected) :on-click [:ed/goto (:start r)] :key (keyword (str "def-" (:id r)))}
          (tx {:ink (second mark)} (first mark))
          (tx {:ink (if here? :accent (if (= "ns" (:head r)) :text-3 :text)) :type (when here? :heading)}
             (clip (:name r) (- w 4))))))))

;; ── bars ────────────────────────────────────────────────────────────────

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
                    (clip (sx/text t i) 18)))))))

(defn- top-bar [st t]
  (let [n-edits (count (filter (fn [r] (= :edit (:kind r))) (:records (:hist st))))]
    (row {:gap 8 :surface :inset :pad [0 8]}
      (tx {:ink :accent :type :heading} (glyph :brand))
      (let [p (or (:path st) "scratch") i (str/last-index-of p "/")]
        (row {:gap 0}
          (when i (tx {:ink :text-3} (subs p 0 (inc i))))
          (tx {:ink :text :type :heading} (if i (subs p (inc i)) p))))
      (when (ed/dirty? st) (tx {:ink :warning} (str (glyph :dot) " unsaved")))
      (when-let [nm (sx/ns-name-of t)] (tx {:ink :text-3} (str "ns " nm)))
      (spacer)
      (when (seq (sx/errors t)) (tx {:ink :danger} (str (count (sx/errors t)) " unbalanced")))
      (when (seq (:extra st)) (tx {:ink :info} (str (inc (count (:extra st))) " selections")))
      (tx {:ink :text-3} (str n-edits " edit" (when (not= 1 n-edits) "s")
                             (when (:durable? (:hist st)) " · history kept"))))))

(defn- status-bar [st t]
  (let [p (if (= :insert (:mode st)) (or (first (:carets st)) 0) (first (:sel st)))
        ln (sx/line-of t (min p (:len t))) cl (- p (sx/line-start t ln))
        msg (:msg st)
        prompt (:prompt st)]
    (row {:gap 8 :surface :inset :pad [0 8]}
      (tx {:paint (get mode-paint (:mode st) [:accent :solid]) :type :heading} (str " " (mode-name st) " "))
      (if prompt
        (row {:gap 0}
          (tx {:ink :accent} (if (= :palette (:kind prompt)) ": " "/ "))
          (tx {:ink :text} (:text prompt))
          (tx {:paint [:accent :solid]} " "))
        (tx {:ink :text-3} (clip-left (crumbs t st) 60)))
      (spacer)
      (when (and msg (not prompt))
        (tx {:ink (case (:tone msg) :warn :warning :done :success :quiet :text-3 :text-2)} (clip (:text msg) 70)))
      (when (seq (:pending st)) (tx {:ink :accent} (str/join " " (map key-label (:pending st)))))
      (when (:count st) (tx {:ink :accent} (str (:count st) "×")))
      (tx {:ink :text-3} (str (inc ln) ":" (inc cl))))))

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
  (reset! target-a target)
  (let [past? (some? (:scrub st))
        src (if past? (hist/source-as-of (:hist st) (:src st) (:scrub st)) (:src st))
        t (ed/tree-of src)
        vp (get @layout/code-viewports :code {:rows 40 :cols 100})
        _ (reset! ed/viewport vp)
        h (:rows vp)
        top (min (or (:top st) 0) (max 0 (dec (sx/line-count t))))
        gutter (+ 2 (count (str (sx/line-count t))))
        cols (if (= target :tui) (terminal-cols target) 160)
        ;; narrow terminals give the code the room: the outline goes first
        outline? (>= cols 118)
        side-w (cond (>= cols 150) 42 (>= cols 118) 38 :else 34)
        outline-w 24
        px (fn [n] (if (= target :tui) n (* n 9)))
        live-t (ed/tree st)
        cw (- side-w 2)
        side (cond
               (= :prompt (:mode st)) (if (= :palette (get-in st [:prompt :kind])) (palette-panel st cw) (form-card st live-t cw))
               (seq (:pending st)) (which-key st cw)
               (= :history (:panel st)) (history-panel st cw)
               (= :help (:panel st)) (help-panel st cw)
               :else (form-card st live-t cw))]
    (col {:key :editor-root :surface :frame :grow 1 :height :full}
      (top-bar st live-t)
      (row {:grow 1 :gap (px 1) :align :stretch}
        (when outline?
          (col {:width (px outline-w) :surface :sunken :pad [0 8] :gap 0}
            (row {:gap 8} (tx {:ink :text-3} "DEFINITIONS") (spacer) (tx {:ink :text-3} (str (count (:rows (:views st))))))
            (outline st live-t (- outline-w 2) (max 4 (- h 2)))))
        [:code-surface {:key :code :rows (truncate-rows (code-rows st src t top h) (max 10 (:cols vp))) :gutter gutter :grow 1 :look {:type :mono}
                        :surface (if past? :sunken :base)
                        :on-key [:ed/key] :on-click-cell [:ed/click]}]
        (col {:width (px side-w) :surface :sunken :pad [0 8] :gap 16}
          side
          (spacer)
          (tip-box st cw)))
      (status-bar st live-t))))
