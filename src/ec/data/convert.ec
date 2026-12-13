(ns ec.data.convert)
(defn parse-integer
  ([s] (parse-integer s 10))
  ([s base]
   (let [r (ec.str/parse-int s base)]
     (cond (tuple? r) (elem r 0) (vector? r) (first r) :else (throw (ex-info (str "badarg: " s) {}))))))
(defn atom-to-string
  ([a] (cond
         (nil? a) "nil"
         (= true a) "true"
         (= false a) "false"
         (keyword? a) (let [ns (namespace a)] (if ns (str ns "/" (name a)) (name a)))
         :else (str a)))
  ([a _enc] (atom-to-string a)))
(defn atom-to-list [a] (ec.data.bytes/to-list (atom-to-string a)))
(defn string-to-atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn string-to-existing-atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn format-float [f & _opts] (str f))
(defn format-integer
  ([n] (ec.str/int-to-str n 10))
  ([n base] (ec.str/int-to-str n base)))
(defn digits-to-integer
  ([x] (let [r (ec.str/parse-int (if (string? x) x (ec.str/from-unicode x)))]
         (cond (tuple? r) (elem r 0) (vector? r) (first r) :else r)))
  ([x base] (let [r (ec.str/parse-int (if (string? x) x (ec.str/from-unicode x)) base)]
              (cond (tuple? r) (elem r 0) (vector? r) (first r) :else r))))
