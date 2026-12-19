(ns vc.dag
  "Generation-numbered Commit DAG algorithms, LCA (merge-base), topological ordering,
   JJ-style revset evaluator, and direct Datom Datalog query engine."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as db]))

;; ── Fast Entity Lookups ─────────────────────────────────────────────────────

(defn commit-by-oid [database oid]
  (ffirst (d/q '[:find ?c :in $ ?oid :where [?c :commit/oid ?oid]] database oid)))

(defn commit-entity [database eid]
  (when eid (d/entity database eid)))

(defn commit-parents
  "Return ordered vector of parent commit EIDs for commit `cid`."
  [database cid]
  (let [ent (d/entity database cid)
        poids (:commit/parent-oids ent)]
    (if (seq poids)
      (vec (keep #(commit-by-oid database %) poids))
      (vec (mapv first (d/q '[:find ?p :in $ ?c :where [?c :commit/parents ?p]] database cid))))))

(defn commit-children
  "Return vector of child commit EIDs pointing to commit `cid`."
  [database cid]
  (mapv first (d/q '[:find ?child :in $ ?p :where [?child :commit/parents ?p]] database cid)))

(defn commit-gen [database cid]
  (or (db/attr-value database cid :commit/gen) 1))

(defn active-change-for-commit
  "Return non-abandoned change EID pointing to commit `cid`, or nil."
  [database cid]
  (ffirst (d/q '[:find ?ch
                 :in $ ?c
                 :where [?ch :change/commit ?c]
                        [?ch :change/abandoned? false]]
               database cid)))

(defn active-commits
  "Set of all commit EIDs currently referenced by non-abandoned changes."
  [database]
  (set (mapv first (d/q '[:find ?c
                          :where [?ch :change/commit ?c]
                                 [?ch :change/abandoned? false]]
                        database))))

;; ── Generation-Numbered DAG Operations ──────────────────────────────────────

(defn ancestors
  "Set of all ancestor commit EIDs of `start-cids` (inclusive)."
  [database start-cids]
  (let [starts (if (coll? start-cids) start-cids [start-cids])]
    (loop [queue (vec (remove nil? starts)) seen #{}]
      (if (empty? queue)
        seen
        (let [cur (peek queue)
              rest-q (pop queue)]
          (if (contains? seen cur)
            (recur rest-q seen)
            (let [ps (commit-parents database cur)]
              (recur (into rest-q (remove seen ps)) (conj seen cur)))))))))

(defn ancestor?
  "True if `anc-cid` is an ancestor of (or equal to) `desc-cid`.
   Uses commit generation numbers to prune unreachable branches early."
  [database anc-cid desc-cid]
  (cond
    (or (nil? anc-cid) (nil? desc-cid)) false
    (= anc-cid desc-cid) true
    :else
    (let [target-gen (commit-gen database anc-cid)]
      (if (< (commit-gen database desc-cid) target-gen)
        false
        (loop [queue [desc-cid] seen #{}]
          (if (empty? queue)
            false
            (let [cur (peek queue)
                  rest-q (pop queue)]
              (cond
                (= cur anc-cid) true
                (contains? seen cur) (recur rest-q seen)
                (< (commit-gen database cur) target-gen) (recur rest-q (conj seen cur))
                :else (recur (into rest-q (remove seen (commit-parents database cur)))
                             (conj seen cur))))))))))

(defn descendants
  "Set of all active descendant commit EIDs of `start-cids` (inclusive)."
  [database start-cids]
  (let [active (active-commits database)
        starts (if (coll? start-cids) start-cids [start-cids])]
    (loop [queue (vec (remove nil? starts)) seen #{}]
      (if (empty? queue)
        seen
        (let [cur (peek queue)
              rest-q (pop queue)]
          (if (contains? seen cur)
            (recur rest-q seen)
            (let [kids (filterv active (commit-children database cur))]
              (recur (into rest-q (remove seen kids)) (conj seen cur)))))))))

(defn lca
  "Compute Lowest Common Ancestor (merge-base) commit EID of `cid-a` and `cid-b`, or nil.
   Ranks common ancestors by highest generation number (Sapling/Git commit-graph strategy)."
  [database cid-a cid-b]
  (cond
    (or (nil? cid-a) (nil? cid-b)) nil
    (= cid-a cid-b) cid-a
    :else
    (let [anc-a (ancestors database [cid-a])
          anc-b (ancestors database [cid-b])
          common (filterv anc-a anc-b)]
      (when (seq common)
        (let [by-gen (sort-by #(- (commit-gen database %)) common)]
          ;; Filter out any common ancestor that is itself an ancestor of another common ancestor
          (first by-gen))))))

(defn range-commits
  "Commits reachable from `to-cid` excluding ancestors of `from-cid` (`from..to`)."
  [database from-cid to-cid]
  (let [excl (if from-cid (ancestors database [from-cid]) #{})
        incl (ancestors database [to-cid])]
    (set (remove excl incl))))

(defn ahead-behind
  "Return `{:ahead n :behind m}` comparing `local-cid` against `other-cid`."
  [database local-cid other-cid]
  (let [anc-l (if local-cid (ancestors database [local-cid]) #{})
        anc-o (if other-cid (ancestors database [other-cid]) #{})]
    {:ahead (count (remove anc-o anc-l))
     :behind (count (remove anc-l anc-o))}))

(defn heads
  "Active commit EIDs that have no active child commits."
  [database]
  (let [active (active-commits database)]
    (set (filterv (fn [c] (empty? (filterv active (commit-children database c)))) active))))

(defn roots
  "Commit EIDs in `cids` that have no parent within `cids`."
  [database cids]
  (let [s (set cids)]
    (set (filterv (fn [c] (not-any? s (commit-parents database c))) s))))

(defn topo-sort
  "Order `cids` newest-first (children before parents), breaking ties by generation & timestamp."
  [database cids]
  (let [s (set cids)
        ;; Sort by descending generation then descending commit time (guarantees children before parents!)
        key-fn (fn [c]
                 [(- (commit-gen database c))
                  (- (or (db/attr-value database c :commit/time) 0))
                  c])]
    (vec (sort-by key-fn s))))

(defn topo-sort-oldest-first
  "Order `cids` oldest-first (parents before children) — ideal for rebasing."
  [database cids]
  (vec (reverse (topo-sort database cids))))

;; ── Identifier Resolution (@, bookmarks, change IDs, commit OID prefixes) ───

(defn resolve-single
  "Resolve a single revision token (`@`, `@-`, bookmark, remote ref, change ID prefix,
   or commit OID prefix) to a commit EID, or throw a clear ex-info."
  ([database tok] (resolve-single database tok "default"))
  ([database tok wc-id]
   (let [t (str/trim (str tok))]
     (cond
       ;; Trailing `-` suffix(es): parent traversal (`@-`, `main--`, etc.)
       (and (> (count t) 1) (str/ends-with? t "-"))
       (let [base (resolve-single database (subs t 0 (dec (count t))) wc-id)]
         (or (first (commit-parents database base))
             (throw (ex-info (str "Revision has no parent: " t) {:rev t}))))

       ;; Trailing `+` suffix: sole child traversal
       (and (> (count t) 1) (str/ends-with? t "+"))
       (let [base (resolve-single database (subs t 0 (dec (count t))) wc-id)
             active (active-commits database)
             kids (filterv active (commit-children database base))]
         (if (= 1 (count kids))
           (first kids)
           (throw (ex-info (str "Revision does not have a unique child: " t) {:rev t :children (count kids)}))))

       ;; Current workspace working-copy commit
       (= t "@")
       (or (ffirst (d/q '[:find ?c
                          :in $ ?wid
                          :where [?w :wc/id ?wid]
                                 [?w :wc/change ?ch]
                                 [?ch :change/commit ?c]]
                        database wc-id))
           (throw (ex-info (str "No working-copy change found for workspace: " wc-id) {:wc wc-id})))

       :else
       (or
         ;; 1. Exact ref name (e.g. "main", "refs/heads/main", "origin/main")
         (ffirst (d/q '[:find ?c :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database t))
         (ffirst (d/q '[:find ?c :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database (str "refs/heads/" t)))
         (ffirst (d/q '[:find ?c :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database (str "refs/remotes/" t)))
         (ffirst (d/q '[:find ?c :in $ ?n :where [?r :ref/name ?n] [?r :ref/target ?c]] database (str "refs/tags/" t)))
         ;; 2. Exact or unique prefix match on active Change ID
         (let [matches (d/q '[:find ?cid ?c
                              :where [?ch :change/id ?cid]
                                     [?ch :change/commit ?c]
                                     [?ch :change/abandoned? false]]
                            database)
               hits (filterv #(str/starts-with? (first %) t) matches)]
           (cond
             (= 1 (count hits)) (second (first hits))
             (> (count hits) 1) (throw (ex-info (str "Ambiguous change ID prefix: " t) {:prefix t :matches (mapv first hits)}))
             :else nil))
         ;; 3. Exact or unique prefix match on native Commit OID (SHA-256) or Git Commit OID (SHA-1)
         (let [native-matches (d/q '[:find ?oid ?c :where [?c :commit/oid ?oid]] database)
               git-matches    (d/q '[:find ?oid ?c :where [?c :commit/git-oid ?oid]] database)
               hits (vec (distinct (mapv second
                                     (filter (fn [[oid _]] (str/starts-with? oid t))
                                             (concat native-matches git-matches)))))]
           (cond
             (= 1 (count hits)) (first hits)
             (> (count hits) 1) (throw (ex-info (str "Ambiguous commit OID prefix: " t) {:prefix t :matches hits}))
             :else nil))
         (throw (ex-info (str "Unknown revision: " t) {:rev t})))))))

;; ── JJ-Style Revset Language Powered by Datom Datalog ───────────────────────

(defn- split-top-level
  "Split `s` on operator `op` only when outside parentheses and quotes."
  [s op]
  (let [n (count s) opl (count op)]
    (loop [i 0 depth 0 in-q? false start 0 acc []]
      (cond
        (>= i n)
        (conj acc (str/trim (subs s start n)))

        (= (subs s i (inc i)) "\"")
        (recur (inc i) depth (not in-q?) start acc)

        in-q?
        (recur (inc i) depth in-q? start acc)

        (= (subs s i (inc i)) "(")
        (recur (inc i) (inc depth) false start acc)

        (= (subs s i (inc i)) ")")
        (recur (inc i) (max 0 (dec depth)) false start acc)

        (and (zero? depth) (<= (+ i opl) n) (= (subs s i (+ i opl)) op))
        (recur (+ i opl) 0 false (+ i opl) (conj acc (str/trim (subs s start i))))

        :else
        (recur (inc i) depth false start acc)))))

(defn- strip-quotes [s]
  (let [t (str/trim s)]
    (if (and (>= (count t) 2) (str/starts-with? t "\"") (str/ends-with? t "\""))
      (subs t 1 (dec (count t)))
      t)))

(defn eval-revset
  "Evaluate a JJ-style revset expression against Datom `database`, returning a set of commit EIDs.
   Supports: `@`, `@-`, bookmarks, change/commit prefixes, `a..b`, `a::b`, `|`, `&`, `~`,
   `ancestors(x)`, `descendants(x)`, `heads()`, `roots(x)`, `conflicts()`, `all()`,
   `author(\"...\")`, `file(\"...\")`, `def(\"...\")`, `proof(\"pass\")`."
  ([database expr] (eval-revset database expr "default"))
  ([database expr wc-id]
   (let [s (str/trim (str expr))]
     (cond
       (empty? s) #{}

       ;; Strip balanced outer parens
       (and (str/starts-with? s "(") (str/ends-with? s ")")
            (= 1 (count (split-top-level (subs s 1 (dec (count s))) "|"))))
       (let [inner (subs s 1 (dec (count s)))
             balanced? (loop [i 0 d 0]
                         (cond
                           (< d 0) false
                           (>= i (count inner)) (zero? d)
                           (= (subs inner i (inc i)) "(") (recur (inc i) (inc d))
                           (= (subs inner i (inc i)) ")") (recur (inc i) (dec d))
                           :else (recur (inc i) d)))]
         (if balanced?
           (eval-revset database inner wc-id)
           (throw (ex-info (str "Unbalanced parentheses in revset: " s) {:revset s}))))

       ;; Set union: A | B
       (> (count (split-top-level s "|")) 1)
       (reduce (fn [acc part] (into acc (eval-revset database part wc-id)))
               #{}
               (split-top-level s "|"))

       ;; Set difference: A ~ B
       (> (count (split-top-level s "~")) 1)
       (let [parts (split-top-level s "~")]
         (reduce (fn [acc part] (set (remove (eval-revset database part wc-id) acc)))
                 (eval-revset database (first parts) wc-id)
                 (rest parts)))

       ;; Set intersection: A & B
       (> (count (split-top-level s "&")) 1)
       (let [parts (split-top-level s "&")]
         (reduce (fn [acc part]
                   (let [rhs (eval-revset database part wc-id)]
                     (set (filterv rhs acc))))
                 (eval-revset database (first parts) wc-id)
                 (rest parts)))

       ;; DAG slice: A::B (descendants(A) & ancestors(B))
       (> (count (split-top-level s "::")) 1)
       (let [[lhs rhs] (split-top-level s "::")
             dset (if (empty? lhs) (active-commits database) (descendants database (eval-revset database lhs wc-id)))
             aset (if (empty? rhs) (active-commits database) (ancestors database (eval-revset database rhs wc-id)))]
         (set (filterv aset dset)))

       ;; Range: A..B (ancestors(B) ~ ancestors(A))
       (> (count (split-top-level s "..")) 1)
       (let [[lhs rhs] (split-top-level s "..")
             excl (if (empty? lhs) #{} (ancestors database (eval-revset database lhs wc-id)))
             incl (if (empty? rhs) (active-commits database) (ancestors database (eval-revset database rhs wc-id)))]
         (set (remove excl incl)))

       ;; Built-in revset functions
       (and (str/includes? s "(") (str/ends-with? s ")"))
       (let [lp (str/index-of s "(")
             fname (str/trim (subs s 0 lp))
             arg (str/trim (subs s (inc lp) (dec (count s))))]
         (case fname
           "all"         (active-commits database)
           "heads"       (if (empty? arg) (heads database)
                           (let [sub (eval-revset database arg wc-id)]
                             (set (filterv #(not-any? sub (commit-children database %)) sub))))
           "roots"       (roots database (eval-revset database arg wc-id))
           "ancestors"   (ancestors database (eval-revset database arg wc-id))
           "descendants" (descendants database (eval-revset database arg wc-id))
           "conflicts"   (set (mapv first (d/q '[:find ?c
                                                 :where [?ch :change/conflict? true]
                                                        [?ch :change/abandoned? false]
                                                        [?ch :change/commit ?c]]
                                               database)))
           "author"      (let [needle (str/lower-case (strip-quotes arg))
                               active (active-commits database)]
                           (set (keep (fn [[c a]]
                                        (when (and (contains? active c)
                                                   (str/includes? (str/lower-case a) needle)) c))
                                      (d/q '[:find ?c ?a :where [?c :commit/author ?a]] database))))
           "file"        (let [needle (strip-quotes arg)
                               active (active-commits database)]
                           (set (keep (fn [[c p]]
                                        (when (and (contains? active c)
                                                   (or (= p needle) (str/starts-with? p needle) (str/includes? p needle))) c))
                                      (d/q '[:find ?c ?p :where [?c :commit/changed-paths ?p]] database))))
           "def"         (let [needle (strip-quotes arg)
                               active (active-commits database)]
                           (set (keep (fn [[c ns-s nm]]
                                        (when (and (contains? active c)
                                                   (or (= nm needle) (= (str ns-s "/" nm) needle))) c))
                                      (d/q '[:find ?c ?ns ?nm
                                             :where [?d :def/commit ?c]
                                                    [?d :def/ns ?ns]
                                                    [?d :def/name ?nm]]
                                           database))))
           "proof"       (let [st (keyword (str/replace (strip-quotes arg) #"^:" ""))
                               active (active-commits database)]
                           (set (filterv active
                                  (mapv first (d/q '[:find ?c
                                                     :in $ ?st
                                                     :where [?p :proof/commit ?c]
                                                            [?p :proof/status ?st]]
                                                   database st)))))
           (throw (ex-info (str "Unknown revset function: " fname) {:fn fname :revset s}))))

       :else
       #{(resolve-single database s wc-id)}))))

(defn run-datalog
  "Execute an arbitrary Datom Datalog query (EDN string or vector) against `database`."
  [database query-or-str]
  (let [qform (if (string? query-or-str) (read-string query-or-str) query-or-str)]
    (d/q qform database)))
