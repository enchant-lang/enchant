;; ec.dev.source.syntax — a lossless, error-tolerant reading of Enchant source.
;;
;; The source string stays the truth. Reading never fails: an unclosed list
;; runs to the end of the file, a stray closer becomes an :error leaf, and
;; comments, discards and whitespace keep their exact bytes. Every node knows
;; its span, so an edit is always a splice of the original text and a file
;; saves byte for byte as it was read.
;;
;; A tree is
;;   {:src    the source string
;;    :len    its length
;;    :nodes  [node …], node 0 is the root, ids are reading order
;;    :lines  [offset …], where each line starts
;;    :paint  [[start end role] …], every visible token, in order}
;;
;; A node is
;;   {:id :kind :start :end :parent :children}
;; plus, for collections and prefixes, :open-end (end of the opening
;; delimiter) and :close-start (start of the closer, nil when unclosed), and
;; :error when the reader had to guess.
(ns ^:native ec.dev.source.syntax
  (:require [ec.dev.source.selection :as selection]
            [clojure.string :as str]))

;; ── tokens ──────────────────────────────────────────────────────────────

(defn- string-end
  "Where the string opening at `start` really ends (after its closing quote),
   or the end of `src`. Used when a very long string outruns the tokenizer."
  [src start]
  (loop [from (inc start)]
    (let [q (str/index-of src "\"" from)]
      (if (nil? q)
        (count src)
        (let [slashes (loop [k (dec q) n 0] (if (and (>= k start) (= "\\" (subs src k (inc k)))) (recur (dec k) (inc n)) n))]
          (if (even? slashes) (inc q) (recur (inc q))))))))

(def openers
  "Opening delimiter → [collection kind, its closer]."
  {"(" [:list ")"] "[" [:vector "]"] "{" [:map "}"] "#{" [:set "}"] "#(" [:fn ")"]})

(def ^:private closer? #{")" "]" "}"})

(def prefixes
  "Reader prefix → [node kind, how many forms it takes]."
  {"'" [:quote 1] "`" [:syntax-quote 1] "~" [:unquote 1] "~@" [:unquote-splicing 1]
   "@" [:deref 1] "#'" [:var 1] "^" [:meta 2] "#^" [:meta 2] "#_" [:discard 1]
   "#?" [:reader-cond 1] "#?@" [:reader-cond 1]})

(def coll-kinds #{:list :vector :map :set :fn})
(def prefix-kinds #{:quote :syntax-quote :unquote :unquote-splicing :deref :var :meta :discard :reader-cond})
(def leaf-kinds #{:symbol :keyword :number :string :regex :char :literal :comment :error})

(defn- string-closed? [t]
  (boolean (re-matches #"#?\"[^\"\\]*(?:\\[\s\S][^\"\\]*)*\"" t)))

(defn line-starts
  "Offsets where each line of `src` starts."
  [src]
  (loop [ls (re-seq #"[^\n]*\n" src) acc [0] p 0]
    (if (empty? ls)
      acc
      (let [p2 (+ p (count (first ls)))]
        (recur (rest ls) (conj acc p2) p2)))))

;; ── reading ─────────────────────────────────────────────────────────────
;;
;; One regex pass gives every token and, by which group matched, its kind.
;; Open collections and prefixes are frames on a stack (a list of plain
;; maps); their children collect in a side map and each node is written once,
;; when it closes. Ids are given in reading order, so an id orders by start.

(def ^:private group-re
  #"(\"[^\"\\]*(?:\\[\s\S][^\"\\]*)*\"?)|(#\"[^\"\\]*(?:\\[\s\S][^\"\\]*)*\"?)|(;[^\n]*)|(\\(?:newline|space|tab|return|formfeed|backspace|u[0-9a-fA-F]{4}|[\s\S]))|(#[{(]|[(\[{])|([)\]}])|(#\?@|#[_'?^]|~@|['`~@^])|([\s,]+)|([+-]?[0-9][^\s,()\[\]{}\";]*)|(:[^\s,()\[\]{}\";]*)|([^\s,()\[\]{}\";]+|[\s\S])")

(def ^:private group-kinds
  [nil :string :regex :comment :char :open :close :prefix :ws :number :keyword :atom])

(defn- match-kind [m]
  (loop [g 1] (if (or (>= g 11) (some? (nth m g))) (nth group-kinds g) (recur (inc g)))))

(defn- frame-node
  "The node a frame becomes when it closes at `end`."
  [kids f end close-start error]
  (cond-> {:id (:id f) :kind (:kind f) :start (:start f) :open-end (:open-end f)
           :end end :close-start close-start :parent (:parent f)
           :children (vec (reverse (get kids (:id f) ())))}
    error (assoc :error error)))

(defn- give
  "Frame `stack`'s innermost gets child `id` (ending at `end`). A prefix that
   now has all its forms closes too, and so on outward.
   State is [nodes kids need stack]."
  [state id end counts?]
  ;; an explicit loop: `recur` to a function with destructured parameters
  ;; does not re-bind them in this runtime
  (loop [nodes (nth state 0) kids (nth state 1) need (nth state 2) stack (nth state 3) id id counts? counts?]
    (let [f (first stack) fid (:id f)
          kids (assoc kids fid (cons id (get kids fid ())))]
      (if (and counts? (= :prefix (:type f)))
        (let [left (dec (get need fid))]
          (if (<= left 0)
            (recur (assoc nodes fid (frame-node kids f end nil nil)) kids need (rest stack) fid true)
            [nodes kids (assoc need fid left) stack]))
        [nodes kids need stack]))))

(defn- close-innermost
  "Close the innermost frame without its closer, at `at`."
  [[nodes kids need stack] at]
  (let [f (first stack)
        prefix? (= :prefix (:type f))
        last-kid (first (get kids (:id f)))
        end (if prefix? (max (:open-end f) (if last-kid (get-in nodes [last-kid :end]) 0)) at)
        n (frame-node kids f end nil (if prefix? :incomplete :unclosed))]
    (give [(assoc nodes (:id f) n) kids need (rest stack)] (:id f) end true)))

(defn read-tree
  "Read `src` into a tree. Never throws."
  [src]
  (let [src (str (or src ""))
        len (count src)
        root {:id 0 :type :coll :kind :root :close nil}]
    (loop [ms (if (zero? len) () (re-seq group-re src)) pos 0 nid 1
           st [{} {} {} (list root)]]
      (if (empty? ms)
        (let [[nodes kids need stack] st]
          (if (next stack)
            (recur ms pos nid (close-innermost st len))
            (let [t {:src src :len len :count nid :lines (line-starts src)
                     :nodes (assoc nodes 0 {:id 0 :kind :root :start 0 :end len :open-end 0 :close-start len :parent nil
                                            :children (vec (reverse (get kids 0 ())))})}]
              (assoc t :errors (find-errors t)))))
        (let [m (first ms) t (nth m 0) end (+ pos (count t)) k (match-kind m)
              [nodes kids need stack] st f (first stack)]
          (case k
            :ws (recur (rest ms) end nid st)
            :comment (recur (rest ms) end (inc nid)
                            (give [(assoc nodes nid {:id nid :kind :comment :trivia? true :start pos :end end
                                                     :parent (:id f) :children []})
                                   kids need stack] nid end false))
            :open (let [[ck close] (get openers t)]
                    (recur (rest ms) end (inc nid)
                           [nodes kids need (cons {:id nid :type :coll :kind ck :close close :start pos :open-end end
                                                   :parent (:id f)} stack)]))
            :prefix (let [[pk n] (get prefixes t)]
                      (recur (rest ms) end (inc nid)
                             [nodes kids (assoc need nid n)
                              (cons {:id nid :type :prefix :kind pk :start pos :open-end end :parent (:id f)} stack)]))
            :close (cond
                     (and (= :coll (:type f)) (= t (:close f)))
                     (recur (rest ms) end nid
                            (give [(assoc nodes (:id f) (frame-node kids f end pos nil)) kids need (rest stack)]
                                  (:id f) end true))
                     (= :prefix (:type f))
                     (recur ms pos nid (close-innermost st pos))
                     :else
                     (recur (rest ms) end (inc nid)
                            (give [(assoc nodes nid {:id nid :kind :error :error :unmatched :start pos :end end
                                                     :parent (:id f) :children []})
                                   kids need stack] nid end true)))
            (let [kind (if (= :atom k) (if (contains? #{"nil" "true" "false"} t) :literal :symbol) k)
                  strung? (or (= :string kind) (= :regex kind))
                  closed? (or (not strung?) (string-closed? t))
                  ;; a very long string can outrun the tokenizer: find its
                  ;; real end and read on from there
                  real-end (if (and strung? (not closed?) (< end len))
                             (string-end src (if (= :regex kind) (inc pos) pos))
                             end)
                  ms (if (= real-end end) (rest ms) (re-seq group-re (subs src real-end)))
                  closed? (or closed? (and (> real-end end) (= "\"" (subs src (dec real-end) real-end))))
                  n {:id nid :kind kind :start pos :end real-end :parent (:id f) :children []}]
              (recur (or ms ()) real-end (inc nid)
                     (give [(assoc nodes nid (if closed? n (assoc n :error :unclosed))) kids need stack]
                           nid real-end true)))))))))

;; ── reading again after an edit ─────────────────────────────────────────
;;
;; Most edits stay inside one top-level form. Then only that form is read
;; again: its old nodes go, its new nodes join (with fresh ids), and every
;; node after it shifts by the edit's length. Anything less local reads the
;; whole file. Ids stay unique but no longer follow reading order after this;
;; nothing outside this file relies on that.

(declare find-errors)

(defn- subtree-ids [nodes id]
  (loop [stack (list id) acc []]
    (if (empty? stack) acc
      (let [i (first stack)]
        (recur (into (rest stack) (:children (get nodes i))) (conj acc i))))))

(defn- shift-node [n d]
  (cond-> (assoc n :start (+ (:start n) d) :end (+ (:end n) d))
    (:open-end n) (assoc :open-end (+ (:open-end n) d))
    (:close-start n) (assoc :close-start (+ (:close-start n) d))))

(defn reread
  "The tree of `src`, which is `old`'s source after `change` (sorted splices)."
  [old src change]
  (let [nodes (:nodes old)
        tops (:children (get nodes 0))
        f0 (first (first change)) t1 (second (last change))
        fid (when (seq change)
              (some (fn [id] (let [n (get nodes id)] (when (and (< (:start n) f0) (< t1 (dec (:end n)))) id))) tops))
        fnode (when fid (get nodes fid))
        delta (reduce (fn [d [f t x]] (+ d (- (count x) (- t f)))) 0 change)]
    (if (or (nil? fnode) (some (fn [e] (and (>= (:start e) (:start fnode)) (< (:start e) (:end fnode)))) (:errors old)))
      (read-tree src)
      (let [a (:start fnode) new-end (+ (:end fnode) delta)
            sub (read-tree (subs src a new-end))
            sroot (get (:nodes sub) 0)]
        (if (not (and (= 1 (count (:children sroot))) (empty? (:errors sub))
                      (let [c (get (:nodes sub) (first (:children sroot)))] (and (= 0 (:start c)) (= (:len sub) (:end c))))))
          (read-tree src)
          (let [old-ids (subtree-ids nodes fid)
                base (reduce dissoc nodes old-ids)
                old-end (:end fnode)
                base (reduce-kv (fn [m id n] (if (and (pos? id) (>= (:start n) old-end)) (assoc m id (shift-node n delta)) m))
                                base base)
                next-id (:count old)
                idmap (fn [i] (if (zero? i) 0 (+ next-id (dec i))))
                new-top (idmap (first (:children sroot)))
                base (reduce (fn [m i]
                               (let [n (get (:nodes sub) i)]
                                 (assoc m (idmap i)
                                        (-> (shift-node n a)
                                            (assoc :id (idmap i) :parent (idmap (:parent n))
                                                   :children (mapv idmap (:children n)))))))
                             base (range 1 (:count sub)))
                root (get nodes 0)
                base (assoc base 0 (assoc root :end (+ (:end root) delta) :close-start (+ (:close-start root) delta)
                                          :children (mapv (fn [c] (if (= c fid) new-top c)) (:children root))))
                t {:src src :len (count src) :count (+ next-id (dec (:count sub))) :lines (line-starts src) :nodes base}]
            (assoc t :errors (mapv (fn [e] (if (>= (:start e) old-end) (assoc e :start (+ (:start e) delta)) e)) (:errors old)))))))))

;; ── reading a tree ──────────────────────────────────────────────────────

(defn node [tree id] (get-in tree [:nodes id]))
(defn text [tree id] (let [n (node tree id)] (subs (:src tree) (:start n) (:end n))))
(defn span-text [tree a b] (subs (:src tree) a b))
(defn coll-node? [n] (contains? coll-kinds (:kind n)))
(defn prefix? [n] (contains? prefix-kinds (:kind n)))
(defn branch? [n] (or (coll-node? n) (prefix? n) (= :root (:kind n))))
(defn trivia? [n] (= :comment (:kind n)))
(defn root? [n] (= :root (:kind n)))

(defn forms
  "The child ids of `id` that are forms (comments are skipped)."
  [tree id]
  (filterv (fn [c] (not (trivia? (node tree c)))) (:children (node tree id))))

(defn position [v x] (loop [i 0] (cond (>= i (count v)) nil (= (nth v i) x) i :else (recur (inc i)))))

(defn sibling
  "The form `delta` places away from `id` among its parent's forms, or nil."
  [tree id delta]
  (let [n (node tree id)]
    (when-let [p (:parent n)]
      (selection/neighbor (forms tree p) id delta))))

(defn ancestors-of
  "Ids from `id` up to (not including) the root."
  [tree id]
  (loop [id id acc []]
    (let [n (node tree id)]
      (if (or (nil? n) (root? n)) acc (recur (:parent n) (conj acc id))))))

(defn top-level
  "The top-level form containing `id`."
  [tree id]
  (last (ancestors-of tree id)))

(defn enclosing-coll
  "The nearest collection (or root) that holds `id`."
  [tree id]
  (loop [p (:parent (node tree id))]
    (let [n (node tree p)]
      (if (or (nil? n) (root? n) (coll-node? n)) p (recur (:parent n))))))

(defn- child-containing [tree id a b]
  (some (fn [c] (let [n (node tree c)] (when (and (<= (:start n) a) (<= b (:end n)) (< a (:end n))) c)))
        (:children (node tree id))))

(defn deepest
  "The deepest node whose span holds [a b]: the root when none does."
  [tree a b]
  (loop [id 0]
    (if-let [c (child-containing tree id a b)] (recur c) id)))

(defn node-at
  "The deepest node under offset `pos` (nil on whitespace at top level)."
  [tree pos]
  (let [id (deepest tree pos (inc pos))]
    (when (and (pos? id) (< pos (:end (node tree id)))) id)))

(defn exact
  "The node whose span is exactly [a b], preferring the outermost, or nil."
  [tree a b]
  (loop [id 0 found nil]
    (let [n (node tree id)
          found (if (and (not (root? n)) (= a (:start n)) (= b (:end n)) (nil? found)) id found)]
      (if-let [c (child-containing tree id a b)] (recur c found) found))))

(defn resolve-span
  "What [a b] selects: {:id n} for one node, {:parent p :i i :j j} for a run
   of sibling forms, or {:id deepest} when the span matches neither."
  [tree a b]
  (or (when-let [id (exact tree a b)] {:id id})
      (let [p (deepest tree a b)
            fs (forms tree p)
            i (some (fn [k] (when (= a (:start (node tree (nth fs k)))) k)) (range (count fs)))
            j (some (fn [k] (when (= b (:end (node tree (nth fs k)))) k)) (range (count fs)))]
        (when (and i j (< i j)) {:parent p :i i :j j}))
      {:id (deepest tree a b)}))

;; ── lines ───────────────────────────────────────────────────────────────

(defn line-of
  "Zero-based line of offset `pos`."
  [tree pos]
  (let [ls (:lines tree)]
    (loop [lo 0 hi (dec (count ls))]
      (if (>= lo hi) lo
        (let [mid (quot (+ lo hi 1) 2)]
          (if (<= (nth ls mid) pos) (recur mid hi) (recur lo (dec mid))))))))

(defn line-start [tree line] (nth (:lines tree) line (:len tree)))
(defn line-end
  "Offset of the newline that ends `line` (or the end of the file)."
  [tree line]
  (let [ls (:lines tree)]
    (if (< (inc line) (count ls)) (dec (nth ls (inc line))) (:len tree))))
(defn line-count [tree] (count (:lines tree)))
(defn col-of [tree pos] (- pos (line-start tree (line-of tree pos))))
(defn line-text [tree line] (subs (:src tree) (line-start tree line) (line-end tree line)))

;; ── names and roles ─────────────────────────────────────────────────────

(defn head-text
  "The text of the first form of a list, when it is a symbol."
  [tree id]
  (let [n (node tree id)]
    (when (= :list (:kind n))
      (when-let [h (first (forms tree id))]
        (when (= :symbol (:kind (node tree h))) (text tree h))))))

(defn def-name
  "For a top-level (defX name …) form, the name's text."
  [tree id]
  (let [h (head-text tree id)]
    (when (and h (str/starts-with? h "def"))
      (let [fs (forms tree id)
            nm (loop [k 1]
                 (when-let [c (get fs k)]
                   (let [cn (node tree c)]
                     (cond (= :symbol (:kind cn)) c
                           (= :meta (:kind cn)) (last (forms tree c))
                           :else nil))))]
        (when nm (text tree nm))))))

(defn ns-name-of
  "The namespace an `(ns …)` form at the top names, or nil."
  [tree]
  (some (fn [id] (when (= "ns" (head-text tree id))
                   (when-let [s (second (forms tree id))] (text tree s))))
        (forms tree 0)))

(def special-heads
  #{"def" "defn" "defn-" "defmacro" "defonce" "defprotocol" "defrecord" "deftype" "defmulti" "defmethod"
    "fn" "let" "letfn" "loop" "recur" "if" "if-not" "if-let" "if-some" "when" "when-not" "when-let" "when-some"
    "cond" "condp" "case" "do" "doseq" "dotimes" "for" "try" "catch" "finally" "throw" "ns" "require" "quote"
    "->" "->>" "some->" "some->>" "cond->" "cond->>" "as->" "binding" "with-open" "and" "or" "not" "comment"})

(defn paint
  "The visible tokens between offsets [a b) as [start end role id], in source
   order, found by walking only the branches that reach the window. Roles:
   :comment :string :regex :char :number :keyword :literal :symbol :head
   :special :delim :prefix :error."
  ([tree] (paint tree 0 (:len tree)))
  ([tree a b]
   (if-let [spans (:paint-spans tree)]
     ;; documents read elsewhere (ec.dev.source.org) bring their painting with them
     (filterv (fn [[s e]] (and (< s b) (> e a))) spans)
   (let [nodes (:nodes tree) src (:src tree)
         walk (fn walk [id head acc]
                (let [n (get nodes id) k (:kind n)]
                  (cond
                    (or (>= (:start n) b) (<= (:end n) a)) acc
                    (or (coll-node? n) (prefix? n) (= :root k))
                    (let [role (cond (:error n) :error (prefix? n) :prefix :else :delim)
                          acc (if (= :root k) acc (conj acc [(:start n) (:open-end n) role id]))
                          kids (:children n)
                          h (when (= :list k) (first (filter (fn [c] (not= :comment (:kind (get nodes c)))) kids)))
                          acc (reduce (fn [acc c] (walk c (= c h) acc)) acc kids)]
                      (if (and (:close-start n) (not= :root k)) (conj acc [(:close-start n) (:end n) role id]) acc))
                    :else
                    (let [role (cond (:error n) :error
                                     (and head (= :symbol k)) (if (contains? special-heads (subs src (:start n) (:end n))) :special :head)
                                     :else k)]
                      (conj acc [(:start n) (:end n) role id])))))]
     (walk 0 false [])))))

(defn- find-errors [tree]
  (vec (sort-by :start (keep (fn [i] (let [n (get-in tree [:nodes i])] (when (:error n) (select-keys n [:id :kind :error :start]))))
             (range (:count tree))))))

(defn errors
  "The nodes the reader had to guess about: [{:id :kind :error :start}].
   Found once per tree."
  [tree]
  (or (:errors tree) (find-errors tree)))

(defn balanced? [tree] (empty? (errors tree)))
