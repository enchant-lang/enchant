;; Lean WASI/Zellij compatibility shim for Enchant Native Core.
;; Provides only the pure-functional stdlib & host adapters needed by
;; core.bl + ui.design.color.tone + ui.design.color + ui.design.styles + ui.catalog + ui.palette + ui.zellij-bar.

(ns ^:native ec.lang)

(defn seq-map [f xs] (map f xs))
(defn seq-filter [f xs] (filter f xs))
(defn map-get ([m k] (get m k)) ([m k d] (get m k d)))
(defn map-merge [a b] (merge a b))
(defn map-keys [m] (keys m))
(defn seq-sort ([xs] (sort xs)) ([f xs] (sort f xs)))
(defn boolean [x] (if x true false))
(defn pos? [n] (> n 0))
(defn neg? [n] (< n 0))
(defn zero? [n] (= n 0))
(defn not-empty [x] (when (seq x) x))

(defn fnil
  ([f default]
   (fn
     ([a] (f (if (nil? a) default a)))
     ([a b] (f (if (nil? a) default a) b))
     ([a b c] (f (if (nil? a) default a) b c))
     ([a b c & more] (apply f (if (nil? a) default a) b c more))))
  ([f d1 d2]
   (fn
     ([a b] (f (if (nil? a) d1 a) (if (nil? b) d2 b)))
     ([a b c] (f (if (nil? a) d1 a) (if (nil? b) d2 b) c))
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) c more)))))

(defn set [coll]
  (if (nil? coll) #{} (into #{} coll)))

(defn starts-with? [s prefix] (ec.str/starts-with? s prefix))
(defn ends-with? [s suffix] (ec.str/ends-with? s suffix))
(defn includes? [s sub] (ec.str/contains? s sub))

(ns String)
(defn trim [s] (ec.str/trim s))
(defn trim_leading [s] (ec.str/trim-left s))
(defn trim_trailing [s] (ec.str/trim-right s))
(defn downcase [s] (ec.str/downcase s))
(defn upcase [s] (ec.str/upcase s))
(defn starts_with? [s p] (ec.str/starts-with? s p))
(defn ends_with? [s p] (ec.str/ends-with? s p))
(defn contains? [s p] (ec.str/contains? s p))
(defn split
  ([s] (ec.str/split s " "))
  ([s sep] (ec.str/split s sep)))
(defn replace [s old new] (ec.str/replace s old new))
(defn length [s] (ec.str/length s))
(defn slice
  ([s start] (ec.str/slice s start))
  ([s start len] (ec.str/slice s start len)))
(defn graphemes [s] (ec.str/graphemes s))
(defn pad_leading
  ([s n] (ec.str/pad-leading s n " "))
  ([s n ch] (ec.str/pad-leading s n ch)))

(ns Integer)
(defn parse
  ([s] (ec.str/parse-int s 10))
  ([s base] (ec.str/parse-int s base)))
(defn to_string
  ([n] (ec.str/int-to-string n 10))
  ([n base] (ec.str/int-to-string n base)))

(ns Path)
(defn basename [p] (ec.io.path/basename p))
(defn dirname [p] (ec.io.path/dirname p))
(defn join [a b] (ec.io.path/join a b))

(ns System)
(defn get_env
  ([k] (ec.sys/env k))
  ([k default] (let [v (ec.sys/env k)] (if (nil? v) default v))))

(ns bl.json)
(defn encode [v] (ec.data.codec.json/encode v))
(defn decode [s] (ec.data.codec.json/decode s))

(ns persistent_term)
(def ^:private store (atom {}))
(defn get
  ([k] (clojure.core/get @store k))
  ([k default] (clojure.core/get @store k default)))
(defn put [k v]
  (swap! store assoc k v)
  :ok)
(defn erase [k]
  (swap! store dissoc k)
  true)

;; Native operations available before project imports.
(ns ec.lang.numbers)
(defn round [x] (ec.math/round x))
(defn truncate [x] (ec.math/trunc x))

(ns ec.data.codec)
(defn parse-integer
  ([s] (ec.str/parse-int-raw s 10))
  ([s base] (ec.str/parse-int-raw s base)))

(ns ec.runtime.process)
(def ^:private __pdict (atom {}))
(defn pdict-get
  ([] @__pdict)
  ([k] (clojure.core/get @__pdict k :undefined)))
(defn pdict-put [k v]
  (let [prev (clojure.core/get @__pdict k :undefined)]
    (swap! __pdict assoc k v)
    prev))
(defn clear-local [k]
  (let [prev (clojure.core/get @__pdict k :undefined)]
    (swap! __pdict dissoc k)
    prev))

(ns Env)
(defn current_ns [] (ec.env/current-ns))

(ns ec.lang)

(ns BeamLisp.LazySeq)
(defn share_callback [f] f)

(ns BeamLisp.LazyMemo)
(defn seen [] (atom #{}))
(defn seen_admit [seen-atom keys]
  (let [res (reduce
              (fn [[s flags] k]
                (if (contains? s k)
                  [s (conj flags false)]
                  [(conj s k) (conj flags true)]))
              [@seen-atom []]
              keys)]
    (reset! seen-atom (first res))
    (apply list (second res))))

(ns BeamLisp.Ns.Rt)
(defn map-multi [f c1 more-colls]
  (let [cs (mapv #(vec (or % [])) (cons c1 more-colls))]
    (loop [i 0 acc []]
      (if (every? #(< i (count %)) cs)
        (recur (inc i) (conj acc (apply f (mapv #(nth % i) cs))))
        acc))))

(ns BeamLisp.Env)
(defn loaded_ns? [ns-name] (ec.sys/loaded-ns? ns-name))
(defn local_var? [ns-name var-name] (ec.ns/has-var? ns-name var-name))
(defn fetch! [ns-name var-name] (ec.ns/fetch ns-name var-name))
(defn peek [ns-name var-name] (ec.ns/peek ns-name var-name))
(defn alias_target [ns-name alias-name] (ec.ns/alias-target ns-name alias-name))
(defn doc_string [_ns _sym] nil)

(ns Map)
(defn delete [m k] (dissoc m k))

(ns binary)
(defn split
  ([s pat] (ec.str/split s pat))
  ([s pat _opts] (ec.str/split s pat)))

(ns ec.lang)
(defn sorted-map? [_] false)
(defn sorted-set? [_] false)

(ns BeamLisp.Record)
(defn record? [x] (and (map? x) (some? (:__type x))))
(defn record_module? [_] false)
(defn fields_of [x] (if (map? x) (vec (remove #(= % :__type) (keys x))) []))
(defn info [x] (when (record? x) {:type (:__type x) :fields (fields_of x)}))

(ns ec.lang)
(ns ec.lang)
(defn compare [a b]
  (cond
    (= a b) 0
    (nil? a) -1
    (nil? b) 1
    (< a b) -1
    :else 1))

(defn- ec-lt? [comp-fn a b]
  (let [r (comp-fn a b)]
    (cond
      (boolean? r) r
      (number? r) (< r 0)
      :else (boolean r))))

(defn- ec-merge [comp-fn xs ys]
  (loop [a xs b ys acc []]
    (cond
      (empty? a) (concat acc b)
      (empty? b) (concat acc a)
      (ec-lt? comp-fn (first b) (first a)) (recur a (rest b) (conj acc (first b)))
      :else (recur (rest a) b (conj acc (first a))))))

(defn sort
  ([coll] (sort compare coll))
  ([comp-fn coll]
   (let [v (vec (or coll []))
         n (count v)]
     (if (<= n 1)
       (seq v)
       (let [mid (quot n 2)
             left (sort comp-fn (subvec v 0 mid))
             right (sort comp-fn (subvec v mid n))]
         (ec-merge comp-fn left right))))))

(defmacro cond-> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))

(defmacro cond->> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))


(ns ec.lang)

(ns ec.lang)
(defn disj
  ([s] s)
  ([s k] (if (nil? s) nil (set (remove #(= % k) s))))
  ([s k & ks] (reduce disj (disj s k) ks)))

(defn repeat
  ([x] (lazy-seq (cons x (repeat x))))
  ([n x] (loop [i 0 acc []] (if (< i n) (recur (inc i) (conj acc x)) (seq acc)))))

;; Override BEAM-specific `core/name` and `core/namespace` so keyword/symbol
;; extraction matches Clojure/Enchant Native `(str :k) => ":k"` semantics
;; identically in both tree-walked code and Tier-0 `vm.rs` (`Op::Name`).
(ns core)
(defn name [x]
  (if (string? x)
    x
    (let [raw (str x)
          s (if (and (keyword? x) (ec.str/starts-with? raw ":"))
              (ec.str/slice raw 1)
              raw)
          parts (ec.str/split s "/")]
      (if (> (count parts) 1) (second parts) s))))

(defn namespace [x]
  (when-not (string? x)
    (let [raw (str x)
          s (if (and (keyword? x) (ec.str/starts-with? raw ":"))
              (ec.str/slice raw 1)
              raw)
          parts (ec.str/split s "/")]
      (when (> (count parts) 1) (first parts)))))

;; Pure-Enchant `get-in` using a local missing-value sentinel (compiles 100% to vm.rs bytecode).
(defn get-in
  ([m ks] (get-in m ks nil))
  ([m ks not-found]
   (let [kv (vec ks)
         n (count kv)]
     (loop [i 0 cur m]
       (if (>= i n)
         cur
         (let [k (nth kv i)
               v (get cur k :__enchant_get_in_missing__)]
           (if (= v :__enchant_get_in_missing__)
             not-found
             (recur (+ i 1) v))))))))
