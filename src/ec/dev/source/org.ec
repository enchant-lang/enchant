;; ec.dev.source.org — Org documents as structure, for Enchant Edit.
;;
;; The same contract as ec.dev.source.syntax: the source string stays the truth,
;; reading never fails, every node knows its span, so an edit is a splice of
;; the original text and a file saves byte for byte as it was read. The tree
;; has the shape ec.dev.source.syntax gives (node 0 is the root; nodes carry :id
;; :kind :start :end :parent :children), so the editor's span-based moves,
;; selections, history and views work on Org unchanged.
;;
;; Kinds
;;   :section   a headline and everything under it (branch; :level :todo
;;              :priority :title :tags; :chunk-end is where its text ends,
;;              blank lines included, for moving and folding)
;;   :heading   the headline line (branch over :todo :priority :title :tags)
;;   :para      consecutive text lines
;;   :list      consecutive items (branch over :item)
;;   :table     consecutive table rows (branch over :row)
;;   :block     #+begin_x … #+end_x
;;   :drawer    :NAME: … :END: (branch over :property)
;;   :keyword   a #+KEY: line          :planning  SCHEDULED:/DEADLINE:/CLOSED:
;;   :comment   a "# " line (trivia, like a Lisp comment)
;;
;; Painting is precomputed as :paint-spans [[start end role id] …] (sorted,
;; disjoint), which ec.dev.source.syntax/paint serves directly. Structural edits
;; return {:change [[from to text] …] :sel [a b]} or {:error "…"} exactly as
;; ec.dev.source.ops does, so they commit, undo and explain like any other edit.
(ns ^:native ec.dev.source.org
  (:require [clojure.string :as str]))

;; ── reading lines ───────────────────────────────────────────────────────

(defn org-path?
  "Does `path` name an Org document (.org, .ec.org, .bl.org …)?"
  [path]
  (boolean (and (string? path) (str/ends-with? (str/lower-case path) ".org"))))

(defn- line-starts [src]
  (loop [i 0 acc [0]]
    (let [nl (str/index-of src "\n" i)]
      (if (nil? nl) acc (recur (inc nl) (conj acc (inc nl)))))))

(def default-todo {:todo ["TODO"] :done ["DONE"]})

(defn todo-keywords
  "The TODO keyword sequences declared by #+TODO / #+SEQ_TODO lines:
   {:todo [...] :done [...]}; without a bar the last word is done."
  [src]
  (let [decls (keep (fn [l] (second (re-find #"(?i)^\s*#\+(?:SEQ_|TYP_)?TODO:\s*(.*)$" l))) (str/split src #"\n"))]
    (if (empty? decls)
      default-todo
      (reduce (fn [acc d]
                (let [t (str/trim (str/replace d #"\([^)]*\)" ""))
                      [a b] (if (str/includes? t "|")
                              (let [i (str/index-of t "|")] [(subs t 0 i) (subs t (inc i))])
                              (let [ws (str/split t #"\s+")] [(str/join " " (butlast ws)) (str (last ws))]))
                      words (fn [x] (vec (remove str/blank? (str/split (str/trim x) #"\s+"))))]
                  {:todo (into (:todo acc) (words a)) :done (into (:done acc) (words b))}))
              {:todo [] :done []} decls))))

(defn- classify
  "What one line is. Returns a keyword."
  [line]
  (cond
    (re-find #"^\*+\s" line) :heading
    (re-find #"^\*+$" line) :heading
    (str/blank? line) :blank
    (re-find #"(?i)^\s*#\+begin_" line) :begin
    (re-find #"(?i)^\s*#\+end_" line) :end
    (re-find #"^\s*#\+[A-Za-z_]+:" line) :keyword
    (re-find #"^\s*#(\s|$)" line) :comment
    (re-find #"(?i)^\s*:END:\s*$" line) :drawer-end
    (re-find #"^\s*:[A-Za-z0-9_@#%+-]+:\s*$" line) :drawer-begin
    (re-find #"^\s*(SCHEDULED|DEADLINE|CLOSED):" line) :planning
    (re-find #"^\s*\|" line) :table
    (re-find #"^(\s+\*|\s*[-+]|\s*\d+[.)])(\s|$)" line) :item
    :else :text))

(defn- indent-of [line] (count (or (re-find #"^[ \t]*" line) "")))

;; ── the tree ────────────────────────────────────────────────────────────

(defn- add-node
  "Append `node` under `parent` in the builder `b`; returns [b id]."
  [b node parent]
  (let [id (count (:nodes b))
        node (assoc node :id id :parent parent :children [])]
    [(-> b
         (update :nodes conj node)
         (update-in [:nodes parent :children] conj id))
     id]))

(defn- set-end [b id end] (assoc-in b [:nodes id :end] end))

(defn- headline-parts
  "The pieces of a headline at offset `ls`: {:level :todo [s e kw] :priority
   [s e c] :title [s e] :tags [s e] :stars-end n}."
  [line ls kws]
  (let [stars (count (re-find #"^\*+" line))
        rest-start (min (count line) (+ stars 1))
        body (subs line rest-start)
        all-kw (set (concat (:todo kws) (:done kws)))
        kw (let [w (re-find #"^\S+" body)] (when (and w (contains? all-kw w) (or (= (count w) (count body)) (= " " (subs body (count w) (inc (count w)))))) w))
        after-kw (if kw (min (count body) (inc (count kw))) 0)
        pri (re-find #"^\[#([A-Za-z0-9])\]" (subs body after-kw))
        after-pri (if pri (min (count body) (+ after-kw (count (first pri)) (if (< (+ after-kw (count (first pri))) (count body)) 1 0))) after-kw)
        tag-m (re-find #"\s+(:[\w@#%:]+:)\s*$" body)
        tags-start (when tag-m (+ (- (count body) (count (first tag-m))) (str/index-of (first tag-m) ":")))
        title-end (if tag-m (- (count body) (count (first tag-m))) (count (str/trimr body)))
        title-end (max after-pri title-end)
        base (+ ls rest-start)]
    {:level stars
     :stars-end (+ ls stars)
     :todo (when kw [(+ base 0) (+ base (count kw)) kw])
     :priority (when pri [(+ base after-kw) (+ base after-kw (count (first pri))) (second pri)])
     :title (when (< after-pri title-end) [(+ base after-pri) (+ base title-end)])
     :tags (when tag-m [(+ base tags-start) (+ base tags-start (count (second tag-m)))])}))

(defn- inline-spans
  "Paint spans for inline markup inside [ls le) of `line`: links, =code=,
   ~verbatim~, timestamps, checkboxes, *bold*. Sorted and disjoint."
  [line ls id]
  (let [pats [[#"\[\[[^\]]+\](?:\[[^\]]*\])?\]" :link]
              [#"<\d{4}-\d{2}-\d{2}[^>]*>|\[\d{4}-\d{2}-\d{2}[^\]]*\]" :timestamp]
              [#"\[[ X-]\]" :checkbox]
              [#"=[^=\s](?:[^=\n]*?[^=\s])?=" :code]
              [#"~[^~\s](?:[^~\n]*?[^~\s])?~" :code]
              [#"\*[^*\s](?:[^*\n]*?[^*\s])?\*" :bold]]
        found (for [[re role] pats
                    m (let [ms (re-seq re line)] (map (fn [x] (if (vector? x) (first x) x)) ms))]
                [m role])
        ;; locate each match, left to right, keeping only non-overlapping ones
        located (loop [fs found acc []]
                  (if (empty? fs) acc
                    (let [[m role] (first fs)
                          from (loop [from 0]
                                 (let [i (str/index-of line m from)]
                                   (cond (nil? i) nil
                                         (some (fn [[a b]] (and (< i b) (> (+ i (count m)) a))) acc) (recur (inc i))
                                         :else i)))]
                      (recur (rest fs) (if from (conj acc [from (+ from (count m)) role]) acc)))))]
    (mapv (fn [[a b role]] [(+ ls a) (+ ls b) role id]) (sort-by first located))))

(defn- line-paint
  "Paint spans for one line of kind `k` (not headings)."
  [k line ls id in-block?]
  (let [le (+ ls (count line))
        ind (indent-of line)]
    (cond
      in-block? (if (contains? #{:begin :end} k) [[ls le :org-meta id]] [[ls le :org-block id]])
      (= k :keyword) (let [m (re-find #"^\s*#\+[A-Za-z_]+:" line)]
                       [[(+ ls ind) (+ ls (count m)) :org-meta id] [(+ ls (count m)) le :org-keyword-value id]])
      (= k :comment) [[ls le :comment id]]
      (contains? #{:drawer-begin :drawer-end} k) [[(+ ls ind) le :org-meta id]]
      (= k :planning) (let [m (re-find #"^\s*(SCHEDULED|DEADLINE|CLOSED):" line)]
                        (into [[(+ ls ind) (+ ls (count m)) :org-meta id]]
                              (filter (fn [[a]] (>= a (+ ls (count m)))) (inline-spans line ls id))))
      (= k :table) [[ls le :org-table id]]
      (= k :item) (let [m (re-find #"^\s*(?:[-+*]|\d+[.)])" line)]
                    (into [[(+ ls ind) (+ ls (count m)) :org-bullet id]]
                          (filter (fn [[a]] (>= a (+ ls (count m)))) (inline-spans line ls id))))
      :else (inline-spans line ls id))))

(defn read-tree
  "Read Org `src` into a tree (see the namespace doc). Never fails."
  [src]
  (let [src (or src "")
        len (count src)
        starts (line-starts src)
        n-lines (count starts)
        line-end (fn [i] (if (< (inc i) n-lines) (dec (nth starts (inc i))) len))
        line-at (fn [i] (subs src (nth starts i) (line-end i)))
        kws (todo-keywords src)
        done-set (set (:done kws))
        b0 {:nodes [{:id 0 :kind :root :start 0 :end len :parent nil :children []}] :paint []}]
    ;; one pass over lines; `stack` holds open sections [[level id] …]
    (loop [i 0 b b0 stack [] open nil]
      ;; `open` is the element being grown: {:kind :id :ind} for para/list/table/drawer/block
      (if (>= i n-lines)
        ;; close every section at the end of the file
        (let [b (reduce (fn [b [_ sid]] (-> b (assoc-in [:nodes sid :chunk-end] len))) b stack)
              b (reduce (fn [b [_ sid]]
                          (let [kids (:children (get-in b [:nodes sid]))
                                last-end (if (seq kids) (reduce max (map (fn [c] (:end (get-in b [:nodes c]))) kids)) (:end (get-in b [:nodes sid])))]
                            (set-end b sid last-end)))
                        b (reverse stack))]
          {:src src :len len :lang :org :nodes (:nodes b) :count (count (:nodes b))
           :lines starts :errors [] :todo kws
           :paint-spans (vec (sort-by first (:paint b)))})
        (let [ls (nth starts i) le (line-end i) line (line-at i)
              k (classify line)
              container (if (seq stack) (second (peek stack)) 0)
              in-block? (= :block (:kind open))
              in-drawer? (= :drawer (:kind open))]
          (cond
            ;; inside a block everything until #+end_ belongs to it
            (and in-block? (not= k :end))
            (recur (inc i) (-> b (set-end (:id open) le) (update :paint into (line-paint k line ls (:id open) true))) stack open)

            in-block?
            (recur (inc i) (-> b (set-end (:id open) le) (update :paint into (line-paint :end line ls (:id open) true))) stack nil)

            ;; inside a drawer: properties until :END:
            (and in-drawer? (not= k :drawer-end) (not= k :heading))
            (let [[b pid] (add-node b {:kind :property :start (+ ls (indent-of line)) :end le} (:id open))
                  m (re-find #"^\s*:[^:\s]+:" line)
                  paint (if m [[(+ ls (indent-of line)) (+ ls (count m)) :org-property pid] [(+ ls (count m)) le :plain pid]] [[ls le :plain pid]])]
              (recur (inc i) (-> b (set-end (:id open) le) (update :paint into paint)) stack open))

            in-drawer?
            (if (= k :drawer-end)
              (recur (inc i) (-> b (set-end (:id open) le) (update :paint conj [(+ ls (indent-of line)) le :org-meta (:id open)])) stack nil)
              (recur i b stack nil))

            (= k :heading)
            (let [level (count (re-find #"^\*+" line))
                  ;; close sections at this level or deeper
                  [b stack] (loop [b b stack stack]
                              (if (and (seq stack) (>= (first (peek stack)) level))
                                (let [[_ sid] (peek stack)
                                      kids (:children (get-in b [:nodes sid]))
                                      last-end (reduce max (:end (get-in b [:nodes sid])) (map (fn [c] (:end (get-in b [:nodes c]))) kids))]
                                  (recur (-> b (assoc-in [:nodes sid :chunk-end] ls) (set-end sid last-end)) (pop stack)))
                                [b stack]))
                  parent (if (seq stack) (second (peek stack)) 0)
                  hp (headline-parts line ls kws)
                  [b sid] (add-node b {:kind :section :start ls :end le :level level
                                       :todo (nth (:todo hp) 2 nil) :priority (nth (:priority hp) 2 nil)
                                       :title (if (:title hp) (subs src (first (:title hp)) (second (:title hp))) "")
                                       :tags (if (:tags hp) (vec (remove str/blank? (str/split (subs src (first (:tags hp)) (second (:tags hp))) #":"))) [])}
                                    parent)
                  [b hid] (add-node b {:kind :heading :start ls :end le :open-end (:stars-end hp) :level level} sid)
                  leaf (fn [b k sp] (if sp (first (add-node b {:kind k :start (first sp) :end (second sp)} hid)) b))
                  b (-> b (leaf :todo (:todo hp)) (leaf :priority (:priority hp)) (leaf :title (:title hp)) (leaf :tags (:tags hp)))
                  done? (contains? done-set (nth (:todo hp) 2 nil))
                  title-role (keyword (str "org-h" (min 4 level)))
                  paint (cond-> [[ls (:stars-end hp) :org-stars hid]]
                          (:todo hp) (conj [(first (:todo hp)) (second (:todo hp)) (if done? :org-done :org-todo) hid])
                          (:priority hp) (conj [(first (:priority hp)) (second (:priority hp)) :org-priority hid])
                          (:title hp) (conj [(first (:title hp)) (second (:title hp)) (if done? :org-done-title title-role) hid])
                          (:tags hp) (conj [(first (:tags hp)) (second (:tags hp)) :org-tags hid]))]
              (recur (inc i) (update b :paint into paint) (conj stack [level sid]) nil))

            (= k :blank)
            ;; a blank line ends paragraphs and tables; a list survives one blank line
            (recur (inc i) b stack (when (= :list (:kind open)) (assoc open :blank true)))

            (= k :begin)
            (let [[b bid] (add-node b {:kind :block :start (+ ls (indent-of line)) :end le
                                       :lang (second (re-find #"(?i)#\+begin_src\s+(\S+)" line))} container)]
              (recur (inc i) (update b :paint into (line-paint :begin line ls bid true)) stack {:kind :block :id bid}))

            (= k :drawer-begin)
            (let [[b did] (add-node b {:kind :drawer :start (+ ls (indent-of line)) :end le} container)]
              (recur (inc i) (update b :paint conj [(+ ls (indent-of line)) le :org-meta did]) stack {:kind :drawer :id did}))

            (contains? #{:keyword :comment :planning :end} k)
            (let [[b nid] (add-node b {:kind (if (= k :end) :para k) :start (+ ls (indent-of line)) :end le} container)]
              (recur (inc i) (update b :paint into (line-paint k line ls nid false)) stack nil))

            (= k :table)
            (if (= :table (:kind open))
              (let [[b rid] (add-node b {:kind :row :start (+ ls (indent-of line)) :end le} (:id open))]
                (recur (inc i) (-> b (set-end (:id open) le) (update :paint into (line-paint k line ls rid false))) stack open))
              (let [[b tid] (add-node b {:kind :table :start (+ ls (indent-of line)) :end le} container)
                    [b rid] (add-node b {:kind :row :start (+ ls (indent-of line)) :end le} tid)]
                (recur (inc i) (update b :paint into (line-paint k line ls rid false)) stack {:kind :table :id tid})))

            (= k :item)
            (let [ind (indent-of line)
                  same-list? (and (= :list (:kind open)) (>= ind (:ind open)))
                  nested? (and same-list? (> ind (:ind open)) (:item open))
                  [b lid open] (if same-list? [b (:id open) open]
                                 (let [[b lid] (add-node b {:kind :list :start (+ ls ind) :end le} container)]
                                   [b lid {:kind :list :id lid :ind ind}]))]
              (if nested?
                ;; a deeper bullet continues the current item
                (recur (inc i) (-> b (set-end (:item open) le) (set-end lid le) (update :paint into (line-paint k line ls (:item open) false)))
                       stack (dissoc open :blank))
                (let [[b iid] (add-node b {:kind :item :start (+ ls ind) :end le} lid)]
                  (recur (inc i) (-> b (set-end lid le) (update :paint into (line-paint k line ls iid false)))
                         stack (-> open (assoc :item iid) (dissoc :blank))))))

            :else ;; text
            (cond
              ;; indented text continues the current list item
              (and (= :list (:kind open)) (:item open) (> (indent-of line) (:ind open)))
              (recur (inc i) (-> b (set-end (:item open) le) (set-end (:id open) le) (update :paint into (line-paint k line ls (:item open) false)))
                     stack (dissoc open :blank))

              (= :para (:kind open))
              (recur (inc i) (-> b (set-end (:id open) le) (update :paint into (line-paint k line ls (:id open) false))) stack open)

              :else
              (let [[b pid] (add-node b {:kind :para :start (+ ls (indent-of line)) :end le} container)]
                (recur (inc i) (update b :paint into (line-paint k line ls pid false)) stack {:kind :para :id pid})))))))))

;; ── reading the tree ────────────────────────────────────────────────────

(defn node [t id] (get-in t [:nodes id]))
(defn- index-in [v x] (loop [i 0] (cond (>= i (count v)) -1 (= (nth v i) x) i :else (recur (inc i)))))
(defn org-tree? [t] (= :org (:lang t)))

(defn section-of
  "The section holding node `id` (itself when it is one), or nil at top level."
  [t id]
  (loop [id id]
    (let [n (node t id)]
      (cond (nil? n) nil
            (= :section (:kind n)) id
            (= :root (:kind n)) nil
            :else (recur (:parent n))))))

(defn sections [t] (filterv (fn [n] (= :section (:kind n))) (:nodes t)))

(defn chunk
  "[start end) of section `sid`'s text, its trailing blank lines included."
  [t sid]
  (let [n (node t sid)] [(:start n) (or (:chunk-end n) (:end n))]))

(defn headline-line-end [t sid]
  (let [n (node t sid) src (:src t) nl (str/index-of src "\n" (:start n))]
    (if nl nl (:len t))))

(defn sibling-sections [t sid]
  (let [p (:parent (node t sid))]
    (filterv (fn [c] (= :section (:kind (node t c)))) (:children (node t p)))))

(defn outline-rows
  "One row per section, in reading order, for the editor's outline view."
  [t]
  (mapv (fn [n] {:id (:id n) :name (if (str/blank? (:title n)) "(untitled)" (:title n))
                 :head "*" :level (:level n) :todo (:todo n) :priority (:priority n) :tags (:tags n)
                 :hash (str (:start n) ":" (:title n) ":" (:todo n)) :start (:start n) :end (:end n)})
        (sections t)))

(def kind-words
  {:section "Section" :heading "Headline" :todo "TODO keyword" :priority "Priority" :title "Title" :tags "Tags"
   :para "Paragraph" :list "List" :item "List item" :table "Table" :row "Table row" :block "Block"
   :drawer "Drawer" :property "Property" :keyword "Keyword line" :planning "Planning line" :comment "Comment"})

(def kind-lessons
  {:section "A headline and everything under it. Tab folds it, t cycles its TODO state, , its priority, < > promote and demote it, J K move it among its siblings."
   :heading "The headline line. j goes into its TODO keyword, priority, title and tags."
   :todo "The TODO state. t cycles through the states declared by #+TODO."
   :priority "The priority cookie. , cycles A, B, C and none."
   :title "The headline's title. c retypes it."
   :tags "The headline's tags."
   :item "A list item. x ticks or unticks its checkbox."
   :list "A list: j walks its items."
   :table "A table: j walks its rows."
   :block "A block (#+begin … #+end)."
   :drawer "A drawer (:NAME: … :END:), such as PROPERTIES or LOGBOOK."})

(defn card
  "The words for node `id` of an Org tree, as enchant.editor.lessons/card gives them."
  [t id]
  (let [n (node t id) k (:kind n)
        txt (subs (:src t) (:start n) (min (:end n) (+ (:start n) 40)))]
    {:kind k
     :title (case k
              :section (str (apply str (repeat (:level n) "*")) " " (or (:todo n) "") (when (:todo n) " ") (:title n))
              :root "the document"
              (str/trim (first (str/split txt #"\n"))))
     :lesson (get kind-lessons k)
     :place (get kind-words k (name k))
     :head nil}))

;; ── structural edits (same result shape as ec.dev.source.ops) ─────────────────

(defn- err [s] {:error s})

(defn- sec-at
  "The section the selection [a b] is in or on."
  [t [a b]]
  (let [deep (loop [id 0]
               (let [c (some (fn [c] (let [n (node t c)] (when (and (<= (:start n) a) (<= b (max (:end n) (or (:chunk-end n) 0))) (< a (max (:end n) (or (:chunk-end n) 0)))) c)))
                             (:children (node t id)))]
                 (if c (recur c) id)))]
    (section-of t deep)))

(defn- sel-of [t sid] (let [n (node t sid)] [(:start n) (:end n)]))

(defn cycle-todo
  "Cycle the TODO keyword of the selected section: none → first → … → last
   done → none, over the states #+TODO declares."
  [t sel]
  (if-let [sid (sec-at t sel)]
    (let [n (node t sid) hid (first (:children n))
          seq-kw (vec (concat (:todo (:todo t)) (:done (:todo t))))
          cur (:todo n)
          i (when cur (index-in seq-kw cur))
          nxt (cond (nil? cur) (first seq-kw)
                    (or (nil? i) (neg? i) (= i (dec (count seq-kw)))) nil
                    :else (nth seq-kw (inc i)))
          todo-leaf (some (fn [c] (when (= :todo (:kind (node t c))) (node t c))) (:children (node t hid)))
          stars-end (:open-end (node t hid))
          change (cond
                   todo-leaf [[(:start todo-leaf) (min (:len t) (inc (:end todo-leaf))) (if nxt (str nxt " ") "")]]
                   nxt [[(inc stars-end) (inc stars-end) (str nxt " ")]]
                   :else [])
          delta (- (count (if nxt (str nxt " ") "")) (if todo-leaf (- (min (:len t) (inc (:end todo-leaf))) (:start todo-leaf)) 0))]
      (if (empty? change) (err "No TODO keyword to cycle.")
        {:change change :sel [(:start n) (+ (:end n) delta)] :label (str "TODO → " (or nxt "none"))}))
    (err "Select a headline or something under one to change its TODO state.")))

(defn cycle-priority
  "Cycle the priority cookie of the selected section: none → A → B → C → none."
  [t sel]
  (if-let [sid (sec-at t sel)]
    (let [n (node t sid) hid (first (:children n))
          leaf (fn [k] (some (fn [c] (when (= k (:kind (node t c))) (node t c))) (:children (node t hid))))
          pl (leaf :priority) tl (leaf :todo)
          cur (:priority n)
          nxt (get {nil "A" "A" "B" "B" "C" "C" nil} cur)
          at (cond tl (inc (:end tl)) :else (inc (:open-end (node t hid))))
          change (if pl
                   [[(:start pl) (min (:len t) (inc (:end pl))) (if nxt (str "[#" nxt "] ") "")]]
                   [[at at (str "[#" nxt "] ")]])
          delta (if pl (- (count (if nxt (str "[#" nxt "] ") "")) (- (min (:len t) (inc (:end pl))) (:start pl))) (count (str "[#" nxt "] ")))]
      {:change change :sel [(:start n) (+ (:end n) delta)] :label (str "Priority → " (or nxt "none"))})
    (err "Select a headline to change its priority.")))

(defn- heading-starts-in
  "Offsets of every headline line inside [a b)."
  [t a b]
  (keep (fn [n] (when (and (= :section (:kind n)) (<= a (:start n)) (< (:start n) b)) (:start n))) (:nodes t)))

(defn shift-level
  "Promote (delta -1) or demote (delta +1) the selected section and its subtree."
  [t sel delta]
  (if-let [sid (sec-at t sel)]
    (let [n (node t sid) [a b] (chunk t sid)]
      (if (and (neg? delta) (= 1 (:level n)))
        (err "Already a top-level headline.")
        (let [starts (heading-starts-in t a b)
              change (vec (for [s starts] (if (pos? delta) [s s "*"] [s (inc s) ""])))
              k (count starts)
              end (+ (:end n) (* delta k))]
          {:change change :sel [(:start n) end] :label (if (pos? delta) "Demote subtree" "Promote subtree")})))
    (err "Select a headline to promote or demote it.")))

(defn- ensure-nl [s] (if (or (str/blank? s) (str/ends-with? s "\n")) s (str s "\n")))

(defn move-section
  "Swap the selected section (with its subtree) with its previous (delta -1)
   or next (delta +1) sibling section."
  [t sel delta]
  (if-let [sid (sec-at t sel)]
    (let [sibs (sibling-sections t sid)
          i (index-in sibs sid)
          j (+ i delta)]
      (if (or (neg? j) (>= j (count sibs)))
        (err (if (pos? delta) "Already the last section at this level." "Already the first section at this level."))
        (let [[a1 b1] (chunk t (nth sibs (min i j)))
              [a2 b2] (chunk t (nth sibs (max i j)))
              src (:src t)
              first-txt (ensure-nl (subs src a1 b1))
              second-txt (ensure-nl (subs src a2 b2))
              tail-fix (if (and (= b2 (:len t)) (not (str/ends-with? src "\n"))) 1 0)
              moved-first? (pos? delta)
              new (str second-txt first-txt)
              new (if (pos? tail-fix) (subs new 0 (dec (count new))) new)
              n (node t sid)
              rel (- (:end n) (:start n))
              start (if moved-first? (+ a1 (count second-txt)) a1)]
          {:change [[a1 b2 new]] :sel [start (+ start rel)] :label (if (pos? delta) "Move section down" "Move section up")})))
    (err "Select a headline to move it.")))

(defn new-heading
  "Open a sibling headline after the selected section (or a first one).
   Returns {:change :caret} where :caret is where typing starts."
  [t sel]
  (let [sid (sec-at t sel)
        src (:src t)]
    (if sid
      (let [n (node t sid) [_ b] (chunk t sid)
            stars (apply str (repeat (:level n) "*"))
            prefix (if (or (zero? b) (str/ends-with? (subs src 0 b) "\n")) "" "\n")
            txt (str prefix stars " \n")]
        {:change [[b b txt]] :caret (+ b (count prefix) (:level n) 1)})
      (let [b (:len t) prefix (if (or (zero? b) (str/ends-with? src "\n")) "" "\n")]
        {:change [[b b (str prefix "* \n")]] :caret (+ b (count prefix) 2)}))))

(defn toggle-checkbox
  "Tick or untick the checkbox of the selected list item."
  [t sel]
  (let [[a _] sel
        id (loop [id 0]
             (let [c (some (fn [c] (let [n (node t c)] (when (and (<= (:start n) a) (< a (max (:end n) (inc (:start n))))) c))) (:children (node t id)))]
               (if c (recur c) id)))
        item (loop [id id] (let [n (node t id)] (cond (nil? n) nil (= :item (:kind n)) n (= :root (:kind n)) nil :else (recur (:parent n)))))]
    (if-let [it item]
      (let [line (subs (:src t) (:start it) (min (:end it) (or (str/index-of (:src t) "\n" (:start it)) (:end it))))
            m (re-find #"^(\s*(?:[-+*]|\d+[.)])\s+)\[([ X-])\]" line)]
        (if m
          (let [at (+ (:start it) (count (second m)) 1)
                cur (nth m 2)]
            {:change [[at (inc at) (if (= cur "X") " " "X")]] :sel [(:start it) (:end it)] :label (if (= cur "X") "Untick" "Tick")})
          (let [b (re-find #"^\s*(?:[-+*]|\d+[.)])\s+" line)
                at (+ (:start it) (count b))]
            {:change [[at at "[ ] "]] :sel [(:start it) (+ (:end it) 4)] :label "Add a checkbox"})))
      (err "Select a list item to tick it."))))

;; ── folding (a view of the tree, not an edit) ───────────────────────────

(defn fold-target
  "The section to fold for selection `sel`: the section it is in."
  [t sel]
  (sec-at t sel))

(defn hidden-lines
  "Line numbers hidden by folding the sections whose start offsets are in
   `folds` (offsets that no longer start a section are ignored)."
  [t folds]
  (if (empty? folds)
    #{}
    (let [line-of (fn [p] (loop [lo 0 hi (dec (count (:lines t)))]
                            (if (>= lo hi) lo
                              (let [mid (quot (+ lo hi 1) 2)]
                                (if (<= (nth (:lines t) mid) p) (recur mid hi) (recur lo (dec mid)))))))
          by-start (into {} (map (fn [n] [(:start n) n]) (sections t)))]
      (reduce (fn [acc p]
                (if-let [n (get by-start p)]
                  (let [l0 (line-of (:start n))
                        l1 (line-of (max (:start n) (dec (or (:chunk-end n) (:end n)))))]
                    (into acc (range (inc l0) (inc l1))))
                  acc))
              #{} folds))))
