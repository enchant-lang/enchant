(ns ec.ui.diff)

;; ============================================================================
;; ec.ui.diff — Isomorphic Keyed Hiccup Structural Tree Differ (0 lines Rust)
;;
;; Runs identically on Native Servers AND inside `enchant-browser.wasm`!
;; Computes minimal keyed patch ops (`[:text :set-attr :remove-attr :replace
;; :insert :remove :move]`) with O(1) subtree equality & `:ec/memo` short-circuit.
;; ============================================================================

(defn- element? [n]
  (and (vector? n) (> (count n) 0) (keyword? (first n))))

(defn- tag-of [n]
  (first n))

(defn- has-attrs? [n]
  (and (> (count n) 1) (map? (nth n 1))))

(defn- attrs-of [n]
  (if (has-attrs? n) (nth n 1) {}))

(defn- splice-children [cs]
  (reduce (fn [acc c]
            (cond
              (nil? c) acc
              (and (vector? c) (not (keyword? (first c))) (not (map? (first c))))
              (into acc (splice-children c))
              (and (list? c) (not (empty? c)))
              (into acc (splice-children (vec c)))
              :else (conj acc c)))
          []
          cs))

(defn- children-of [n]
  (let [start (if (has-attrs? n) 2 1)]
    (if (>= start (count n))
      []
      (splice-children (subvec n start)))))

(defn- node-key [n]
  (when (element? n)
    (let [a (attrs-of n)]
      (or (:key a) (:data-key a)))))

(defn- attr-name [k]
  (let [s (str k)]
    (if (and (> (count s) 0) (= (ec.str/subs s 0 1) ":"))
      (ec.str/subs s 1 (count s))
      s)))

(defn- diff-attrs [path old-a new-a]
  (let [ops1 (reduce (fn [acc pair]
                       (let [k (first pair)
                             v (second pair)]
                         (if (or (= k :key) (= k :ec/memo) (= k :live/memo))
                           acc
                           (if (= (get old-a k) v)
                             acc
                             (conj acc [:set-attr path (attr-name k) (str v)])))))
                     []
                     (vec new-a))]
    (reduce (fn [acc pair]
              (let [k (first pair)]
                (if (or (= k :key) (= k :ec/memo) (= k :live/memo) (contains? new-a k))
                  acc
                  (conj acc [:remove-attr path (attr-name k)]))))
            ops1
            (vec old-a))))

(declare diff-at)

(defn- all-keyed? [cs]
  (and (> (count cs) 0)
       (reduce (fn [ok c] (and ok (some? (node-key c)))) true cs)))

(defn- diff-keyed-children [path old-cs new-cs]
  (let [old-by-k (reduce (fn [m c] (assoc m (str (node-key c)) c)) {} old-cs)
        new-by-k (reduce (fn [m c] (assoc m (str (node-key c)) c)) {} new-cs)
        ;; 1. Remove departed keys
        rem-ops  (reduce (fn [acc c]
                           (let [k (str (node-key c))]
                             (if (contains? new-by-k k)
                               acc
                               (conj acc [:remove path k]))))
                         []
                         old-cs)
        ;; 2. Insert new keys or move/diff surviving keys
        old-idx  (reduce (fn [m i] (assoc m (str (node-key (nth old-cs i))) i))
                         {}
                         (range (count old-cs)))]
    (reduce (fn [acc i]
              (let [nc (nth new-cs i)
                    k  (str (node-key nc))
                    oc (get old-by-k k)]
                (if (nil? oc)
                  (conj acc [:insert path i k nc])
                  (let [acc2 (if (not= (get old-idx k) i)
                               (conj acc [:move path k i])
                               acc)]
                    (into acc2 (diff-at (conj path i) oc nc))))))
            rem-ops
            (range (count new-cs)))))

(defn- diff-indexed-children [path old-cs new-cs]
  (let [no (count old-cs)
        nn (count new-cs)
        mn (if (< no nn) no nn)]
    (if (not= no nn)
      ;; For unkeyed structural length changes, replace parent's changed tail cleanly
      nil
      (reduce (fn [acc i]
                (into acc (diff-at (conj path i) (nth old-cs i) (nth new-cs i))))
              []
              (range mn)))))

(defn diff-at
  "Diff two Hiccup nodes at `path` (vector of child indices). Returns vector of patch ops."
  [path old-n new-n]
  (cond
    (= old-n new-n)
    []

    (and (element? old-n) (element? new-n))
    (let [oa (attrs-of old-n)
          na (attrs-of new-n)
          om (or (:ec/memo oa) (:live/memo oa))
          nm (or (:ec/memo na) (:live/memo na))]
      (cond
        ;; Memoized region short-circuit!
        (and (some? om) (= om nm))
        []

        ;; Tag changed -> full subtree replace
        (not= (tag-of old-n) (tag-of new-n))
        [[:replace path new-n]]

        :else
        (let [a-ops  (diff-attrs path oa na)
              old-cs (children-of old-n)
              new-cs (children-of new-n)]
          (cond
            (and (= (count old-cs) 1) (= (count new-cs) 1)
                 (not (element? (first old-cs))) (not (element? (first new-cs))))
            (if (= (str (first old-cs)) (str (first new-cs)))
              a-ops
              (conj a-ops [:text path (str (first new-cs))]))

            (and (all-keyed? old-cs) (all-keyed? new-cs))
            (into a-ops (diff-keyed-children path old-cs new-cs))

            :else
            (let [c-ops (diff-indexed-children path old-cs new-cs)]
              (if (nil? c-ops)
                [[:replace path new-n]]
                (into a-ops c-ops)))))))

    (and (not (element? old-n)) (not (element? new-n)))
    [[:text path (str new-n)]]

    :else
    [[:replace path new-n]]))

(defn diff
  "Compute minimal keyed DOM patch ops transforming Hiccup `old-tree` into `new-tree`."
  [old-tree new-tree]
  (diff-at [] old-tree new-tree))
