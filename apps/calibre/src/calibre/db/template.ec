(ns calibre.db.template
  "Calibre Template Language Compiler & Evaluator:
   - Single-Function Mode: `{author_sort}/{title} - {authors}`
   - Template Program Mode: `{series:'ifempty($, \"Standalone\")'}`
   - General Program Mode: `program: ...`
   - Native Enchant Mode: `enchant: ...` (pure sandboxed expressions)
   Plus Metadata Plugboards and Save-to-Disk path sanitization."
  (:require [clojure.string :as str]
            [clojure.edn :as edn]))

(defn- parse-int [s dflt]
  (let [v (try (edn/read-string (str/trim (str s))) (catch _ nil))]
    (if (number? v) (long v) dflt)))

(defn- parse-dbl [s dflt]
  (let [v (try (edn/read-string (str/trim (str s))) (catch _ nil))]
    (if (number? v) (double v) dflt)))

(defn field-value
  "Resolve a Calibre template field name from a canonical book map."
  [book fname]
  (let [k (str/lower-case (str/trim (str fname)))]
    (cond
      (= k "title")        (or (:title book) "")
      (= k "title_sort")   (or (:sort book) (:title book) "")
      (= k "authors")      (str/join " & " (or (:authors book) []))
      (= k "author_sort")  (or (:author-sort book) "")
      (= k "series")       (or (:series book) "")
      (= k "series_index") (if (:series book) (str (or (:series-index book) 1.0)) "")
      (= k "tags")         (str/join ", " (or (:tags book) []))
      (= k "publisher")    (or (:publisher book) "")
      (= k "rating")       (str (or (:rating book) 0))
      (= k "pages")        (str (or (:pages book) 0))
      (= k "id")           (str (or (:id book) ""))
      (= k "uuid")         (or (:uuid book) "")
      (= k "pubdate")      (or (:pubdate book) "")
      (= k "formats")      (str/join ", " (or (:formats book) []))
      (= k "languages")    (str/join ", " (or (:languages book) []))
      (= k "comments")     (or (:comments book) "")
      (= k "isbn")         (or (get (:identifiers book) "isbn") "")
      (str/starts-with? k "#")
      (let [v (get (:custom book) (keyword (subs k 1)))]
        (cond
          (nil? v) ""
          (sequential? v) (str/join ", " (map str v))
          :else (str v)))
      :else "")))

(defn- split-args [s]
  (let [n (count s)]
    (loop [i 0 depth 0 in-q? nil buf "" acc []]
      (if (>= i n)
        (let [t (str/trim buf)] (if (seq t) (conj acc t) acc))
        (let [c (subs s i (inc i))]
          (cond
            (and in-q? (= c in-q?)) (recur (inc i) depth nil (str buf c) acc)
            in-q? (recur (inc i) depth in-q? (str buf c) acc)
            (or (= c "\"") (= c "'")) (recur (inc i) depth c (str buf c) acc)
            (= c "(") (recur (inc i) (inc depth) nil (str buf c) acc)
            (= c ")") (recur (inc i) (max 0 (dec depth)) nil (str buf c) acc)
            (and (= c ",") (zero? depth))
            (recur (inc i) 0 nil "" (conj acc (str/trim buf)))
            :else (recur (inc i) depth nil (str buf c) acc)))))))

(defn- eval-gpm-expr [expr book dollar-val]
  (let [s (str/trim (str expr))]
    (cond
      (= s "$") (str (or dollar-val ""))
      (and (str/starts-with? s "\"") (str/ends-with? s "\"") (>= (count s) 2))
      (subs s 1 (dec (count s)))
      (and (str/starts-with? s "'") (str/ends-with? s "'") (>= (count s) 2))
      (subs s 1 (dec (count s)))
      (re-matches #"^-?\d+(\.\d+)?$" s) s
      ;; Function call `fn(a, b, ...)`
      (re-matches #"^[a-zA-Z_][a-zA-Z0-9_]*\(.*\)$" s)
      (let [p  (str/index-of s "(")
            fn-name (str/lower-case (subs s 0 p))
            inner   (subs s (inc p) (dec (count s)))
            args    (mapv #(eval-gpm-expr % book dollar-val) (split-args inner))]
        (case fn-name
          ("field" "raw_field") (field-value book (first args))
          "ifempty"    (if (str/blank? (first args)) (str (second args)) (str (first args)))
          "test"       (if (not (str/blank? (first args))) (str (second args)) (str (nth args 2 "")))
          "uppercase"  (str/upper-case (str (first args)))
          "lowercase"  (str/lower-case (str (first args)))
          "capitalize" (str/capitalize (str (first args)))
          "titlecase"  (str/join " " (map str/capitalize (str/split (str (first args)) #"\s+")))
          "strcat"     (apply str args)
          "shorten"    (let [txt (str (first args))
                             l   (parse-int (second args) 10)
                             mid (str (nth args 2 "..."))
                             r   (parse-int (nth args 3 "10") 10)]
                         (if (<= (count txt) (+ l r (count mid)))
                           txt
                           (str (subs txt 0 l) mid (subs txt (- (count txt) r)))))
          "re"         (let [txt (str (first args))
                             pat (str (second args))
                             rep (str (nth args 2 ""))]
                         (try (str/replace txt (re-pattern pat) rep) (catch _ txt)))
          "contains"   (let [txt (str (first args))
                             pat (str (second args))
                             t-v (str (nth args 2 ""))
                             f-v (str (nth args 3 ""))]
                         (if (try (boolean (re-find (re-pattern pat) txt)) (catch _ false)) t-v f-v))
          "substr"     (let [txt (str (first args))
                             a   (max 0 (parse-int (second args) 0))
                             b   (min (count txt) (parse-int (nth args 2 (str (count txt))) (count txt)))]
                         (if (< a b) (subs txt a b) ""))
          "list_item"  (let [items (mapv str/trim (str/split (str (first args)) (re-pattern (str (nth args 2 ",")))))
                             idx   (parse-int (second args) 0)]
                         (or (nth items idx nil) ""))
          "count"      (let [sep (str (or (second args) ","))
                             v   (str/trim (str (first args)))]
                         (if (str/blank? v) "0" (str (count (remove str/blank? (str/split v (re-pattern sep)))))))
          "format_number"
          (let [v (parse-dbl (first args) nil)]
            (if v (format (or (second args) "%.1f") v) ""))
          (str (first args))))
      :else (field-value book s))))

(defn- eval-format-spec [val spec]
  (let [sp (str/trim spec)]
    (cond
      (str/blank? sp) val
      (and (str/starts-with? sp "0") (str/ends-with? sp "f"))
      (if-let [d (parse-dbl val nil)] (format (str "%" sp) d) val)
      (re-matches #"^0\d+d$" sp)
      (if-let [d (parse-dbl val nil)] (format (str "%" sp) (long d)) val)
      :else val)))

(defn eval-template
  "Evaluate a Calibre template string against canonical `book` map."
  [template-str book]
  (let [t (str (or template-str ""))]
    (cond
      (str/starts-with? t "program:")
      (eval-gpm-expr (subs t 8) book "")

      (str/starts-with? t "enchant:")
      (let [code (str "(let [book " (pr-str (select-keys book [:id :title :sort :authors :author-sort :tags :series :series-index :publisher :rating :pages :formats :pubdate :identifiers :custom])) "] " (subs t 8) ")")
            res (ec.eval/eval-captured "user" code)]
        (if (:ok res) (str (:value res)) ""))

      :else
      ;; Single-Function & Template Program Mode `{field:spec|prefix|suffix}`
      (str/replace t #"\{([^}]+)\}"
                   (fn [[_ body]]
                     (let [;; Check Template Program Mode `{field:'...'}`
                           tpm-idx (str/index-of body ":'")]
                       (if (and tpm-idx (str/ends-with? body "'"))
                         (let [fname (subs body 0 tpm-idx)
                               prog  (subs body (+ tpm-idx 2) (dec (count body)))
                               fval  (field-value book fname)]
                           (eval-gpm-expr prog book fval))
                         (let [pipe-parts (str/split body #"\|" -1)
                               head (first pipe-parts)
                               prefix (or (second pipe-parts) "")
                               suffix (or (nth pipe-parts 2 nil) "")
                               [fname spec] (if-let [ci (str/index-of head ":")]
                                              [(subs head 0 ci) (subs head (inc ci))]
                                              [head ""])
                               raw-val (field-value book fname)
                               val     (eval-format-spec raw-val spec)]
                           (if (str/blank? val)
                             ""
                             (str prefix val suffix))))))))))

(defn sanitize-filename [s]
  (-> (str (or s "Unknown"))
      (str/replace #"[<>:\"/\\|?*\x00-\x1f]" "_")
      (str/replace #"\s+" " ")
      str/trim))

(defn format-save-path
  "Render a Save-to-Disk / Send-to-Device relative path from a Calibre template."
  [template-str book ext]
  (let [rendered (eval-template (or template-str "{author_sort}/{title}/{title} - {authors}") book)
        segs (mapv sanitize-filename (remove str/blank? (str/split rendered #"/")))
        rel  (if (seq segs) (str/join "/" segs) (sanitize-filename (:title book)))]
    (if (and ext (not (str/blank? ext)))
      (str rel "." (str/lower-case (name ext)))
      rel)))

(defn apply-plugboard
  "Apply a Calibre metadata plugboard `{:title \"...\" :authors \"...\" ...}` to a copy of `book`."
  [book plugboard-map]
  (reduce-kv (fn [b k tmpl]
               (let [v (eval-template tmpl book)]
                 (if (str/blank? v)
                   b
                   (case (keyword k)
                     :authors (assoc b :authors (mapv str/trim (str/split v #"&")))
                     :tags    (assoc b :tags (mapv str/trim (str/split v #",")))
                     (assoc b (keyword k) v)))))
             book
             (or plugboard-map {})))
