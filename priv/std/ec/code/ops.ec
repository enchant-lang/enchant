;; ec.code.ops — the structural edit algebra.
;;
;; Every edit is a CHANGE: splices [from to text] on the source, sorted and
;; non-overlapping. A change applies to text, maps positions across itself and
;; inverts against the source it was made on, so an edit is data that can be
;; stored, replayed, undone and explained.
;;
;; Structural operations read the tree and return
;;   {:change [[from to text] …] :sel [a b]}      the selection after, in the new text
;;   {:error "why, said for a person"}            when the operation does not apply
;; A structural operation never unbalances the tree: it moves, copies or
;; removes whole forms and delimiters in pairs.
(ns ^:native ec.code.ops
  (:require [clojure.string :as str]
            [ec.code.syntax :as sx]))

;; ── changes ─────────────────────────────────────────────────────────────

(defn normalize [change]
  (vec (sort-by (fn [[f t]] [f t]) (remove (fn [[f t x]] (and (= f t) (= "" x))) change))))

(defn apply-change
  "The text of `src` after `change`."
  [src change]
  (loop [cs (seq change) prev 0 acc ()]
    (if (empty? cs)
      (apply str (reverse (cons (subs src prev) acc)))
      (let [[f t x] (first cs)]
        (recur (rest cs) t (cons x (cons (subs src prev f) acc)))))))

(defn map-pos
  "Where offset `pos` lands after `change`. `bias` (:left or :right) says
   which side of text inserted exactly at `pos` it stays on."
  ([change pos] (map-pos change pos :left))
  ([change pos bias]
   (loop [cs (seq change) d 0]
     (if (empty? cs)
       (+ pos d)
       (let [[f t x] (first cs) grow (- (count x) (- t f))]
         (cond
           (< pos f) (+ pos d)
           (and (= pos f) (= f t)) (if (= bias :right) (recur (rest cs) (+ d grow)) (+ pos d))
           (< pos t) (+ f d (if (= bias :right) (count x) 0))
           :else (recur (rest cs) (+ d grow))))))))

(defn map-span [change [a b]]
  (let [a2 (map-pos change a :left) b2 (map-pos change b :right)] [a2 (max a2 b2)]))

(defn invert
  "The change that takes the result of `change` on `src` back to `src`."
  [src change]
  (loop [cs (seq change) d 0 acc []]
    (if (empty? cs)
      acc
      (let [[f t x] (first cs) nf (+ f d)]
        (recur (rest cs) (+ d (- (count x) (- t f)))
               (conj acc [nf (+ nf (count x)) (subs src f t)]))))))

(defn compose-sel
  "Map selection `sel` through a sequence of changes."
  [changes sel]
  (reduce (fn [s c] (map-span c s)) sel changes))

;; ── layout: indentation as Enchant reads it ─────────────────────────────

(def body-heads
  "Heads whose later forms are a body, indented two spaces."
  #{"defn" "defn-" "defmacro" "def" "defonce" "fn" "let" "letfn" "loop" "when" "when-not" "when-let"
    "when-some" "when-first" "if-let" "if-some" "doseq" "dotimes" "for" "binding" "with-open" "try"
    "catch" "finally" "ns" "do" "case" "cond" "condp" "cond->" "cond->>" "comment" "deftest" "testing"
    "defprotocol" "defrecord" "deftype" "reify" "extend-protocol" "extend-type" "defmulti" "defmethod"
    "future" "locking" "doto" "while" "defpart" "deflook" "add-watch" "go" "go-loop"})

(defn- leading-ws [s] (or (re-find #"^[ \t]*" s) ""))

(defn- coll-at
  "The innermost collection whose inside holds offset `q`, and whether `q`
   is inside a string or comment (where layout is the author's)."
  [tree q]
  (let [id (sx/deepest tree q (inc q))
        n (sx/node tree id)]
    (cond
      (and (contains? #{:string :regex :comment} (:kind n)) (< (:start n) q)) [nil true]
      :else
      (loop [id id]
        (let [n (sx/node tree id)]
          (if (or (sx/root? n)
                  (and (sx/coll-node? n) (<= (:open-end n) q) (or (nil? (:close-start n)) (<= q (:close-start n)))))
            [id false]
            (recur (:parent n))))))))

(defn indent-for
  "The column a line whose first form starts at `q` belongs at. `col` gives
   a node position's column (after any earlier re-indentation)."
  [tree q col]
  (let [[cid in-text?] (coll-at tree q)]
    (when-not in-text?
      (let [c (sx/node tree cid)]
        (if (sx/root? c)
          0
          (let [open-col (col (:start c))
                width (- (:open-end c) (:start c))]
            (if (contains? #{:list :fn} (:kind c))
              (let [fs (sx/forms tree cid)
                    h (first fs) hn (when h (sx/node tree h))
                    ht (when (and hn (= :symbol (:kind hn))) (sx/text tree h))
                    a (second fs) an (when a (sx/node tree a))]
                (cond
                  (and ht (or (contains? body-heads ht) (str/starts-with? ht "def") (str/starts-with? ht "with-")))
                  (+ open-col 2)
                  (and an (< (:start an) q) (= (sx/line-of tree (:start an)) (sx/line-of tree (:start c))))
                  (col (:start an))
                  :else (+ open-col width)))
              (+ open-col width))))))))

(defn reindent
  "The change that lays out lines `from-line`..`to-line` (inclusive) of
   `tree` as Enchant reads them. Lines inside strings keep their layout;
   blank lines lose stray spaces."
  [tree from-line to-line]
  (let [last-line (min to-line (dec (sx/line-count tree)))]
    (loop [ln (max 1 from-line) deltas {} acc []]
      (if (> ln last-line)
        acc
        (let [ls (sx/line-start tree ln)
              txt (sx/line-text tree ln)
              ws (leading-ws txt)
              q (+ ls (count ws))
              blank? (= (count ws) (count txt))
              col (fn [p] (let [l (sx/line-of tree p)]
                            (+ (- p (sx/line-start tree l)) (get deltas l 0))))
              want (cond blank? 0 :else (indent-for tree q col))]
          (if (or (nil? want) (= want (count ws)))
            (recur (inc ln) deltas acc)
            (recur (inc ln) (assoc deltas ln (- want (count ws)))
                   (conj acc [ls q (apply str (repeat want " "))]))))))))

(defn reindent-forms
  "Re-lay out every top-level form that `spans` (in `tree`'s offsets) touch."
  [tree spans]
  (let [tops (distinct (keep (fn [[a b]]
                               (let [id (sx/deepest tree (min a (max 0 (dec (:len tree)))) (min (:len tree) (max (inc a) b)))]
                                 (when (pos? id) (sx/top-level tree id))))
                             spans))]
    (normalize (mapcat (fn [t] (let [n (sx/node tree t)]
                                 (reindent tree (inc (sx/line-of tree (:start n))) (sx/line-of tree (:end n)))))
                       tops))))

;; ── what a selection is ─────────────────────────────────────────────────

(defn unit
  "What selection [a b] holds: {:a :b :parent :i :j :id} where :i..:j are
   the forms of :parent it covers and :id is set when it is one node."
  [tree [a b]]
  (let [r (sx/resolve-span tree a b)]
    (if (:id r)
      (let [n (sx/node tree (:id r)) p (:parent n)
            fs (when p (sx/forms tree p)) i (when fs (sx/position fs (:id r)))]
        {:id (:id r) :a (:start n) :b (:end n) :parent p :i i :j i})
      (let [fs (sx/forms tree (:parent r))]
        {:a (:start (sx/node tree (nth fs (:i r)))) :b (:end (sx/node tree (nth fs (:j r))))
         :parent (:parent r) :i (:i r) :j (:j r)}))))

(defn- form-at [tree parent i] (when (and parent i (>= i 0)) (get (sx/forms tree parent) i)))
(defn- line-of [tree p] (sx/line-of tree p))
(defn- same-line? [tree p q] (= (line-of tree p) (line-of tree q)))
(defn- n [tree id] (sx/node tree id))
(defn- txt [tree a b] (subs (:src tree) a b))

(defn- err [s] {:error s})

(defn- target-coll
  "The collection an operation on `u` acts on: the selected node when it is
   a collection, else the collection around it."
  [tree u]
  (if (and (:id u) (sx/coll-node? (n tree (:id u))))
    (:id u)
    (let [c (sx/enclosing-coll tree (or (:id u) (form-at tree (:parent u) (:i u))))]
      (when (and c (not (sx/root? (n tree c)))) c))))

(defn- opener [tree c] (let [cn (n tree c)] (txt tree (:start cn) (:open-end cn))))
(defn- closer [tree c] (let [cn (n tree c)] (txt tree (:close-start cn) (:end cn))))

(defn separator
  "What goes between a form and a new sibling: a newline (indented) when
   the form spans lines or stands at the top, else a space."
  [tree u]
  (cond
    (or (nil? (:parent u)) (sx/root? (n tree (:parent u)))) "\n\n"
    (not (same-line? tree (:a u) (max (:a u) (dec (:b u)))))
    (str "\n" (apply str (repeat (sx/col-of tree (:a u)) " ")))
    :else " "))

;; ── removing ────────────────────────────────────────────────────────────

(defn delete-span
  "The splice that removes the forms of `u` together with the whitespace
   that set them apart, and the span to select afterwards (old offsets).
   Comments around the forms stay; blank lines do not pile up."
  [tree u]
  (let [{:keys [a b parent i j]} u
        pn-parent (n tree parent)
        kids (:children pn-parent)
        fs (sx/forms tree parent)
        first-id (nth fs i) last-id (nth fs j)
        ki (sx/position kids first-id) kj (sx/position kids last-id)
        prev-any (when (pos? ki) (n tree (nth kids (dec ki))))
        next-any (when (< (inc kj) (count kids)) (n tree (nth kids (inc kj))))
        next-form (when-let [f (get fs (inc j))] (n tree f))
        prev-form (when (pos? i) (n tree (nth fs (dec i))))
        then (cond next-form [(:start next-form) (:end next-form)]
                   prev-form [(:start prev-form) (:end prev-form)]
                   :else nil)
        ls (sx/line-start tree (line-of tree a))
        le (sx/line-end tree (line-of tree b))
        alone? (and (str/blank? (txt tree ls a)) (str/blank? (txt tree b le)))
        top? (sx/root? pn-parent)]
    (cond
      top?
      {:splice (cond prev-any [(:end prev-any) b ""]
                     next-any [a (:start next-any) ""]
                     :else [a b ""])
       :then then}
      (and next-any (same-line? tree b (:start next-any))) {:splice [a (:start next-any) ""] :then then}
      ;; a comment ends its line: removing up to it would pull code into it
      (and prev-any (sx/trivia? prev-any) (not (same-line? tree a (:end prev-any))))
      {:splice (if (and alone? next-any) [ls (min (:len tree) (inc le)) ""] [a b ""]) :then then}
      (and prev-any (same-line? tree a (:end prev-any))) {:splice [(:end prev-any) b ""] :then then}
      (and alone? next-any) {:splice [ls (min (:len tree) (inc le)) ""] :then then}
      prev-any {:splice [(:end prev-any) b ""] :then then}
      next-any {:splice [a (:start next-any) ""] :then then}
      :else {:splice [(:open-end pn-parent) (or (:close-start pn-parent) b) ""] :emptied parent})))

(defn delete [tree sel]
  (let [u (unit tree sel)]
    (if (nil? (:parent u))
      (err "That is the whole file. Select a form inside it first.")
      (let [{:keys [splice then emptied]} (delete-span tree u)
            ch [splice]]
        {:change ch
         :removed (txt tree (:a u) (:b u))
         :sel (cond emptied (let [pn (n tree emptied)] [(:start pn) (- (:end pn) (- (nth splice 1) (nth splice 0)))])
                    then (map-span ch then)
                    :else (let [p (map-pos ch (:a u))] [p p]))}))))

;; ── moving delimiters: slurp and barf ───────────────────────────────────

(defn slurp-forward
  "Pull the form after a collection into it: (a b) c → (a b c)."
  [tree sel]
  (let [u (unit tree sel) c (target-coll tree u)]
    (if (nil? c) (err "Slurp works on a list, vector, map or set. Select one, or a form inside one.")
      (let [cn (n tree c) nx (sx/sibling tree c 1)]
        (cond
          (nil? (:close-start cn)) (err "This collection has no closing delimiter to move.")
          (nil? nx) (err (str "Nothing after " (opener tree c) "…" (closer tree c) " to pull in. Slurp takes the next form at the same level."))
          :else
          (let [xn (n tree nx) cl (closer tree c)
                bare? (empty? (sx/forms tree c))
                ch (if bare?
                     [[(:close-start cn) (:start xn) ""] [(:end xn) (:end xn) cl]]
                     [[(:close-start cn) (:end cn) ""] [(:end xn) (:end xn) cl]])]
            {:change ch :sel (if (= c (:id u)) [(:start cn) (map-pos ch (:end xn) :right)] (map-span ch [(:a u) (:b u)]))
             :flash [(:start cn) (map-pos ch (:end xn) :right)]}))))))

(defn barf-forward
  "Push a collection's last form out after it: (a b c) → (a b) c."
  [tree sel]
  (let [u (unit tree sel) c (target-coll tree u)]
    (if (nil? c) (err "Barf works on a list, vector, map or set. Select one, or a form inside one.")
      (let [cn (n tree c) fs (sx/forms tree c)]
        (cond
          (nil? (:close-start cn)) (err "This collection has no closing delimiter to move.")
          (empty? fs) (err "This collection is empty: nothing to push out.")
          :else
          (let [lastf (n tree (peek fs))
                prevf (when (> (count fs) 1) (n tree (nth fs (- (count fs) 2))))
                cl (closer tree c)
                ch (if prevf
                     [[(:end prevf) (:end prevf) cl] [(:close-start cn) (:end cn) ""]]
                     [[(:open-end cn) (:start lastf) (str cl " ")] [(:close-start cn) (:end cn) ""]])
                new-end (if prevf (+ (:end prevf) (count cl)) (+ (:open-end cn) (count cl)))
                coll-sel [(:start cn) new-end]]
            {:change ch
             :sel (if (= c (:id u)) coll-sel (map-span ch [(:a u) (:b u)]))
             :flash coll-sel}))))))

(defn slurp-backward
  "Pull the form before a collection into it: a (b c) → (a b c)."
  [tree sel]
  (let [u (unit tree sel) c (target-coll tree u)]
    (if (nil? c) (err "Slurp works on a list, vector, map or set. Select one, or a form inside one.")
      (let [cn (n tree c) pv (sx/sibling tree c -1)]
        (if (nil? pv) (err "Nothing before this collection to pull in.")
          (let [pn (n tree pv) op (opener tree c)
                bare? (empty? (sx/forms tree c))
                ch (if bare?
                     [[(:start pn) (:start pn) op] [(:end pn) (:open-end cn) ""]]
                     [[(:start pn) (:start pn) op] [(:start cn) (:open-end cn) ""]])
                new [(:start pn) (map-pos ch (:end cn) :right)]]
            {:change ch :sel (if (= c (:id u)) new (map-span ch [(:a u) (:b u)])) :flash new}))))))

(defn barf-backward
  "Push a collection's first form out before it: (a b c) → a (b c)."
  [tree sel]
  (let [u (unit tree sel) c (target-coll tree u)]
    (if (nil? c) (err "Barf works on a list, vector, map or set. Select one, or a form inside one.")
      (let [cn (n tree c) fs (sx/forms tree c) op (opener tree c)]
        (cond
          (empty? fs) (err "This collection is empty: nothing to push out.")
          (nil? (:close-start cn)) (err "This collection has no closing delimiter.")
          :else
          (let [second-f (when (> (count fs) 1) (n tree (second fs)))
                ch (if second-f
                     [[(:start cn) (:open-end cn) ""] [(:start second-f) (:start second-f) op]]
                     [[(:start cn) (:open-end cn) ""] [(:close-start cn) (:close-start cn) (str " " op)]])
                new [(map-pos ch (if second-f (:start second-f) (:close-start cn)) :left) (map-pos ch (:end cn) :right)]
                new (if second-f new [(+ (first new) 1) (second new)])]
            {:change ch :sel (if (= c (:id u)) new (map-span ch [(:a u) (:b u)])) :flash new}))))))

;; ── reshaping ───────────────────────────────────────────────────────────

(defn raise
  "Replace the form around the selection with the selection: (f (g x)) on
   (g x) → (g x)."
  [tree sel]
  (let [u (unit tree sel) p (:parent u)]
    (if (or (nil? p) (sx/root? (n tree p)))
      (err "This form is already at the top level: there is nothing around it to replace.")
      (let [pn (n tree p) t (txt tree (:a u) (:b u))]
        {:change [[(:start pn) (:end pn) t]] :sel [(:start pn) (+ (:start pn) (count t))]
         :flash [(:start pn) (+ (:start pn) (count t))]}))))

(defn wrap
  "Put the selection inside a new collection: x → (x)."
  [tree sel open close]
  (let [u (unit tree sel)]
    (if (nil? (:parent u)) (err "Select a form to wrap.")
      {:change [[(:a u) (:a u) open] [(:b u) (:b u) close]]
       :sel [(:a u) (+ (:b u) (count open) (count close))]})))

(defn splice
  "Remove a collection's delimiters, keeping what is inside: (a (b c) d) on
   (b c) → (a b c d). On a prefixed form, remove the prefix."
  [tree sel]
  (let [u (unit tree sel)
        id (or (:id u) (form-at tree (:parent u) (:i u)))
        nd (n tree id)
        c (cond (or (sx/coll-node? nd) (sx/prefix? nd)) id
                :else (let [p (:parent nd)] (when (and p (not (sx/root? (n tree p)))) p)))]
    (if (nil? c) (err "Select a collection (or a form inside one) to remove its delimiters.")
      (let [cn (n tree c) fs (sx/forms tree c)]
        (if (sx/prefix? cn)
          (let [ch [[(:start cn) (:open-end cn) ""]]
                inner (if (seq fs) [(:start (n tree (first fs))) (:end (n tree (peek fs)))] [(:open-end cn) (:end cn)])]
            {:change ch :sel (map-span ch inner)})
          (let [ch [[(:start cn) (:open-end cn) ""] [(or (:close-start cn) (:end cn)) (:end cn) ""]]
                inner (if (seq fs) [(:start (n tree (first fs))) (:end (n tree (peek fs)))] [(:start cn) (:start cn)])]
            {:change ch :sel (map-span ch inner) :flash (map-span ch inner)}))))))

(defn change-delimiter
  "Turn a list into a vector, a vector into a map, and so on."
  [tree sel open close]
  (let [u (unit tree sel) c (target-coll tree u)]
    (if (nil? c) (err "Select a collection to change its delimiters.")
      (let [cn (n tree c)]
        (if (nil? (:close-start cn)) (err "This collection is not closed.")
          (let [ch [[(:start cn) (:open-end cn) open] [(:close-start cn) (:end cn) close]]]
            {:change ch :sel (if (= c (:id u)) [(:start cn) (map-pos ch (:end cn) :right)] (map-span ch [(:a u) (:b u)]))}))))))

(defn drag
  "Swap the selected forms with their neighbour: `delta` -1 earlier, +1 later."
  [tree sel delta]
  (let [u (unit tree sel) p (:parent u)]
    (if (nil? p) (err "Select a form to move.")
      (let [fs (sx/forms tree p)
            other (get fs (if (pos? delta) (inc (:j u)) (dec (:i u))))]
        (if (nil? other)
          (err (if (pos? delta) "This is already the last form here." "This is already the first form here."))
          (let [on (n tree other) mine (txt tree (:a u) (:b u)) theirs (txt tree (:start on) (:end on))]
            (if (pos? delta)
              (let [ch [[(:a u) (:b u) theirs] [(:start on) (:end on) mine]]
                    s (+ (:start on) (- (count theirs) (- (:b u) (:a u))))]
                {:change ch :sel [s (+ s (count mine))]})
              (let [ch [[(:start on) (:end on) mine] [(:a u) (:b u) theirs]]]
                {:change ch :sel [(:start on) (+ (:start on) (count mine))]}))))))))

(defn duplicate [tree sel]
  (let [u (unit tree sel)]
    (if (nil? (:parent u)) (err "Select a form to duplicate.")
      (let [t (txt tree (:a u) (:b u)) sep (separator tree u)
            s (+ (:b u) (count sep))]
        {:change [[(:b u) (:b u) (str sep t)]] :sel [s (+ s (count t))]}))))

(defn paste [tree sel text where]
  (let [u (unit tree sel) sep (separator tree u)]
    (cond
      (str/blank? text) (err "Nothing yanked yet. `y` copies the selection, `d` cuts it.")
      (nil? (:parent u)) (err "Select a form to paste beside.")
      (not (sx/balanced? (sx/read-tree text))) (err "What was yanked is not balanced, so it cannot be pasted as a form.")
      (= where :after) (let [s (+ (:b u) (count sep))] {:change [[(:b u) (:b u) (str sep text)]] :sel [s (+ s (count text))]})
      :else {:change [[(:a u) (:a u) (str text sep)]] :sel [(:a u) (+ (:a u) (count text))]})))

(defn replace-with [tree sel text]
  (let [u (unit tree sel)]
    (cond
      (str/blank? text) (err "Nothing yanked yet. `y` copies the selection.")
      (not (sx/balanced? (sx/read-tree text))) (err "What was yanked is not balanced.")
      :else {:change [[(:a u) (:b u) text]] :sel [(:a u) (+ (:a u) (count text))]})))

(defn toggle-discard
  "Comment a form out for the reader with #_, or bring it back."
  [tree sel]
  (let [u (unit tree sel) id (or (:id u) (form-at tree (:parent u) (:i u))) nd (n tree id)
        pn (when (:parent nd) (n tree (:parent nd)))]
    (cond
      (= :discard (:kind nd))
      (let [ch [[(:start nd) (:open-end nd) ""]]] {:change ch :sel (map-span ch [(:open-end nd) (:end nd)])})
      (and pn (= :discard (:kind pn)))
      (let [ch [[(:start pn) (:open-end pn) ""]]] {:change ch :sel (map-span ch [(:start nd) (:end nd)])})
      :else
      {:change [[(:a u) (:a u) "#_"]] :sel [(:a u) (+ (:b u) 2)]})))

;; ── threading: nested calls read top to bottom ──────────────────────────

(defn- call-parts
  "[head-text arg-ids] of a list whose children are all forms, or nil."
  [tree id]
  (let [nd (n tree id)]
    (when (and (= :list (:kind nd)) (= (count (:children nd)) (count (sx/forms tree id))))
      (let [fs (sx/forms tree id)]
        (when (>= (count fs) 1) [(sx/text tree (first fs)) (vec (rest fs))])))))

(defn- step-text [head args]
  (if (empty? args) head (str "(" head " " (str/join " " args) ")")))

(defn thread
  "Rewrite nested calls as a threading form. `arrow` is \"->\" (thread the
   first argument) or \"->>\" (the last). (f (g (h x) y) z) → (-> x h (g y) (f z))."
  [tree sel arrow]
  (let [u (unit tree sel) id (:id u)]
    (if (nil? id) (err "Select one call to thread.")
      (loop [cur id steps []]
        (let [parts (call-parts tree cur)
              [head args] parts
              pick (when (seq args) (if (= arrow "->") (first args) (peek args)))
              rest-args (when (seq args) (if (= arrow "->") (subvec args 1) (subvec args 0 (dec (count args)))))]
          (if (and parts pick (not (contains? #{"->" "->>"} head)))
            (recur pick (conj steps (step-text head (mapv (fn [a] (sx/text tree a)) rest-args))))
            (if (< (count steps) 2)
              (err (str "Threading reads well when calls nest at least two deep, like (f (g x)). "
                        "Here " (if (empty? steps) "there is no call to thread." "there is only one call.")))
              (let [nd (n tree id)
                    seed (sx/text tree cur)
                    flat (str "(" arrow " " seed " " (str/join " " (reverse steps)) ")")
                    multi? (> (count flat) 60)
                    out (if multi?
                          (let [pad (apply str (repeat (+ (sx/col-of tree (:start nd)) 1 (count arrow) 1) " "))]
                            (str "(" arrow " " seed "\n" (str/join "\n" (map (fn [s] (str pad s)) (reverse steps))) ")"))
                          flat)]
                {:change [[(:start nd) (:end nd) out]] :sel [(:start nd) (+ (:start nd) (count out))]
                 :flash [(:start nd) (+ (:start nd) (count out))]}))))))))

(defn unthread
  "Turn (-> x f (g y)) back into nested calls (g (f x) y)."
  [tree sel]
  (let [u (unit tree sel) id (:id u) parts (when id (call-parts tree id))]
    (if (or (nil? parts) (not (contains? #{"->" "->>"} (first parts))) (empty? (second parts)))
      (err "Select a (-> …) or (->> …) form to unthread.")
      (let [[arrow [seed & steps]] parts
            out (reduce (fn [acc s]
                          (let [sn (n tree s)]
                            (if-let [[h args] (call-parts tree s)]
                              (let [as (mapv (fn [a] (sx/text tree a)) args)]
                                (str "(" h " " (str/join " " (if (= arrow "->") (cons acc as) (concat as [acc]))) ")"))
                              (str "(" (sx/text tree s) " " acc ")"))))
                        (sx/text tree seed) steps)
            nd (n tree id)]
        {:change [[(:start nd) (:end nd) out]] :sel [(:start nd) (+ (:start nd) (count out))]
         :flash [(:start nd) (+ (:start nd) (count out))]}))))

;; ── finding ─────────────────────────────────────────────────────────────

(defn occurrences
  "Every symbol or keyword in the file spelled like the one selected."
  [tree sel]
  (let [u (unit tree sel) nd (when (:id u) (n tree (:id u)))]
    (when (and nd (contains? #{:symbol :keyword} (:kind nd)))
      (let [t (sx/text tree (:id u))]
        (vec (sort (keep (fn [i] (let [m (n tree i)]
                                   (when (and m (= (:kind m) (:kind nd)) (= t (txt tree (:start m) (:end m))))
                                     [(:start m) (:end m)])))
                         (range 1 (:count tree)))))))))

(defn search
  "Spans of atoms whose text contains `q` (ignoring case), in order."
  [tree q]
  (let [ql (str/lower-case q)]
    (when-not (str/blank? q)
      (vec (sort (keep (fn [i] (let [m (n tree i)]
                                 (when (and m (contains? sx/leaf-kinds (:kind m))
                                            (str/includes? (str/lower-case (txt tree (:start m) (:end m))) ql))
                                   [(:start m) (:end m)])))
                       (range 1 (:count tree))))))))

(defn definition
  "The top-level form that defines the selected symbol's name."
  [tree sel]
  (let [u (unit tree sel) nd (when (:id u) (n tree (:id u)))]
    (when (and nd (= :symbol (:kind nd)))
      (let [t (sx/text tree (:id u))
            short (last (str/split t #"/"))]
        (some (fn [top] (when (= short (sx/def-name tree top))
                          (let [tn (n tree top)] [(:start tn) (:end tn)])))
              (sx/forms tree 0))))))
