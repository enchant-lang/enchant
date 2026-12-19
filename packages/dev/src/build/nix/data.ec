;; dev.build.nix.data.ec — Pure Enchant Nix declarative data parser & emitter.
;;
;; Parses Nix attrsets, nested dotted keys (`a.b = 1;`), lists (`[ ... ]`),
;; strings (`"..."` and `''...''`), integers, booleans, null, and comments
;; (`# ...` and `/* ... */`) directly into Enchant maps/vectors — and emits
;; Enchant data back to clean, idiomatic `.nix`.
(ns dev.build.nix.data
  (:require [clojure.string :as str]))

(defn- to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn- ch-at [s i] (subs s i (inc i)))

(defn- ws-char? [c]
  (or (= c " ") (= c "\t") (= c "\n") (= c "\r")))

(defn- ident-start? [c]
  (boolean (re-find #"^[A-Za-z_]$" c)))

(defn- ident-char? [c]
  (boolean (re-find #"^[A-Za-z0-9_'-]$" c)))

(defn- digit? [c]
  (boolean (re-find #"^[0-9]$" c)))

(defn- skip-line [s i len]
  (loop [j i]
    (if (or (>= j len) (= (ch-at s j) "\n")) j (recur (inc j)))))

(defn- skip-block [s i len]
  (loop [j i]
    (if (>= (inc j) len)
      len
      (if (and (= (ch-at s j) "*") (= (ch-at s (inc j)) "/"))
        (+ j 2)
        (recur (inc j))))))

(defn- skip-ws [s i]
  (let [len (count s)]
    (loop [i i]
      (if (>= i len)
        i
        (let [c (ch-at s i)]
          (cond
            (ws-char? c) (recur (inc i))
            (= c "#") (recur (skip-line s (inc i) len))
            (and (= c "/") (< (inc i) len) (= (ch-at s (inc i)) "*")) (recur (skip-block s (+ i 2) len))
            :else i))))))

(defn- parse-dq-string [s i]
  (let [len (count s)]
    (loop [j (inc i) out []]
      (if (>= j len)
        (throw (ex-info "nix: unterminated string" {:pos i}))
        (let [c (ch-at s j)]
          (cond
            (= c "\"") [(apply str out) (inc j)]
            (= c "\\")
            (if (>= (inc j) len)
              (throw (ex-info "nix: trailing backslash" {:pos j}))
              (let [nc (ch-at s (inc j))
                    ch (cond
                         (= nc "n") "\n"
                         (= nc "r") "\r"
                         (= nc "t") "\t"
                         (= nc "\"") "\""
                         (= nc "\\") "\\"
                         (= nc "$") "$"
                         :else nc)]
                (recur (+ j 2) (conj out ch))))
            :else (recur (inc j) (conj out c))))))))

(defn- parse-indented-string [s i]
  (let [len (count s)
        start (if (and (< (+ i 2) len) (= (ch-at s (+ i 2)) "\n")) (+ i 3) (+ i 2))]
    (loop [j start out []]
      (if (>= (inc j) len)
        (throw (ex-info "nix: unterminated '' string" {:pos i}))
        (if (and (= (ch-at s j) "'") (= (ch-at s (inc j)) "'"))
          (if (and (< (+ j 2) len) (= (ch-at s (+ j 2)) "'"))
            (recur (+ j 3) (conj out "''"))
            [(apply str out) (+ j 2)])
          (recur (inc j) (conj out (ch-at s j))))))))

(defn- parse-ident [s i]
  (let [len (count s)]
    (loop [j i]
      (if (and (< j len) (ident-char? (ch-at s j)))
        (recur (inc j))
        [(subs s i j) j]))))

(defn- parse-int [s i]
  (let [len (count s)
        j0 (if (= (ch-at s i) "-") (inc i) i)]
    (loop [j j0]
      (if (and (< j len) (digit? (ch-at s j)))
        (recur (inc j))
        [(to-int (subs s i j)) j]))))

(declare parse-val)

(defn- parse-attrpath [s i]
  (loop [i (skip-ws s i) parts []]
    (let [i (skip-ws s i)
          c (ch-at s i)
          [seg i2] (if (= c "\"")
                     (parse-dq-string s i)
                     (parse-ident s i))
          parts (conj parts seg)
          i3 (skip-ws s i2)]
      (if (and (< i3 (count s)) (= (ch-at s i3) "."))
        (recur (inc i3) parts)
        [parts i3]))))

(defn- parse-attrset [s i]
  (let [len (count s)]
    (loop [i (skip-ws s (inc i)) acc {}]
      (if (>= i len)
        (throw (ex-info "nix: unterminated {" {:pos i}))
        (if (= (ch-at s i) "}")
          [acc (inc i)]
          (let [[path i1] (parse-attrpath s i)
                i2 (skip-ws s i1)
                _ (when (or (>= i2 len) (not= (ch-at s i2) "="))
                    (throw (ex-info (str "nix: expected '=' at " i2) {:pos i2})))
                [val i3] (parse-val s (inc i2))
                i4 (skip-ws s i3)
                _ (when (or (>= i4 len) (not= (ch-at s i4) ";"))
                    (throw (ex-info (str "nix: expected ';' at " i4) {:pos i4})))]
            (recur (skip-ws s (inc i4)) (assoc-in acc path val))))))))

(defn- parse-list [s i]
  (let [len (count s)]
    (loop [i (skip-ws s (inc i)) acc []]
      (if (>= i len)
        (throw (ex-info "nix: unterminated [" {:pos i}))
        (if (= (ch-at s i) "]")
          [acc (inc i)]
          (let [[v i2] (parse-val s i)]
            (recur (skip-ws s i2) (conj acc v))))))))

(defn- parse-val [s i]
  (let [i (skip-ws s i)
        len (count s)]
    (when (>= i len)
      (throw (ex-info "nix: unexpected EOF" {:pos i})))
    (let [c (ch-at s i)]
      (cond
        (= c "(")
        (let [[v pos] (parse-val s (inc i)) end (skip-ws s pos)]
          (when (or (>= end len) (not= ")" (ch-at s end))) (throw "Expected closing parenthesis"))
          [v (inc end)])
        (= c "{") (parse-attrset s i)
        (= c "[") (parse-list s i)
        (= c "\"") (parse-dq-string s i)
        (and (= c "'") (< (inc i) len) (= (ch-at s (inc i)) "'")) (parse-indented-string s i)
        (or (digit? c) (and (= c "-") (< (inc i) len) (digit? (ch-at s (inc i))))) (parse-int s i)
        (ident-start? c)
        (let [[id i2] (parse-ident s i)]
          (cond
            (= id "true") [true i2]
            (= id "false") [false i2]
            (= id "null") [nil i2]
            :else [id i2]))
        :else (throw (ex-info (str "nix: unexpected char '" c "' at " i) {:pos i}))))))

(defn parse
  "Parse a Nix declarative data string into Enchant maps/vectors/primitives."
  [s]
  (let [[v _] (parse-val s 0)]
    v))

(defn- safe-ident? [s]
  (and (string? s)
       (not (#{"if" "then" "else" "assert" "with" "let" "in" "rec" "inherit" "or"} s))
       (> (count s) 0)
       (boolean (re-find #"^[A-Za-z_][A-Za-z0-9_'-]*$" s))))

(defn- escape-nix-str [s]
  (-> (str s)
      (str/replace "\\" "\\\\")
      (str/replace "\"" "\\\"")
      (str/replace "\n" "\\n")
      (str/replace "\t" "\\t")
      (str/replace "\r" "\\r")
      (str/replace "${" "\\${")))

(defn- escape-indented [s]
  (-> (str s)
      (str/replace "''" "'''")
      (str/replace "${" "''${")))

(defn- valid-nix-path? [s]
  (and (string? s)
       (> (count s) 0)
       (boolean (re-find #"^[A-Za-z0-9._/+~-]+$" s))))

(defn- valid-attr-chain? [s]
  (and (string? s)
       (> (count s) 0)
       (boolean (re-find #"^[A-Za-z_][A-Za-z0-9_'-]*(\.[A-Za-z_][A-Za-z0-9_'-]*)*$" s))))

(defn- emit-key [k]
  (let [s (if (keyword? k) (name k) (str k))]
    (if (safe-ident? s) s (str "\"" (escape-nix-str s) "\""))))

(declare emit)

(defn- emit-interp-part [p]
  (cond
    (string? p) (escape-nix-str p)
    (and (map? p) (:nix/expr p)) (str "${" (:nix/expr p) "}")
    (and (map? p) (:nix/pkg p))
    (let [pkg (name (:nix/pkg p))]
      (when-not (valid-attr-chain? pkg)
        (throw (ex-info "Invalid :nix/pkg name" {:pkg pkg})))
      (str "${pkgs." pkg "}"))
    (and (map? p) (:nix/bin p))
    (let [[pkg bin] (:nix/bin p)
          pname (name pkg)]
      (when-not (valid-attr-chain? pname)
        (throw (ex-info "Invalid :nix/bin pkg" {:pkg pname})))
      (str "${pkgs." pname "}/bin/" (escape-nix-str (str bin))))
    (and (map? p) (:nix/path p))
    (let [pt (:nix/path p)]
      (when-not (valid-nix-path? pt)
        (throw (ex-info "Invalid :nix/path" {:path pt})))
      (str "${" pt "}"))
    :else (escape-nix-str (str p))))

(defn- emit-tagged [v indent]
  (cond
    (contains? v :nix/expr)
    (str (:nix/expr v))

    (contains? v :nix/path)
    (let [p (:nix/path v)]
      (when-not (valid-nix-path? p)
        (throw (ex-info "Invalid :nix/path literal" {:path p})))
      p)

    (contains? v :nix/pkg)
    (let [pkg (name (:nix/pkg v))]
      (when-not (valid-attr-chain? pkg)
        (throw (ex-info "Invalid :nix/pkg literal" {:pkg pkg})))
      (str "pkgs." pkg))

    (contains? v :nix/bin)
    (let [[pkg bin] (:nix/bin v)
          pname (name pkg)]
      (when-not (valid-attr-chain? pname)
        (throw (ex-info "Invalid :nix/bin pkg" {:pkg pname})))
      (str "\"${pkgs." pname "}/bin/" (escape-nix-str (str bin)) "\""))

    (contains? v :nix/interp)
    (str "\"" (apply str (map emit-interp-part (:nix/interp v))) "\"")

    (contains? v :nix/multiline)
    (let [body (escape-indented (:nix/multiline v))]
      (str "''\n" body (when-not (str/ends-with? body "\n") "\n") "''"))

    (contains? v :nix/raw-multiline)
    (let [body (str (:nix/raw-multiline v))]
      (str "''\n" body (when-not (str/ends-with? body "\n") "\n") "''"))

    (contains? v :nix/mk-force)
    (str "(lib.mkForce " (emit (:nix/mk-force v) indent) ")")

    (contains? v :nix/mk-default)
    (str "(lib.mkDefault " (emit (:nix/mk-default v) indent) ")")

    (contains? v :nix/import)
    (let [target (:nix/import v)
          args (:args v)]
      (str "(import " (if (map? target) (emit target indent) (emit {:nix/path target} indent))
           (when args (str " " (emit args indent))) ")"))

    :else nil))

(defn emit
  "Emit an Enchant value (including tagged Nix AST nodes) as clean, formatted Nix syntax."
  ([v] (emit v 0))
  ([v indent]
   (let [pad (apply str (repeat indent "  "))
         pad2 (apply str (repeat (inc indent) "  "))]
     (cond
       (nil? v) "null"
       (true? v) "true"
       (false? v) "false"
       (number? v) (if (neg? v) (str "(" v ")") (str v))
       (keyword? v) (str "\"" (escape-nix-str (name v)) "\"")
       (string? v) (str "\"" (escape-nix-str v) "\"")
       (vector? v)
       (if (empty? v)
         "[ ]"
         (if (every? #(or (string? %) (number? %) (boolean? %) (and (map? %) (or (contains? % :nix/pkg) (contains? % :nix/expr) (contains? % :nix/bin)))) v)
           (str "[ " (str/join " " (map #(emit % 0) v)) " ]")
           (str "[\n" (str/join "\n" (map #(str pad2 (emit % (inc indent))) v)) "\n" pad "]")))
       (map? v)
       (if-let [tagged (emit-tagged v indent)]
         tagged
         (if (empty? v)
           "{ }"
           (str "{\n"
                (str/join "\n"
                          (map (fn [[k x]]
                                 (str pad2 (emit-key k) " = " (emit x (inc indent)) ";"))
                               (sort-by (comp str first) v)))
                "\n" pad "}")))
       :else (throw "Nix compilation accepts literal data only")))))
