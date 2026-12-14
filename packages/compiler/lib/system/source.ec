; Source call facts, independent of codebase storage and indexing services.
; Both arity diagnostics and codebase indexing read these exact same facts.
(ns system.source (:require [typed] [compiler] [compiler.datalog.shape]))

(defn- vocab
  "`{:loops :reads :callee-name}` from `compiler.datalog.shape`, loaded if this Env has
   not initialised it."
  []
  (let [hit (ec.system.process/pdict-get :datalog-shape-vocab)]
    ; `erlang/get` answers :undefined for an unset key, NOT nil — so `some?`
    ; here would treat "no memo yet" as a hit and hand back :undefined, which
    ; `get` then reads as a vocabulary of nil: the lint stops firing and
    ; reports nothing, quietly. (The same trap `oracle.bl:289` documents.)
    (if (and (some? hit) (not= :undefined hit))
      hit
      (let [v (do (try (BeamLisp.Loader/ensure_loaded "compiler.datalog.shape")
                       (catch _ nil))
                  {:loops compiler.datalog.shape/LOOP-HEADS
                   :reads compiler.datalog.shape/STORE-READ-NAMES
                   :auth compiler.datalog.shape/EXPENSIVE-AUTH-NAMES
                   :wildcards compiler.datalog.shape/WILDCARD-READ-NAMES
                   :callee-name compiler.datalog.shape/callee-name})]
        (ec.system.process/pdict-put :datalog-shape-vocab v)
        v))))

(def special-heads
  #{"ns" "def" "fn" "if" "do" "quote" "syntax-quote" "let" "loop" "recur"
    "throw" "try" "receive" "and" "or" "when" "when-not" "cond" "doseq"
    "defn" "defn-" "defmacro" "defmulti" "defmethod" "defprotocol"
    "extend-type" "extend-protocol" "defrecord" "deftype" "reify"
    "defnative" "defserver" "satisfies?"})

; --- form plumbing (reader nodes; see typed for the shape rules) ------------------

(defn node-form [n] (typed/node-form n))
(defn node-tag [n] (typed/node-tag n))
(defn node-items [n] (typed/node-items n))
(defn node-name [n] (typed/node-name n))
(defn node-pos [n] (typed/node-pos n))

(defn line-of [n fallback]
  (let [p (node-pos n)]
    (if (nil? p) fallback (:line p))))

(declare walk-calls)

(defn walk-children [caller ns-str node acc next-id]
  (reduce (fn [[a i] sub] (walk-calls caller ns-str sub a i))
          [acc next-id] (node-items node)))

(defn walk-calls
  "Every (head …) call under `node`, as facts. `caller` is the
   enclosing fn name (string). Returns [facts next-id]. Meta wrappers
   carry the position; the inner list records against the WRAPPER's
   line (via the :__pos env-style hint, same rule as typed)."
  ([caller ns-str node acc next-id]
   (walk-calls caller ns-str node acc next-id #{}))
  ([caller ns-str node acc next-id bound]
   (walk-calls-at caller ns-str node acc next-id nil 0 bound)))

(defn walk-calls-at
  ([caller ns-str node acc next-id hint]
   (walk-calls-at caller ns-str node acc next-id hint 0))
  ([caller ns-str node acc next-id hint depth]
   (walk-calls-at caller ns-str node acc next-id hint depth #{}))
  ([caller ns-str node acc next-id hint depth bound]
  ; `depth` counts the per-element loops (LOOP-HEADS) enclosing `node`:
  ; the FUNCTION argument of the `map` family and the BODY of `for`/`doseq`
  ; are walked one level deeper; a loop's collection argument is not.
  (let [tag (node-tag node)]
    (cond
      (= tag :meta)
        (walk-calls-at caller ns-str (second (ec.core.collections.tuple/to-list node))
                       acc next-id (node-pos node) depth bound)

      (contains? #{:vector :set} tag)
        (reduce (fn [[a i] sub] (walk-calls-at caller ns-str sub a i hint depth bound))
                [acc next-id] (node-items node))

      (= tag :map)
        (reduce (fn [[a i] pair]
                  (let [[a2 i2] (walk-calls-at caller ns-str
                                            (first (ec.core.collections.tuple/to-list pair)) a i hint depth bound)]
                    (walk-calls-at caller ns-str
                                (second (ec.core.collections.tuple/to-list pair)) a2 i2 hint depth bound)))
                [acc next-id] (node-items node))

      (= tag :list)
        (let [items (node-items node)
              head  (node-form (first items))]
          (cond
            ; (:k m) is a keyword LOOKUP — a literal key read on a value, no
            ; call target at all — so it contributes no call fact; its argument
            ; is still walked for the calls inside it.
            (= :keyword (node-tag head))
              (reduce (fn [[a i] sub] (walk-calls-at caller ns-str sub a i hint depth bound))
                      [acc next-id] (rest items))
            (not (= :symbol (node-tag head)))
            ; ((chooser) x) is an APPLICATION, not just a nested expression.
            ; Record its unknown target before walking the head/arguments, so
            ; a dependency cone cannot call an unindexed dynamic invoke pure.
            (let [p (node-pos node)
                  line (if (nil? p) (if (nil? hint) 0 (:line hint)) (:line p))
                  fact {:db/id next-id :call/caller caller
                        :call/callee "<dynamic>" :call/arity (count (rest items))
                        :call/line line :call/loop-depth depth}]
              (reduce (fn [[a i] sub] (walk-calls-at caller ns-str sub a i hint depth bound))
                      [(conj acc fact) (+ next-id 1)] items))
            :else
            (let [hname (node-name head)
                  foreign-index (get {"Enum/map" 1 "Enum/each" 1
                                      "Elixir.Enum/map" 1 "Elixir.Enum/each" 1
                                      "Enum/reduce" (- (count (rest items)) 1)
                                      "Elixir.Enum/reduce" (- (count (rest items)) 1)
                                      "lists/map" 0 "lists/foldl" 0 "lists/foldr" 0}
                                     hname)
                  loop? (or (contains? (get (vocab) :loops) hname) (some? foreign-index))
                  callback-arity (cond
                                   (contains? #{"reduce" "reductions" "Enum/reduce" "Elixir.Enum/reduce"
                                                "lists/foldl" "lists/foldr"} hname) 2
                                   (contains? #{"map" "mapv" "mapcat"} hname) (- (count (rest items)) 1)
                                   :else 1)
                  ; Which arguments run per element. `for`/`doseq`: the BODY
                  ; (everything after the binding vector). The `map` family:
                  ; the FUNCTION (first arg) — the collection argument is
                  ; evaluated ONCE, so a read there is not an N+1.
                  per-element? (fn [k]
                                 (cond
                                   (not loop?) false
                                   (some? foreign-index) (= k foreign-index)
                                   (contains? #{"for" "doseq"} hname) (>= k 1)
                                   :else (= k 0)))
                  rec-children (fn [a i]
                                 (reduce (fn [[a2 i2] [k sub]]
                                           (let [inner-depth (if (per-element? k) (+ depth 1) depth)
                                                 f (node-form sub)]
                                             (if (and (per-element? k)
                                                      (not (contains? #{"for" "doseq"} hname))
                                                      (= :symbol (node-tag f)))
                                               (let [p (node-pos sub)]
                                                 [(conj a2 {:db/id i2 :call/caller caller
                                                            :call/callee (node-name f)
                                                            :call/arity callback-arity
                                                            :call/line (if p (:line p) 0)
                                                            :call/loop-depth inner-depth})
                                                  (inc i2)])
                                               (walk-calls-at caller ns-str sub a2 i2 hint inner-depth bound))))
                                         [a i] (map-indexed (fn [k x] [k x]) (rest items))))]
              (cond
                ; a loop head is walked as WRITTEN, never through its
                ; macro expansion: the expansion of `for` is where the
                ; per-element shape lives, and the depth must be assigned
                ; on the surface form the author reads.
                (or (contains? special-heads hname) loop?)
                  (if loop?
                    (let [p (node-pos node)
                          line (if (nil? p) (if (nil? hint) 0 (:line hint)) (:line p))
                          fact {:db/id next-id
                                :call/caller caller
                                :call/callee hname
                                :call/arity (count (rest items))
                                :call/line line
                                :call/loop-depth depth}]
                      (rec-children (conj acc fact) (+ next-id 1)))
                    (rec-children acc next-id))

                ; unknown head: macro? expand once, walk the expansion —
                ; the call graph sees through threading. Not a macro:
                ; it is a call.
                :else
                  (let [orig   (typed/->tuple [:list items])
                        grew?  (if (contains? bound hname) orig
                                 (compiler/macroexpand-1 orig ns-str))]
                    (if (not (identical? grew? orig))
                      (walk-calls-at caller ns-str grew? acc next-id hint depth bound)
                      (let [p (node-pos node)
                            line (if (nil? p) (if (nil? hint) 0 (:line hint)) (:line p))
                            fact {:db/id next-id
                                  :call/caller caller
                                  :call/callee hname
                                  :call/arity (count (rest items))
                                  :call/line line
                                  :call/loop-depth depth}]
                        (rec-children (conj acc fact) (+ next-id 1)))))))))
      :else [acc next-id]))))

(defn defn-form
  "The NAME a top-level form defines, or nil when it defines nothing.

   The ONE head test: `index-forms` and `system.arity` both ask it, so a form
   that is a `defn` to one is a `defn` to the other. A name-less `defn` (which
   no compiler would accept) answers nil here rather than being handed on as a
   definition with no name."
  [form]
  (let [f (node-form form)]
    (if (and (= :list (node-tag f))
             (not (empty? (node-items f)))
             (= :symbol (node-tag (node-form (first (node-items f)))))
             (contains? #{"defn" "defn-"}
                        (node-name (node-form (first (node-items f))))))
      (let [n (second (node-items f))]
        (if (nil? n) nil (node-name (node-form n))))
      nil)))

;; Shared conservative lexical binding evidence for call attribution.
(defn- pattern-names
  "Every symbol a binding PATTERN introduces, per `typed/bind-pattern` — so the
   two agree on destructuring (vector, map, `:keys`, `:as`)."
  [pat]
  (set (keys (typed/bind-pattern {} pat nil))))

(def ^:private binding-heads
  "Forms that introduce local bindings. A `:refer`red or locally defined name is
   only canonicalized when it is NOT among the names these bind: a shadowing
   `let`/param makes the call DYNAMIC, and a dynamic call is not a static edge."
  #{"fn" "fn*" "defn" "defn-" "let" "loop" "for" "doseq" "when-let" "if-let"
    "when-some" "if-some" "letfn" "catch" "receive" "defmethod" "extend-type"
    "extend-protocol" "defprotocol" "reify" "defrecord" "deftype" "defserver"})

(defn- fn-params-names
  "Names a `fn`/`defn` clause shape binds: the params vector, or every
   `([params] …)` arity list. Scanning STOPS at the params, so a body's own call
   `(helper [q])` is never mistaken for a parameter list."
  [nodes]
  (let [nodes (drop-while (fn [n]
                            (let [t (node-tag (node-form n))]
                              (or (= :symbol t) (= :scalar t))))
                          nodes)]
    (if (empty? nodes)
      #{}
      (let [h (first nodes)]
        (if (= :vector (node-tag (node-form h)))
          (pattern-names (node-form h))
          (reduce (fn [s n]
                    (let [p (first (node-items (node-form n)))]
                      (if (and (some? p) (= :vector (node-tag (node-form p))))
                        (into s (pattern-names (node-form p))) s)))
                  #{} nodes))))))

(defn- method-spec-names
  "Names bound by `(name [params] body…)` method specs — `extend-type`, `reify`,
   `defprotocol`, `defrecord`, … — the first vector among a spec list's first two
   items; a bare vector is a record's field list."
  [nodes]
  (reduce (fn [s n]
            (let [t (node-tag (node-form n))]
              (cond
                (= :vector t) (into s (pattern-names (node-form n)))
                (= :list t)
                  (reduce (fn [s2 x]
                            (if (= :vector (node-tag (node-form x)))
                              (into s2 (pattern-names (node-form x))) s2))
                          s (take 2 (node-items (node-form n))))
                :else s)))
          #{} nodes))

(defn- receive-bound-names
  "A receive is pattern [optional :when guard] body per clause, followed by
   optional (after ms body). Its pattern locals can shadow a referenced fn.
   A malformed tail remains conservative: never attribute a name bound by a
   pattern to a static namespace call."
  [forms]
  (loop [fs forms bound #{}]
    (if (empty? fs)
      bound
      (let [pattern (first fs)
            f (node-form pattern)
            items (if (= :list (node-tag f)) (node-items f) [])
            after? (and (not (empty? items)) (and (= :symbol (node-tag (node-form (first items))))
                             (= "after" (node-name (node-form (first items))))))]
        (if after?
          (recur (rest fs) bound)
          (let [tail (rest fs)
                guarded? (and (not (empty? tail))
                              (= :keyword (node-tag (node-form (first tail))))
                              (= "when" (node-name (node-form (first tail)))))
                body-and-more (if guarded? (drop 2 tail) tail)]
            (recur (rest body-and-more)
                   (into bound (pattern-names f)))))))))

(defn- form-bound-names
  "Every symbol bound by a binding form under `node`. An OVER-approximation is
   the safe direction: a name wrongly thought bound is only left unattributed,
   never falsely attributed to a namespace that shares its spelling."
  [node]
  (let [f (node-form node) t (node-tag f)]
    (cond
      (= :list t)
        (let [items (node-items f)
              h (first items)
              hn (if (and (some? h) (= :symbol (node-tag (node-form h))))
                   (node-name (node-form h)) nil)
              here (cond
                     (or (nil? hn) (not (contains? binding-heads hn))) #{}
                     (= "catch" hn) (pattern-names (nth items 2 nil))
                     (= "receive" hn) (receive-bound-names (rest items))
                     (= "letfn" hn)
                       (let [v (second items)]
                         (if (and (some? v) (= :vector (node-tag (node-form v))))
                           (reduce (fn [s spec]
                                     (let [its (node-items (node-form spec))
                                           hd (first its)]
                                       (into (into s (if (and (some? hd)
                                                              (= :symbol (node-tag (node-form hd))))
                                                       #{(node-name (node-form hd))} #{}))
                                             (fn-params-names (rest its)))))
                                   #{} (node-items (node-form v)))
                           #{}))
                     (contains? #{"let" "loop" "for" "doseq" "when-let" "if-let"
                                  "when-some" "if-some"} hn)
                       (let [v (second items)]
                         (if (and (some? v) (= :vector (node-tag (node-form v))))
                           (pattern-names (node-form v)) #{}))
                     (contains? #{"fn" "fn*" "defn" "defn-"} hn)
                       (fn-params-names (rest items))
                     :else (method-spec-names (rest items)))]
          (reduce (fn [s x] (into s (form-bound-names x))) here items))
      (contains? #{:vector :set} t)
        (reduce (fn [s x] (into s (form-bound-names x))) #{} (node-items f))
      (= :map t)
        (reduce (fn [s pair]
                  (into (into s (form-bound-names (first (ec.core.collections.tuple/to-list pair))))
                        (form-bound-names (second (ec.core.collections.tuple/to-list pair)))))
                #{} (node-items f))
      :else #{})))

(defn bound-by-caller
  "`{caller-name #{bound …}}`: the names bound where each caller's calls live. A
   `defn`'s calls are judged against ITS OWN params and nested `let`/`loop`/…, so
   a shadowing `let` in one function never hides a `:refer` in another. Calls in
   a non-`defn` top-level form — `extend-type`/`defmethod`/`defserver` bodies —
   are reported under `<top>`, so every such form's bindings pool there; a coarse
   bucket is the safe direction (a name wrongly thought bound is only left
   unattributed)."
  [forms]
  (reduce (fn [m form]
            (let [n (or (defn-form form) "<top>")]
              (assoc m n (into (get m n #{}) (form-bound-names form)))))
          {} forms))
