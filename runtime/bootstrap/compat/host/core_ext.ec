;; Core Enchant host extensions (`ec.core`, `ec.io.path`, `clojure.edn`)

;; Enchant-Native Stdlib Extensions & Legacy BEAM/Elixir Compatibility Layer
;;
;; Architecture:
;;   * The native Rust kernel (`src/host_ec.rs`) exposes ONLY minimal,
;;     capability-shaped Enchant primitives (`ec.sys/*`, `ec.io.files/*`, `ec.str/*`,
;;     `ec.re/*`, `ec.data.json/*`, `ec.io.crypto/*`, `ec.core.time/*`, `ec.table/*`,
;;     `ec.system.process/*`, `ec.io.net/*`).
;;   * Path manipulation (`ec.io.path`), reactive actor servers (`proc.server`,
;;     `proc.bus`, `proc.reg`), and legacy BEAM/Elixir host module adapters
;;     live right here in pure Enchant (`.ec`).

;; ============================================================================
;; 1. Core Enchant Extensions (loaded into root/core namespace)
;; ============================================================================

(ns ^:native ec.core)

(defn seq-map [f xs] (map f xs))
(defn seq-filter [f xs] (filter f xs))
(defn map-get ([m k] (get m k)) ([m k d] (get m k d)))
(defn map-merge [a b] (merge a b))
(defn map-keys [m] (keys m))
(defn seq-sort ([xs] (sort xs)) ([f xs] (sort f xs)))
(defn boolean [x] (if x true false))
(defn pos? [n]
  (if (number? n)
    (> n 0)
    (throw (ex-info "pos? requires a number" {:value n}))))
(defn neg? [n]
  (if (number? n)
    (< n 0)
    (throw (ex-info "neg? requires a number" {:value n}))))
(defn zero? [n]
  (if (number? n)
    (== n 0)
    (throw (ex-info "zero? requires a number" {:value n}))))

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
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) c more))))
  ([f d1 d2 d3]
   (fn
     ([a b c] (f (if (nil? a) d1 a) (if (nil? b) d2 b) (if (nil? c) d3 c)))
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) (if (nil? c) d3 c) more)))))

(defn re-pattern [s] (ec.re/compile s))
(defn re-matcher [re s]
  (ec.val/with-raw-meta
    (atom {:re re :s (str s) :matches (vec (ec.re/scan re (str s))) :idx -1 :last nil})
    {:__ec_re_matcher true}))
(defn re-groups [m]
  (let [st (swap! m identity)
        last (:last st)]
    (if (nil? last)
      (throw (ex-info "IllegalStateException: No match found" {}))
      (if (= 1 (count last)) (first last) last))))
(defn re-find
  ([m]
   (let [st (swap! m (fn [cur]
                       (let [next-i (inc (:idx cur))
                             ms (:matches cur)]
                         (if (< next-i (count ms))
                           (assoc cur :idx next-i :last (nth ms next-i))
                           (assoc cur :idx next-i :last nil)))))
         last (:last st)]
     (when last
       (if (= 1 (count last)) (first last) last))))
  ([re s]
   (let [m (ec.re/find re s)]
     (when m
       (if (= 1 (count m)) (first m) m)))))
(defn re-matches [re s]
  (let [m (ec.re/find-full re s)]
    (when m
      (if (= 1 (count m)) (first m) m))))
(defn re-seq [re s]
  (let [rows (ec.re/scan re s)]
    (mapv (fn [m] (if (= 1 (count m)) (first m) m)) rows)))

(defn set [coll]
  (if (nil? coll)
    #{}
    (into #{} coll)))

(defn empty [coll]
  (let [m (meta coll)
        base (cond
               (nil? coll) nil
               (:__ec_queue (ec.val/raw-meta coll)) clojure.lang.PersistentQueue/EMPTY
               (ec.coll/sorted-map? coll) (ec.coll/sorted-map-raw [] (ec.coll/sorted-cmp coll))
               (ec.coll/sorted-set? coll) (ec.coll/sorted-set-raw [] (ec.coll/sorted-cmp coll))
               (list? coll) (list)
               (seq? coll) (list)
               (vector? coll) []
               (set? coll) #{}
               (map? coll) {}
               :else nil)]
    (if (and (some? base) (some? m))
      (with-meta base m)
      base)))

(defn not-empty [x]
  (when (seq x) x))

(defn map-entry? [x]
  (and (vector? x) (= 2 (count x))))

(defn uuid [s]
  {:__type :uuid :value (str s)})

(defn uuid? [x]
  (and (map? x) (= :uuid (:__type x))))

(defn array [& xs]
  (vec xs))

(defn char [x]
  (cond
    (int? x) x
    (and (string? x) (= 1 (count x))) (first (ec.str/codepoints x))
    :else (throw (ex-info "char: cannot coerce" {:value x}))))

(defn byte [x] (int x))
(defn short [x] (int x))
(defn float [x] (double x))

(defn into-array
  ([aseq] (vec aseq))
  ([_type aseq] (vec aseq)))

(defn create-struct [& keys]
  {:__struct_keys (vec keys)})

(defmacro defstruct [name & keys]
  `(def ~name (create-struct ~@keys)))

(defn struct [s & vals]
  (let [ks (:__struct_keys s)]
    (reduce (fn [m i]
              (assoc m (nth ks i) (if (< i (count vals)) (nth vals i) nil)))
            {}
            (range (count ks)))))

(defn struct-map [s & inits]
  (let [base (struct s)]
    (if (empty? inits)
      base
      (apply assoc base inits))))

(defn accessor [_s key]
  (fn [m] (get m key)))

(defn make-hierarchy []
  {:parents {} :descendants {} :ancestors {}})

(def global-hierarchy (make-hierarchy))

(defn parents
  ([tag] (parents global-hierarchy tag))
  ([h tag] (not-empty (get (:parents h) tag))))

(defn ancestors
  ([tag] (ancestors global-hierarchy tag))
  ([h tag] (not-empty (get (:ancestors h) tag))))

(defn descendants
  ([tag] (descendants global-hierarchy tag))
  ([h tag] (not-empty (get (:descendants h) tag))))

(defn derive
  ([tag parent]
   (ec.var/alter-root #'global-hierarchy derive tag parent)
   nil)
  ([h tag parent]
   (when (= tag parent)
     (throw (ex-info "Assert failed: (not= tag parent)" {:tag tag})))
   (when (contains? (get (:ancestors h) parent) tag)
     (throw (ex-info (str "Cyclic derivation: " parent " has " tag " as ancestor")
                     {:tag tag :parent parent})))
   (let [tp (:parents h)
         td (:descendants h)
         ta (:ancestors h)
         tf (fn [m source sources target targets]
              (reduce (fn [ret k]
                        (assoc ret k (reduce conj (get ret k #{}) (cons target (get targets target)))))
                      m
                      (cons source (get sources source))))]
     (if (contains? (get tp tag) parent)
       h
       {:parents (assoc tp tag (conj (get tp tag #{}) parent))
        :ancestors (tf ta tag td parent ta)
        :descendants (tf td parent ta tag td)}))))

(defn underive
  ([tag parent]
   (ec.var/alter-root #'global-hierarchy underive tag parent)
   nil)
  ([h tag parent]
   (let [tp (:parents h)
         cur (get tp tag)]
     (if (contains? cur parent)
       (let [new-parents (let [s (disj cur parent)]
                           (if (empty? s) (dissoc tp tag) (assoc tp tag s)))]
         (reduce (fn [acc [k ps]]
                   (reduce (fn [a p] (derive a k p)) acc ps))
                 (make-hierarchy)
                 new-parents))
       h))))

(defn isa?
  ([child parent] (isa? global-hierarchy child parent))
  ([h child parent]
   (or (= child parent)
       (contains? (get (:ancestors h) child) parent)
       (and (vector? child)
            (vector? parent)
            (= (count child) (count parent))
            (every? true? (map (fn [c p] (isa? h c p)) child parent))))))

(defn ok
  ([st] [:ok st])
  ([st extra] [:ok st extra]))

(defn reply
  ([val st] [:reply val st])
  ([val st extra] [:reply val st extra]))

(defn noreply
  ([st] [:noreply st])
  ([st extra] [:noreply st extra]))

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

(defmacro some-> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro some->> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro if-some
  ([bindings then] (list 'if-some bindings then nil))
  ([bindings then else]
   (let [form (first bindings)
         tst (second bindings)
         tmp (gensym "some")]
     (list 'let [tmp tst]
       (list 'if (list 'nil? tmp)
         else
         (list 'let [form tmp] then))))))

(defmacro when-some [bindings & body]
  (let [form (first bindings)
        tst (second bindings)
        tmp (gensym "some")]
    (list 'let [tmp tst]
      (list 'when (list 'some? tmp)
        (list* 'let [form tmp] body)))))

;; ============================================================================
;; 2. Pure Enchant Path Library (`ec.io.path/*`)
;; ============================================================================

(ns ec.io.path)

(defn- strip-trailing-slash [s]
  (if (and (> (count s) 1) (ec.str/ends-with? s "/"))
    (recur (ec.str/subs s 0 (dec (count s))))
    s))

(defn join
  ([parts]
   (if (or (vector? parts) (seq? parts))
     (apply join parts)
     (str parts)))
  ([a b]
   (let [sa (str a) sb (str b)]
     (cond
       (empty? sb) sa
       (ec.str/starts-with? sb "/") sb
       (empty? sa) sb
       (ec.str/ends-with? sa "/") (str sa sb)
       :else (str sa "/" sb))))
  ([a b & more]
   (reduce join (join a b) more)))

(defn basename [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (if (nil? idx) s (ec.str/subs s (inc idx)))))))

(defn dirname [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (cond
          (nil? idx) "."
          (= idx 0) "/"
          :else (ec.str/subs s 0 idx))))))

(defn rootname
  ([p]
   (let [s (str p)
         slash (ec.str/last-index-of s "/")
         dot (ec.str/last-index-of s ".")]
     (if (and (some? dot)
              (or (nil? slash) (> dot (inc slash)))
              (> dot 0))
       (ec.str/subs s 0 dot)
       s)))
  ([p ext]
   (let [s (str p) e (str ext)]
     (if (ec.str/ends-with? s e)
       (ec.str/subs s 0 (- (count s) (count e)))
       s))))

(defn expand
  ([p] (ec.io.files/expand-path p))
  ([p base] (ec.io.files/expand-path p base)))

(defn wildcard [pat]
  (ec.io.files/glob pat))

;; ============================================================================
;; 3. Enchant-Native Actor Server, Reactive Bus & Client Registry
;;    (`proc.server`, `proc.bus`, `proc.reg` backed directly by `ec.system.process/*`)
;; ============================================================================

(ns ec.core)
(def start proc.server/start)
(def start-link proc.server/start-link)
(def call proc.server/call)
(def cast proc.server/cast)
(def stop proc.server/stop)
(def ok proc.server/ok)
(def reply proc.server/reply)
(def noreply proc.server/noreply)

;; ============================================================================
;; 4. Thin Pure-Enchant Legacy BEAM/Elixir Compatibility Adapters
;; ============================================================================

(ns clojure.edn)
(defn- resolve-tagged [val readers default-fn]
  (cond
    (tagged-literal? val)
    (let [tag (:tag val)
          form (resolve-tagged (:form val) readers default-fn)
          rf (or (get readers tag)
                 (get default-data-readers tag))]
      (cond
        rf (rf form)
        default-fn (default-fn tag form)
        :else (throw (ex-info (str "No reader function for tag " tag) {:tag tag :form form}))))
    (vector? val)
    (let [m (meta val)
          res (mapv #(resolve-tagged % readers default-fn) val)]
      (if m (with-meta res m) res))
    (list? val)
    (let [m (meta val)
          res (apply list (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))
    (set? val)
    (let [m (meta val)
          res (into (empty val) (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))
    (map? val)
    (let [m (meta val)
          res (reduce (fn [acc [k v]]
                        (assoc acc
                               (resolve-tagged k readers default-fn)
                               (resolve-tagged v readers default-fn)))
                      (empty val)
                      val)]
      (if m (with-meta res m) res))
    :else val))

(defn read-string
  ([s] (read-string {} s))
  ([opts s]
   (let [eof (get opts :eof nil)
         readers (get opts :readers)
         default-fn (get opts :default)]
     (if (or (nil? s) (= "" (ec.str/trim (str s))))
       eof
       (let [prev-readers *data-readers*
             prev-default *default-data-reader-fn*]
         (try
           (when (map? readers)
             (set! ec.core/*data-readers* (merge prev-readers readers)))
           (when default-fn
             (set! ec.core/*default-data-reader-fn* default-fn))
           (let [raw (ec.edn/read-string (str s))]
             (if (or (map? readers) default-fn)
               (resolve-tagged raw (or readers {}) default-fn)
               raw))
           (finally
             (set! ec.core/*data-readers* prev-readers)
             (set! ec.core/*default-data-reader-fn* prev-default))))))))

(defn read
  ([stream] (read {} stream))
  ([opts stream] (read-string opts (if (string? stream) stream (str stream)))))

(defn- quote-edn-str [s]
  (str "\""
       (-> s
           (ec.str/replace "\\" "\\\\")
           (ec.str/replace "\"" "\\\"")
           (ec.str/replace "\n" "\\n")
           (ec.str/replace "\r" "\\r")
           (ec.str/replace "\t" "\\t"))
       "\""))

(defn- write-edn-val [v depth]
  (when (> depth 256)
    (throw (ex-info "EDN data exceeds maximum nesting depth (256)" {:depth depth})))
  (let [sub (fn [x] (write-edn-val x (inc depth)))
        join-with (fn [sep xs]
                    (loop [s (seq xs) out []]
                      (if s
                        (recur (next s) (if (empty? out) (conj out (first s)) (conj (conj out sep) (first s))))
                        (apply str out))))]
    (cond
      (nil? v) "nil"
      (true? v) "true"
      (false? v) "false"
      (string? v) (quote-edn-str v)
      (or (number? v) (keyword? v) (symbol? v)) (pr-str v)
      (inst? v) (pr-str v)
      (uuid? v) (pr-str v)
      (tagged-literal? v) (str "#" (:tag v) " " (sub (:form v)))
      (vector? v) (str "[" (join-with " " (mapv sub v)) "]")
      (list? v) (str "(" (join-with " " (mapv sub v)) ")")
      (set? v) (str "#{" (join-with " " (sort (mapv sub v))) "}")
      (map? v) (str "{" (join-with ", " (sort (mapv (fn [[k val]] (str (sub k) " " (sub val))) v))) "}")
      :else (pr-str v))))

(ns ec.core)
(defn keyword
  ;; As in Clojure and the tier's Op::Keyword: a keyword stays, a string or
  ;; symbol names one, anything else is nil.
  ([x]
   (cond
     (keyword? x) x
     (symbol? x) (ec.str/to-keyword (str x))
     (string? x) (ec.str/to-keyword x)
     :else nil))
  ([ns-part nm]
   (if (nil? ns-part)
     (keyword nm)
     (ec.str/to-keyword (str (name ns-part) "/" (name nm))))))

(ns ec.core)
(defn sorted-map? [x] (ec.coll/sorted-map? x))
(defn sorted-set? [x] (ec.coll/sorted-set? x))
(defn sorted-dissoc [m k] (ec.map/dissoc m k))
(defn coll? [x] (or (vector? x) (list? x) (seq? x) (map? x) (set? x)))
(defn sequential? [x] (or (vector? x) (list? x) (seq? x)))
(defn associative? [x] (or (map? x) (vector? x)))
(defn counted? [x] (or (vector? x) (map? x) (set? x) (string? x) (tuple? x)))
(defn ifn? [x] (or (fn? x) (keyword? x) (map? x) (set? x) (vector? x)))
(defn char? [x] (int? x))
(defn bytes? [_] false)
(defn double [x] (if (float? x) x (+ 0.0 x)))
(defn int [x] (ec.core.numbers/truncate x))
(defn long [x] (ec.core.numbers/truncate x))

(ns ec.core)
(defn name [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (if (some? idx) (ec.str/subs raw (inc idx)) raw)))

(defn namespace [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (when (some? idx) (ec.str/subs raw 0 idx))))

(ns ec.core)
(defn compare [a b] (ec.core/native-compare a b))

(defn sort
  ([coll] (ec.core/native-sort coll))
  ([comp-fn coll] (ec.core/native-sort comp-fn coll)))

(defn sort-by
  ([keyfn coll] (ec.core/native-sort-by keyfn coll))
  ([keyfn cmp coll] (ec.core/native-sort-by keyfn cmp coll)))

(ns ec.core)
(defn disj
  ([s]
   (when-not (or (nil? s) (set? s))
     (throw (ex-info "ClassCastException: disj requires a set or nil" {:value s})))
   s)
  ([s k]
   (cond
     (nil? s) nil
     (not (set? s))
     (throw (ex-info "ClassCastException: disj requires a set or nil" {:value s}))
     (ec.coll/sorted-set? s)
     (let [cmp (ec.coll/sorted-cmp s)
           m (meta s)
           cmp-fn (or cmp compare)
           kept (vec (remove (fn [x] (zero? (let [r (cmp-fn x k)]
                                              (cond
                                                (boolean? r) (if r -1 (if (cmp-fn k x) 1 0))
                                                :else r))))
                             s))
           res (ec.coll/sorted-set-raw kept cmp)]
       (if m (with-meta res m) res))
     :else
     (let [m (meta s)
           res (set (remove #(= % k) s))]
       (if m (with-meta res m) res))))
  ([s k & ks] (reduce disj (disj s k) ks)))

(ns ec.core)
(defn repeat
  ([x] (lazy-seq (cons x (repeat x))))
  ([n x]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc x))))))
(defn repeatedly
  ([f] (lazy-seq (cons (f) (repeatedly f))))
  ([n f]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc (f)))))))

(ns ec.core)
(defn hash-map [& kvs]
  (if (empty? kvs) {} (apply assoc {} kvs)))
(defn hash-set [& xs] (set xs))

(ns ec.core)
(defmacro defnative [crate & sigs]
  (cons 'do
    (map (fn [sig]
           (let [fn-name (first sig)
                 sn (str fn-name)]
             (list 'defn fn-name '[& args]
                   (list 'throw (list 'ex-info (str "native crate " crate "/" fn-name " not linked") {:crate crate :fn sn})))))
         sigs)))

(ns ec.core)
(defn take-while [pred coll]
  (loop [xs (seq coll) acc []]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs) (conj acc (first xs)))
      (apply list acc))))

(defn drop-while [pred coll]
  (loop [xs (seq coll)]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs))
      (or xs '()))))

(defn take-last [n coll]
  (let [v (vec (or coll []))
        cnt (count v)
        start (max 0 (- cnt (max 0 n)))]
    (apply list (subvec v start cnt))))

(defn drop-last
  ([coll] (drop-last 1 coll))
  ([n coll]
   (let [v (vec (or coll []))
         cnt (count v)
         end (max 0 (- cnt (max 0 n)))]
     (apply list (subvec v 0 end)))))

(defn not-any? [pred coll] (not (some pred coll)))

;; ============================================================================
;; 9. Wave 2b — Reader, Erlang Calendar & Global `defserver` Dispatch
;; ============================================================================

(ns ec.core)
(defmacro defserver [name & clauses]
  (list* 'proc.server/defserver name clauses))

(ns ec.core)
(defn symbol
  ([x]
   (cond
     (symbol? x) x
     (keyword? x) (ec.str/to-symbol (name x))
     :else (ec.str/to-symbol (str x))))
  ([ns-part nm]
   (if (or (nil? ns-part) (= "" ns-part))
     (ec.str/to-symbol (str nm))
     (ec.str/to-symbol (str (name ns-part) "/" (name nm))))))

(ns ec.core)
(defn subvec
  ([v start] (ec.vec/subvec v start))
  ([v start end] (ec.vec/subvec v start end)))

(ns clojure.edn)
(defn read-string-all [s] (ec.edn/read-string-all s))
(defn write-string [v] (write-edn-val v 0))

(ns core)
(defn sorted-map-of [entries] (into {} entries))
(defn sorted-set-of [xs] (set xs))

(ns ec.core)
(defn tree-seq [branch? children root]
  (if (branch? root)
    (cons root (mapcat (fn [c] (tree-seq branch? children c)) (children root)))
    (list root)))

(ns ec.core)
;; `==` is handled by native exact numeric equality (`numeric_eq`).

;; OTP 27 `:json` module adapter (`:json/decode`, `:json/encode`).

(ns ec.core)
(defn dorun
  ([coll] (loop [s (seq coll)] (when s (recur (next s)))) nil)
  ([n coll] (loop [i n s (seq coll)] (when (and (> i 0) s) (recur (dec i) (next s)))) nil))
(defn doall
  ([coll] (dorun coll) coll)
  ([n coll] (dorun n coll) coll))

(ns core)
(defn second [xs] (first (next xs)))
(defn every? [pred coll] (ec.core/every? pred coll))
(defn not-every? [pred coll] (not (ec.core/every? pred coll)))

(ns ec.core)
(defn not-every? [pred coll] (not (ec.core/every? pred coll)))

(ns core)
(defn list
  ([] '())
  ([x] (cons x '()))
  ([x y] (cons x (cons y '())))
  ([x y & zs] (cons x (cons y (or zs '())))))

(ns core)
(def *command-line-args* (let [a (ec.sys/argv)] (when (seq a) (apply list a))))
