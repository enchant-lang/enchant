;; ec.dev.source.deduce — which structural edits explain a piece of free typing.
;;
;; Insert mode lets a person type anything. When they leave it, the editor
;; asks the question Smalltalk's method finder asks of a receiver, arguments
;; and an answer — "which function takes this to that?" — but of trees: given
;; the source before and after, which structural operations, applied to which
;; forms, turn one into the other? A hit is recorded as that operation, so the
;; edit history reads "Pull in next form" rather than "typed 4 characters",
;; however the text got there. When no operation (or pair of operations)
;; explains it, the change is still described by its shape: a rename, a form
;; added to a call, a form removed, a form rewritten.
;;
;; The same module proposes fixes when typing leaves a delimiter unpaired:
;; close the form where its indentation says it ends, close it where typing
;; stopped, or remove the stray delimiter.
(ns ^:native ec.dev.source.deduce
  (:require [clojure.string :as str]
            [ec.dev.source.syntax :as sx]
            [ec.dev.source.ops :as ops]))

;; ── shapes: source compared as forms, not as spacing ────────────────────

(def ^:private token-re
  #"\"[^\"\\]*(?:\\.[^\"\\]*)*\"|;[^\n]*|#\{|#\(|#_|[()\[\]{}]|[^\s,()\[\]{}\";]+")

(defn shape
  "The source's tokens joined by single spaces: equal for two texts that
   differ only in layout."
  [src]
  (str/join " " (re-seq token-re (str src))))

;; ── where two texts differ ──────────────────────────────────────────────

(defn- prefix-len
  "Length of the longest common prefix (binary search: `subs` is cheap,
   per-character `nth` on strings is not)."
  [a b]
  (loop [lo 0 hi (min (count a) (count b))]
    (if (>= lo hi) lo
      (let [mid (quot (+ lo hi 1) 2)]
        (if (= (subs a 0 mid) (subs b 0 mid)) (recur mid hi) (recur lo (dec mid)))))))

(defn- suffix-len [a b floor]
  (let [la (count a) lb (count b)]
    (loop [lo 0 hi (- (min la lb) floor)]
      (if (>= lo hi) lo
        (let [mid (quot (+ lo hi 1) 2)]
          (if (= (subs a (- la mid)) (subs b (- lb mid))) (recur mid hi) (recur lo (dec mid))))))))

(defn region
  "Where `before` and `after` differ: {:a :b} in before, {:a :b2} in after."
  [before after]
  (let [p (prefix-len before after)
        s (suffix-len before after p)]
    {:a p :b (- (count before) s) :b2 (- (count after) s)}))

;; ── the operations a typed change may be ────────────────────────────────

(def catalog
  "Structural operations, by the name a person sees."
  [{:op :slurp :label "Pull in next form" :run ops/slurp-forward}
   {:op :barf :label "Push out last form" :run ops/barf-forward}
   {:op :slurp-back :label "Pull in previous form" :run ops/slurp-backward}
   {:op :barf-back :label "Push out first form" :run ops/barf-backward}
   {:op :raise :label "Replace parent with this form" :run ops/raise}
   {:op :splice :label "Unwrap" :run ops/splice}
   {:op :wrap :label "Wrap in ( )" :run (fn [t s] (ops/wrap t s "(" ")"))}
   {:op :wrap :label "Wrap in [ ]" :run (fn [t s] (ops/wrap t s "[" "]"))}
   {:op :wrap :label "Wrap in { }" :run (fn [t s] (ops/wrap t s "{" "}"))}
   {:op :redelimit :label "Make it a list" :run (fn [t s] (ops/change-delimiter t s "(" ")"))}
   {:op :redelimit :label "Make it a vector" :run (fn [t s] (ops/change-delimiter t s "[" "]"))}
   {:op :redelimit :label "Make it a map" :run (fn [t s] (ops/change-delimiter t s "{" "}"))}
   {:op :discard :label "Turn off with #_" :run ops/toggle-discard}
   {:op :thread :label "Rewrite as a pipeline (->)" :run (fn [t s] (ops/thread t s "->"))}
   {:op :thread :label "Rewrite as a pipeline (->>)" :run (fn [t s] (ops/thread t s "->>"))}
   {:op :unthread :label "Rewrite as nested calls" :run ops/unthread}
   {:op :delete :label "Delete" :run ops/delete}
   {:op :duplicate :label "Duplicate" :run ops/duplicate}
   {:op :drag :label "Move later" :run (fn [t s] (ops/drag t s 1))}
   {:op :drag :label "Move earlier" :run (fn [t s] (ops/drag t s -1))}])

(defn- candidates
  "Forms of `t` near the region [a b]: those it touches and the ones around
   them, smallest first, at most `n`."
  [t a b n]
  (let [lo (max 0 (dec a)) hi (min (:len t) (inc b))
        ids (filter (fn [i] (let [nd (sx/node t i)]
                              (and nd (not (sx/root? nd)) (not (sx/trivia? nd))
                                   (< (:start nd) (max hi (inc lo))) (> (:end nd) lo))))
                    (range 1 (:count t)))
        ;; a form next to the region (slurp, drag) does not touch it
        near (mapcat (fn [i] (keep (fn [d] (sx/sibling t i d)) [-1 1])) ids)]
    (take n (sort-by (fn [i] (let [nd (sx/node t i)] (- (:end nd) (:start nd)))) (distinct (concat ids near))))))

(def ^:private reshaping
  ;; a second step may move and re-delimit forms, never make or drop them:
  ;; "duplicate, then raise" would explain any typed word
  (filterv (fn [e] (not (contains? #{:duplicate :delete} (:op e)))) catalog))

(defn- try-ops
  "Every [entry sel result-src] for one operation applied at one candidate."
  ([t src cands] (try-ops t src cands catalog))
  ([t src cands entries]
  (for [i cands e entries
        :let [nd (sx/node t i) sel [(:start nd) (:end nd)]
              r (try ((:run e) t sel) (catch _ {:error "failed"}))]
        :when (and (not (:error r)) (seq (:change r)))]
    [e sel (ops/apply-change src (ops/normalize (:change r)))])))

(defn find-ops
  "The operations that take `before` to `after` (as forms, ignoring layout):
   [{:op :label :sel}] of one or two steps, or nil. `budget` bounds the work."
  ([before after] (find-ops before after 4000))
  ([before after budget]
   (let [goal (shape after)
         {:keys [a b]} (region before after)
         t (sx/read-tree before)
         one (try-ops t before (candidates t a b 24))
         hit (some (fn [[e sel out]] (when (= goal (shape out)) [e sel])) one)]
     (if hit
       [(assoc (select-keys (first hit) [:op :label]) :sel (second hit))]
       ;; two steps, smaller neighbourhoods, a bounded number of tries
       (loop [firsts (take 40 (filter (fn [[e]] (not (contains? #{:duplicate :delete} (:op e)))) one)) tries 0]
         (when (and (seq firsts) (< tries budget))
           (let [[e1 sel1 mid] (first firsts)
                 r2 (region mid after)
                 t2 (sx/read-tree mid)
                 cs (candidates t2 (:a r2) (:b r2) 8)
                 two (try-ops t2 mid cs reshaping)
                 hit2 (some (fn [[e2 sel2 out]] (when (= goal (shape out)) [e2 sel2])) two)]
             (if hit2
               [(assoc (select-keys e1 [:op :label]) :sel sel1)
                (assoc (select-keys (first hit2) [:op :label]) :sel (second hit2))]
               (recur (rest firsts) (+ tries (* (count cs) (count reshaping))))))))))))

;; ── describing what no operation explains ───────────────────────────────

(defn- clip [s n] (let [s (str/replace (str s) #"\s+" " ")] (if (> (count s) n) (str (subs s 0 (dec n)) "…") s)))

(defn- owner
  "How to name the form around position `p` of `t`: `price`, `(map …)`."
  [t id]
  (let [top (sx/top-level t id)]
    (or (sx/def-name t top)
        (when-let [h (sx/head-text t id)] (str "(" h " …)"))
        (when-let [h (sx/head-text t top)] (str "(" h " …)")))))

(defn- deepest-at [t a b]
  (let [len (:len t)]
    (when (pos? len) (sx/deepest t (max 0 (min a (dec len))) (max (min len (inc a)) (min b len))))))

(defn- token-region
  "The region, widened to whole tokens: typing `d` over `day` renames `day`."
  [t0 after r]
  (let [{:keys [a b b2]} r
        joins? (fn [s] (boolean (re-find #"^[^\s,()\[\]{}\"]" (str s))))
        added (subs after a b2)
        leaf (fn [p] (when (< -1 p (:len t0))
                       (let [i (sx/node-at t0 p) n (when i (sx/node t0 i))]
                         (when (and n (contains? sx/leaf-kinds (:kind n))) n))))
        la (leaf (dec a)) lb (leaf b)
        ;; only where the edit cuts into a token, or types onto its end
        a' (if (and la (< (:start la) a) (or (< a (:end la)) (joins? added))) (:start la) a)
        grow (if (and lb (< b (:end lb)) (<= (:start lb) b) (or (< (:start lb) b) (joins? (str/reverse added))))
               (- (:end lb) b) 0)]
    {:a a' :b (+ b grow) :b2 (+ b2 grow)}))

(defn describe
  "Words for a change no operation explains: {:op :label}."
  [before after]
  (let [t0 (sx/read-tree before) t1 (sx/read-tree after)
        {:keys [a b b2]} (token-region t0 after (region before after))
        old (subs before a b) new (subs after a b2)
        n0 (deepest-at t0 a b) n1 (deepest-at t1 a b2)
        k0 (when n0 (:kind (sx/node t0 n0))) k1 (when n1 (:kind (sx/node t1 n1)))
        leaf0 (when (and n0 (contains? sx/leaf-kinds k0)) (sx/text t0 n0))
        leaf1 (when (and n1 (contains? sx/leaf-kinds k1)) (sx/text t1 n1))
        where (or (when n1 (owner t1 n1)) (when n0 (owner t0 n0)))
        in (if where (str " in " where) "")]
    (cond
      (= (shape before) (shape after)) {:op :layout :label "Layout only"}
      (and leaf0 leaf1 (= k0 k1 :symbol) (not= leaf0 leaf1))
      {:op :rename :label (str "Rename " (clip leaf0 24) " → " (clip leaf1 24) in)}
      (and leaf0 leaf1 (= k0 k1) (not= leaf0 leaf1))
      {:op :change-literal :label (str "Change " (clip leaf0 20) " → " (clip leaf1 20) in)}
      (and (= a b) (not (str/blank? new)))
      {:op :add :label (str "Add " (clip (str/trim new) 28) in)}
      (and (= a b2) (not (str/blank? old)))
      {:op :remove :label (str "Remove " (clip (str/trim old) 28) in)}
      :else {:op :rewrite :label (str "Rewrite " (clip (str/trim (if leaf1 leaf1 (if n1 (sx/text t1 n1) new))) 32))})))

(defn explain
  "The structural account of typing that took `before` to `after`:
   {:op :label :found? :steps [{:op :label :sel}]}."
  [before after]
  (if (= before after)
    {:op :none :label "No change" :found? false :steps []}
    (let [found (when (< (count before) 60000) (find-ops before after))]
      (if (seq found)
        (let [found (mapv (fn [x] (if (and (contains? #{:delete :duplicate} (:op x)) (:sel x) (= x (first found)))
                                    (assoc x :label (str (:label x) " " (clip (subs before (first (:sel x)) (second (:sel x))) 28)))
                                    x))
                          found)]
        {:op (:op (last found)) :found? true :steps found
         :label (str/join ", then " (map (fn [s] (if (= s (first found)) (:label s) (str/lower-case (:label s)))) found))})
        (assoc (describe before after) :found? false :steps [])))))

;; ── unpaired delimiters, and how to pair them ───────────────────────────

(def ^:private closers {"(" ")" "[" "]" "{" "}" "#{" "}" "#(" ")"})

(defn- line-end-trimmed
  "The end of line `ln`'s code, before trailing blanks and a comment."
  [t ln]
  (let [ls (sx/line-start t ln) txt (sx/line-text t ln)
        code (str/replace txt #"\s*(;.*)?$" "")]
    (+ ls (count code))))

(defn- indent-close
  "Where a collection opened at `s` should close, by indentation: the end of
   the last code line before the next line that starts at its column or
   further left."
  [t s]
  (let [col (sx/col-of t s) ln0 (sx/line-of t s) last-ln (dec (sx/line-count t))]
    (loop [ln (inc ln0) last-code ln0]
      (if (> ln last-ln)
        (line-end-trimmed t last-code)
        (let [txt (sx/line-text t ln) ws (count (or (re-find #"^[ \t]*" txt) ""))]
          (cond
            (or (= ws (count txt)) (str/starts-with? (subs txt ws) ";")) (recur (inc ln) last-code)
            (<= ws col) (line-end-trimmed t last-code)
            :else (recur (inc ln) ln)))))))

(defn problems
  "The unpaired delimiters of `src`: [{:id :kind :at :text :line :what}]."
  [src]
  (let [t (sx/read-tree src)]
    (vec (for [e (sx/errors t)
               :let [n (sx/node t (:id e))
                     open (when (sx/coll-node? n) (subs src (:start n) (:open-end n)))]]
           {:id (:id e) :kind (:kind n) :error (:error n) :at (:start n)
            :line (inc (sx/line-of t (:start n)))
            :text (cond open open (= :error (:kind n)) (subs src (:start n) (:end n))
                        (contains? #{:string :regex} (:kind n)) "\"" :else (subs src (:start n) (min (:end n) (inc (:start n)))))
            :what (cond
                    (= :error (:kind n)) (str "A `" (subs src (:start n) (:end n)) "` on line " (inc (sx/line-of t (:start n))) " closes nothing.")
                    open (str "The `" open "` on line " (inc (sx/line-of t (:start n))) " is never closed.")
                    (contains? #{:string :regex} (:kind n)) (str "The string on line " (inc (sx/line-of t (:start n))) " is never closed.")
                    :else (str "The `" (subs src (:start n) (min (:end n) (:open-end n))) "` on line " (inc (sx/line-of t (:start n))) " has no form after it."))}))))

(defn- options-for
  "Ways to pair one problem `p` of tree `t`: [{:label :change :kind}]."
  [t src p caret]
  (let [n (sx/node t (:id p))]
    (cond
      ;; a closer that closes nothing where it stands
      (= :error (:kind n))
      (let [q (:start n) c (:text p)
            par (sx/node t (:parent n))
            open (when (and par (sx/coll-node? par)) (subs src (:start par) (:open-end par)))
            want (when open (get closers open))]
        (concat
          (when (and want (not= want c))
            [{:label (str "Make it `" want "`, closing the `" open "` on line " (inc (sx/line-of t (:start par))))
              :change [[q (:end n) want]] :kind :make}
             {:label (str "Close the `" open "` first: `" want c "`") :change [[q q want]] :kind :close}])
          [{:label (str "Remove the stray `" c "`") :change [[q (:end n) ""]] :kind :remove}]))

      ;; an opener never closed
      (sx/coll-node? n)
      (let [s (:start n) open (subs src s (:open-end n)) cl (get closers open ")")
            by-indent (indent-close t s)
            at-caret (when (and caret (> caret (:open-end n)) (<= caret (count src))) caret)]
        (concat
          [{:label (str "Close it with `" cl "` at the end of line " (inc (sx/line-of t (max s (dec by-indent)))))
            :change [[by-indent by-indent cl]] :kind :close}]
          (when (and at-caret (not= at-caret by-indent))
            [{:label (str "Close it with `" cl "` where you stopped typing") :change [[at-caret at-caret cl]] :kind :close}])
          (when (empty? (sx/forms t (:id n)))
            [{:label (str "Close it right away: `" open cl "`") :change [[(:open-end n) (:open-end n) cl]] :kind :close}])
          [{:label (str "Remove the `" open "`") :change [[s (:open-end n) ""]] :kind :remove}]))

      ;; a string never closed
      (contains? #{:string :regex} (:kind n))
      (let [e0 (line-end-trimmed t (sx/line-of t (:start n)))
            tail (count (or (re-find #"[\)\]\}]*$" (subs src (:start n) e0)) ""))
            e (- e0 tail)]
        [{:label "Close the string at the end of its line" :change [[e e "\""]] :kind :close}
         {:label "Remove the opening `\"`" :change [[(:start n) (inc (:start n)) ""]] :kind :remove}])

      :else
      [{:label (str "Remove the `" (:text p) "`") :change [[(:start n) (:open-end n) ""]] :kind :remove}])))

(defn fixes
  "Ways to pair the unpaired delimiters in `src`, best first:
   [{:label :change :left :sure?}]. Each option is tried: the ones that
   leave fewer problems come first, and an option that leaves none and keeps
   every form (it adds or changes a delimiter, removes nothing) is `:sure?`.
   `caret` is where typing stopped (or nil)."
  [src caret]
  (let [t (sx/read-tree src) ps (problems src)]
    (when (seq ps)
      (let [opts (for [[i p] (map-indexed vector ps)
                       [j o] (map-indexed vector (options-for t src p caret))
                       :let [ch (ops/normalize (:change o))
                             left (count (problems (ops/apply-change src ch)))]
                       :when (< left (count ps))]
                   (assoc o :change ch :left left :rank [left (if (= :remove (:kind o)) 1 0) i j]))
            ranked (sort-by :rank (vals (into {} (map (fn [o] [(:change o) o]) opts))))
            best (first ranked)]
        (vec (map-indexed (fn [k o] (-> o (dissoc :rank)
                                         (assoc :sure? (and (zero? k) (zero? (:left o)) (not= :remove (:kind o))
                                                            (not (and (second ranked) (zero? (:left (second ranked)))
                                                                      (not= :remove (:kind (second ranked)))))))))
                          (take 4 ranked)))))))

(defn auto-balance
  "Pair every delimiter in `src` by taking the best fix, repeatedly:
   {:src :changes [change …] :labels […]}."
  [src caret]
  (loop [src src steps [] labels [] k 0]
    (let [f (first (fixes src caret))]
      (if (or (nil? f) (> k 40))
        {:src src :changes steps :labels labels}
        (let [ch (ops/normalize (:change f)) src2 (ops/apply-change src ch)]
          (if (>= (count (problems src2)) (count (problems src)))
            {:src src :changes steps :labels labels}
            (recur src2 (conj steps ch) (conj labels (:label f)) (inc k))))))))
