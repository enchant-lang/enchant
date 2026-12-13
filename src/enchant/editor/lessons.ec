;; enchant.editor.lessons — what the editor says about the form you are on.
;;
;; Enchant is learned by moving through it. Each selection gets a short card:
;; what the form is, what its head means, where it sits ("argument 2 of
;; assoc"), and the few structural moves that fit it. The words are data, so
;; a project can add its own.
(ns ^:native enchant.editor.lessons
  (:require [clojure.string :as str]
            [ec.dev.source.syntax :as sx]
            [ec.dev.source.org :as org]))

(def kinds
  {:list "A list. Enchant calls its first form with the rest as arguments."
   :vector "A vector: an ordered collection, read left to right. Also how `fn`, `let` and `defn` write their bindings."
   :map "A map from keys to values, written as pairs."
   :set "A set: each value at most once."
   :fn "An anonymous function. `%` is its argument (`%1`, `%2` when there are more)."
   :symbol "A symbol: a name that stands for a value, a function or a local."
   :keyword "A keyword: a name that stands for itself. Used as map keys, and a keyword called on a map looks itself up."
   :string "A string of text."
   :regex "A regular expression, compiled when the code is read."
   :number "A number."
   :char "A single character."
   :literal "nil, true or false."
   :comment "A comment, kept exactly as written. The reader skips it."
   :discard "`#_` tells the reader to skip the next form: the code stays on the page but does not run."
   :quote "A quote: the form is data, not a call."
   :syntax-quote "A syntax quote, for writing code as data in macros. `~` puts a value back in."
   :unquote "`~` puts a value into a syntax-quoted form."
   :unquote-splicing "`~@` splices a sequence into a syntax-quoted form."
   :deref "`@` reads the current value of an atom, a future or a promise."
   :var "`#'` names the var itself rather than its value."
   :meta "`^` attaches metadata to the next form, such as `^:pure` or a type hint."
   :reader-cond "A reader conditional: different code per platform."
   :error "The reader could not place this delimiter. Delete it with `d`, or fix the form around it."
   :root "The whole file."})

(def heads
  {"defn" "`defn` defines a named function: a name, a docstring if you like, a vector of parameters, then the body."
   "defn-" "`defn-` defines a function private to this namespace."
   "def" "`def` gives a value a name in this namespace."
   "defonce" "`defonce` defines a value once; reloading the file keeps the old one."
   "defmacro" "`defmacro` defines a macro: a function from code to code, run when the code is read."
   "fn" "`fn` makes a function value: parameters, then body."
   "let" "`let` binds names to values for the forms inside it. Bindings come in pairs in the vector."
   "loop" "`loop` binds like `let` and marks where `recur` jumps back to."
   "recur" "`recur` jumps back to the nearest `loop` or function with new values, without growing the stack."
   "if" "`if` takes a test, a form for true and a form for false. Only nil and false are false."
   "when" "`when` runs its body only if the test is true; it returns nil otherwise."
   "when-not" "`when-not` runs its body only if the test is false."
   "if-let" "`if-let` binds a value and takes the first branch when it is not nil."
   "when-let" "`when-let` binds a value and runs the body when it is not nil."
   "cond" "`cond` tries test/result pairs in order and returns the first result whose test is true."
   "case" "`case` picks a branch by comparing a value to constants. Fast, but the constants are literal."
   "do" "`do` runs forms in order and returns the last."
   "->" "`->` threads a value through calls as their first argument: read it top to bottom."
   "->>" "`->>` threads a value through calls as their last argument, as with `map` and `filter`."
   "ns" "`ns` names this namespace and lists what it requires."
   "require" "`require` loads a namespace and lets you refer to it by an alias."
   "try" "`try` runs its body and lets `catch` handle what is thrown."
   "doseq" "`doseq` runs its body once per element, for side effects."
   "for" "`for` builds a lazy sequence from bindings, like a list comprehension."
   "map" "`map` calls a function on each element and returns the results."
   "filter" "`filter` keeps the elements a predicate says yes to."
   "reduce" "`reduce` folds a collection into one value with a function of (accumulator, element)."
   "assoc" "`assoc` returns a map with a key set to a value. The original is unchanged."
   "update" "`update` returns a map with a key's value replaced by a function of it."
   "get" "`get` looks a key up in a map (or an index in a vector), with an optional default."
   "swap!" "`swap!` changes an atom by applying a function to its value."
   "reset!" "`reset!` sets an atom to a new value."
   "atom" "`atom` makes a reference whose value can change, safely, with `swap!` and `reset!`."
   "str" "`str` joins its arguments into one string."
   "println" "`println` prints its arguments and a newline. That is a side effect: the function is no longer pure."})

(defn- ordinal [n] (case n 1 "first" 2 "second" 3 "third" 4 "fourth" 5 "fifth" (str n "th")))

(defn place
  "Where the node sits, in words: \"argument 2 of `assoc`\", \"the name in
   `defn`\", \"key in a map\"."
  [tree id]
  (let [n (sx/node tree id) p (:parent n) pn (when p (sx/node tree p))]
    (when (and pn (not (sx/root? pn)))
      (let [fs (sx/forms tree p) i (sx/position fs id)
            h (or (sx/head-text tree p)
                  (when (= :list (:kind pn))
                    (when-let [f (first fs)] (when (= :keyword (:kind (sx/node tree f))) (sx/text tree f)))))]
        (cond
          (nil? i) nil
          (and (= :list (:kind pn)) (zero? i)) (str "the head of this call")
          (and (contains? def-heads h) (= :string (:kind n))) (str "the docstring of `" (or (sx/def-name tree p) h) "`")
          (and (contains? fn-heads h) (= :vector (:kind n))) (str "the parameters of `" (or (sx/def-name tree p) h) "`")
          (and (contains? def-heads h) (> i 1)) (str "the body of `" (or (sx/def-name tree p) h) "`")
          (and (= :list (:kind pn)) h (contains? #{"defn" "defn-" "def" "defmacro" "defonce"} h) (= 1 i)) (str "the name in `" h "`")
          (and (= :list (:kind pn)) h (contains? #{"let" "loop" "for" "doseq" "binding" "when-let" "if-let"} h) (= 1 i)) (str "the bindings of `" h "`")
          (and (= :list (:kind pn)) h) (str (ordinal i) " argument of `" h "`")
          (= :map (:kind pn)) (if (even? i) "a key in this map" "a value in this map")
          (and (= :vector (:kind pn)) (contains? fn-heads (sx/head-text tree (:parent pn))))
          (str "a parameter of `" (or (sx/def-name tree (:parent pn)) "this fn") "`")
          (and (= :vector (:kind pn)) (let [g (:parent pn) gh (when g (sx/head-text tree g))]
                                        (contains? #{"let" "loop" "for" "doseq" "binding" "when-let" "if-let"} gh)))
          (if (even? i) "a name being bound" "the value it is bound to")
          :else (str "item " (inc i) " of this " (name (:kind pn))))))))

(def ^:private fn-heads #{"defn" "defn-" "fn" "defmacro" "fn*"})
(def ^:private let-heads #{"let" "loop" "when-let" "if-let" "when-some" "if-some" "binding" "with-open" "doseq" "for" "dotimes"})
(def ^:private def-heads #{"defn" "defn-" "def" "defmacro" "defonce" "defmulti"})

(defn- symbols-in
  "Symbol nodes anywhere under `id` (destructuring binds them all)."
  [tree id]
  (let [n (sx/node tree id)]
    (if (= :symbol (:kind n)) [id] (mapcat (fn [c] (symbols-in tree c)) (sx/forms tree id)))))

(defn binding-of
  "Where the symbol `id` is bound in scope: {:how :param|:local :head h
   :owner name :line n}, or nil."
  [tree id]
  (let [name (sx/text tree id)]
    (loop [a (:parent (sx/node tree id))]
      (let [an (sx/node tree a)]
        (when (and an (not (sx/root? an)))
          (let [h (sx/head-text tree a)
                fs (sx/forms tree a)
                hit (cond
                      (contains? fn-heads h)
                      (when-let [pv (some (fn [f] (when (= :vector (:kind (sx/node tree f))) f)) (rest fs))]
                        (when (some (fn [s] (= name (sx/text tree s))) (symbols-in tree pv))
                          {:how :param :head h :owner (sx/def-name tree a) :at (:start (sx/node tree pv))}))
                      (contains? let-heads h)
                      (when-let [bv (second fs)]
                        (when (= :vector (:kind (sx/node tree bv)))
                          (let [bs (sx/forms tree bv)
                                targets (mapcat (fn [k] (symbols-in tree (nth bs k))) (range 0 (count bs) 2))]
                            (when (some (fn [s] (= name (sx/text tree s))) targets)
                              {:how :local :head h :at (:start (sx/node tree bv))})))))]
            (if hit (assoc hit :line (inc (sx/line-of tree (:at hit)))) (recur (:parent an)))))))))

(defn defined-here [tree name]
  (some (fn [top] (when (= name (sx/def-name tree top)) {:line (inc (sx/line-of tree (:start (sx/node tree top))))
                                                          :head (sx/head-text tree top)}))
        (sx/forms tree 0)))

(defn runtime-doc
  "The running image's doc and arglists for `name`, or nil."
  [name]
  (try
    (let [[ns-s short] (if (str/includes? name "/") (str/split name #"/") ["clojure.core" name])
          ns-s (case ns-s "str" "clojure.string" ns-s)
          m (ec.env/var-meta ns-s short)]
      (when (and m (or (:doc m) (:arglists m))) m))
    (catch _ nil)))

(defn- symbol-lesson
  "What a symbol means where it stands."
  [tree id]
  (let [name (sx/text tree id) p (:parent (sx/node tree id))
        b (binding-of tree id)
        here (defined-here tree name)]
    (cond
      (and b (= :param (:how b)))
      (str "`" name "` is a parameter of `" (or (:owner b) (:head b)) "` (line " (:line b) "): the value a caller passes in.")
      (and b (= :local (:how b)))
      (str "`" name "` is a local, bound by `" (:head b) "` on line " (:line b) ". It exists only inside that form.")
      here (str "`" name "` is defined in this file by `" (:head here) "` on line " (:line here) ". `g d` goes there.")
      (get heads name) (get heads name)
      (and (= :list (:kind (sx/node tree p))) (= id (first (sx/forms tree p))) (nil? (runtime-doc name)))
      (str "`" name "` is the function this call runs.")
      :else (when-let [m (runtime-doc name)]
              (str "`" name "`"
                   (when-let [al (:arglists m)] (str " " (pr-str al)))
                   (when-let [d (:doc m)] (str ": " (first (str/split (str d) #"\n")))))))))

(defn- call-lesson
  "What a call means: the head's own lesson, or where its function comes from."
  [tree id h]
  (if-let [known (get heads h)]
    known
    (let [hl (symbol-lesson tree (first (sx/forms tree id)))
          n (dec (count (sx/forms tree id)))]
      (if hl
        (str "A call to `" h "`. " hl)
        (str "A call: `" h "` runs with " n " argument" (when (not= 1 n) "s") ".")))))

(defn card
  "The words for the selected node: {:kind :title :lesson :place :head}."
  [tree id]
  (if (org/org-tree? tree) (org/card tree id)
  (let [n (sx/node tree id) k (:kind n)
        t (when (contains? sx/leaf-kinds k) (sx/text tree id))
        h (sx/head-text tree id)]
    {:kind k
     :title (cond (and h (= :list k)) (str "(" h " …)")
                  t (if (> (count t) 28) (str (subs t 0 27) "…") t)
                  :else (name k))
     :lesson (or (when h (call-lesson tree id h))
                 (when (= :symbol k) (symbol-lesson tree id))
                 (get kinds k))
     :place (place tree id)
     :head h})))

(def tips
  "Short notes the editor shows once, when what you just did has a better move."
  {:closer-skipped "Closing delimiters are kept for you: typing one moves past it."
   :closer-stray "That closer has nothing to close yet. Type on: Esc pairs it for you, or offers the ways to."
   :closer-refused "Backspace stepped over a closing delimiter instead of deleting it. To remove a whole form, press Esc then `d`."
   :many-sibling-steps "`w` and `b` walk every form in reading order, at any depth."
   :delete-then-paste "`J` and `K` move a form among its neighbours in one step."
   :manual-wrap "`W` wraps the selection in a new call and puts you at its head."
   :unbound "Nothing is on that key here. `space` opens the menu, `?` explains every key."
   :insert-exit "Esc leaves insert mode. The form you just typed stays selected."})

;; ── what a definition says about itself ─────────────────────────────────

(defn- unquote-string [s]
  (let [s (str s) body (if (and (>= (count s) 2) (str/starts-with? s "\"")) (subs s 1 (dec (count s))) s)]
    (-> body (str/replace "\\n" "\n") (str/replace "\\\"" "\""))))

(defn def-info
  "What the top-level definition `id` says about itself:
   {:head :name :role :doc :arglists [\"[day]\" …] :value :line :pure?}, or nil."
  [tree id]
  (let [h (sx/head-text tree id) nm (sx/def-name tree id)]
    (when nm
      (let [fs (sx/forms tree id)
            name-node (sx/node tree (second fs))
            after (vec (drop 2 fs))
            kind (fn [f] (:kind (sx/node tree f)))
            doc-id (when (and (> (count after) 1) (= :string (kind (first after)))) (first after))
            body (vec (remove (fn [f] (or (= f doc-id) (= :map (kind f)))) after))
            fn? (contains? #{"defn" "defn-" "defmacro"} h)
            v (first body)
            arglists (when fn?
                       (case (kind v)
                         :vector [(sx/text tree v)]
                         :list (vec (keep (fn [f] (when (= :list (kind f))
                                                    (when-let [g (first (sx/forms tree f))]
                                                      (when (= :vector (kind g)) (sx/text tree g)))))
                                          body))
                         []))]
        {:head h :name nm
         :role (case h ("defn" "defn-") "Function" "defmacro" "Macro" ("def" "defonce") "Value"
                 "defmulti" "Multimethod" "defprotocol" "Protocol" "defrecord" "Record" "Definition")
         :private? (= "defn-" h)
         :pure? (and (= :meta (:kind name-node)) (str/includes? (sx/text tree (second fs)) ":pure"))
         :doc (when doc-id (unquote-string (sx/text tree doc-id)))
         :arglists arglists
         :value (when (and (not fn?) (seq body)) (sx/text tree (last body)))
         :line (inc (sx/line-of tree (:start (sx/node tree id))))}))))

(defn call-shape
  "How a call to `nm` with parameter vector `params` reads: `(rate-for day)`."
  [nm params]
  (let [inner (str/trim (subs params 1 (max 1 (dec (count params)))))]
    (str "(" nm (when-not (str/blank? inner) (str " " inner)) ")")))
