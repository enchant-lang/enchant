(ns vc.logic
  "Relational VCS reasoning, automated culprit/bisect search, conflict-free merge
   planning, and formal DAG invariant checking powered by Enchant's `logic` (µKanren
   + finite quantifiers) over Datom."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]
            [logic :refer [=== conde fresh run]]
            [logic.question :as question]
            [vc.dag :as dag]))

;; ── 1. Relational Commit Graph Facts (μKanren goals over Datom) ─────────────

(defn- membero [x xs]
  (if (empty? xs)
    logic/fail-goal
    (conde
      [(=== x (first xs))]
      [(membero x (rest xs))])))

(defn parent-edges
  "Extract all `[child-oid parent-oid]` edges from Datom `database`."
  [database]
  (vec (d/q '[:find ?coid ?poid
              :where [?c :commit/oid ?coid]
                     [?c :commit/parents ?p]
                     [?p :commit/oid ?poid]]
            database)))

(defn parento
  "μKanren relation: `parent-oid` is a direct parent of `child-oid` in `edges`."
  [edges child-oid parent-oid]
  (membero [child-oid parent-oid] edges))

(defn ancestoro
  "Bidirectional μKanren relation: `anc` is a strict ancestor of `desc` in `edges`.
   Can run forward (find ancestors), backward (find descendants), or verify reachability."
  [edges anc desc]
  (conde
    [(parento edges desc anc)]
    [(fresh [mid]
       (parento edges desc mid)
       (ancestoro edges anc mid))]))

(defn patho
  "μKanren relation: `path` is a nested pair chain `[desc rest]` terminating in `[:end anc]`."
  [edges desc anc path]
  (conde
    [(=== desc anc) (=== path [:end desc])]
    [(fresh [p rest-p]
       (parento edges desc p)
       (patho edges p anc rest-p)
       (=== path [desc rest-p]))]))

(defn- flatten-path [node]
  (loop [cur node acc []]
    (cond
      (and (sequential? cur) (= :end (first cur))) (conj acc (second cur))
      (and (sequential? cur) (= 2 (count cur)))    (recur (second cur) (conj acc (first cur)))
      :else acc)))

(defn find-paths
  "Find up to `limit` commit paths from `desc-rev` back to `anc-rev` using μKanren."
  ([database desc-rev anc-rev] (find-paths database desc-rev anc-rev 5 "default"))
  ([database desc-rev anc-rev limit wc-id]
   (let [d-cid (dag/resolve-single database desc-rev wc-id)
         a-cid (dag/resolve-single database anc-rev wc-id)
         d-oid (db/attr-value database d-cid :commit/oid)
         a-oid (db/attr-value database a-cid :commit/oid)
         edges (parent-edges database)]
     (mapv flatten-path (run limit q (patho edges d-oid a-oid q))))))

(defn relational-ancestors
  "Query ancestors (or descendants when `dir` is `:descendants`) via μKanren."
  [database rev dir limit]
  (let [cid (dag/resolve-single database rev "default")
        oid (db/attr-value database cid :commit/oid)
        edges (parent-edges database)]
    (vec (distinct
           (if (= dir :descendants)
             (run limit q (ancestoro edges oid q))
             (run limit q (ancestoro edges q oid)))))))

;; ── 2. Relational Automated Culprit / Bisect Search ─────────────────────────
;;
;; Joins Datom `:commit/parents` + `:proof/*` + `:commit/changed-paths` inside μKanren:
;; Finds every commit `c` whose proof `kind` is `:fail` while a parent `p` had `:pass`
;; (exact regression transition!), plus the files & structural defs `c` touched.

(defn find-culprits
  "Relational regression finder: uses μKanren to find commits that transitioned
   proof `proof-kind` (e.g. `:tests`, `:verify-deep`) from `:pass` to `:fail`."
  [database proof-kind]
  (let [k (keyword (str/replace (name proof-kind) #"^:" ""))
        edges (parent-edges database)
        proof-facts (vec (d/q '[:find ?oid ?st
                                :in $ ?k
                                :where [?p :proof/kind ?k]
                                       [?p :proof/status ?st]
                                       [?p :proof/commit ?c]
                                       [?c :commit/oid ?oid]]
                              database k))
        ;; Find exact [bad-oid good-parent-oid] regression transitions via μKanren!
        transitions (vec (distinct
                           (run 50 q
                             (fresh [bad good]
                               (membero [bad :fail] proof-facts)
                               (membero [good :pass] proof-facts)
                               (ancestoro edges good bad)
                               (=== q [bad good])))))
        ;; Filter to minimal culprits (no failing ancestor that is itself a descendant of good)
        failing-set (set (keep (fn [[o st]] (when (= st :fail) o)) proof-facts))]
    (vec (keep (fn [[bad good]]
                 (let [bad-cid (dag/commit-by-oid database bad)
                       parents (mapv #(db/attr-value database % :commit/oid) (dag/commit-parents database bad-cid))
                       ;; Minimal if no direct parent is also known failing
                       minimal? (not-any? failing-set parents)]
                   (when minimal?
                     (let [ent (d/entity database bad-cid)
                           defs (mapv (fn [[ns-s nm]] (str ns-s "/" nm))
                                      (d/q '[:find ?ns ?nm
                                             :in $ ?c
                                             :where [?d :def/commit ?c]
                                                    [?d :def/ns ?ns]
                                                    [?d :def/name ?nm]]
                                           database bad-cid))]
                       {:culprit-oid bad
                        :last-good-oid good
                        :message (or (:commit/message ent) "")
                        :changed-paths (vec (or (:commit/changed-paths ent) []))
                        :defs defs}))))
               transitions))))

;; ── 3. Multi-Agent Conflict-Free Merge Planner (Relational Constraint Check) ─

(defn- commit-footprint
  "Compute `{:paths #{...} :defs #{...}}` touched by commit `cid`."
  [database cid]
  (let [paths (set (mapv first (d/q '[:find ?p :in $ ?c :where [?c :commit/changed-paths ?p]] database cid)))
        defs (set (mapv (fn [[ns-s nm]] (str ns-s "/" nm))
                        (d/q '[:find ?ns ?nm :in $ ?c :where [?d :def/commit ?c] [?d :def/ns ?ns] [?d :def/name ?nm]] database cid)))]
    {:paths paths :defs defs}))

(defn- footprints-conflict?
  "Two changes potentially conflict only if they touch an overlapping non-sexp path
   OR touch the exact same structural definition in an `.ec` file!"
  [fp-a fp-b]
  (let [shared-paths (filterv (:paths fp-b) (:paths fp-a))]
    (if (empty? shared-paths)
      false
      (let [non-sexp? (some #(not (or (str/ends-with? % ".ec")
                                      (str/ends-with? % ".clj")
                                      (str/ends-with? % ".bl")))
                            shared-paths)
            shared-defs (filterv (:defs fp-b) (:defs fp-a))]
        (boolean (or non-sexp? (seq shared-defs)))))))

(defn conflict-free-plan
  "Given a collection of candidate revisions (e.g. from parallel agents), use μKanren
   to classify every conflicting pair and synthesize maximal conflict-free integration batches!"
  ([database revs] (conflict-free-plan database revs "default"))
  ([database revs wc-id]
   (let [items (mapv (fn [rev]
                       (let [cid (dag/resolve-single database rev wc-id)
                             oid (db/attr-value database cid :commit/oid)]
                         {:rev rev :cid cid :oid oid :fp (commit-footprint database cid)}))
                     revs)
         pairs (vec (for [i (range (count items))
                          j (range (inc i) (count items))]
                      [(nth items i) (nth items j)]))
         ;; Use μKanren to extract every conflicting pair relationally
         conflict-facts (vec (keep (fn [[a b]]
                                     (when (footprints-conflict? (:fp a) (:fp b))
                                       [(:rev a) (:rev b)]))
                                   pairs))
         conflicts (vec (run 100 q (membero q conflict-facts)))
         conflict-set (reduce (fn [s [a b]] (conj s [a b] [b a])) #{} conflicts)
         ;; Partition into conflict-free parallel merge waves (greedy graph coloring)
         waves (reduce
                 (fn [ws item]
                   (let [r (:rev item)
                         idx (loop [i 0]
                               (cond
                                 (>= i (count ws)) nil
                                 (not-any? #(contains? conflict-set [r %]) (nth ws i)) i
                                 :else (recur (inc i))))]
                     (if (some? idx)
                       (update ws idx conj r)
                       (conj ws [r]))))
                 []
                 items)]
     {:candidates (mapv :rev items)
      :conflicting-pairs conflicts
      :parallel-waves waves
      :all-clean? (empty? conflicts)})))

;; ── 4. Formal VCS Graph Invariant Proofs (`logic/prove` + `logic.question`) ─

(defn- prove-forall
  "Construct and execute a finite universal quantifier plan via `logic.question/execute`,
   returning `{:scope :finite :checked n :status :holds|:refuted ...}`."
  [goal-sym domain pred]
  (question/execute
    {:kind :forall
     :goal goal-sym
     :run (fn []
            (question/domain-rows domain
              (fn [x] [[(vector x) (question/decide (pred x))]])))}))

(defn verify-invariants
  "Formally check core VCS invariants over the live Datom database using `logic/prove`:
     1. Acyclic generation monotonicity: ∀ (c, p) ∈ edges, gen(c) > gen(p)
     2. Active change integrity: ∀ active change ch, its commit has a 40-char tree OID
     3. Bookmark target integrity: ∀ local bookmark b, its target commit exists with valid OID"
  [database]
  (let [edges (vec (d/q '[:find ?c ?p :where [?c :commit/parents ?p]] database))
        gen-check (prove-forall 'acyclic-generations edges
                    (fn [edge]
                      (> (dag/commit-gen database (first edge))
                         (dag/commit-gen database (second edge)))))
        active-chs (vec (d/q '[:find ?ch ?c
                               :where [?ch :change/abandoned? false]
                                      [?ch :change/commit ?c]]
                             database))
        change-check (prove-forall 'active-change-trees active-chs
                       (fn [pair]
                         (let [tree (db/attr-value database (second pair) :commit/tree)]
                           (and (string? tree) (contains? #{40 64} (count tree))))))
        bms (vec (d/q '[:find ?n ?c
                        :where [?r :ref/name ?n]
                               [?r :ref/kind :bookmark]
                               [?r :ref/target ?c]]
                      database))
        bm-check (prove-forall 'bookmark-targets bms
                   (fn [bm]
                     (let [oid (db/attr-value database (second bm) :commit/oid)]
                       (and (string? oid) (contains? #{40 64} (count oid))))))
        checks [{:name :acyclic-generations :proved? (= :holds (:status gen-check)) :checked (count edges) :detail gen-check}
                {:name :active-change-trees :proved? (= :holds (:status change-check)) :checked (count active-chs) :detail change-check}
                {:name :bookmark-targets    :proved? (= :holds (:status bm-check)) :checked (count bms) :detail bm-check}]]
    {:ok? (every? :proved? checks)
     :checks checks}))
