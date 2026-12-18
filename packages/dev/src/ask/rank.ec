(ns ^:native dev.ask.rank
  "Pure-Enchant Reciprocal Rank Fusion (RRF), visibility priors, exact segment
   boosting, and per-namespace diversity capping over native `ec.idx/candidates`."
  (:require [clojure.string :as str]))

(defn visibility-prior
  "Multiplicative prior favoring public APIs and module records over internal/lib helpers."
  [vis is-module?]
  (let [base (case vis
               "public"  1.10
               "library" 0.95
               "private" 0.55
               0.35)]
    (if is-module? (* base 1.05) base)))

(defn exact-segment-boost
  "Small additive boost when an original query token exactly matches a fn or ns segment."
  [orig-tokens cand]
  (let [ns-parts (set (str/split (str (or (:ns cand) "")) #"[.\-_]+"))
        fn-parts (set (str/split (str (or (:name cand) "")) #"[\-_?!]+"))
        mod?     (boolean (:is_module cand))
        fname    (str (or (:name cand) ""))]
    (min 0.20
         (reduce
           (fn [acc qt]
             (cond
               (and (not mod?) (or (= fname qt) (contains? fn-parts qt))) (+ acc 0.08)
               (contains? ns-parts qt) (+ acc 0.06)
               :else acc))
           0.0
           (distinct orig-tokens)))))

(defn rrf-rank
  "Fuse native `(bm25, sem)` candidates using pure-Enchant Reciprocal Rank Fusion,
   visibility priors, exact segment boost, and per-namespace diversity capping."
  ([candidates orig-tokens] (rrf-rank candidates orig-tokens {}))
  ([candidates orig-tokens {:keys [k per-ns-cap rrf-k]
                            :or   {k 10 per-ns-cap 2 rrf-k 60.0}}]
   (if (empty? candidates)
     []
     (let [n        (count candidates)
           indexed  (mapv (fn [i c] (assoc c :_i i)) (range n) candidates)
           by-bm    (sort-by #(- (double (or (:bm25 %) 0.0))) indexed)
           by-sem   (sort-by #(- (double (or (:sem %) 0.0))) indexed)
           bm-rank  (into {} (map-indexed (fn [r c]
                                            [(:_i c) (if (> (double (or (:bm25 c) 0.0)) 0.0)
                                                       (double (inc r))
                                                       (double (+ n 500)))])
                                          by-bm))
           sem-rank (into {} (map-indexed (fn [r c] [(:_i c) (double (inc r))]) by-sem))
           scored   (mapv (fn [c]
                            (let [i     (:_i c)
                                  r-bm  (/ 1.0 (+ rrf-k (get bm-rank i)))
                                  r-sem (/ 1.0 (+ rrf-k (get sem-rank i)))
                                  rrf   (* 30.0 (+ (* 1.15 r-bm) (* 0.85 r-sem)))
                                  boost (exact-segment-boost orig-tokens c)
                                  prior (visibility-prior (:visibility c) (:is_module c))
                                  score (* (+ rrf boost) prior)]
                              (-> c (dissoc :_i) (assoc :score score))))
                          indexed)
           ordered  (sort-by #(- (double (:score %))) scored)]
       (loop [xs ordered ns-counts {} acc []]
         (if (or (empty? xs) (>= (count acc) k))
           acc
           (let [c   (first xs)
                 nsn (str (or (:ns c) ""))
                 cnt (get ns-counts nsn 0)]
             (if (>= cnt per-ns-cap)
               (recur (rest xs) ns-counts acc)
               (recur (rest xs) (assoc ns-counts nsn (inc cnt)) (conj acc c))))))))))
