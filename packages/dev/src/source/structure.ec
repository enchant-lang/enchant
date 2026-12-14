(ns dev.source.structure
  "Structural editing shared by notebook replay and the interactive editor."
  (:require [clojure.string :as str]
            [dev.source.syntax :as sx]
            [dev.source.ops :as ops]
            [dev.source.history :as hist]
            [dev.source.analysis :as views]
            [dev.source.explain :as lessons]
            [dev.source.org :as org]))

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

(defn first-form-span [t]
  (if-let [f (first (sx/forms t 0))]
    (let [n (sx/node t f)] [(:start n) (:end n)])
    [0 0]))

(defn say [st text & [tone]] (assoc st :msg {:text text :tone (or tone :info)}))
(defn warn [st text] (say st text :warn))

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

(defn touched-spans [ch]
  (mapv (fn [[f t x]] (let [nf (ops/map-pos ch f :left)] [nf (+ nf (count x))])) ch))

(defn names-touched [t spans]
  (distinct (keep (fn [[a b]] (let [id (sx/deepest t (min a (max 0 (dec (:len t)))) (min (:len t) (max (inc a) b)))]
                                (when (pos? id) (sx/def-name t (sx/top-level t id)))))
                  spans)))

(defn advance-views [st]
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

(defn select-id [st id]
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

(defn op! [st f label op]
  (commit st (f (tree st) (:sel st)) {:op op :label label}))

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

(defn initial [src path opts]
  (let [lang (or (:lang opts) (if (org/org-path? path) :org :enchant))
        t (tree-of src lang)]
    {:src src :path path :lang lang :folds #{} :extra [] :sel (first-form-span t)
     :hist (hist/open (when-not (false? (:history? opts)) path) src)
     :views (views/mark-saved (views/step (views/empty-views) t))}))

;; The closed command set for replay cannot run code, save files or send input.
(def by-id
  {:nav/next {:label "Next form" :run (fn [st] (nav-sibling st 1))}
   :nav/prev {:label "Previous form" :run (fn [st] (nav-sibling st -1))}
   :nav/out {:label "Out to the enclosing form" :run nav-out}
   :nav/in {:label "Into its first item" :run nav-in}
   :struct/raise {:label "Replace parent with this" :run (fn [st] (op! st ops/raise "Replace parent with this form" :raise))}
   :struct/discard {:label "Turn off / on (#_)" :run (fn [st] (op! st ops/toggle-discard "Turn off / on (#_)" :discard))}
   :struct/thread {:label "Pipeline ⇄ nested calls" :run (fn [st] (let [t (tree st) id (sel-node st)]
                    (if (contains? #{"->" "->>"} (sx/head-text t id))
                      (op! st ops/unthread "Rewrite as nested calls" :unthread)
                      (let [a (ops/thread t (:sel st) "->") b (ops/thread t (:sel st) "->>")
                            ;; the arrow whose chain reads further wins
                            depth (fn [r] (if (:error r) 0 (count (re-seq #"\n|\) \(| [a-z]" (str (get-in r [:change 0 2]))))))
                            pick (cond (:error a) [b "Rewrite as a pipeline (->>)"] (:error b) [a "Rewrite as a pipeline (->)"]
                                       (> (depth b) (depth a)) [b "Rewrite as a pipeline (->>)"] :else [a "Rewrite as a pipeline (->)"])]
                        (commit st (first pick) {:op :thread :label (second pick)})))))}
   :hist/undo {:label "Undo" :run do-undo}
   :hist/redo {:label "Redo" :run do-redo}})

(defn apply-command [state command]
  (if-let [run (get-in by-id [command :run])]
    (run state)
    state))
