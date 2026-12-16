;; ui.internal.split.protocol — the closed grammar of what may cross between a split app's
;; two halves.
;;
;; A `ui.split/defapp` declares its wire as data:
;;
;;   [:text min max]      a string of min..max Unicode codepoints
;;   [:int min max]       an exact integer in [min, max]
;;   :bool                true or false
;;   :exact               an integer of any size
;;   [:one-of k …]        one of the listed keywords
;;   [:list max T]        a vector of at most `max` values of type T
;;   [:record {k T …}]    a map with EXACTLY the declared keyword keys
;;   :name                a reference to another entry of the `:wire` table; a
;;                        type may name itself through a list, so values are
;;                        finite trees of any shape, bounded by `max-depth`
;;
;; Three operations, all total and free of effects:
;;
;;   ok?       does a value have the declared type? The authority asks it of
;;             every intent's arguments and of every board it is about to
;;             publish; a seat asks it of every board it receives.
;;   explain   WHY a value does not have the type: the path to the first
;;             offending part, what was expected there and what was found.
;;   project   the declared view of a value: a record keeps only its declared
;;             keys, recursively. Server-private state never reaches the wire
;;             because the projection has no field for it.
;;
;; The grammar is closed. An unknown tag, an unknown reference or a malformed
;; type is not satisfied, so a broken contract fails closed.
(ns ui.internal.split.protocol)

(def max-depth
  "How many lists and records may nest in one wire value."
  24)

(def tags
  "Every vector type the grammar knows, with the shape of its declaration."
  {:text   "[:text min max]"
   :int    "[:int min max]"
   :one-of "[:one-of :a :b …]"
   :list   "[:list max T]"
   :record "[:record {:key T …}]"})

(defn spec-type
  "The type a spec denotes: a named reference is looked up in `types`; a
   primitive keyword or a vector type is itself."
  [types spec]
  (cond
    (= spec :bool) :bool
    (= spec :exact) :exact
    (keyword? spec) (get types spec)
    (vector? spec) spec
    :else nil))

(defn text-length
  "The length a `[:text min max]` bound measures: Unicode codepoints."
  [s]
  (count (ec.str/codepoints s)))

(defn- fail [problem expected got]
  {:path [] :problem problem :expected expected :got got})

(defn- under
  "Problem `p`, found one step (`k`) deeper."
  [k p]
  (when (some? p) (assoc p :path (into [k] (:path p)))))

(declare problem-at)

(defn- list-problem [types item-spec xs depth]
  (loop [i 0 xs (seq xs)]
    (when (some? xs)
      (let [p (problem-at types item-spec (first xs) depth)]
        (if (some? p) (under i p) (recur (inc i) (next xs)))))))

(defn- record-problem [types fields v depth]
  (loop [ks (seq (keys fields))]
    (when (some? ks)
      (let [k (first ks)]
        (if (not (contains? v k))
          (under k (fail :missing-key (get fields k) nil))
          (let [p (problem-at types (get fields k) (get v k) depth)]
            (if (some? p) (under k p) (recur (next ks)))))))))

(defn- extra-key [fields v]
  (some (fn [k] (when (not (contains? fields k)) k)) (keys v)))

(defn- problem-at
  "nil when `v` satisfies `spec` at `depth` containers deep, else the first
   problem (see `explain`)."
  [types spec v depth]
  (let [t (spec-type types spec)]
    (cond
      (nil? t) (fail :unknown-type spec v)
      (= t :bool) (when (not (boolean? v)) (fail :not-a-boolean spec v))
      (= t :exact) (when (not (int? v)) (fail :not-an-integer spec v))
      (not (vector? t)) (fail :malformed-type spec v)
      :else
      (let [k (first t)]
        (cond
          (= k :text)
          (cond
            (not (string? v)) (fail :not-text t v)
            (< (text-length v) (nth t 1)) (fail :text-too-short t v)
            (< (nth t 2) (text-length v)) (fail :text-too-long t v)
            :else nil)

          (= k :int)
          (cond
            (not (int? v)) (fail :not-an-integer t v)
            (or (< v (nth t 1)) (< (nth t 2) v)) (fail :out-of-range t v)
            :else nil)

          (= k :one-of)
          (when (not (and (keyword? v) (some (fn [x] (= x v)) (rest t))))
            (fail :not-a-choice t v))

          (< max-depth (inc depth)) (fail :nested-too-deep t nil)

          (= k :list)
          (cond
            (not (vector? v)) (fail :not-a-list t v)
            (< (nth t 1) (count v)) (fail :list-too-long t (count v))
            :else (list-problem types (nth t 2) v (inc depth)))

          (= k :record)
          (let [fields (nth t 1)]
            (cond
              (not (map? fields)) (fail :malformed-type t v)
              (not (map? v)) (fail :not-a-record t v)
              :else
              (or (record-problem types fields v (inc depth))
                  (when-let [extra (extra-key fields v)]
                    (under extra (fail :undeclared-key nil (get v extra)))))))

          :else (fail :unknown-type t v))))))

(defn explain
  "Why `v` does not satisfy `spec` under the named `types`, or nil when it
   does. The answer names the first offending part:

     {:path [:items 2 :qty] :problem :out-of-range :expected [:int 1 99] :got 120}

   `:path` walks record keys and list positions from the value's root."
  [types spec v]
  (problem-at types spec v 0))

(defn ok?
  "Does `v` satisfy `spec` under the named `types`?"
  [types spec v]
  (nil? (problem-at types spec v 0)))

(declare project)

(defn- project-record [types fields v]
  (reduce (fn [acc k]
            (if (contains? v k)
              (assoc acc k (project types (get fields k) (get v k)))
              acc))
          {} (keys fields)))

(defn project
  "The declared view of `v`: records keep only declared keys, lists project
   each item, everything else is itself. The result still needs `ok?`."
  [types spec v]
  (let [t (spec-type types spec)]
    (cond
      (not (vector? t)) v
      (and (= :record (first t)) (map? v) (map? (nth t 1))) (project-record types (nth t 1) v)
      (and (= :list (first t)) (vector? v)) (mapv (fn [x] (project types (nth t 2) x)) v)
      :else v)))

;; ── a contract's own questions ───────────────────────────────────────────────

(defn intent
  "The contract entry for intent `op`, or nil for an undeclared intent."
  [contract op]
  (get (:intents contract) op))

(defn args-spec [contract op]
  [:record (or (:params (intent contract op)) {})])

(defn args-ok?
  "Do `args` satisfy intent `op`'s declared parameter record?"
  [contract op args]
  (and (some? (intent contract op))
       (ok? (:wire contract) (args-spec contract op) args)))

(defn explain-args
  "Why `args` do not satisfy intent `op`'s parameters, or nil."
  [contract op args]
  (if (nil? (intent contract op))
    (fail :unknown-intent (vec (keys (:intents contract))) op)
    (explain (:wire contract) (args-spec contract op) args)))

(defn board-ok? [contract board]
  (ok? (:wire contract) (:snapshot contract) board))

(defn explain-board [contract board]
  (explain (:wire contract) (:snapshot contract) board))

(defn board
  "The board a state shows: its projection onto the declared snapshot type."
  [contract state]
  (project (:wire contract) (:snapshot contract) state))

(defn problem-text
  "One line a person can act on, for a problem `explain` found."
  [p]
  (when (some? p)
    (let [at (if (empty? (:path p)) "the value" (str "at " (pr-str (:path p))))
          exp (:expected p)]
      (case (:problem p)
        :unknown-type     (str at ": " (pr-str exp) " is not a declared wire type")
        :malformed-type   (str at ": " (pr-str exp) " is not a wire type")
        :not-a-boolean    (str at ": expected true or false, got " (pr-str (:got p)))
        :not-an-integer   (str at ": expected an integer, got " (pr-str (:got p)))
        :not-text         (str at ": expected text, got " (pr-str (:got p)))
        :text-too-short   (str at ": text needs at least " (nth exp 1) " character" (if (= 1 (nth exp 1)) "" "s"))
        :text-too-long    (str at ": text may have at most " (nth exp 2) " character" (if (= 1 (nth exp 2)) "" "s"))
        :out-of-range     (str at ": " (pr-str (:got p)) " is outside " (nth exp 1) ".." (nth exp 2))
        :not-a-choice     (str at ": " (pr-str (:got p)) " is not one of " (pr-str (vec (rest exp))))
        :nested-too-deep  (str at ": nested deeper than " max-depth)
        :not-a-list       (str at ": expected a vector, got " (pr-str (:got p)))
        :list-too-long    (str at ": " (:got p) " items, at most " (nth exp 1) " allowed")
        :not-a-record     (str at ": expected a map, got " (pr-str (:got p)))
        :missing-key      (str at ": the key is missing")
        :undeclared-key   (str at ": the key is not declared")
        :unknown-intent   (str (pr-str (:got p)) " is not a declared intent; known: " (pr-str exp))
        (str at ": " (name (:problem p)))))))
