(ns datom.change.dbsp.extended
  "Extended incremental DBSP operator engines for `datom.change.dbsp.compiler`:
     1. Incremental Trigram + Full-Text Search (`text-match`)
     2. Incremental Top-K Vector Cosine Similarity (`similar-to`)
     3. Stratified Recursive Rules (`%`) with Semi-Naive Insertion,
        DRed (Delete & Rederive) Incremental Retraction, and Derivation Provenance."
  (:require [clojure.math :as math]
            [clojure.string :as str]
            [compiler.datalog.parse :as parse]))

;; ── 1. Incremental Trigram + Full-Text Search (`text-match`) ────────────────

(defn- normalize-text [s]
  (if (string? s)
    (str/trim (str/lower-case s))
    ""))

(defn trigrams
  "Extract the set of padded 3-character trigrams from normalized string `s`."
  [s]
  (let [t (normalize-text s)]
    (if (empty? t)
      #{}
      (let [padded (str "  " t " ")
            n (count padded)]
        (if (< n 3)
          #{padded}
          (loop [i 0 acc #{}]
            (if (> (+ i 3) n)
              acc
              (recur (inc i) (conj acc (subs padded i (+ i 3)))))))))))

(defn score-text
  "Score `doc-text` against `query-str` using case-insensitive substring boost
   + trigram Jaccard overlap. Returns a rounded score in `[0.0, 1.0]`."
  [doc-text query-str]
  (let [d (normalize-text doc-text)
        q (normalize-text query-str)]
    (cond
      (or (empty? d) (empty? q)) 0.0
      (= d q) 1.0
      :else
      (let [q-tris (trigrams q)
            d-tris (trigrams d)
            inter (count (filter #(contains? d-tris %) q-tris))
            uni (+ (count q-tris) (count d-tris) (- inter))
            jacc (if (pos? uni) (/ (double inter) (double uni)) 0.0)
            raw (if (str/includes? d q)
                  (+ 0.6 (* 0.4 (min 1.0 (+ jacc (/ (double (count q)) (double (max 1 (count d))))))))
                  jacc)]
        (/ (double (int (+ 0.5 (* 10000.0 (min 1.0 raw))))) 10000.0)))))

(defn make-text-index
  "Create an empty incremental trigram text-search operator for `attr` & `query-str`."
  ([attr query-str] (make-text-index attr query-str 0.15))
  ([attr query-str min-score]
   {:kind :text-match
    :attr attr
    :query query-str
    :query-trigrams (trigrams query-str)
    :min-score (double (or min-score 0.15))
    :docs {}        ;; {[e text] -> score-or-nil}
    :inv {}         ;; {trigram -> #{[e text] ...}}
    :active {}}))   ;; {[e text] -> [e score]}

(defn text-index-apply
  "Incrementally apply signed base tuple deltas `[[[e a v] +1|-1] ...]` to a
   `text-match` index. Returns `[next-idx signed-match-deltas]` where each delta
   is `{:tuple [e score] :base-datom [e attr text] :w +1|-1}`."
  [idx tuple-deltas]
  (let [attr (:attr idx)
        q (:query idx)
        min-s (:min-score idx)]
    (reduce
      (fn [[st out] [tup w]]
        (let [[e a v] tup]
          (if (or (not= a attr) (not (string? v)))
            [st out]
            (let [dkey [e v]]
              (if (> w 0)
                (if (contains? (:docs st) dkey)
                  [st out]
                  (let [tris (trigrams v)
                        inv2 (reduce (fn [m tr] (update m tr (fnil conj #{}) dkey)) (:inv st) tris)
                        sc (score-text v q)
                        hit? (>= sc min-s)
                        st2 (-> st
                                (assoc-in [:docs dkey] (when hit? sc))
                                (assoc :inv inv2)
                                (cond-> hit? (assoc-in [:active dkey] [e sc])))]
                    [st2 (if hit?
                           (conj out {:tuple [e sc] :base-datom tup :w 1})
                           out)]))
                (if (contains? (:docs st) dkey)
                  (let [old-hit (get-in st [:active dkey])
                        tris (trigrams v)
                        inv2 (reduce (fn [m tr]
                                       (let [s2 (disj (get m tr #{}) dkey)]
                                         (if (seq s2) (assoc m tr s2) (dissoc m tr))))
                                     (:inv st) tris)
                        st2 (-> st
                                (update :docs dissoc dkey)
                                (assoc :inv inv2)
                                (update :active dissoc dkey))]
                    [st2 (if old-hit
                           (conj out {:tuple old-hit :base-datom tup :w -1})
                           out)])
                  [st out]))))))
      [idx []]
      tuple-deltas)))

;; ── 2. Incremental Top-K Vector Cosine Similarity (`similar-to`) ────────────

(defn- normalize-vec [xs]
  (when (and (or (vector? xs) (seq? xs)) (seq xs) (every? number? xs))
    (let [fs (mapv double xs)
          sq (reduce (fn [acc x] (+ acc (* x x))) 0.0 fs)
          norm (math/sqrt sq)]
      (if (> norm 1e-12)
        (mapv #(/ % norm) fs)
        fs))))

(defn cosine-score [u v]
  (if (and u v (= (count u) (count v)))
    (let [dot (loop [i 0 acc 0.0]
                (if (< i (count u))
                  (recur (inc i) (+ acc (* (nth u i) (nth v i))))
                  acc))]
      (/ (double (int (+ 0.5 (* 10000.0 dot)))) 10000.0))
    0.0))

(defn make-vec-index
  "Create an empty incremental top-k cosine similarity operator for `attr`."
  ([attr query-vec k] (make-vec-index attr query-vec k -1.0))
  ([attr query-vec k min-score]
   {:kind :similar-to
    :attr attr
    :query-raw (vec query-vec)
    :query-unit (normalize-vec query-vec)
    :k (max 1 (int (or k 10)))
    :min-score (double (or min-score -1.0))
    :entries {}     ;; {[e raw-vec] -> score}
    :topk {}}))     ;; {[e raw-vec] -> [e score]}

(defn- recompute-topk [entries k min-score]
  (let [eligible (keep (fn [[key sc]]
                         (when (>= sc min-score) [key [(first key) sc]]))
                       entries)
        ranked (->> eligible
                    (sort-by (fn [[_ [e sc]]] [(- sc) (pr-str e)]))
                    (take k))]
    (into {} ranked)))

(defn vec-index-apply
  "Incrementally apply signed base tuple deltas `[[[e a v] +1|-1] ...]` to a
   `similar-to` top-k index. Returns `[next-idx signed-match-deltas]`."
  [idx tuple-deltas]
  (let [attr (:attr idx)
        qu (:query-unit idx)
        k (:k idx)
        min-s (:min-score idx)
        old-topk (:topk idx)
        [entries2 changed?]
        (reduce
          (fn [[ents ch?] [[e a v] w]]
            (if (not= a attr)
              [ents ch?]
              (let [ekey [e v]]
                (if (> w 0)
                  (if-let [uv (normalize-vec v)]
                    (if (contains? ents ekey)
                      [ents ch?]
                      [(assoc ents ekey (cosine-score qu uv)) true])
                    [ents ch?])
                  (if (contains? ents ekey)
                    [(dissoc ents ekey) true]
                    [ents ch?])))))
          [(:entries idx) false]
          tuple-deltas)]
    (if-not changed?
      [idx []]
      (let [new-topk (recompute-topk entries2 k min-s)
            removed (keep (fn [[ekey tup]]
                            (when (not= tup (get new-topk ekey))
                              {:tuple tup :base-datom [(first ekey) attr (second ekey)] :w -1}))
                          old-topk)
            added (keep (fn [[ekey tup]]
                          (when (not= tup (get old-topk ekey))
                            {:tuple tup :base-datom [(first ekey) attr (second ekey)] :w 1}))
                        new-topk)
            deltas (into (vec removed) added)]
        [(assoc idx :entries entries2 :topk new-topk) deltas]))))

;; ── 3. Stratified Recursive Rules (`%`) — Semi-Naive + DRed Retraction ──────

(def ^:private rule-pred-ops
  {'= = 'not= not= '< < '<= <= '> > '>= >=})

(defn- normalize-rule-neg [clause]
  (cond
    (and (vector? clause) (= :not (first clause)) (= 2 (count clause))) (second clause)
    (and (list? clause) (= 'not (first clause)) (= 2 (count clause))) (second clause)
    :else nil))

(defn- rule-call-clause? [clause rule-names]
  (cond
    (and (list? clause) (contains? rule-names (first clause))) clause
    (and (vector? clause) (= 1 (count clause)) (list? (first clause))
         (contains? rule-names (first (first clause)))) (first clause)
    :else nil))

(defn- stratify-rules
  "Compute topological strata for `rule-defs` and reject unstratified negative
   recursion (any cycle crossing a negative rule dependency)."
  [rule-names parsed-rules]
  ;; Build dependency edges: {:from head-pred :to body-pred :neg? bool}
  (let [edges (vec (mapcat
                     (fn [r]
                       (concat
                         (map (fn [c] {:from (:name r) :to (:pred c) :neg? false}) (:pos-calls r))
                         (map (fn [c] {:from (:name r) :to (:pred c) :neg? true}) (:neg-calls r))))
                     parsed-rules))
        max-s (max 1 (count rule-names))
        strata (loop [st (zipmap rule-names (repeat 0)) iter 0]
                 (if (> iter (+ 2 (* 2 max-s)))
                   (throw (ex-info "Unstratified negative recursion in Datalog rules"
                                   {:kind :unstratified-recursion :rules (vec rule-names)}))
                   (let [next-st (reduce
                                   (fn [m {:keys [from to neg?]}]
                                     (let [cur (get m from 0)
                                           req (if neg? (inc (get m to 0)) (get m to 0))]
                                       (if (> req cur) (assoc m from req) m)))
                                   st edges)]
                     (if (= next-st st)
                       st
                       (recur next-st (inc iter))))))]
    ;; Group predicate names by ascending stratum
    (->> (group-by #(get strata %) rule-names)
         (sort-by first)
         (mapv (fn [[_ ps]] (vec (sort-by str ps)))))))

(defn compile-rules
  "Compile a Datomic/Enchant rule set `rules-vec` into stratified rule specs."
  [rules-vec]
  (let [rnames (set (map (fn [r] (first (first r))) rules-vec))
        parsed (vec
                 (map-indexed
                   (fn [idx rdef]
                     (let [head (first rdef)
                           hname (first head)
                           hargs (vec (rest head))
                           body (vec (rest rdef))]
                       (reduce
                         (fn [acc clause]
                           (if-let [neg-inner (normalize-rule-neg clause)]
                             (if-let [rc (rule-call-clause? neg-inner rnames)]
                               (update acc :neg-calls conj {:pred (first rc) :args (vec (rest rc))})
                               (update acc :neg-pats conj {:pattern neg-inner :attr (second neg-inner)
                                                           :e-term (nth neg-inner 0) :v-term (nth neg-inner 2)}))
                             (if-let [rc (rule-call-clause? clause rnames)]
                               (update acc :pos-calls conj {:pred (first rc) :args (vec (rest rc))})
                               (if (parse/predicate-clause? clause)
                                 (let [[op lhs rhs] (first clause)]
                                   (update acc :filters conj {:op op :lhs lhs :rhs rhs}))
                                 (update acc :pos-pats conj {:pattern clause :attr (second clause)
                                                             :e-term (nth clause 0) :v-term (nth clause 2)})))))
                         {:idx idx :name hname :head-args hargs
                          :pos-pats [] :pos-calls [] :neg-pats [] :neg-calls [] :filters []}
                         body)))
                   rules-vec))
        strata (stratify-rules rnames parsed)
        pos-attrs (set (mapcat #(map :attr (:pos-pats %)) parsed))
        neg-attrs (set (mapcat #(map :attr (:neg-pats %)) parsed))]
    {:rule-names rnames
     :rules parsed
     :by-pred (group-by :name parsed)
     :strata strata
     :pos-attrs pos-attrs
     :neg-attrs neg-attrs
     :attrs (into pos-attrs neg-attrs)}))

;; Base and derived relation helpers for rule evaluation

(defn unify-term
  "Unify a Datalog term (variable, wildcard `_`, or literal) against value `val`."
  [binding term val]
  (cond
    (parse/variable? term)
    (if (contains? binding term)
      (when (= (get binding term) val) binding)
      (assoc binding term val))
    (parse/blank? term) binding
    (= term val) binding
    :else nil))

(defn- unify-pat [binding sp [e _ v]]
  (when-let [b1 (unify-term binding (:e-term sp) e)]
    (unify-term b1 (:v-term sp) v)))

(defn- unify-call [binding args tuple]
  (when (= (count args) (count tuple))
    (loop [i 0 b binding]
      (if (< i (count args))
        (if-let [b2 (unify-term b (nth args i) (nth tuple i))]
          (recur (inc i) b2)
          nil)
        b))))

(defn- probe-base [base-rels sp binding]
  (let [rel (get base-rels (:attr sp))
        et (:e-term sp)
        vt (:v-term sp)
        eb (if (parse/variable? et) (get binding et ::u) (if (parse/blank? et) ::u et))
        vb (if (parse/variable? vt) (get binding vt ::u) (if (parse/blank? vt) ::u vt))]
    (cond
      (nil? rel) #{}
      (not= eb ::u) (get-in rel [:by-e eb] #{})
      (not= vb ::u) (get-in rel [:by-v vb] #{})
      :else (:tuples rel))))

(defn- probe-derived [derived-idx pred args binding]
  (let [rel (get derived-idx pred)]
    (if (nil? rel)
      #{}
      (let [hit (first (keep-indexed
                         (fn [i a]
                           (let [v (cond
                                     (parse/variable? a) (get binding a ::u)
                                     (parse/blank? a) ::u
                                     :else a)]
                             (when (not= v ::u) [i v])))
                         args))]
        (if hit
          (get-in rel [:by-arg (first hit) (second hit)] #{})
          (:tuples rel))))))

(defn- base-add [base-rels tup]
  (let [[e a v] tup]
    (if (contains? (get-in base-rels [a :tuples] #{}) tup)
      base-rels
      (-> base-rels
          (update-in [a :tuples] (fnil conj #{}) tup)
          (update-in [a :by-e e] (fnil conj #{}) tup)
          (update-in [a :by-v v] (fnil conj #{}) tup)))))

(defn- base-remove [base-rels tup]
  (let [[e a v] tup]
    (if-not (contains? (get-in base-rels [a :tuples] #{}) tup)
      base-rels
      (let [es (disj (get-in base-rels [a :by-e e] #{}) tup)
            vs (disj (get-in base-rels [a :by-v v] #{}) tup)]
        (-> base-rels
            (update-in [a :tuples] disj tup)
            (cond-> (seq es) (assoc-in [a :by-e e] es)
                    (empty? es) (update-in [a :by-e] dissoc e))
            (cond-> (seq vs) (assoc-in [a :by-v v] vs)
                    (empty? vs) (update-in [a :by-v] dissoc v)))))))

(defn- derived-add [derived-idx pred tup]
  (if (contains? (get-in derived-idx [pred :tuples] #{}) tup)
    derived-idx
    (let [d1 (update-in derived-idx [pred :tuples] (fnil conj #{}) tup)]
      (loop [i 0 acc d1]
        (if (< i (count tup))
          (recur (inc i) (update-in acc [pred :by-arg i (nth tup i)] (fnil conj #{}) tup))
          acc)))))

(defn- derived-remove [derived-idx pred tup]
  (if-not (contains? (get-in derived-idx [pred :tuples] #{}) tup)
    derived-idx
    (let [d1 (update-in derived-idx [pred :tuples] disj tup)]
      (loop [i 0 acc d1]
        (if (< i (count tup))
          (let [v (nth tup i)
                s2 (disj (get-in acc [pred :by-arg i v] #{}) tup)]
            (recur (inc i)
                   (if (seq s2)
                     (assoc-in acc [pred :by-arg i v] s2)
                     (update-in acc [pred :by-arg i] dissoc v))))
          acc)))))

(defn- rule-filters-ok? [filters binding]
  (every? (fn [{:keys [op lhs rhs]}]
            (let [lv (if (parse/variable? lhs) (get binding lhs) lhs)
                  rv (if (parse/variable? rhs) (get binding rhs) rhs)
                  f (get rule-pred-ops op)]
              (and f (boolean (f lv rv)))))
          filters))

(defn- rule-negations-ok? [rule base-rels derived-idx binding]
  (and (every? (fn [sp]
                 (empty? (filter #(some? (unify-pat binding sp %))
                                 (probe-base base-rels sp binding))))
               (:neg-pats rule))
       (every? (fn [{:keys [pred args]}]
                 (empty? (filter #(some? (unify-call binding args %))
                                 (probe-derived derived-idx pred args binding))))
               (:neg-calls rule))))

(defn- eval-rule-body
  "Evaluate a single rule body against `base-rels` and `derived-idx`, optionally
   requiring one specific clause (`seed-kind` :base/:call at `seed-idx`) to draw
   only from `seed-tuples` (semi-naive delta join!)."
  [rule base-rels derived-idx seed-kind seed-idx seed-tuples]
  (let [pos-pats (:pos-pats rule)
        pos-calls (:pos-calls rule)
        clauses (into (vec (map-indexed (fn [i sp] {:kind :base :idx i :spec sp}) pos-pats))
                      (map-indexed (fn [i c] {:kind :call :idx i :spec c}) pos-calls))
        ordered (if seed-kind
                  (let [seed-c (first (filter #(and (= seed-kind (:kind %)) (= seed-idx (:idx %))) clauses))
                        rest-c (filterv #(not= % seed-c) clauses)]
                    (into [seed-c] rest-c))
                  clauses)
        rows (reduce
               (fn [acc cl]
                 (let [use-seed? (and seed-kind (= seed-kind (:kind cl)) (= seed-idx (:idx cl)))]
                   (reduce
                     (fn [out {:keys [binding base-datoms derived-deps]}]
                       (if (= :base (:kind cl))
                         (let [sp (:spec cl)
                               cands (if use-seed? seed-tuples (probe-base base-rels sp binding))]
                           (reduce
                             (fn [o tup]
                               (if-let [b2 (unify-pat binding sp tup)]
                                 (conj o {:binding b2
                                          :base-datoms (conj base-datoms tup)
                                          :derived-deps derived-deps})
                                 o))
                             out cands))
                         (let [{:keys [pred args]} (:spec cl)
                               cands (if use-seed? seed-tuples (probe-derived derived-idx pred args binding))]
                           (reduce
                             (fn [o tup]
                               (if-let [b2 (unify-call binding args tup)]
                                 (conj o {:binding b2
                                          :base-datoms base-datoms
                                          :derived-deps (conj derived-deps [pred tup])})
                                 o))
                             out cands))))
                     [] acc)))
               [{:binding {} :base-datoms #{} :derived-deps #{}}]
               ordered)]
    (keep (fn [{:keys [binding base-datoms derived-deps]}]
            (when (and (rule-filters-ok? (:filters rule) binding)
                       (rule-negations-ok? rule base-rels derived-idx binding))
              (let [htup (mapv #(if (parse/variable? %) (get binding %) %) (:head-args rule))]
                {:pred (:name rule)
                 :tuple htup
                 :prov {:rule-idx (:idx rule)
                        :base-datoms base-datoms
                        :derived-deps derived-deps}})))
          rows)))

(defn- add-derivation
  "Record a derived tuple + its provenance + reverse dependency edges."
  [st pred tup prov]
  (let [key [pred tup]
        had? (contains? (get-in st [:derived pred :tuples] #{}) tup)
        existing-provs (get-in st [:prov key] #{})]
    (if (contains? existing-provs prov)
      [st false]
      (let [st1 (-> st
                    (update :derived derived-add pred tup)
                    (update-in [:prov key] (fnil conj #{}) prov)
                    (as-> s
                      (reduce (fn [s2 bd] (update-in s2 [:rev-base bd] (fnil conj #{}) key))
                              s (:base-datoms prov)))
                    (as-> s
                      (reduce (fn [s2 dd] (update-in s2 [:rev-derived dd] (fnil conj #{}) key))
                              s (:derived-deps prov))))]
        [st1 (not had?)]))))

(defn- run-stratum-fixpoint
  "Run semi-naive fixpoint over one stratum `stratum-preds` starting from
   initial delta map `init-delta` (or full evaluation when `full?` is true)."
  [st compiled stratum-preds init-delta base-deltas-by-attr full?]
  (let [s-rules (vec (mapcat #(get-in compiled [:by-pred %] []) stratum-preds))]
    ;; First round: full eval (on materialize / rederive) OR seeded by base/lower-stratum deltas
    (let [[st1 delta1]
          (if full?
            (reduce
              (fn [[s dmap] rule]
                (reduce
                  (fn [[s2 dm2] {:keys [pred tuple prov]}]
                    (let [[s3 new?] (add-derivation s2 pred tuple prov)]
                      [s3 (if new? (update dm2 pred (fnil conj #{}) tuple) dm2)]))
                  [s dmap]
                  (eval-rule-body rule (:base st) (:derived s) nil nil nil)))
              [st {}]
              s-rules)
            (reduce
              (fn [[s dmap] rule]
                (let [from-base
                      (mapcat (fn [i]
                                (let [sp (nth (:pos-pats rule) i)
                                      bd (get base-deltas-by-attr (:attr sp))]
                                  (when (seq bd)
                                    (eval-rule-body rule (:base st) (:derived s) :base i bd))))
                              (range (count (:pos-pats rule))))
                      from-calls
                      (mapcat (fn [i]
                                (let [c (nth (:pos-calls rule) i)
                                      cd (get init-delta (:pred c))]
                                  (when (seq cd)
                                    (eval-rule-body rule (:base st) (:derived s) :call i cd))))
                              (range (count (:pos-calls rule))))]
                  (reduce
                    (fn [[s2 dm2] {:keys [pred tuple prov]}]
                      (let [[s3 new?] (add-derivation s2 pred tuple prov)]
                        [s3 (if new? (update dm2 pred (fnil conj #{}) tuple) dm2)]))
                    [s dmap]
                    (concat from-base from-calls))))
              [st {}]
              s-rules))]
      ;; Semi-naive recursive loop until delta is empty
      (loop [s st1 cur-delta delta1 total-added delta1]
        (if (empty? cur-delta)
          [s total-added]
          (let [[s-next next-delta]
                (reduce
                  (fn [[sa dm] rule]
                    (let [results
                          (mapcat (fn [i]
                                    (let [c (nth (:pos-calls rule) i)
                                          cd (get cur-delta (:pred c))]
                                      (when (seq cd)
                                        (eval-rule-body rule (:base sa) (:derived sa) :call i cd))))
                                  (range (count (:pos-calls rule))))]
                      (reduce
                        (fn [[sb dm2] {:keys [pred tuple prov]}]
                          (let [[sc new?] (add-derivation sb pred tuple prov)]
                            [sc (if new? (update dm2 pred (fnil conj #{}) tuple) dm2)]))
                        [sa dm]
                        results)))
                  [s {}]
                  s-rules)
                merged-added (reduce-kv (fn [m p ts] (update m p (fnil into #{}) ts)) total-added next-delta)]
            (recur s-next next-delta merged-added)))))))

(defn init-rules
  "Materialize all stratified recursive rules from initial base tuples."
  [compiled initial-base-tuples]
  (let [base-rels (reduce base-add {} initial-base-tuples)
        st0 {:compiled compiled
             :base base-rels
             :derived {}
             :prov {}
             :rev-base {}
             :rev-derived {}}]
    (reduce
      (fn [st stratum-preds]
        (first (run-stratum-fixpoint st compiled stratum-preds {} {} true)))
      st0
      (:strata compiled))))

(defn- remove-key-completely [st key]
  (let [[pred tup] key
        provs (get-in st [:prov key] #{})
        st1 (-> st
                (update :derived derived-remove pred tup)
                (update :prov dissoc key))]
    (reduce
      (fn [s prov]
        (let [s1 (reduce (fn [sa bd]
                           (let [rem (disj (get-in sa [:rev-base bd] #{}) key)]
                             (if (seq rem)
                               (assoc-in sa [:rev-base bd] rem)
                               (update sa :rev-base dissoc bd))))
                         s (:base-datoms prov))]
          (reduce (fn [sa dd]
                    (let [rem (disj (get-in sa [:rev-derived dd] #{}) key)]
                      (if (seq rem)
                        (assoc-in sa [:rev-derived dd] rem)
                        (update sa :rev-derived dissoc dd))))
                  s1 (:derived-deps prov))))
      st1 provs)))

(defn advance-rules
  "Incrementally advance stratified recursive rules with signed base tuple deltas
   `[[[e a v] +1|-1] ...]`. Uses Semi-Naive insertion + DRed (Delete & Rederive)
   retraction so cyclic graphs & diamonds stay exact without full recomputation.
   Returns `[next-rule-state derived-deltas]` where `derived-deltas` is a map
   `{pred-sym -> [[tuple +1|-1] ...]}`."
  [rule-state base-tuple-deltas]
  (let [compiled (:compiled rule-state)
        rel-attrs (:attrs compiled)
        relevant (filterv (fn [[tup _]] (contains? rel-attrs (nth tup 1))) base-tuple-deltas)]
    (if (empty? relevant)
      [rule-state {}]
      (let [;; Snapshot old derived sets for affected predicates only at end
            old-derived (into {} (map (fn [p] [p (get-in rule-state [:derived p :tuples] #{})]) (:rule-names compiled)))
            added-base (mapv first (filter #(> (second %) 0) relevant))
            retracted-base (mapv first (filter #(< (second %) 0) relevant))
            ;; Apply base relation edits
            base2 (reduce (fn [br [tup w]] (if (> w 0) (base-add br tup) (base-remove br tup)))
                          (:base rule-state) relevant)
            st1 (assoc rule-state :base base2)
            ;; Does any rule use negation on an added/retracted attr? If so, re-eval that stratum safely
            has-neg? (some (fn [r] (or (seq (:neg-pats r)) (seq (:neg-calls r)))) (:rules compiled))
            st-final
            (if has-neg?
              ;; Stratified re-evaluation from base2 (clean & exact across negative strata)
              (reduce
                (fn [s spreds]
                  (let [s-cleared (reduce (fn [sa p]
                                            (reduce remove-key-completely sa
                                                    (map (fn [t] [p t]) (get-in sa [:derived p :tuples] #{}))))
                                          s spreds)]
                    (first (run-stratum-fixpoint s-cleared compiled spreds {} {} true))))
                st1 (:strata compiled))
              ;; Pure positive stratified rules: Semi-Naive + DRed!
              (let [;; Phase 1 (DRed Over-Delete): BFS from retracted base datoms
                    suspects (if (empty? retracted-base)
                               #{}
                               (let [seeds (reduce (fn [s bd] (into s (get-in st1 [:rev-base bd] #{}))) #{} retracted-base)]
                                 (loop [frontier seeds seen seeds]
                                   (if (empty? frontier)
                                     seen
                                     (let [next-f (reduce (fn [acc k]
                                                            (into acc (remove seen (get-in st1 [:rev-derived k] #{}))))
                                                          #{} frontier)]
                                       (recur next-f (into seen next-f)))))))
                    st-del (reduce remove-key-completely st1 suspects)
                    ;; Phase 2 (DRed Rederive + Semi-Naive Insert):
                    ;; If suspects existed, rederive any surviving paths across affected strata;
                    ;; otherwise run pure semi-naive delta from `added-base`!
                    added-by-attr (reduce (fn [m tup] (update m (nth tup 1) (fnil conj #{}) tup)) {} added-base)]
                (if (seq suspects)
                  ;; Rederive affected strata cleanly from surviving derived + base2
                  (let [affected-preds (set (map first suspects))]
                    (reduce
                      (fn [s spreds]
                        (if (or (some affected-preds spreds) (seq added-by-attr))
                          (first (run-stratum-fixpoint s compiled spreds {} added-by-attr true))
                          s))
                      st-del (:strata compiled)))
                  ;; Pure insertion fast-path: O(|new derivations|) semi-naive!
                  (first
                    (reduce
                      (fn [[s prev-deltas] spreds]
                        (let [[s2 d2] (run-stratum-fixpoint s compiled spreds prev-deltas added-by-attr false)]
                          [s2 (reduce-kv (fn [m p ts] (update m p (fnil into #{}) ts)) prev-deltas d2)]))
                      [st-del {}]
                      (:strata compiled))))))
            ;; Compute exact net signed deltas per predicate
            derived-deltas
            (reduce
              (fn [m p]
                (let [before (get old-derived p #{})
                      after (get-in st-final [:derived p :tuples] #{})
                      rem (keep #(when-not (contains? after %) [% -1]) before)
                      add (keep #(when-not (contains? before %) [% 1]) after)
                      both (into (vec rem) add)]
                  (if (seq both) (assoc m p both) m)))
              {}
              (:rule-names compiled))]
        [st-final derived-deltas]))))

(defn explain-derived
  "Unwind the recursive derivation chain for `[pred tuple]` in `rule-state`,
   returning base datoms and derivation steps (cycle-safe)."
  ([rule-state pred tuple] (explain-derived rule-state pred tuple #{}))
  ([rule-state pred tuple visited]
   (let [key [pred tuple]]
     (if (contains? visited key)
       {:pred pred :tuple tuple :cycle? true :base-datoms #{} :steps []}
       (let [provs (get-in rule-state [:prov key] #{})
             visited2 (conj visited key)
             ;; Pick shortest/minimal supporting derivation tree for clean explanation
             best (first (sort-by (fn [p] [(count (:derived-deps p)) (count (:base-datoms p)) (:rule-idx p)]) provs))]
         (if-not best
           {:pred pred :tuple tuple :present? false :base-datoms #{} :steps []}
           (let [sub (mapv (fn [[dp dt]] (explain-derived rule-state dp dt visited2))
                           (sort-by pr-str (:derived-deps best)))
                 all-base (reduce (fn [s ch] (into s (:base-datoms ch)))
                                  (set (:base-datoms best)) sub)]
             {:pred pred
              :tuple tuple
              :present? true
              :rule-idx (:rule-idx best)
              :base-datoms all-base
              :direct-datoms (vec (sort-by pr-str (:base-datoms best)))
              :sub-derivations sub})))))))
