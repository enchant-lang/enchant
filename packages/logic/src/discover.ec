(ns logic.discover
  "Pure-Enchant symbolic discovery, signature quotients, active questioning,
   and witness-checked sublimation with automatic counterexample retraction.

   Unifies five recurring mechanisms into one composable vocabulary:
   1. Signature quotients (`signature`, `quotient-groups`, `quotient-size`)
   2. Conflict witnesses (`conflicts`, `exact?`)
   3. Failure-driven feature refinement (`refine-vocabulary`, `separating-conjunction`)
   4. Optimal information gathering (`min-clues`, `minimax-question`, `narrow`)
   5. Witness-checked sublimation and retraction (`compile-router`, `decide`, `observe-and-update`)")

;; ── 1. Signature quotients & conflict witnesses ──────────────────────

(defn signature
  "Evaluate an ordered vocabulary of `[name pred-fn]` pairs on `x`."
  [vocab x]
  (mapv (fn [[_ pred]] (pred x)) vocab))

(defn quotient-groups
  "Partition `[input answer]` observations by their signature under `vocab`."
  [vocab observations]
  (reduce (fn [groups [x y]]
            (let [sig (signature vocab x)]
              (update groups sig (fn [rows] (conj (or rows []) [x y])))))
          {}
          observations))

(defn quotient-size
  "Return the number of distinct signature classes induced by `vocab` on `observations`."
  [vocab observations]
  (count (quotient-groups vocab observations)))

(defn conflicts
  "Return a vector of conflict witnesses `{:sig :answers :rows}` for every
   signature class containing more than one distinct observed answer."
  [vocab observations]
  (->> (quotient-groups vocab observations)
       (keep (fn [[sig rows]]
               (let [answers (set (map second rows))]
                 (when (> (count answers) 1)
                   {:sig sig :answers answers :rows rows}))))
       vec))

(defn exact?
  "Return true iff `vocab` separates every conflicting label in `observations`."
  [vocab observations]
  (empty? (conflicts vocab observations)))

;; ── 2. Failure-driven vocabulary refinement & conjunction synthesis ──

(defn- refinement-rank
  "Lower tuple is better:
   1. fewest remaining conflicting observations,
   2. fewest remaining conflict classes,
   3. smallest total quotient cardinality (favors compressing abstractions)."
  [vocab observations]
  (let [cs (conflicts vocab observations)
        conflict-rows (reduce + 0 (map (fn [c] (count (:rows c))) cs))]
    [conflict-rows (count cs) (quotient-size vocab observations)]))

(defn- better-rank? [a b]
  (cond
    (nil? b) true
    (< (nth a 0) (nth b 0)) true
    (> (nth a 0) (nth b 0)) false
    (< (nth a 1) (nth b 1)) true
    (> (nth a 1) (nth b 1)) false
    :else (< (nth a 2) (nth b 2))))

(defn refine-vocabulary
  "Given a conflicting `vocab` and `candidates` (`[[name pred-fn] ...]`), select
   the best refinement resolving conflicts while minimizing quotient cardinality.
   Checks both extending `vocab` with a candidate and replacing `vocab` with a
   single candidate when a cleaner abstraction suffices.
   Returns `{:vocab ... :added name :replaced? bool :rank [...]}` or nil."
  [vocab candidates observations]
  (when (seq (conflicts vocab observations))
    (let [used (set (map first vocab))
          avail (remove (fn [[k _]] (contains? used k)) candidates)
          base-rank (refinement-rank vocab observations)]
      (reduce (fn [best cand]
                (let [[k _pred] cand
                      extended (conj (vec vocab) cand)
                      ext-rank (refinement-rank extended observations)
                      solo [cand]
                      solo-rank (refinement-rank solo observations)
                      pick (if (better-rank? solo-rank ext-rank)
                             {:vocab solo :added k :replaced? true :rank solo-rank}
                             {:vocab extended :added k :replaced? false :rank ext-rank})]
                  (if (and (better-rank? (:rank pick) base-rank)
                           (or (nil? best) (better-rank? (:rank pick) (:rank best))))
                    pick
                    best)))
              nil
              avail))))

(defn separating-conjunction
  "Constructively build a conjunction of `[atom-name expected-val]` literals
   separating `target` from every item in `conflict-xs` using `atoms` (`[[name fn] ...]`).
   Greedy halving yields at most O(log k) literals when balanced discriminators exist."
  [target conflict-xs atoms]
  (loop [remaining (vec conflict-xs)
         literals []]
    (if (empty? remaining)
      {:status :separated :literals literals :remaining []}
      (let [best (reduce (fn [acc [k f]]
                           (let [tv (f target)
                                 kept (filterv (fn [x] (= (f x) tv)) remaining)
                                 elim (- (count remaining) (count kept))]
                             (if (and (pos? elim)
                                      (or (nil? acc) (> elim (:elim acc))))
                               {:lit [k tv] :elim elim :kept kept}
                               acc)))
                         nil
                         atoms)]
        (if (nil? best)
          {:status :inseparable :literals literals :remaining remaining}
          (recur (:kept best) (conj literals (:lit best))))))))

(defn matches-conjunction?
  "Return true iff `x` satisfies every `[atom-name expected-val]` literal using `atoms-map`."
  [literals atoms-map x]
  (every? (fn [[k expected]]
            (let [f (get atoms-map k)]
              (and (some? f) (= (f x) expected))))
          literals))

;; ── 3. Optimal information gathering (minimum clues & minimax query) ─

(defn min-clues
  "Find an exact minimum set of probes from `probes` (`[[name fn] ...]`) that
   pairwise distinguishes every hypothesis in `hypotheses`.
   Optional `opts`: `{:max-clues n}` bounds subset search depth."
  ([hypotheses probes] (min-clues hypotheses probes {}))
  ([hypotheses probes opts]
   (let [n (count hypotheses)
         max-clues (get opts :max-clues (count probes))
         pairs (vec (for [i (range n)
                          j (range (inc i) n)]
                      [(nth hypotheses i) (nth hypotheses j)]))
         total-pairs (count pairs)
         all-pairs (set (range total-pairs))]
     (if (zero? total-pairs)
       {:clues [] :count 0 :pairs-separated 0 :total-pairs 0 :complete? true}
       (let [probe-kills (mapv (fn [[k f]]
                                 [k (set (keep-indexed
                                           (fn [idx [a b]]
                                             (when (not= (f a) (f b)) idx))
                                           pairs))])
                               probes)]
         (loop [queue [[[] #{} 0]]
                best {:clues [] :count 0 :pairs-separated 0 :total-pairs total-pairs :complete? false}]
           (if (empty? queue)
             best
             (let [[chosen covered start-i] (first queue)
                   rest-q (subvec queue 1)
                   cur-best (if (> (count covered) (:pairs-separated best))
                              {:clues chosen
                               :count (count chosen)
                               :pairs-separated (count covered)
                               :total-pairs total-pairs
                               :complete? (= covered all-pairs)}
                              best)]
               (if (= covered all-pairs)
                 cur-best
                 (if (>= (count chosen) max-clues)
                   (recur rest-q cur-best)
                   (let [children
                         (for [idx (range start-i (count probe-kills))
                               :let [[k kills] (nth probe-kills idx)
                                     next-cov (into covered kills)]
                               :when (> (count next-cov) (count covered))]
                           [(conj chosen k) next-cov (inc idx)])]
                     (recur (into rest-q children) cur-best))))))))))))

(defn minimax-question
  "Pick the probe in `probes` (`[[name fn] ...]`) that minimizes the worst-case
   surviving hypothesis bucket size. Returns `{:question :worst :buckets}` or nil."
  [hypotheses probes]
  (when (and (seq hypotheses) (seq probes))
    (reduce (fn [best [qname qfn]]
              (let [grouped (group-by (fn [h] (qfn h)) hypotheses)
                    buckets (into {} (map (fn [[k bs]] [k (count bs)]) grouped))
                    worst (apply max (vals buckets))]
                (if (or (nil? best)
                        (< worst (:worst best))
                        (and (= worst (:worst best))
                             (> (count buckets) (count (:buckets best)))))
                  {:question qname :worst worst :buckets buckets}
                  best)))
            nil
            probes)))

(defn narrow
  "Retain only hypotheses in `hypotheses` whose value under `probe-fn` equals `answer`."
  [hypotheses probe-fn answer]
  (filterv (fn [h] (= (probe-fn h) answer)) hypotheses))

;; ── 4. Witness-checked sublimation, routing, and retraction ──────────

(defn compile-router
  "Compile `observations` under `vocab` into a signature router.
   Pure classes become `:exact` O(1) lookups; conflicting classes become `:fallback`."
  [vocab observations]
  (reduce (fn [router [sig rows]]
            (let [answers (set (map second rows))]
              (assoc router sig
                     (if (= 1 (count answers))
                       {:mode :exact :answer (first answers) :support (count rows)}
                       {:mode :fallback :answers answers :support (count rows)}))))
          {}
          (quotient-groups vocab observations)))

(defn decide
  "Answer `x` via compiled exact lookup when `router` holds an `:exact` entry
   for `(signature vocab x)`; otherwise escalate to `fallback-fn`."
  [router vocab fallback-fn x]
  (let [sig (signature vocab x)
        entry (get router sig)]
    (if (and entry (= :exact (:mode entry)))
      {:source :compiled :answer (:answer entry) :sig sig :support (:support entry)}
      {:source :fallback :answer (fallback-fn x) :sig sig})))

(defn observe-and-update
  "Incorporate a new `[x y]` observation into a discovery state
   `{:vocab :observations :candidates :router :auto-refine?}`.
   Automatically retracts any previously `:exact` signature contradicted by `y`
   back to `:fallback`, and optionally refines `:vocab` to re-sublimate."
  [state [x y]]
  (let [vocab (:vocab state)
        prev-router (or (:router state) (compile-router vocab (:observations state)))
        prev-sig (signature vocab x)
        prev-entry (get prev-router prev-sig)
        retracted? (boolean (and prev-entry
                                 (= :exact (:mode prev-entry))
                                 (not= (:answer prev-entry) y)))
        obs2 (conj (vec (:observations state)) [x y])
        refined (when (and (:auto-refine? state)
                           (seq (:candidates state))
                           (not (exact? vocab obs2)))
                  (refine-vocabulary vocab (:candidates state) obs2))
        vocab2 (if refined (:vocab refined) vocab)
        router2 (compile-router vocab2 obs2)]
    (assoc state
           :vocab vocab2
           :observations obs2
           :router router2
           :retracted? retracted?
           :refined refined)))
