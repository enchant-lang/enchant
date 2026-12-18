;; Clojure numeric tower, parsers, portable math & core compatibility

(ns Long)
(def MAX_VALUE 9223372036854775807)
(def MIN_VALUE -9223372036854775808)

(ns Double)
(def MAX_VALUE 1.7976931348623157E308)
(def MIN_VALUE 4.9E-324)
(def MAX_EXPONENT 1023)
(def MIN_EXPONENT -1022)
(def POSITIVE_INFINITY ##Inf)
(def NEGATIVE_INFINITY ##-Inf)
(def NaN ##NaN)
(defn isNaN [x] (and (float? x) (not (= x x))))
(defn isInfinite [x] (and (float? x) (or (= x ##Inf) (= x ##-Inf))))
(defn compare [a b]
  (let [fa (if (float? a) a (+ 0.0 a))
        fb (if (float? b) b (+ 0.0 b))
        na (isNaN fa)
        nb (isNaN fb)]
    (cond
      (and na nb) 0
      na 1
      nb -1
      (< fa fb) -1
      (> fa fb) 1
      :else
      ;; Distinguish -0.0 vs +0.0 via IEEE-754 sign bit
      (let [ba (ec.float/to-bits fa)
            bb (ec.float/to-bits fb)]
        (cond
          (= ba bb) 0
          (< ba bb) -1
          :else 1)))))

(ns UUID)
(defn randomUUID []
  (let [hex "0123456789abcdef"
        bs (ec.io.crypto/rand-bytes 16)
        byte-hex (fn [idx]
                   (let [b (ec.data.bytes/at bs idx)
                         b (cond
                             (= idx 6) (bit-or (bit-and b 0x0f) 0x40)
                             (= idx 8) (bit-or (bit-and b 0x3f) 0x80)
                             :else b)]
                     (str (ec.str/subs hex (bit-shift-right b 4) (inc (bit-shift-right b 4)))
                          (ec.str/subs hex (bit-and b 0x0f) (inc (bit-and b 0x0f))))))]
    (uuid (str (byte-hex 0) (byte-hex 1) (byte-hex 2) (byte-hex 3) "-"
               (byte-hex 4) (byte-hex 5) "-"
               (byte-hex 6) (byte-hex 7) "-"
               (byte-hex 8) (byte-hex 9) "-"
               (byte-hex 10) (byte-hex 11) (byte-hex 12) (byte-hex 13) (byte-hex 14) (byte-hex 15)))))

(ns core)

(defn NaN? [x]
  (and (float? x) (not (= x x))))

(defn infinite? [x]
  (and (float? x) (or (= x ##Inf) (= x ##-Inf))))

(defn rational? [x]
  (or (integer? x) (ratio? x) (decimal? x)))

(defn rationalize [x]
  (cond
    (integer? x) x
    (ratio? x) x
    (decimal? x) (/ (bigint (ec.float/from-f64-exact-ratio (double x))) 1)
    (float? x) (ec.float/from-f64-exact-ratio x)
    :else (throw (ex-info (str "cannot rationalize " x) {:value x}))))

(defn nat-int? [x] (and (integer? x) (>= x 0)))
(defn pos-int? [x] (and (integer? x) (> x 0)))
(defn neg-int? [x] (and (integer? x) (< x 0)))

(defn even? [n]
  (if (integer? n)
    (= 0 (rem n 2))
    (throw (ex-info "even? requires an integer" {:value n}))))

(defn odd? [n]
  (if (integer? n)
    (not (= 0 (rem n 2)))
    (throw (ex-info "odd? requires an integer" {:value n}))))

(defn abs [x]
  (if (number? x)
    (if (< x 0) (- x) x)
    (throw (ex-info "abs requires a number" {:value x}))))

(defn max
  ([x] x)
  ([x y]
   (when-not (and (number? x) (number? y))
     (throw (ex-info "max requires numbers" {:x x :y y})))
   (cond
     (or (NaN? x) (NaN? y)) ##NaN
     (> x y) x
     :else y))
  ([x y & more]
   (reduce max (max x y) more)))

(defn min
  ([x] x)
  ([x y]
   (when-not (and (number? x) (number? y))
     (throw (ex-info "min requires numbers" {:x x :y y})))
   (cond
     (or (NaN? x) (NaN? y)) ##NaN
     (< x y) x
     :else y))
  ([x y & more]
   (reduce min (min x y) more)))

(def +' +)
(def -' -)
(def *' *)
(def inc' inc)
(def dec' dec)

(defn .toString [x]
  (if (and (map? x) (= :uuid (:__type x)))
    (:value x)
    (str x)))

(defn parse-long [s]
  (when-not (string? s)
    (throw (ex-info "parse-long requires a string" {:value s})))
  (when (ec.re/find #"^[+-]?[0-9]+$" s)
    (let [neg? (ec.str/starts-with? s "-")
          digits (if (or neg? (ec.str/starts-with? s "+"))
                   (ec.str/subs s 1)
                   s)
          n (bigint digits)
          signed (if neg? (- n) n)]
      (when (and (>= signed Long/MIN_VALUE) (<= signed Long/MAX_VALUE))
        signed))))

(defn parse-double [s]
  (when-not (string? s)
    (throw (ex-info "parse-double requires a string" {:value s})))
  (let [t (ec.str/trim s)]
    (cond
      (or (= t "") (not (= t s))) nil
      (or (= s "Infinity") (= s "+Infinity")) ##Inf
      (= s "-Infinity") ##-Inf
      (or (= s "NaN") (= s "+NaN") (= s "-NaN")) ##NaN
      (ec.re/find #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$" s)
      (ec.str/parse-double-raw s)
      :else nil)))

(defn parse-boolean [s]
  (when-not (string? s)
    (throw (ex-info "parse-boolean requires a string" {:value s})))
  (cond
    (= s "true") true
    (= s "false") false
    :else nil))

(defn parse-uuid [s]
  (when-not (string? s)
    (throw (ex-info "parse-uuid requires a string" {:value s})))
  (when (ec.re/find #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$" s)
    (uuid s)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Sorted Collections, Metadata-Preserving Core Ops & Tagged Readers
;; ---------------------------------------------------------------------------

(defn comparator [pred]
  (fn [x y]
    (cond
      (pred x y) -1
      (pred y x) 1
      :else 0)))

(defn sorted-map [& keyvals]
  (when (odd? (count keyvals))
    (throw (ex-info "sorted-map requires an even number of arguments" {:count (count keyvals)})))
  (loop [m (ec.coll/sorted-map-raw [] nil)
         xs (seq keyvals)]
    (if xs
      (recur (assoc m (first xs) (second xs)) (nnext xs))
      m)))

(defn sorted-map-by [cmp & keyvals]
  (when (odd? (count keyvals))
    (throw (ex-info "sorted-map-by requires an even number of arguments" {:count (count keyvals)})))
  (loop [m (ec.coll/sorted-map-raw [] cmp)
         xs (seq keyvals)]
    (if xs
      (recur (assoc m (first xs) (second xs)) (nnext xs))
      m)))

(defn sorted-set [& keys]
  (reduce conj (ec.coll/sorted-set-raw [] nil) keys))

(defn sorted-set-by [cmp & keys]
  (reduce conj (ec.coll/sorted-set-raw [] cmp) keys))

(defn rseq [rev]
  (when (seq rev)
    (reverse rev)))

(defn- cmp-num [cmp a b]
  (let [r (cmp a b)]
    (if (boolean? r)
      (if r -1 (if (cmp b a) 1 0))
      r)))

(defn- subseq-test-pred [cmp test key]
  (cond
    (= test >)  (fn [k] (>  (cmp-num cmp k key) 0))
    (= test >=) (fn [k] (>= (cmp-num cmp k key) 0))
    (= test <)  (fn [k] (<  (cmp-num cmp k key) 0))
    (= test <=) (fn [k] (<= (cmp-num cmp k key) 0))
    :else (throw (ex-info "subseq/rsubseq test must be one of >, >=, <, <=" {:test test}))))

(defn subseq
  ([sc test key]
   (let [cmp (or (ec.coll/sorted-cmp sc) compare)
         pred (subseq-test-pred cmp test key)
         kfn (if (ec.coll/sorted-map? sc) first identity)
         res (filter (fn [entry] (pred (kfn entry))) (seq sc))]
     (when (seq res) res)))
  ([sc start-test start-key end-test end-key]
   (let [cmp (or (ec.coll/sorted-cmp sc) compare)
         p1 (subseq-test-pred cmp start-test start-key)
         p2 (subseq-test-pred cmp end-test end-key)
         kfn (if (ec.coll/sorted-map? sc) first identity)
         res (filter (fn [entry] (let [k (kfn entry)] (and (p1 k) (p2 k)))) (seq sc))]
     (when (seq res) res))))

(defn rsubseq
  ([sc test key]
   (when-let [s (subseq sc test key)]
     (reverse s)))
  ([sc start-test start-key end-test end-key]
   (when-let [s (subseq sc start-test start-key end-test end-key)]
     (reverse s))))

(defn transient? [x]
  (boolean (:__ec_transient (ec.val/raw-meta x))))

(defn- queue? [x]
  (boolean (:__ec_queue (ec.val/raw-meta x))))

(defn- transient-check [t]
  (if (transient? t)
    (let [st (swap! t identity)]
      (if (:editable? st)
        st
        (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {}))))
    nil))

(defn find [m k]
  (let [m (if (transient? m) (:val (transient-check m)) m)]
    (cond
      (nil? m) nil
      (map? m) (when (contains? m k) [k (get m k)])
      (vector? m) (when (and (int? k) (>= k 0) (< k (count m))) [k (nth m k)])
      :else nil)))

(defn select-keys [m ks]
  (let [meta-m (meta m)
        res (reduce (fn [acc k]
                      (if (contains? m k) (assoc acc k (get m k)) acc))
                    {} ks)]
    (if meta-m (with-meta res meta-m) res)))

(defn merge [& maps]
  (when (some identity maps)
    (reduce (fn [acc m]
              (cond
                (nil? m) acc
                (nil? acc) m
                :else (conj acc m)))
            nil maps)))

(defn merge-with [f & maps]
  (when (some identity maps)
    (reduce (fn [acc m]
              (cond
                (nil? m) acc
                (nil? acc) m
                :else
                (reduce (fn [a e]
                          (let [k (key e) v (val e)]
                            (if (contains? a k)
                              (assoc a k (f (get a k) v))
                              (assoc a k v))))
                        acc (seq m))))
            nil maps)))

(defn peek [coll]
  (cond
    (nil? coll) nil
    (queue? coll) (first coll)
    (sorted? coll)
    (throw (ex-info "peek: not supported on sorted collections" {:coll coll}))
    (vector? coll) (when (pos? (count coll)) (nth coll (dec (count coll))))
    (list? coll) (first coll)
    (seq? coll) (first coll)
    :else (throw (ex-info "peek: unsupported collection" {:coll coll}))))

(defn pop [coll]
  (cond
    (nil? coll) nil
    (queue? coll)
    (if (empty? coll)
      coll
      (ec.val/with-raw-meta (subvec coll 1) (ec.val/raw-meta coll)))
    (sorted? coll)
    (throw (ex-info "pop: not supported on sorted collections" {:coll coll}))
    (not (or (vector? coll) (list? coll)))
    (throw (ex-info "ClassCastException: pop requires a vector or list" {:coll coll}))
    (empty? coll)
    (throw (ex-info (if (vector? coll) "Can't pop empty vector" "Can't pop empty list") {}))
    (vector? coll)
    (let [m (meta coll)
          res (subvec coll 0 (dec (count coll)))]
      (if m (with-meta res m) res))
    :else
    (let [m (meta coll)
          res (rest coll)]
      (if m (with-meta res m) res))))

(defn get-in
  ([m ks] (get-in m ks nil))
  ([m ks not-found]
   (when-not (or (nil? ks) (sequential? ks))
     (throw (ex-info "IllegalArgumentException: get-in requires sequential keys" {:ks ks})))
   (loop [sentinel :__ec_get_in_not_found__
          m m
          ks (seq ks)]
     (if ks
       (let [m (get m (first ks) sentinel)]
         (if (= sentinel m)
           not-found
           (recur sentinel m (next ks))))
       m))))

(defn transient [coll]
  (when-not (or (vector? coll) (map? coll) (set? coll))
    (throw (ex-info "ClassCastException: collection cannot be made transient" {:coll coll})))
  (ec.val/with-raw-meta (atom {:val coll :editable? true}) {:__ec_transient true}))

(defn persistent! [t]
  (if (transient? t)
    (let [[old _] (swap-vals! t (fn [st]
                                  (when-not (:editable? st)
                                    (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {})))
                                  (assoc st :editable? false)))]
      (:val old))
    t))

(defn- transient-mutate! [t f]
  (if (transient? t)
    (do
      (swap! t (fn [st]
                 (when-not (:editable? st)
                   (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {})))
                 (let [cur (:val st)
                       m (meta cur)
                       nxt (f cur)
                       nxt (if (and (some? m) (nil? (meta nxt))) (with-meta nxt m) nxt)]
                   (assoc st :val nxt))))
      t)
    (f t)))

(defn conj!
  ([] (transient []))
  ([coll] coll)
  ([coll x] (transient-mutate! coll (fn [c] (conj c x))))
  ([coll x & xs] (transient-mutate! coll (fn [c] (apply conj c x xs)))))

(defn assoc!
  ([coll k v] (transient-mutate! coll (fn [c] (assoc c k v))))
  ([coll k v & kvs] (transient-mutate! coll (fn [c] (apply assoc c k v kvs)))))

(defn dissoc!
  ([coll] coll)
  ([coll k] (transient-mutate! coll (fn [c] (dissoc c k))))
  ([coll k & ks] (transient-mutate! coll (fn [c] (apply dissoc c k ks)))))

(defn disj!
  ([coll] coll)
  ([coll k] (transient-mutate! coll (fn [c] (disj c k))))
  ([coll k & ks] (transient-mutate! coll (fn [c] (apply disj c k ks)))))

(defn pop! [coll]
  (transient-mutate! coll (fn [c]
                            (when (empty? c)
                              (throw (ex-info "IllegalStateException: Can't pop empty vector" {})))
                            (pop c))))

(defn replace [smap coll]
  (if (vector? coll)
    (let [m (meta coll)
          res (mapv (fn [x] (if (contains? smap x) (get smap x) x)) coll)]
      (if m (with-meta res m) res))
    (map (fn [x] (if (contains? smap x) (get smap x) x)) coll)))

(defn vary-meta [obj f & args]
  (with-meta obj (apply f (meta obj) args)))

(defn tagged-literal [tag form]
  {:__type :tagged-literal :tag tag :form form})

(defn tagged-literal? [x]
  (and (map? x) (= :tagged-literal (:__type x))))

(defn inst? [x]
  (and (map? x) (= :inst (:__type x))))

(defn inst-ms [x]
  (cond
    (inst? x) (:ms x)
    (int? x) x
    :else (throw (ex-info "inst-ms requires an instant" {:value x}))))

;; ---------------------------------------------------------------------------
;; Pure-Enchant clojure.instant (RFC-3339 parser + calendar validator)
;; ---------------------------------------------------------------------------

(ns clojure.instant)

(defn- leap-year? [y]
  (and (zero? (mod y 4))
       (or (not (zero? (mod y 100)))
           (zero? (mod y 400)))))

(defn- days-in-month [y m]
  (cond
    (= m 2) (if (leap-year? y) 29 28)
    (or (= m 4) (= m 6) (= m 9) (= m 11)) 30
    :else 31))

(defn- days-from-civil [y m d]
  (let [yr (if (<= m 2) (dec y) y)
        era (quot (if (>= yr 0) yr (- yr 399)) 400)
        yoe (- yr (* era 400))
        doy (+ (quot (+ (* 153 (+ m (if (> m 2) -3 9))) 2) 5) (dec d))
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (+ (* era 146097) doe -719468)))

(defn- parse-int-opt [s default]
  (if (or (nil? s) (= s ""))
    default
    (parse-long s)))

(defn- parse-frac-nanos [frac]
  (if (or (nil? frac) (= frac ""))
    0
    (let [n (count frac)
          padded (cond
                   (> n 9) (ec.str/subs frac 0 9)
                   (< n 9) (str frac (apply str (repeat (- 9 n) "0")))
                   :else frac)]
      (parse-long padded))))

(defn validated [new-instant]
  (fn [years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes]
    (when-not (and (<= 1 months 12))
      (throw (ex-info (str "Invalid month: " months) {:month months})))
    (when-not (<= 1 days (days-in-month years months))
      (throw (ex-info (str "Invalid day " days " for " years "-" months) {:year years :month months :day days})))
    (when-not (<= 0 hours 23)
      (throw (ex-info (str "Invalid hour: " hours) {:hour hours})))
    (when-not (<= 0 minutes 59)
      (throw (ex-info (str "Invalid minute: " minutes) {:minute minutes})))
    (when-not (<= 0 seconds 60)
      (throw (ex-info (str "Invalid second: " seconds) {:second seconds})))
    (when-not (<= 0 offset-hours 23)
      (throw (ex-info (str "Invalid offset hour: " offset-hours) {:offset-hours offset-hours})))
    (when-not (<= 0 offset-minutes 59)
      (throw (ex-info (str "Invalid offset minute: " offset-minutes) {:offset-minutes offset-minutes})))
    (new-instant years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes)))

(def ^:private timestamp-re
  #"^(\d\d\d\d)(?:-(\d\d)(?:-(\d\d)(?:[Tt ](\d\d):(\d\d)(?::(\d\d)(?:\.(\d+))?)?(?:[Zz]|([+-])(\d\d):(\d\d))?)?)?)?$")

(defn parse-timestamp [new-instant cs]
  (when-not (string? cs)
    (throw (ex-info "parse-timestamp requires a string" {:value cs})))
  (let [m (ec.re/find timestamp-re cs)]
    (when-not m
      (throw (ex-info (str "Unrecognized date/time syntax: " cs) {:value cs})))
    (let [years (parse-long (nth m 1 nil))
          months (parse-int-opt (nth m 2 nil) 1)
          days (parse-int-opt (nth m 3 nil) 1)
          hours (parse-int-opt (nth m 4 nil) 0)
          minutes (parse-int-opt (nth m 5 nil) 0)
          seconds (parse-int-opt (nth m 6 nil) 0)
          nanos (parse-frac-nanos (nth m 7 nil))
          sign-str (nth m 8 nil)
          offset-sign (if (= sign-str "-") -1 1)
          offset-hours (parse-int-opt (nth m 9 nil) 0)
          offset-minutes (parse-int-opt (nth m 10 nil) 0)]
      (new-instant years months days hours minutes seconds nanos offset-sign offset-hours offset-minutes))))

(defn- construct-instant [years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes]
  (let [offset-secs (* offset-sign (+ (* offset-hours 3600) (* offset-minutes 60)))
        epoch-secs (+ (* (days-from-civil years months days) 86400)
                      (* hours 3600)
                      (* minutes 60)
                      seconds
                      (- offset-secs))
        ms (+ (* epoch-secs 1000) (quot nanoseconds 1000000))]
    {:__type :inst :ms ms :nanos nanoseconds}))

(def read-instant-date
  (let [f (validated construct-instant)]
    (fn [cs] (parse-timestamp f cs))))

(def read-instant-calendar read-instant-date)
(def read-instant-timestamp read-instant-date)

(ns ec.core)
(defn class [x]
  (cond
    (nil? x) nil
    (boolean? x) :ec/Boolean
    (int? x) :ec/Long
    (float? x) :ec/Double
    (ratio? x) :ec/Ratio
    (decimal? x) :ec/BigDecimal
    (string? x) :ec/String
    (keyword? x) :ec/Keyword
    (symbol? x) :ec/Symbol
    (vector? x) :ec/PersistentVector
    (list? x) :ec/PersistentList
    (ec.coll/sorted-map? x) :ec/PersistentTreeMap
    (ec.coll/sorted-set? x) :ec/PersistentTreeSet
    (inst? x) :ec/Instant
    (uuid? x) :ec/UUID
    (tagged-literal? x) :ec/TaggedLiteral
    (map? x) :ec/PersistentHashMap
    (set? x) :ec/PersistentHashSet
    (fn? x) :ec/Fn
    (seq? x) :ec/LazySeq
    :else :ec/Object))

(defn array-map [& keyvals]
  (apply hash-map keyvals))

(def default-data-readers
  {'inst clojure.instant/read-instant-date
   'uuid (fn [s]
           (or (parse-uuid s)
               (throw (ex-info (str "Invalid UUID string: " s) {:value s}))))})
(def *data-readers* {})
(def *default-data-reader-fn* nil)

;; ---------------------------------------------------------------------------
;; Pure-Enchant Volatiles (zero extra Rust types — tagged atom handles)
;; ---------------------------------------------------------------------------
(defn volatile! [val]
  (ec.val/with-raw-meta (atom val) {:__ec_volatile true}))

(defn volatile? [x]
  (boolean (:__ec_volatile (ec.val/raw-meta x))))

(defn vreset! [vol newval]
  (when-not (volatile? vol)
    (throw (ex-info "vreset! requires a volatile" {:value vol})))
  (reset! vol newval))

(defn vswap! [vol f & args]
  (when-not (volatile? vol)
    (throw (ex-info "vswap! requires a volatile" {:value vol})))
  (apply swap! vol f args))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Tap System (add-tap / remove-tap / tap> / tap->)
;; ---------------------------------------------------------------------------
(def ^:private __ec_tapset (atom #{}))

(defn add-tap [f]
  (when (ifn? f)
    (swap! __ec_tapset conj f))
  nil)

(defn remove-tap [f]
  (swap! __ec_tapset disj f)
  nil)

(defn tap> [x]
  (doseq [f @__ec_tapset]
    (try (f x) (catch _ nil)))
  true)

(defn tap-> [x]
  (tap> x)
  x)

;; ---------------------------------------------------------------------------
;; Pure-Enchant Option A Hybrid Lazy Engine (`ec.core.lazy`)
;; ---------------------------------------------------------------------------

(ns ec.core.lazy)

(defn range
  ([end] (range 0 end 1))
  ([start end] (range start end 1))
  ([start end step]
   (cond
     (zero? step)
     (if (= start end)
       ()
       (letfn [(rep [x] (lazy-seq (cons x (rep x))))]
         (rep start)))
     (pos? step)
     (letfn [(go [cur]
               (lazy-seq
                 (when (< cur end)
                   (cons cur (go (+ cur step))))))]
       (go start))
     :else
     (letfn [(go [cur]
               (lazy-seq
                 (when (> cur end)
                   (cons cur (go (+ cur step))))))]
       (go start)))))

(defn concat
  ([] (lazy-seq nil))
  ([x] (lazy-seq x))
  ([x y]
   (lazy-seq
     (let [s (seq x)]
       (if s
         (cons (first s) (concat (rest s) y))
         (seq y)))))
  ([x y & zs]
   (letfn [(cat-all [xys zs]
             (lazy-seq
               (let [s (seq xys)]
                 (if s
                   (cons (first s) (cat-all (rest s) zs))
                   (when zs
                     (cat-all (first zs) (next zs)))))))]
     (cat-all (concat x y) zs))))

(defn map
  ([f coll]
   (lazy-seq
     (when-let [s (seq coll)]
       (cons (f (first s)) (map f (rest s))))))
  ([f c1 c2]
   (lazy-seq
     (let [s1 (seq c1) s2 (seq c2)]
       (when (and s1 s2)
         (cons (f (first s1) (first s2))
               (map f (rest s1) (rest s2)))))))
  ([f c1 c2 c3]
   (lazy-seq
     (let [s1 (seq c1) s2 (seq c2) s3 (seq c3)]
       (when (and s1 s2 s3)
         (cons (f (first s1) (first s2) (first s3))
               (map f (rest s1) (rest s2) (rest s3)))))))
  ([f c1 c2 c3 & colls]
   (letfn [(step [cs]
             (lazy-seq
               (let [ss (ec.core/mapv seq cs)]
                 (when (every? identity ss)
                   (cons (apply f (ec.core/mapv first ss))
                         (step (ec.core/mapv rest ss)))))))]
     (step (cons c1 (cons c2 (cons c3 colls)))))))

(defn filter [pred coll]
  (lazy-seq
    (loop [s (seq coll)]
      (when s
        (let [f (first s) r (rest s)]
          (if (pred f)
            (cons f (filter pred r))
            (recur (seq r))))))))

(defn keep [f coll]
  (lazy-seq
    (loop [s (seq coll)]
      (when s
        (let [v (f (first s)) r (rest s)]
          (if (nil? v)
            (recur (seq r))
            (cons v (keep f r))))))))

(defn take [n coll]
  (lazy-seq
    (when (pos? n)
      (when-let [s (seq coll)]
        (cons (first s) (take (dec n) (rest s)))))))

(defn drop [n coll]
  (lazy-seq
    (loop [i n s (seq coll)]
      (if (and (pos? i) s)
        (recur (dec i) (next s))
        s))))

(defn eduction-reduce
  ([f ed]
   (eduction-reduce f (f) ed))
  ([f init ed]
   (let [xf (apply comp (:xforms ed))
         ;; Complete inner stateful transducers without double-completing outer `f`.
         no-complete-f (fn
                         ([] (f))
                         ([acc] acc)
                         ([acc x] (f acc x)))
         step-fn (xf no-complete-f)
         acc (reduce step-fn init (:coll ed))]
     (step-fn acc))))

(defn eduction-seq [ed]
  (let [xf (apply comp (:xforms ed))
        out (transduce xf conj [] (:coll ed))]
    (seq out)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Lazy Seqs, Lazy `for`/`doseq`, and Full Clojure Transducers
;; ---------------------------------------------------------------------------

(ns ec.core)

(defn realized? [x]
  (ec.val/realized? x))

(defmacro lazy-cat [& colls]
  `(ec.core.lazy/concat ~@(map (fn [c] (list 'lazy-seq c)) colls)))

(defn- parse-for-groups [seq-exprs]
  (when (odd? (count seq-exprs))
    (throw (ex-info "for/doseq requires an even number of forms in binding vector" {:forms seq-exprs})))
  (loop [xs (seq seq-exprs)
         groups []]
    (if (nil? xs)
      groups
      (let [k (first xs)
            v (second xs)
            nxt (nnext xs)]
        (cond
          (or (= k :let) (= k :when) (= k :while))
          (if (empty? groups)
            (throw (ex-info (str "for/doseq modifier " k " must follow a binding") {:forms seq-exprs}))
            (let [idx (dec (count groups))
                  last-g (nth groups idx)]
              (recur nxt (assoc groups idx (update last-g :mods conj [k v])))))
          :else
          (recur nxt (conj groups {:bind k :expr v :mods []})))))))

(defn- emit-for-mods [mods step-sym rest-sym inner-form]
  (if (empty? mods)
    inner-form
    (let [[mk mv] (first mods)
          cont (emit-for-mods (subvec mods 1) step-sym rest-sym inner-form)]
      (cond
        (= mk :let)   `(let ~mv ~cont)
        (= mk :when)  `(if ~mv ~cont (~step-sym ~rest-sym))
        (= mk :while) `(when ~mv ~cont)
        :else cont))))

(defn- emit-for-groups [groups body-expr]
  (let [g (first groups)
        more (next groups)
        step-sym (gensym "for_step_")
        s-sym (gensym "for_s_")
        r-sym (gensym "for_r_")
        inner (if more
                `(ec.core.lazy/concat ~(emit-for-groups more body-expr) (~step-sym ~r-sym))
                `(cons ~body-expr (~step-sym ~r-sym)))
        wrapped (emit-for-mods (:mods g) step-sym r-sym inner)]
    `((fn ~step-sym [~s-sym]
        (lazy-seq
          (when-let [~s-sym (seq ~s-sym)]
            (let [~(:bind g) (first ~s-sym)
                  ~r-sym (rest ~s-sym)]
              ~wrapped))))
      ~(:expr g))))

(defmacro for [seq-exprs body-expr]
  (let [groups (parse-for-groups seq-exprs)]
    (if (empty? groups)
      `(list ~body-expr)
      (emit-for-groups groups body-expr))))

(defn- emit-doseq-mods [mods rest-sym inner-form]
  (if (empty? mods)
    inner-form
    (let [[mk mv] (first mods)
          cont (emit-doseq-mods (subvec mods 1) rest-sym inner-form)]
      (cond
        (= mk :let)   `(let ~mv ~cont)
        (= mk :when)  `(if ~mv ~cont (recur (seq ~rest-sym)))
        (= mk :while) `(when ~mv ~cont)
        :else cont))))

(defn- emit-doseq-groups [groups body]
  (let [g (first groups)
        more (next groups)
        s-sym (gensym "doseq_s_")
        r-sym (gensym "doseq_r_")
        inner (if more
                `(do ~(emit-doseq-groups more body) (recur (seq ~r-sym)))
                `(do ~@body (recur (seq ~r-sym))))
        wrapped (emit-doseq-mods (:mods g) r-sym inner)]
    `(loop [~s-sym (seq ~(:expr g))]
       (when ~s-sym
         (let [~(:bind g) (first ~s-sym)
               ~r-sym (rest ~s-sym)]
           ~wrapped)))))

(defmacro doseq [seq-exprs & body]
  (let [groups (parse-for-groups seq-exprs)]
    (if (empty? groups)
      `(do ~@body nil)
      (emit-doseq-groups groups body))))

;; Option A hybrid lazy sequence combinators + complete transducer arities
(defn- preserving-reduced [rf]
  (fn [a b]
    (let [ret (rf a b)]
      (if (reduced? ret)
        (reduced ret)
        ret))))

(defn completing
  ([f] (completing f identity))
  ([f cf]
   (fn
     ([] (f))
     ([x] (cf x))
     ([x y] (f x y)))))

(defn cat [rf]
  (let [rrf (preserving-reduced rf)]
    (fn
      ([] (rf))
      ([result] (rf result))
      ([result input]
       (reduce rrf result input)))))

(defn halt-when
  ([pred] (halt-when pred nil))
  ([pred retf]
   (fn [rf]
     (fn
       ([] (rf))
       ([result]
        (if (and (map? result) (contains? result ::halt))
          (::halt result)
          (rf result)))
       ([result input]
        (if (pred input)
          (reduced {::halt (if retf (retf (rf result) input) input)})
          (rf result input)))))))

(defn eduction [& xforms-and-coll]
  (when (empty? xforms-and-coll)
    (throw (ex-info "eduction requires at least a collection" {})))
  {:__type :eduction
   :xforms (vec (butlast xforms-and-coll))
   :coll (last xforms-and-coll)})

(defn remove
  ([pred] (filter (complement pred)))
  ([pred coll] (filter (complement pred) coll)))

(defn take-while
  ([pred]
   (fn [rf]
     (fn
       ([] (rf))
       ([result] (rf result))
       ([result input]
        (if (pred input)
          (rf result input)
          (ensure-reduced result))))))
  ([pred coll]
   (if (ec.val/lazy-seq? coll)
     (letfn [(step [s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (when (pred (first s))
                     (cons (first s) (step (rest s)))))))]
       (step coll))
     (loop [s (seq coll) acc []]
       (if (and s (pred (first s)))
         (recur (next s) (conj acc (first s)))
         (apply list acc))))))

(defn drop-while
  ([pred]
   (fn [rf]
     (let [dv (volatile! true)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [drop? @dv]
            (if (and drop? (pred input))
              result
              (do
                (vreset! dv nil)
                (rf result input)))))))))
  ([pred coll]
   (letfn [(step [s]
             (let [s (seq s)]
               (if (and s (pred (first s)))
                 (recur (rest s))
                 s)))]
     (if (ec.val/lazy-seq? coll)
       (lazy-seq (step coll))
       (or (step coll) ())))))

(defn take-nth
  ([n]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [i (vswap! iv inc)]
            (if (or (<= n 0) (zero? (rem i n)))
              (rf result input)
              result)))))))
  ([n coll]
   (if (<= n 0)
     (if (seq coll) (repeat (first coll)) ())
     (letfn [(step [s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (cons (first s) (step (drop n s))))))]
       (if (ec.val/lazy-seq? coll)
         (step coll)
         (loop [s (seq coll) acc []]
           (if s
             (recur (seq (drop n s)) (conj acc (first s)))
             (apply list acc))))))))

(defn mapcat
  ([f] (comp (map f) cat))
  ([f & colls]
   (let [mapped (apply map f colls)]
     (if (some (fn [c] (ec.val/lazy-seq? c)) colls)
       (letfn [(step [s]
                 (lazy-seq
                   (when-let [s (seq s)]
                     (ec.core.lazy/concat (first s) (step (rest s))))))]
         (step mapped))
       (apply concat mapped)))))

(defn map-indexed
  ([f]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (rf result (f (vswap! iv inc) input)))))))
  ([f coll]
   ;; letfn owns an atom for recursive calls. Eager inputs never use it.
   (if (ec.val/lazy-seq? coll)
     (letfn [(step [idx s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (cons (f idx (first s)) (step (inc idx) (rest s))))))]
       (step 0 coll))
     (loop [idx 0 s (seq coll) acc []]
       (if s
         (recur (inc idx) (next s) (conj acc (f idx (first s))))
         (apply list acc))))))

(defn keep-indexed
  ([f]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [v (f (vswap! iv inc) input)]
            (if (nil? v)
              result
              (rf result v))))))))
  ([f coll]
   ;; letfn owns an atom for recursive calls. Eager inputs never use it.
   (if (ec.val/lazy-seq? coll)
     (letfn [(step [idx s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (let [v (f idx (first s))]
                     (if (nil? v)
                       (step (inc idx) (rest s))
                       (cons v (step (inc idx) (rest s))))))))]
       (step 0 coll))
     (loop [idx 0 s (seq coll) acc []]
       (if s
         (let [v (f idx (first s))]
           (recur (inc idx) (next s) (if (nil? v) acc (conj acc v))))
         (apply list acc))))))

(defn distinct
  ([]
   (fn [rf]
     (let [seen (volatile! #{})]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (if (contains? @seen input)
            result
            (do
              (vswap! seen conj input)
              (rf result input))))))))
  ([coll]
   (letfn [(step [xs seen]
             (lazy-seq
               (loop [s (seq xs)]
                 (when s
                   (let [f (first s)]
                     (if (contains? seen f)
                       (recur (next s))
                       (cons f (step (rest s) (conj seen f)))))))))]
     (step coll #{}))))

(defn dedupe
  ([]
   (fn [rf]
     (let [pv (volatile! ::none)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [prior @pv]
            (vreset! pv input)
            (if (= prior input)
              result
              (rf result input))))))))
  ([coll]
   (letfn [(step [xs prior]
             (lazy-seq
               (loop [s (seq xs)]
                 (when s
                   (let [f (first s)]
                     (if (= prior f)
                       (recur (next s))
                       (cons f (step (rest s) f))))))))]
     (if (ec.val/lazy-seq? coll)
       (step coll ::none)
       (loop [s (seq coll) prior ::none acc []]
         (if s
           (let [f (first s)]
             (if (= prior f)
               (recur (next s) f acc)
               (recur (next s) f (conj acc f))))
           (apply list acc)))))))

(defn nthrest [coll n]
  (loop [n n xs coll]
    (let [s (seq xs)]
      (if (and (pos? n) s)
        (recur (dec n) (rest s))
        xs))))

(defn interleave
  ([] ())
  ([c1] (if (ec.val/lazy-seq? c1) (lazy-seq c1) (seq c1)))
  ([c1 c2]
   (letfn [(step [a b]
             (lazy-seq
               (let [s1 (seq a) s2 (seq b)]
                 (when (and s1 s2)
                   (cons (first s1) (cons (first s2) (step (rest s1) (rest s2))))))))]
     (if (or (ec.val/lazy-seq? c1) (ec.val/lazy-seq? c2))
       (step c1 c2)
       (loop [s1 (seq c1) s2 (seq c2) acc []]
         (if (and s1 s2)
           (recur (next s1) (next s2) (conj (conj acc (first s1)) (first s2)))
           (apply list acc))))))
  ([c1 c2 & colls]
   (letfn [(step [cs]
             (lazy-seq
               (let [ss (mapv seq cs)]
                 (when (every? identity ss)
                   (ec.core.lazy/concat (mapv first ss) (step (mapv rest ss)))))))]
     (step (cons c1 (cons c2 colls))))))

(defn interpose
  ([sep]
   (fn [rf]
     (let [started (volatile! false)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (if @started
            (let [sepr (rf result sep)]
              (if (reduced? sepr)
                sepr
                (rf sepr input)))
            (do
              (vreset! started true)
              (rf result input))))))))
  ([sep coll]
   (if (ec.val/lazy-seq? coll)
     (drop 1 (interleave (repeat sep) coll))
     (loop [s (seq coll) acc []]
       (if s
         (recur (next s) (if (empty? acc) (conj acc (first s)) (conj (conj acc sep) (first s))))
         (apply list acc))))))

(defn partition
  ([n coll] (partition n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (doall (take n s))]
                   (when (= n (count p))
                     (cons p (go (drop step s))))))))]
     (go coll)))
  ([n step pad coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (doall (take n s))]
                   (if (= n (count p))
                     (cons p (go (drop step s)))
                     (list (take n (concat p pad))))))))]
     (go coll))))

(defn partition-all
  ([n]
   (fn [rf]
     (let [a (volatile! [])]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [v (vswap! a conj input)]
            (if (= n (count v))
              (do (vreset! a [])
                  (rf result v))
              result)))))))
  ([n coll] (partition-all n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [seg (doall (take n s))]
                   (cons seg (go (nthrest s step)))))))]
     (go coll))))

(defn partition-by
  ([f]
   (fn [rf]
     (let [a (volatile! [])
           pv (volatile! ::none)]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [pval @pv
                val (f input)]
            (vreset! pv val)
            (if (or (= pval ::none) (= val pval))
              (do (vswap! a conj input) result)
              (let [v @a]
                (vreset! a [])
                (let [ret (rf result v)]
                  (when-not (reduced? ret)
                    (vswap! a conj input))
                  ret)))))))))
  ([f coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [fst (first s)
                       fv (f fst)
                       run (cons fst (take-while #(= fv (f %)) (next s)))]
                   (cons run (lazy-seq (go (drop (count run) s))))))))]
     (go coll))))

(defn replace
  ([smap]
   (map #(if (contains? smap %) (get smap %) %)))
  ([smap coll]
   (if (vector? coll)
     (let [m (meta coll)
           res (mapv (fn [x] (if (contains? smap x) (get smap x) x)) coll)]
       (if m (with-meta res m) res))
     (map (fn [x] (if (contains? smap x) (get smap x) x)) coll))))

(defn random-sample
  ([prob]
   (filter (fn [_] (< (ec.rand/float) prob))))
  ([prob coll]
   (filter (fn [_] (< (ec.rand/float) prob)) coll)))

(defn sequence
  ([coll]
   (if (seq? coll)
     coll
     (or (seq coll) ())))
  ([xform coll]
   (let [step-fn (xform conj)]
     (if (ec.val/lazy-seq? coll)
       (letfn [(drive [s]
                 (lazy-seq
                   (if-let [s (seq s)]
                     (let [buf (step-fn [] (first s))]
                       (if (reduced? buf)
                         (let [done (step-fn (unreduced buf))]
                           (seq done))
                         (ec.core.lazy/concat buf (drive (rest s)))))
                     (seq (step-fn [])))))]
         (or (drive coll) ()))
       (apply list (transduce xform conj [] coll)))))
  ([xform coll & colls]
   (let [all-colls (cons coll colls)
         step-fn (xform conj)]
     (letfn [(drive [cs]
               (lazy-seq
                 (let [ss (mapv seq cs)]
                   (if (every? identity ss)
                     (let [buf (apply step-fn [] (mapv first ss))]
                       (if (reduced? buf)
                         (seq (step-fn (unreduced buf)))
                         (ec.core.lazy/concat buf (drive (mapv rest ss)))))
                     (seq (step-fn []))))))]
       (or (drive all-colls) ())))))

(defn cycle [coll]
  (when (seq coll)
    (letfn [(go [s]
              (lazy-seq
                (if-let [s (seq s)]
                  (cons (first s) (go (rest s)))
                  (go coll))))]
      (go coll))))

(defn zipmap [keys vals]
  (loop [m {}
         ks (seq keys)
         vs (seq vals)]
    (if (and ks vs)
      (recur (assoc m (first ks) (first vs)) (next ks) (next vs))
      m)))

(defn not-every? [pred coll]
  (not (every? pred coll)))

(defn not-any? [pred coll]
  (not (some pred coll)))

(defn run! [proc coll]
  (reduce (fn [_ x] (proc x)) nil coll)
  nil)

(defn to-array [coll]
  (vec coll))

(defn object-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) nil))
     (vec size-or-seq))))

(defn long-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0))
     (mapv long size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv long (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0)))
     (vec (repeat (int size) (long init-val-or-seq))))))

(defn int-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0))
     (mapv int size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv int (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0)))
     (vec (repeat (int size) (int init-val-or-seq))))))

(defn double-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0.0))
     (mapv double size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv double (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0.0)))
     (vec (repeat (int size) (double init-val-or-seq))))))

(defn float-array
  ([size-or-seq] (double-array size-or-seq))
  ([size init-val-or-seq] (double-array size init-val-or-seq)))

(defn byte-array
  ([size-or-seq] (int-array size-or-seq))
  ([size init-val-or-seq] (int-array size init-val-or-seq)))

(defn char-array
  ([size-or-seq] (int-array size-or-seq))
  ([size init-val-or-seq] (int-array size init-val-or-seq)))

(defn into-array
  ([aseq] (vec aseq))
  ([_type aseq] (vec aseq)))

(defn vector-of
  ([_t] [])
  ([_t & xs] (vec xs)))

(defn- make-plain-ex [type-sym msg cause]
  {:__ec_plain_ex true
   :__ec_ex_type type-sym
   :message msg
   :cause cause
   :trace []})

(defn Exception.
  ([] (make-plain-ex 'java.lang.Exception nil nil))
  ([msg] (make-plain-ex 'java.lang.Exception (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Exception (when (some? msg) (str msg)) cause)))

(defn RuntimeException.
  ([] (make-plain-ex 'java.lang.RuntimeException nil nil))
  ([msg] (make-plain-ex 'java.lang.RuntimeException (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.RuntimeException (when (some? msg) (str msg)) cause)))

(defn Throwable.
  ([] (make-plain-ex 'java.lang.Throwable nil nil))
  ([msg] (make-plain-ex 'java.lang.Throwable (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Throwable (when (some? msg) (str msg)) cause)))

(defn Error.
  ([] (make-plain-ex 'java.lang.Error nil nil))
  ([msg] (make-plain-ex 'java.lang.Error (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Error (when (some? msg) (str msg)) cause)))

(defn IllegalArgumentException.
  ([] (make-plain-ex 'java.lang.IllegalArgumentException nil nil))
  ([msg] (make-plain-ex 'java.lang.IllegalArgumentException (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.IllegalArgumentException (when (some? msg) (str msg)) cause)))

(defn IndexOutOfBoundsException.
  ([] (make-plain-ex 'java.lang.IndexOutOfBoundsException "IndexOutOfBoundsException" nil))
  ([msg] (make-plain-ex 'java.lang.IndexOutOfBoundsException (when (some? msg) (str msg)) nil)))

(defn .getMessage [e] (ex-message e))
(defn .getData [e] (ex-data e))
(defn .getCause [e] (ex-cause e))
(defn .setStackTrace [_e _arr] nil)
(def StackTraceElement :StackTraceElement)

(defn Throwable->map [t]
  (let [chain (loop [cur t acc []]
                (if (nil? cur)
                  acc
                  (recur (ex-cause cur) (conj acc cur))))
        via (mapv (fn [ex]
                    (let [base {:type (or (:__ec_ex_type ex) 'java.lang.Throwable)
                                :message (ex-message ex)}
                          d (ex-data ex)]
                      (if (some? d) (assoc base :data d) base)))
                  chain)
        root-ex (last chain)
        cause-msg (when root-ex (ex-message root-ex))
        top-data (some ex-data (reverse chain))
        res {:via via
             :trace (or (:trace t) [])}]
    (cond-> res
      (some? cause-msg) (assoc :cause cause-msg)
      (some? top-data) (assoc :data top-data))))

(defn java.util.Date.
  ([] {:__type :inst :ms (ec.core.time/unix-now :millisecond)})
  ([ms] {:__type :inst :ms (int ms)}))

(defn Object. []
  {:__type :object :id (gensym "obj_")})

(defn Integer. [x]
  (if (string? x) (parse-long x) (int x)))

(defn StringBuilder.
  ([] "")
  ([x] (str x)))

(defn StringBuffer.
  ([] "")
  ([x] (str x)))

(defn HashSet.
  ([] #{})
  ([coll] (set coll)))

(ns Integer)
(def TYPE :int)

(ns Long)
(def TYPE :long)

(ns Float)
(def TYPE :float)
(def POSITIVE_INFINITY ##Inf)
(def NEGATIVE_INFINITY ##-Inf)
(def NaN ##NaN)

(ns Double)
(def TYPE :double)

(ns Byte)
(def TYPE :byte)

(ns Character)
(def TYPE :char)

(ns Math)
(defn abs [x] (if (< x 0) (- x) x))
(defn sqrt [x] (ec.math/sqrt (double x)))
(defn floor [x] (ec.math/floor (double x)))
(defn ceil [x] (ec.math/ceil (double x)))
(defn rint [x] (ec.math/rint (double x)))
(defn pow [a b] (ec.math/pow (double a) (double b)))
(defn round
  "Java `Math/round`: nearest long, ties toward positive infinity."
  [x]
  (let [d (double x)]
    (cond
      (== d ##Inf) 9223372036854775807
      (== d ##-Inf) -9223372036854775808
      (not (== d d)) 0
      :else (long (ec.math/floor (+ d 0.5))))))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Delays, Promises, Futures (meta-tagged atoms)
;; ---------------------------------------------------------------------------

(ns ec.core)

(defn delay? [x]
  (boolean (:__ec_delay (ec.val/raw-meta x))))

(defn make-delay [thunk]
  (ec.val/with-raw-meta (atom {:status :pending :thunk thunk}) {:__ec_delay true}))

(defmacro delay [& body]
  `(ec.core/make-delay (fn [] ~@body)))

(defn- atom-deref-raw [a]
  ;; Read underlying atom state directly via swap! identity (bypasses delay deref hook)
  (swap! a identity))

(defn force [x]
  (if (delay? x)
    (let [st (atom-deref-raw x)]
      (cond
        (= :ok (:status st)) (:val st)
        (= :error (:status st)) (throw (:err st))
        :else
        (try
          (let [v ((:thunk st))]
            (reset! x {:status :ok :val v})
            v)
          (catch e
            (reset! x {:status :error :err e})
            (throw e)))))
    x))

(defn promise []
  (ec.val/with-raw-meta (atom {:delivered? false :val nil}) {:__ec_promise true}))

(defn promise? [x]
  (boolean (:__ec_promise (ec.val/raw-meta x))))

(defn deliver [p val]
  (when (promise? p)
    (let [prev (atom-deref-raw p)]
      (when-not (:delivered? prev)
        (reset! p {:delivered? true :val val})
        p))))

(defn deref-promise
  ([p]
   (let [st (atom-deref-raw p)]
     (if (:delivered? st)
       (:val st)
       nil)))
  ([p _timeout-ms timeout-val]
   (let [st (atom-deref-raw p)]
     (if (:delivered? st)
       (:val st)
       timeout-val))))

(defn future-call [f]
  (let [d (make-delay f)]
    ;; Eagerly force on native single-shot or memoized delay
    (try (force d) (catch _ nil))
    d))

(defmacro future [& body]
  `(ec.core/future-call (fn [] ~@body)))

(defn future? [x]
  (delay? x))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Vars, Dynamic `binding`, `with-redefs`, `with-local-vars`
;; ---------------------------------------------------------------------------
(defn var? [x]
  (boolean (or (:__ec_var (ec.val/raw-meta x))
               (:__ec_local_var (ec.val/raw-meta x)))))

(defn var-get [v]
  (deref v))

(defn var-set [v val]
  (if (:__ec_local_var (ec.val/raw-meta v))
    (reset! v val)
    (ec.var/alter-root v (fn [_] val))))

(defn alter-var-root [v f & args]
  (apply ec.var/alter-root v f args))

(defn with-bindings* [binding-map f & args]
  (ec.var/push-bindings binding-map)
  (try
    (apply f args)
    (finally
      (ec.var/pop-bindings))))

(defmacro with-bindings [binding-map & body]
  `(ec.core/with-bindings* ~binding-map (fn [] ~@body)))

(defmacro binding [bindings & body]
  (let [pairs (partition 2 bindings)
        bmap (reduce (fn [m [sym expr]]
                       (assoc m `(var ~sym) expr))
                     {}
                     pairs)]
    `(ec.core/with-bindings* ~bmap (fn [] ~@body))))

(defn with-redefs-fn [binding-map func]
  (let [entries (vec binding-map)
        olds (mapv (fn [[v _]] [v (ec.var/get-root v)]) entries)]
    (try
      (doseq [[v nv] entries]
        (ec.var/alter-root v (fn [_] nv)))
      (func)
      (finally
        (doseq [[v ov] olds]
          (ec.var/alter-root v (fn [_] ov)))))))

(defmacro with-redefs [bindings & body]
  (let [pairs (partition 2 bindings)
        bmap (reduce (fn [m [sym expr]]
                       (assoc m `(var ~sym) expr))
                     {}
                     pairs)]
    `(ec.core/with-redefs-fn ~bmap (fn [] ~@body))))

(defmacro with-local-vars [name-vals-vec & body]
  (let [pairs (partition 2 name-vals-vec)
        let-binds (vec (mapcat (fn [[sym init]]
                                 [sym `(ec.val/with-raw-meta (atom ~init) {:__ec_local_var true})])
                               pairs))]
    `(let ~let-binds ~@body)))

(defn ns-publics [ns]
  (ec.var/ns-publics (if (symbol? ns) (name ns) (str ns))))

(defmacro while [test & body]
  `(loop []
     (when ~test
       ~@body
       (recur))))

(defn .comparator [c]
  (ec.coll/sorted-cmp c))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Full Clojure Multimethods (zero new Rust types)
;; ---------------------------------------------------------------------------

(ns ec.core.dispatch)

(defn- get-hierarchy [st]
  (let [h (:hierarchy st)]
    (cond
      (nil? h) ec.core/global-hierarchy
      (ec.core/var? h) (deref h)
      (atom? h) @h
      (map? h) h
      :else ec.core/global-hierarchy)))

(defn- prefers-pair? [h pref-table x y]
  (let [x-prefs (get pref-table x)]
    (or (and x-prefs (contains? x-prefs y))
        (some (fn [p] (ec.core/isa? h y p)) x-prefs)
        (some (fn [anc] (prefers-pair? h pref-table anc y))
              (ec.core/parents h x)))))

(defn- dominates? [h pref-table x y]
  (or (prefers-pair? h pref-table x y)
      (ec.core/isa? h x y)))

(defn- find-best-method [st dval]
  (let [mt (:methods st)
        pref (:prefers st)
        h (get-hierarchy st)]
    (if (contains? mt dval)
      (get mt dval)
      (let [matches (filter (fn [[k _]] (ec.core/isa? h dval k)) mt)]
        (cond
          (empty? matches)
          (get mt (:default st))

          (= 1 (count matches))
          (second (first matches))

          :else
          (let [best (reduce
                       (fn [best-entry cand]
                         (let [bk (first best-entry)
                               ck (first cand)]
                           (cond
                             (nil? best-entry) cand
                             (dominates? h pref ck bk) cand
                             :else best-entry)))
                       nil
                       matches)
                bk (first best)
                ambiguous (some (fn [[ck _]]
                                  (and (not= ck bk)
                                       (not (dominates? h pref bk ck))))
                                matches)]
            (if ambiguous
              (throw (ex-info
                       (str "IllegalArgumentException: Multiple methods in multimethod '"
                            (:name st) "' match dispatch value: " dval)
                       {:multi (:name st) :dispatch-val dval}))
              (second best))))))))

(defn make-multi [name dispatch-fn default-val hierarchy]
  (let [state (atom {:name name
                     :dispatch-fn dispatch-fn
                     :default default-val
                     :hierarchy hierarchy
                     :methods {}
                     :prefers {}})
        caller (fn [& args]
                 (let [st @state
                       dval (apply (:dispatch-fn st) args)
                       mfn (find-best-method st dval)]
                   (if mfn
                     (apply mfn args)
                     (throw (ex-info
                              (str "IllegalArgumentException: No method in multimethod '"
                                   (:name st) "' for dispatch value: " dval)
                              {:multi (:name st) :dispatch-val dval})))))]
    (ec.val/with-raw-meta caller {:__ec_multi state})))

(defn multi-state [mm]
  (or (:__ec_multi (ec.val/raw-meta mm))
      (throw (ex-info "Expected a multimethod" {:value mm}))))

(ns ec.core)

(defmacro defmulti [name & args]
  (let [args (if (string? (first args)) (rest args) args)
        args (if (map? (first args)) (rest args) args)
        dispatch-fn (first args)
        opts (apply hash-map (rest args))
        default-val (get opts :default :default)
        hierarchy (get opts :hierarchy nil)]
    `(def ~name (ec.core.dispatch/make-multi '~name ~dispatch-fn ~default-val ~hierarchy))))

(defmacro defmethod [multifn dispatch-val & fn-tail]
  `(do
     (swap! (ec.core.dispatch/multi-state ~multifn)
            assoc-in [:methods ~dispatch-val] (fn ~@fn-tail))
     ~multifn))

(defn remove-method [multifn dispatch-val]
  (swap! (ec.core.dispatch/multi-state multifn) update :methods dissoc dispatch-val)
  multifn)

(defn remove-all-methods [multifn]
  (swap! (ec.core.dispatch/multi-state multifn) assoc :methods {})
  multifn)

(defn prefer-method [multifn dispatch-val-x dispatch-val-y]
  (swap! (ec.core.dispatch/multi-state multifn)
         update-in [:prefers dispatch-val-x]
         (fn [s] (conj (or s #{}) dispatch-val-y)))
  multifn)

(defn prefers [multifn]
  (:prefers @(ec.core.dispatch/multi-state multifn)))

(defn methods [multifn]
  (:methods @(ec.core.dispatch/multi-state multifn)))

(defn get-method [multifn dispatch-val]
  (let [st @(ec.core.dispatch/multi-state multifn)]
    (or (get (:methods st) dispatch-val)
        (get (:methods st) (:default st)))))

;; ---------------------------------------------------------------------------
;; Pure-Enchant `extend` & `instance?`
;; ---------------------------------------------------------------------------
(defn extend [atype & proto+mmaps]
  (doseq [[proto mmap] (partition 2 proto+mmaps)]
    (ec.proto/extend-type-map atype proto mmap))
  nil)

(defn instance? [c x]
  (let [cname (cond
                (keyword? c) (name c)
                (symbol? c) (name c)
                (string? c) c
                :else (str c))
        short (let [parts (ec.str/split cname ".")]
                (last parts))
        rm (ec.val/raw-meta x)
        ec-type (:__ec_type rm)]
    (cond
      (and ec-type (= (name ec-type) short)) true
      (= short "Object") (some? x)
      (= short "Throwable") (and (map? x) (contains? x :message))
      (= short "Exception") (and (map? x) (contains? x :message))
      (= short "RuntimeException") (and (map? x) (contains? x :message))
      (= short "IllegalArgumentException") (and (map? x) (contains? x :message))
      (= short "NullPointerException") (and (map? x) (contains? x :message))
      (= short "ArithmeticException") (and (map? x) (contains? x :message))
      (= short "IndexOutOfBoundsException") (and (map? x) (contains? x :message))
      (= short "String") (string? x)
      (= short "CharSequence") (string? x)
      (= short "Number") (number? x)
      (= short "Long") (int? x)
      (= short "Integer") (int? x)
      (= short "Double") (float? x)
      (= short "Float") (float? x)
      (= short "Boolean") (boolean? x)
      (= short "Keyword") (keyword? x)
      (= short "Symbol") (symbol? x)
      (= short "Named") (or (keyword? x) (symbol? x))
      (= short "Seqable") (or (nil? x) (coll? x) (string? x) (seq? x))
      (= short "Sequential") (sequential? x)
      (= short "IPersistentVector") (vector? x)
      (= short "PersistentVector") (vector? x)
      (= short "IPersistentMap") (map? x)
      (= short "PersistentHashMap") (map? x)
      (= short "IPersistentSet") (set? x)
      (= short "PersistentHashSet") (set? x)
      (= short "PersistentTreeMap") (ec.coll/sorted-map? x)
      (= short "PersistentTreeSet") (ec.coll/sorted-set? x)
      (= short "ISeq") (seq? x)
      (= short "IFn") (ifn? x)
      (= short "IDeref") (or (atom? x) (volatile? x) (delay? x) (promise? x) (var? x))
      (= short "Var") (var? x)
      (= short "IRecord") (record? x)
      (= short "Atom") (atom? x)
      (= short "Delay") (delay? x)
      (= short "Volatile") (volatile? x)
      :else false)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Clojure 1.11 + 1.13 Core Helpers & Destructuring Engine
;; ---------------------------------------------------------------------------
(defn req! [m k]
  (if (and (map? m) (contains? m k))
    (get m k)
    (throw (ex-info (str "Key not found: " (pr-str k)) {:key k}))))

(defn assoc-some
  ([m k v]
   (if (nil? v) m (assoc m k v)))
  ([m k v & kvs]
   (let [ret (if (nil? v) m (assoc m k v))]
     (if kvs
       (recur ret (first kvs) (second kvs) (nnext kvs))
       ret))))

(defn some-vals [m]
  (when (and (map? m) (seq m))
    m))

(defn merge-deep
  ([] nil)
  ([m] m)
  ([m1 m2]
   (cond
     (nil? m1) m2
     (nil? m2) m1
     (and (map? m1) (map? m2))
     (reduce (fn [acc [k v]]
               (let [old (get acc k)]
                 (if (and (map? old) (map? v))
                   (assoc acc k (merge-deep old v))
                   (assoc acc k v))))
             m1
             m2)
     (vector? m1)
     (reduce-kv assoc m1 m2)
     (map? m1)
     (reduce-kv assoc m1 m2)
     :else m2))
  ([m1 m2 & more]
   (reduce merge-deep (merge-deep m1 m2) more)))

(defn merge-deep-with
  ([_f] nil)
  ([_f m] m)
  ([f m1 m2]
   (cond
     (nil? m1) m2
     (nil? m2) m1
     (and (map? m1) (map? m2))
     (reduce (fn [acc [k v]]
               (if (contains? acc k)
                 (let [old (get acc k)]
                   (if (and (map? old) (map? v))
                     (assoc acc k (merge-deep-with f old v))
                     (assoc acc k (f old v))))
                 (assoc acc k v)))
             m1
             m2)
     :else (f m1 m2)))
  ([f m1 m2 & more]
   (reduce (fn [a b] (merge-deep-with f a b)) (merge-deep-with f m1 m2) more)))

(defn seq-to-map-for-destructuring [s]
  (cond
    (nil? s) nil
    (map? s) s
    :else
    (let [xs (vec s)
          n (count xs)]
      (cond
        (= n 0) nil
        (= n 1) (let [x (first xs)] (if (map? x) x nil))
        (odd? n) (merge (apply hash-map (pop xs)) (peek xs))
        :else (apply hash-map xs)))))

(ns ec.core.destructure)

(defn- unwrap-quote [x]
  (if (and (seq? x) (= 2 (count x)) (= 'quote (first x)))
    (second x)
    x))

(defn- directive-info [k]
  (when (keyword? k)
    (let [nm (name k)
          ns-str (namespace k)]
      (cond
        (= nm "keys")  {:kind :keys :ns ns-str :req? false}
        (= nm "keys!") {:kind :keys :ns ns-str :req? true}
        (= nm "syms")  {:kind :syms :ns ns-str :req? false}
        (= nm "syms!") {:kind :syms :ns ns-str :req? true}
        (= nm "strs")  {:kind :strs :ns ns-str :req? false}
        (= nm "strs!") {:kind :strs :ns ns-str :req? true}
        :else nil))))

(defn- sym-for-unbound [raw]
  (cond
    (symbol? raw) (symbol (name raw))
    (keyword? raw) (symbol (name raw))
    (string? raw) (symbol raw)
    :else nil))

(defn- parse-key-vec [{:keys [kind ns req?]} v]
  (let [xs (vec v)
        amp-idx (loop [i 0]
                  (cond
                    (>= i (count xs)) nil
                    (= '& (nth xs i)) i
                    :else (recur (inc i))))
        left (if amp-idx (subvec xs 0 amp-idx) xs)
        right (if amp-idx (subvec xs (inc amp-idx)) [])
        left-entries
        (mapv (fn [it]
                (let [local (symbol (name it))
                      lkey (case kind
                             :keys (cond
                                     (keyword? it) (if (and ns (nil? (namespace it)))
                                                     (keyword ns (name it))
                                                     it)
                                     (symbol? it) (if (namespace it)
                                                    (keyword (namespace it) (name it))
                                                    (if ns (keyword ns (name it)) (keyword (name it))))
                                     :else it)
                             :syms (if (symbol? it)
                                     (if (namespace it)
                                       it
                                       (if ns (symbol ns (name it)) it))
                                     it)
                             :strs (name it))]
                  {:local local :key lkey :req? req? :bound? true}))
              left)
        right-entries
        (mapv (fn [it]
                (let [raw (unwrap-quote it)
                      lkey (if (and (= kind :keys) (keyword? raw) ns (nil? (namespace raw)))
                             (keyword ns (name raw))
                             raw)
                      usym (sym-for-unbound raw)]
                  {:local nil :key lkey :req? req? :bound? false :unbound-sym usym}))
              right)]
    (into left-entries right-entries)))

(defn- destructure-map-rec [pat raw-val parent-has-missing?]
  (let [m (cond
            (nil? raw-val) nil
            (map? raw-val) raw-val
            (or (sequential? raw-val) (seq? raw-val)) (ec.core/seq-to-map-for-destructuring raw-val)
            :else raw-val)
        as-sym (get pat :as)
        or-map (let [om (get pat :or)] (if (map? om) om {}))
        missing-sym (get pat :missing)
        select-sym (get pat :select)
        all-sym (get pat :all)
        excess-sym (get pat :excess)
        req-map (get pat :req!)
        has-missing? (contains? pat :missing)
        has-select? (contains? pat :select)
        has-all? (contains? pat :all)
        has-excess? (contains? pat :excess)

        ;; Collect all entries (scalar key directives, direct bindings, :req! bindings)
        parsed
        (reduce
          (fn [acc [k v]]
            (let [dinfo (directive-info k)]
              (cond
                dinfo
                (let [ents (parse-key-vec dinfo v)]
                  (update acc :scalars into ents))

                (and (keyword? k)
                     (contains? #{:as :or :missing :select :all :excess :req!} k))
                acc

                :else
                (let [lkey (unwrap-quote v)]
                  (if (map? k)
                    (update acc :nested conj {:pat k :key lkey :req? false :from-req? false})
                    (update acc :scalars conj {:local k :key lkey :req? false :bound? true :from-req? false}))))))
          {:scalars [] :nested []}
          pat)

        ;; Fold :req! entries
        parsed
        (if (map? req-map)
          (reduce
            (fn [acc [rk rv]]
              (let [lkey (unwrap-quote rv)]
                (if (map? rk)
                  (update acc :nested conj {:pat rk :key lkey :req? true :from-req? true})
                  (update acc :scalars conj {:local rk :key lkey :req? true :bound? true :from-req? true}))))
            parsed
            req-map)
          parsed)

        scalars (:scalars parsed)
        nested (:nested parsed)

        ;; Track keys also declared as required via scalar directives (e.g. {:keys! [a & :nest] {:keys! [x]} :nest})
        nested-key-set (set (map :key nested))
        scalar-req-keys (set (map :key (filter :req? scalars)))

        ;; Validate :or against :req! (cannot default a :req! key)
        _ (doseq [e (concat scalars nested)]
            (when (:from-req? e)
              (when (or (and (:local e) (contains? or-map (:local e)))
                        (contains? or-map (:key e)))
                (throw (ex-info "Cannot specify :or default for :req! binding" {:entry e :or or-map})))))

        ;; Validate :or when :all is present (every :or key must match a bound local or declared key)
        _ (when (and has-all? (seq or-map))
            (let [valid-or-keys
                  (reduce (fn [s e]
                            (let [s (conj s (:key e))]
                              (if (and (:bound? e) (symbol? (:local e)))
                                (conj s (:local e))
                                s)))
                          #{}
                          (concat scalars nested))]
              (doseq [[ok _] or-map]
                (when-not (contains? valid-or-keys ok)
                  (throw (ex-info (str "Invalid :or default key with :all: " (pr-str ok)) {:key ok}))))))

        ;; Process scalar entries
        scalar-res
        (reduce
          (fn [st {:keys [local key req? bound? unbound-sym]}]
            (let [has-k? (and (map? m) (contains? m key))
                  has-or-local? (and bound? (symbol? local) (contains? or-map local))
                  has-or-key? (contains? or-map key)
                  has-or? (or has-or-local? has-or-key?)
                  or-val (if has-or-local? (get or-map local) (if has-or-key? (get or-map key) nil))
                  val (if has-k? (get m key) (if has-or? or-val nil))
                  st (update st :declared conj key)
                  st (if (and unbound-sym (not bound?))
                       (update st :unbound conj unbound-sym)
                       st)
                  st (if (and req? (not has-k?) (not (contains? nested-key-set key)))
                       (update st :missing assoc key nil)
                       st)
                  st (if bound?
                       (update st :bindings conj [local val])
                       st)
                  ;; For keys that ALSO have a nested map pattern, let the nested pass handle :select/:all
                  st (if (contains? nested-key-set key)
                       st
                       (let [st (if (or has-k? has-or?)
                                  (-> st
                                      (update :sel-updates assoc key val)
                                      (cond-> (and (not has-k?) has-or?) (assoc :sel-had-or? true)))
                                  st)
                             st (if (and (not has-k?) has-or?)
                                  (-> st
                                      (update :all-updates assoc key val)
                                      (assoc :all-had-or? true))
                                  st)]
                         st))]
              st))
          {:bindings []
           :unbound #{}
           :declared #{}
           :missing {}
           :sel-updates {}
           :sel-had-or? false
           :all-updates {}
           :all-had-or? false}
          scalars)

        ;; Process nested map patterns
        final-res
        (reduce
          (fn [st {:keys [pat key req?]}]
            (let [req? (or req? (contains? scalar-req-keys key))
                  has-k? (and (map? m) (contains? m key))
                  has-or-key? (contains? or-map key)
                  sub-val (if has-k? (get m key) (if has-or-key? (get or-map key) nil))
                  sub (destructure-map-rec pat sub-val (or has-missing? parent-has-missing?))
                  st (-> st
                         (update :declared conj key)
                         (update :bindings into (:bindings sub))
                         (update :unbound into (:unbound sub)))
                  ;; Missing propagation
                  st (cond
                       (not (nil? (:missing sub)))
                       (update st :missing assoc key (:missing sub))

                       (and req? (not has-k?))
                       (update st :missing assoc key nil)

                       :else st)
                  ;; Select propagation
                  sub-sel (:select sub)
                  st (cond
                       (and (not (nil? sub-sel)) (or has-k? (:sel-had-or? sub)))
                       (-> st
                           (update :sel-updates assoc key sub-sel)
                           (cond-> (:sel-had-or? sub) (assoc :sel-had-or? true)))

                       has-k?
                       (update st :sel-updates assoc key sub-val)

                       :else st)
                  ;; All propagation
                  sub-all (:all sub)
                  st (cond
                       (and (not (nil? sub-all)) (or has-k? (:all-had-or? sub)))
                       (-> st
                           (update :all-updates assoc key sub-all)
                           (cond-> (:all-had-or? sub) (assoc :all-had-or? true)))

                       has-k?
                       (update st :all-updates assoc key sub-val)

                       :else st)
                  ;; Excess propagation
                  st (if (not (nil? (:excess sub)))
                       (update st :nested-excess assoc key (:excess sub))
                       st)]
              st))
          (assoc scalar-res :nested-excess {})
          nested)

        missing-res (not-empty (:missing final-res))
        _ (when (and missing-res (not has-missing?) (not parent-has-missing?))
            (throw (ex-info (str "Missing required keys: " (pr-str missing-res))
                            {:missing missing-res})))

        sel-updates (:sel-updates final-res)
        select-res (if (and (nil? m) (empty? sel-updates))
                     nil
                     (if (map? m)
                       (merge {} sel-updates)
                       (if (empty? sel-updates) nil sel-updates)))

        all-updates (:all-updates final-res)
        all-res (if (and (nil? m) (empty? all-updates))
                  nil
                  (merge (if (map? m) m {}) all-updates))

        base-excess (if (map? m)
                      (reduce dissoc m (:declared final-res))
                      {})
        excess-res (not-empty (merge base-excess (:nested-excess final-res)))

        bindings (:bindings final-res)
        bindings (if as-sym (conj bindings [as-sym m]) bindings)
        bindings (if has-missing? (conj bindings [missing-sym missing-res]) bindings)
        bindings (if has-select? (conj bindings [select-sym select-res]) bindings)
        bindings (if has-all? (conj bindings [all-sym all-res]) bindings)
        bindings (if has-excess? (conj bindings [excess-sym excess-res]) bindings)]
    {:bindings bindings
     :unbound (:unbound final-res)
     :missing missing-res
     :select select-res
     :sel-had-or? (:sel-had-or? final-res)
     :all all-res
     :all-had-or? (:all-had-or? final-res)
     :excess excess-res}))

(defn bind-map [pat val]
  (destructure-map-rec pat val false))

(ns ec.core)

(defmacro selector [pat]
  (when-not (map? pat)
    (throw (ex-info "selector requires a map destructuring pattern" {:pat pat})))
  (let [dirs [:select :all :missing :excess]
        present (filterv #(contains? pat %) dirs)]
    (when (empty? present)
      (throw (ex-info "selector pattern must contain at least one of :select, :all, :missing, :excess" {:pat pat})))
    (let [info (reduce
                 (fn [acc d]
                   (let [raw (get pat d)
                         sym (if (or (nil? raw) (= '_ raw)) (gensym (str "sel_" (name d) "_")) raw)]
                     (-> acc
                         (update :pat assoc d sym)
                         (update :syms assoc d sym))))
                 {:pat pat :syms {}}
                 present)
          pat2 (:pat info)
          syms (:syms info)
          arg-sym (gensym "sel_in_")
          body (if (= 1 (count present))
                 (get syms (first present))
                 (reduce (fn [form d]
                           (list 'ec.core/assoc-some form d (get syms d)))
                         {}
                         present))]
      `(fn [~arg-sym]
         (let [~pat2 ~arg-sym]
           ~body)))))

;; ---------------------------------------------------------------------------
;; Wave 2A: Core Compatibility Extensions (Pure Enchant)
;; ---------------------------------------------------------------------------

(ns ec.core)

(def ^:dynamic *out* nil)

(defn ex-info
  ([msg map] (ex-info msg map nil))
  ([msg map cause]
   {:__ec_ex_info true
    :__ec_ex_type 'clojure.lang.ExceptionInfo
    :message msg
    :data (if (nil? map) {} map)
    :cause cause}))

(defn fnext [x] (first (next x)))
(defn ffirst [x] (first (first x)))
(defn nfirst [x] (next (first x)))
(defn nnext [x] (next (next x)))

(defn- condp-emit [pred expr clauses]
  (let [c (seq clauses)]
    (cond
      (nil? c)
      `(throw (IllegalArgumentException. (str "No matching clause: " ~expr)))

      (nil? (next c))
      (first c)

      (= :>> (second c))
      (let [a (first c)
            f (nth c 2)
            more (drop 3 c)]
        `(if-let [p# (~pred ~a ~expr)]
           (~f p#)
           ~(condp-emit pred expr more)))

      :else
      (let [a (first c)
            b (second c)
            more (drop 2 c)]
        `(if (~pred ~a ~expr)
           ~b
           ~(condp-emit pred expr more))))))

(defmacro condp [pred expr & clauses]
  (let [gpred (gensym "pred__")
        gexpr (gensym "expr__")]
    `(let [~gpred ~pred
           ~gexpr ~expr]
       ~(condp-emit gpred gexpr clauses))))

(defmacro new [cls & args]
  (list* (symbol (str cls ".")) args))

(defn every-pred [& preds]
  (fn [& args]
    (if (empty? args)
      true
      (loop [ps preds]
        (if (seq ps)
          (let [p (first ps)]
            (if (loop [xs args]
                  (if (seq xs)
                    (if (p (first xs))
                      (recur (next xs))
                      false)
                    true))
              (recur (next ps))
              false))
          true)))))

(defn some-fn [& preds]
  (fn [& args]
    (if (empty? args)
      nil
      (loop [ps preds]
        (when (seq ps)
          (let [p (first ps)
                hit (loop [xs args]
                      (when (seq xs)
                        (or (p (first xs))
                            (recur (next xs)))))]
            (or hit (recur (next ps)))))))))

(defn max-key
  ([k x] x)
  ([k x y] (if (> (k x) (k y)) x y))
  ([k x y & more]
   (let [kx (k x)
         ky (k y)]
     (loop [best (if (> kx ky) x y)
            best-k (if (> kx ky) kx ky)
            xs more]
       (if (seq xs)
         (let [cur (first xs)
               ck (k cur)]
           (if (> best-k ck)
             (recur best best-k (next xs))
             (recur cur ck (next xs))))
         best)))))

(defn min-key
  ([k x] x)
  ([k x y] (if (< (k x) (k y)) x y))
  ([k x y & more]
   (let [kx (k x)
         ky (k y)]
     (loop [best (if (< kx ky) x y)
            best-k (if (< kx ky) kx ky)
            xs more]
       (if (seq xs)
         (let [cur (first xs)
               ck (k cur)]
           (if (< best-k ck)
             (recur best best-k (next xs))
             (recur cur ck (next xs))))
         best)))))

(defn update-vals [m f]
  (with-meta
    (reduce-kv (fn [acc k v] (assoc acc k (f v))) {} m)
    (meta m)))

(defn update-keys [m f]
  (with-meta
    (reduce-kv (fn [acc k v] (assoc acc (f k) v)) {} m)
    (meta m)))

(defn newline []
  (ec.io/write-out "\n")
  nil)

(defn pr [& more]
  (ec.io/write-out (apply pr-str more))
  nil)

(defn prn [& more]
  (ec.io/write-out (str (apply pr-str more) "\n"))
  nil)

;; ---------------------------------------------------------------------------
;; Wave 2B: Printer Controls, Queues, Math Context, Sequence & Macro Helpers
;; ---------------------------------------------------------------------------

(ns clojure.lang.PersistentQueue)
(def EMPTY (ec.val/with-raw-meta [] {:__ec_queue true}))

(ns ec.core)

(defn Long. [x]
  (if (string? x) (parse-long x) (int x)))

(defn java.math.BigInteger. [s]
  (ec.val/with-raw-meta (bigint s) {:__ec_java_bigint true}))

(defn ident? [x] (or (keyword? x) (symbol? x)))
(defn simple-ident? [x] (and (ident? x) (nil? (namespace x))))
(defn qualified-ident? [x] (and (ident? x) (some? (namespace x))))
(defn simple-keyword? [x] (and (keyword? x) (nil? (namespace x))))
(defn qualified-keyword? [x] (and (keyword? x) (some? (namespace x))))
(defn simple-symbol? [x] (and (symbol? x) (nil? (namespace x))))
(defn qualified-symbol? [x] (and (symbol? x) (some? (namespace x))))

(defn .toUpperCase [s]
  (ec.str/upcase (str s)))

(defn .toLowerCase [s]
  (ec.str/downcase (str s)))

(defn .sym [v]
  (symbol (name v)))

(defn .startsWith [s prefix]
  (ec.str/starts-with? (str s) (str prefix)))

(defn .endsWith [s suffix]
  (ec.str/ends-with? (str s) (str suffix)))

(defn .contains [coll x]
  (cond
    (string? coll) (ec.str/contains? coll (str x))
    (transient? coll) (contains? coll x)
    (set? coll) (contains? coll x)
    (map? coll) (contains? coll x)
    (sequential? coll) (boolean (some #(= % x) coll))
    :else false))

(defn bean [x]
  (if (map? x)
    (into {} (map (fn [[k v]] [(keyword (name k)) v]) x))
    {:value x}))

(def ^:dynamic *print-length* nil)
(def ^:dynamic *print-level* nil)
(def ^:dynamic *print-dup* nil)
(def ^:dynamic *print-meta* nil)
(def ^:dynamic *print-namespace-maps* false)
(def ^:dynamic *print-readably* true)
(def ^:dynamic *math-context* nil)

(declare ec-print-val)

(defn- format-var-str [v]
  (let [ns-s (namespace v)
        nm (name v)
        full-ns (if (or (nil? ns-s) (= ns-s "ec.core") (= ns-s "core") (= ns-s "bl.core"))
                  "clojure.core"
                  ns-s)]
    (str "#'" full-ns "/" nm)))

(defn- common-map-ns [m]
  (let [ks (keys m)]
    (when (seq ks)
      (let [first-k (first ks)
            first-ns (when (qualified-ident? first-k) (namespace first-k))]
        (when (and first-ns
                   (every? (fn [k] (and (qualified-ident? k) (= first-ns (namespace k)))) ks))
          first-ns)))))

(defn- format-unqualified-key [k _readably?]
  (if (keyword? k)
    (str ":" (name k))
    (name k)))

(defn- format-seq-items [xs open close depth readably?]
  (if (and (some? *print-level*) (>= depth *print-level*))
    "#"
    (let [s (seq xs)]
      (if (nil? s)
        (str open close)
        (let [lim *print-length*
              next-d (inc depth)]
          (if (and (some? lim) (<= lim 0))
            (str open "..." close)
            (loop [cur s
                   i 0
                   parts []]
              (if (nil? cur)
                (str open (apply str (interpose " " parts)) close)
                (if (and (some? lim) (>= i lim))
                  (str open (apply str (interpose " " (conj parts "..."))) close)
                  (recur (next cur)
                         (inc i)
                         (conj parts (ec-print-val (first cur) next-d readably?))))))))))))

(defn- format-map-val [m depth readably?]
  (if (and (some? *print-level*) (>= depth *print-level*))
    "#"
    (let [entries (seq m)]
      (if (nil? entries)
        "{}"
        (let [lim *print-length*
              next-d (inc depth)
              ns-prefix (when *print-namespace-maps* (common-map-ns m))
              open (if ns-prefix (str "#:" ns-prefix "{") "{")]
          (if (and (some? lim) (<= lim 0))
            (str open "...}")
            (loop [cur entries
                   i 0
                   parts []]
              (if (nil? cur)
                (str open (apply str (interpose ", " parts)) "}")
                (if (and (some? lim) (>= i lim))
                  (str open (apply str (interpose ", " (conj parts "..."))) "}")
                  (let [[k v] (first cur)
                        ks (if ns-prefix
                             (format-unqualified-key k readably?)
                             (ec-print-val k next-d readably?))
                        vs (ec-print-val v next-d readably?)]
                    (recur (next cur)
                           (inc i)
                           (conj parts (str ks " " vs)))))))))))))

(defn- format-vector-items [xs depth readably?]
  ;; Walk the vector directly. A print limit must stop before visiting
  ;; hidden elements, so keep the bounded sequence traversal in that case.
  (cond
    (some? *print-length*)
    (format-seq-items xs "[" "]" depth readably?)

    (and (some? *print-level*) (>= depth *print-level*))
    "#"

    :else
    (let [next-d (inc depth)
          parts (mapv (fn [v] (ec-print-val v next-d readably?)) xs)]
      (str "[" (ec.str/join " " parts) "]"))))

(defn- ec-print-val [x depth readably?]
  (let [rm (ec.val/raw-meta x)
        is-var? (and (map? rm) (:__ec_var rm))
        is-jbigint? (and (map? rm) (:__ec_java_bigint rm))
        m (when *print-meta* (meta x))
        body
        (cond
          (nil? x) "nil"

          is-var?
          (format-var-str x)

          (and *print-dup* is-jbigint?)
          (str "#=(java.math.BigInteger. \"" (str x) "\")")

          (and (map? x) (or (:__ec_plain_ex x) (:__ec_ex_info x)))
          (str "#error " (ec-print-val (Throwable->map x) depth true))

          (string? x)
          (if (or readably? *print-dup*)
            (ec.io/pr-val-raw x)
            x)

          (vector? x)
          (format-vector-items x depth readably?)

          (set? x)
          (format-seq-items x "#{" "}" depth readably?)

          (map? x)
          (format-map-val x depth readably?)

          (or (list? x) (seq? x) (queue? x))
          (format-seq-items x "(" ")" depth readably?)

          (or readably? *print-dup*)
          (ec.io/pr-val-raw x)

          :else
          (str x))]
    (if (and *print-meta* (some? m))
      (str "^" (ec-print-val m depth true) " " body)
      body)))

(defn pr-str
  "pr to a string, returning it."
  [& more]
  (apply str (interpose " " (map (fn [x] (ec-print-val x 0 true)) more))))

(defn print-str
  "print to a string, returning it."
  [& more]
  (apply str (interpose " " (map (fn [x] (ec-print-val x 0 false)) more))))

(defn println-str
  "println to a string, returning it."
  [& more]
  (str (apply print-str more) "\n"))

(defn prn-str
  "prn to a string, returning it."
  [& more]
  (str (apply pr-str more) "\n"))

(defmacro with-out-str [& body]
  `(let [buf# (atom "")]
     (binding [*out* buf#]
       ~@body)
     @buf#))

(defmacro with-precision [precision & exprs]
  (let [[mode body] (if (= :rounding (first exprs))
                      [(name (second exprs)) (drop 2 exprs)]
                      ["HALF_UP" exprs])]
    `(binding [*math-context* {:precision ~precision :rounding ~mode}]
       ~@body)))

(defmacro as-> [expr name & forms]
  `(let [~name ~expr
         ~@(interleave (repeat name) forms)]
     ~name))

(defn- case-match-expr [g test-const]
  (if (and (seq? test-const) (not (empty? test-const)))
    (list* 'or (map (fn [t] (list '= g (list 'quote t))) test-const))
    (list '= g (list 'quote test-const))))

(defn- case-clauses [g cs]
  (loop [cs cs acc []]
    (cond
      (empty? cs)
      (conj acc :else (list 'throw (list 'IllegalArgumentException. (list 'str "No matching clause: " g))))

      (empty? (rest cs))
      (conj acc :else (first cs))

      :else
      (recur (rest (rest cs))
             (conj acc (case-match-expr g (first cs)) (second cs))))))

(defmacro case [e & clauses]
  (let [g (gensym "case_val__")]
    `(let [~g ~e]
       (cond ~@(case-clauses g clauses)))))

(defn partitionv
  ([n coll] (partitionv n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (vec (take n s))]
                   (when (= n (count p))
                     (cons p (go (nthrest s step))))))))]
     (go coll)))
  ([n step pad coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (vec (take n s))]
                   (if (= n (count p))
                     (cons p (go (nthrest s step)))
                     (list (vec (take n (concat p pad)))))))))]
     (go coll))))

(defn partitionv-all
  ([n]
   (fn [rf]
     (let [a (volatile! [])]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [v (vswap! a conj input)]
            (if (= n (count v))
              (do (vreset! a [])
                  (rf result v))
              result)))))))
  ([n coll] (partitionv-all n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [seg (vec (take n s))]
                   (cons seg (go (nthrest s step)))))))]
     (go coll))))

(defn reductions
  ([f coll]
   (lazy-seq
     (if-let [s (seq coll)]
       (reductions f (first s) (rest s))
       (list (f)))))
  ([f init coll]
   (if (reduced? init)
     (list @init)
     (cons init
           (lazy-seq
             (when-let [s (seq coll)]
               (reductions f (f init (first s)) (rest s))))))))

(defn iteration
  [step & {:keys [somef vf kf initk]
           :or {vf identity
                kf identity
                somef some?
                initk nil}}]
  (letfn [(go [k]
            (lazy-seq
              (let [ret (step k)]
                (when (somef ret)
                  (let [v (vf ret)
                        nk (kf ret)]
                    (cons v (when (some? nk) (go nk))))))))]
    (go initk)))

(ns ec.core)
