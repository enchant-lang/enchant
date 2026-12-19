(ns calibre.db.search
  "Complete Calibre Search Query Language Parser & Evaluator (`calibre/db/search.py`
   1:1 parity) plus native Enchant semantic search (`~?=\"...\"`) and FTS integration."
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [ec.core.time]
            [calibre.db.library :as lib]
            [calibre.db.template :as tmpl]))

(declare eval-ast)

;; ── Tokenizer ───────────────────────────────────────────────────────────────

(defn tokenize
  "Tokenize a Calibre search string into tokens: `:lparen`, `:rparen`, `:and`,
   `:or`, `:not`, or `{:type :term :field ... :value ...}`."
  [s]
  (let [raw (str/trim (or s ""))
        n   (count raw)]
    (loop [i 0 acc []]
      (if (>= i n)
        acc
        (let [ch (subs raw i (inc i))]
          (cond
            (re-matches #"\s" ch) (recur (inc i) acc)
            (= ch "(") (recur (inc i) (conj acc {:type :lparen}))
            (= ch ")") (recur (inc i) (conj acc {:type :rparen}))
            :else
            (let [[tok next-i]
                  (loop [j i in-q? false esc? false buf ""]
                    (if (>= j n)
                      [buf j]
                      (let [c (subs raw j (inc j))]
                        (cond
                          esc? (recur (inc j) in-q? false (str buf c))
                          (= c "\\") (recur (inc j) in-q? true buf)
                          (= c "\"") (recur (inc j) (not in-q?) false (str buf c))
                          (and (not in-q?) (or (re-matches #"\s" c) (= c "(") (= c ")")))
                          [buf j]
                          :else (recur (inc j) in-q? false (str buf c))))))
                  low (str/lower-case tok)]
              (cond
                (= low "and") (recur next-i (conj acc {:type :and}))
                (= low "or")  (recur next-i (conj acc {:type :or}))
                (= low "not") (recur next-i (conj acc {:type :not}))
                (= tok "-")   (recur next-i (conj acc {:type :not}))
                :else
                (let [neg? (and (str/starts-with? tok "-") (> (count tok) 1))
                      body (if neg? (subs tok 1) tok)
                      ;; Parse optional `field:value` (also supports `~?=query` semantic search)
                      acc2 (if neg? (conj acc {:type :not}) acc)
                      term (cond
                             (str/starts-with? body "~?=")
                             {:type :term :field :semantic :value (str/replace (subs body 3) #"^\"|\"$" "")}

                             (str/includes? body ":")
                             (let [idx (str/index-of body ":")
                                   fld (str/lower-case (subs body 0 idx))
                                   val (str/replace (subs body (inc idx)) #"^\"|\"$" "")]
                               {:type :term :field fld :value val})

                             :else
                             {:type :term :field :all :value (str/replace body #"^\"|\"$" "")})]
                  (recur next-i (conj acc2 term)))))))))))

;; ── Recursive-Descent Parser ────────────────────────────────────────────────

(declare parse-or)

(defn- parse-primary [toks]
  (let [t (first toks)]
    (cond
      (nil? t) [nil toks]
      (= (:type t) :not)
      (let [[sub rem] (parse-primary (rest toks))]
        [{:op :not :child sub} rem])
      (= (:type t) :lparen)
      (let [[sub rem] (parse-or (rest toks))
            rem2 (if (= (:type (first rem)) :rparen) (rest rem) rem)]
        [sub rem2])
      (= (:type t) :term)
      [{:op :term :field (:field t) :value (:value t)} (rest toks)]
      :else [nil (rest toks)])))

(defn- parse-and [toks]
  (let [[left rem] (parse-primary toks)]
    (loop [acc left r rem]
      (let [nxt (first r)]
        (cond
          (nil? nxt) [acc r]
          (= (:type nxt) :and)
          (let [[right r2] (parse-primary (rest r))]
            (recur {:op :and :left acc :right right} r2))
          ;; Implicit AND between adjacent terms / parens / NOT
          (contains? #{:term :lparen :not} (:type nxt))
          (let [[right r2] (parse-primary r)]
            (recur {:op :and :left acc :right right} r2))
          :else [acc r])))))

(defn- parse-or [toks]
  (let [[left rem] (parse-and toks)]
    (loop [acc left r rem]
      (if (= (:type (first r)) :or)
        (let [[right r2] (parse-and (rest r))]
          (recur {:op :or :left acc :right right} r2))
        [acc r]))))

(defn parse
  "Parse a Calibre search query string into an AST."
  [query]
  (let [toks (tokenize query)]
    (if (empty? toks)
      {:op :all}
      (first (parse-or toks)))))

;; ── Match Evaluators ────────────────────────────────────────────────────────

(defn- parse-num [s]
  (let [v (try (edn/read-string (str/trim (str s))) (catch _ nil))]
    (if (number? v) (double v) (throw (str "not a number: " s)))))

(defn- parse-size-bytes [s]
  (let [u (str/upper-case (str/trim s))]
    (cond
      (str/ends-with? u "G") (* (parse-num (subs u 0 (dec (count u)))) 1073741824.0)
      (str/ends-with? u "M") (* (parse-num (subs u 0 (dec (count u)))) 1048576.0)
      (str/ends-with? u "K") (* (parse-num (subs u 0 (dec (count u)))) 1024.0)
      :else (parse-num u))))

(defn- compare-num [actual expr size?]
  (try
    (let [s (str/trim expr)
          [op num-s] (cond
                       (str/starts-with? s ">=") [:ge (subs s 2)]
                       (str/starts-with? s "<=") [:le (subs s 2)]
                       (str/starts-with? s "!=") [:ne (subs s 2)]
                       (str/starts-with? s ">")  [:gt (subs s 1)]
                       (str/starts-with? s "<")  [:lt (subs s 1)]
                       (str/starts-with? s "=")  [:eq (subs s 1)]
                       :else                     [:eq s])
          target (if size? (parse-size-bytes num-s) (parse-num num-s))
          av     (double (or actual 0))]
      (case op
        :ge (>= av target)
        :le (<= av target)
        :gt (> av target)
        :lt (< av target)
        :ne (not= av target)
        :eq (= av target)))
    (catch _ false)))

(defn- match-str [actual pattern hierarchical?]
  (let [a (str (or actual ""))
        a-low (str/lower-case a)
        p (str (or pattern ""))]
    (cond
      (= p "true")  (not (str/blank? a))
      (= p "false") (str/blank? a)
      (str/starts-with? p "=")
      (let [want (str/lower-case (subs p 1))]
        (if hierarchical?
          (or (= a-low want) (str/starts-with? a-low (str want ".")))
          (= a-low want)))
      (str/starts-with? p "~")
      (try (boolean (re-find (re-pattern (str "(?i)" (subs p 1))) a)) (catch _ false))
      :else
      (str/includes? a-low (str/lower-case p)))))

(defn- match-date [actual-str-or-ms expr now-ms]
  (let [s (str/lower-case (str/trim expr))]
    (if-let [[_ op days-s] (re-matches #"(>=|<=|>|<|=)?(\d+)daysago" s)]
      (let [days (long (parse-num days-s))
            cutoff (- now-ms (* days 86400000))
            actual-ms (if (number? actual-str-or-ms) actual-str-or-ms 0)]
        (case (or op ">")
          ">"  (> actual-ms cutoff)
          ">=" (>= actual-ms cutoff)
          "<"  (< actual-ms cutoff)
          "<=" (<= actual-ms cutoff)
          (= actual-ms cutoff)))
      (let [a (str (or actual-str-or-ms ""))]
        (cond
          (str/starts-with? s ">=") (>= (compare a (subs s 2)) 0)
          (str/starts-with? s "<=") (<= (compare a (subs s 2)) 0)
          (str/starts-with? s ">")  (> (compare a (subs s 1)) 0)
          (str/starts-with? s "<")  (< (compare a (subs s 1)) 0)
          :else (str/includes? (str/lower-case a) s))))))

(defn- eval-term [library books ctx field value]
  (cond
    (= field :semantic)
    (set (map :book-id (lib/semantic-search library value {:k 25})))

    (= field "search")
    (let [ss (get (lib/list-saved-searches library) value)]
      (if (and ss (not (contains? (:seen-ss ctx) value)))
        (eval-ast library books (update ctx :seen-ss conj value) (parse ss))
        #{}))

    (= field "fts")
    (set (map :book-id (lib/fts-search library value {:stemmed? true})))

    :else
    (set
     (keep
      (fn [b]
        (let [hit?
              (case field
                :all
                (or (match-str (:title b) value false)
                    (some #(match-str % value false) (:authors b))
                    (some #(match-str % value true) (:tags b))
                    (match-str (:series b) value false)
                    (match-str (:publisher b) value false)
                    (match-str (:comments b) value false))

                ("title" "t")       (match-str (:title b) value false)
                ("author" "authors" "a") (if (= value "false") (empty? (:authors b))
                                             (some #(match-str % value false) (:authors b)))
                ("tag" "tags")      (cond
                                      (= value "false") (empty? (:tags b))
                                      (= value "true")  (boolean (seq (:tags b)))
                                      :else (some #(match-str % value true) (:tags b)))
                ("series" "s")      (match-str (:series b) value false)
                ("series_index")    (compare-num (:series-index b) value false)
                ("publisher" "pub") (match-str (:publisher b) value false)
                ("format" "formats") (cond
                                       (= value "false") (empty? (:formats b))
                                       (= value "true")  (boolean (seq (:formats b)))
                                       :else (some #(match-str % value false) (:formats b)))
                ("language" "languages") (some #(match-str % value false) (:languages b))
                ("comments" "comment")   (match-str (:comments b) value false)
                ("rating" "r")      (cond
                                      (= value "false") (= 0 (or (:rating b) 0))
                                      (= value "true")  (> (or (:rating b) 0) 0)
                                      :else
                                      ;; Calibre ratings in search accept 1..5 stars (stored as 2..10 half-stars)
                                      (let [stars (/ (double (or (:rating b) 0)) 2.0)]
                                        (compare-num stars value false)))
                ("pages")           (compare-num (:pages b) value false)
                ("size")            (compare-num (:size b) value true)
                ("id")              (compare-num (:id b) value false)
                ("cover")           (if (= value "false") (not (:has-cover? b)) (boolean (:has-cover? b)))
                ("marked")          (cond
                                      (= value "true")  (boolean (seq (:marked b)))
                                      (= value "false") (nil? (:marked b))
                                      :else (= (str (:marked b)) value))
                ("pubdate")         (match-date (:pubdate b) value (:now-ms ctx))
                ("date" "timestamp") (match-date (:timestamp b) value (:now-ms ctx))
                ("last_modified")   (match-date (:last-modified b) value (:now-ms ctx))
                ("identifiers" "identifier" "isbn")
                (let [idents (:identifiers b)]
                  (cond
                    (= field "isbn") (match-str (get idents "isbn") value false)
                    (= value "true") (boolean (seq idents))
                    (= value "false") (empty? idents)
                    (str/includes? value ":")
                    (let [idx (str/index-of value ":")
                          tp  (str/lower-case (subs value 0 idx))
                          v   (subs value (inc idx))]
                      (match-str (get idents tp) v false))
                    :else (some (fn [[k v]] (or (match-str k value false) (match-str v value false))) idents)))
                ("template")
                (not (str/blank? (tmpl/eval-template value b)))
                ;; Custom column `#label`
                (if (str/starts-with? (str field) "#")
                  (let [ck (keyword (subs (str field) 1))
                        cv (get (:custom b) ck)]
                    (cond
                      (= value "true")  (and (some? cv) (not= cv false) (not= cv ""))
                      (= value "false") (or (nil? cv) (= cv false) (= cv ""))
                      (number? cv)      (compare-num cv value false)
                      (sequential? cv)  (some #(match-str % value true) cv)
                      :else             (match-str (str cv) value false)))
                  false))]
          (when hit? (:id b))))
      books))))

(defn eval-ast [library books ctx ast]
  (let [all-ids (set (map :id books))]
    (case (:op ast)
      :all  all-ids
      :term (eval-term library books ctx (:field ast) (:value ast))
      :not  (let [s (eval-ast library books ctx (:child ast))]
              (set (remove s all-ids)))
      :and  (let [l (eval-ast library books ctx (:left ast))
                  r (eval-ast library books ctx (:right ast))]
              (set (filter r l)))
      :or   (let [l (eval-ast library books ctx (:left ast))
                  r (eval-ast library books ctx (:right ast))]
              (into l r))
      all-ids)))

(defn search-books
  "Evaluate a Calibre search string (plus optional `:virtual-library` name) against `library`.
   Returns matching canonical book maps."
  ([library query] (search-books library query {}))
  ([library query opts]
   (let [all-books (or (:books opts) (lib/list-books library))
         ctx {:now-ms (or (:now-ms opts) (ec.core.time/system-time :millisecond))
              :seen-ss #{}}
         vl-books (if-let [vl-name (:virtual-library opts)]
                    (if-let [vl-expr (get (lib/list-virtual-libraries library) vl-name)]
                      (let [vl-ids (eval-ast library all-books ctx (parse vl-expr))]
                        (filterv #(contains? vl-ids (:id %)) all-books))
                      all-books)
                    all-books)
         q (str/trim (or query ""))]
     (if (str/blank? q)
       vl-books
       (let [ast (parse q)]
         (if (and (= (:op ast) :term) (= (:field ast) :semantic))
           (let [by-id (into {} (map (fn [b] [(:id b) b]) vl-books))
                 hits  (lib/semantic-search library (:value ast) {:k 50 :restrict-ids (keys by-id)})]
             (vec (keep #(when-let [b (get by-id (:book-id %))] (assoc b :semantic-score (:score %))) hits)))
           (let [hit-ids (eval-ast library vl-books ctx ast)]
             (filterv #(contains? hit-ids (:id %)) vl-books))))))))
