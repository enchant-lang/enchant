;; lab.lower — the bytecode tier's rewrites as readable rules, checked
;; against the runtime that applies them.
;;
;; The tier replaces a call such as (String/split s sep) with a faster
;; opcode once a function has been called a few times. Each replacement is
;; a claim: "the opcode gives what the builtin gives". In Rust that claim is
;; an unchecked match arm. Here it is a rule shaped like a Smell rule,
;;
;;   (deflower split-on-literal :safe
;;     (String/split ?s ?sep) => (%op str-split ?s ?sep)
;;     :when {?sep :literal-string})
;;
;; and the checker holds the runtime to it. It writes each rule's pattern
;; into ordinary functions, in every shape a program can take:
;;
;;   :params    each ?var arrives as an argument
;;   :inline    one ?var is written in the source as a literal
;;   :shadowed  the operator is a local function that shadows the builtin
;;
;; then runs them in a fresh runtime, calling each function past the point
;; where the tier compiles it. A rule holds when every call gives what the
;; first call gave. The values come from one awkward pool shared by all
;; rules, so a rule cannot pass by testing only the inputs its author
;; imagined: the regex separator that broke String/split is in the pool.

(ns lab.lower
  (:require [lab.check :as c]))

;; ── rules ───────────────────────────────────────────────────────────

(def rules (atom []))

(defn register! [rule]
  (swap! rules (fn [rs] (conj (vec (remove #(= (:name %) (:name rule)) rs)) rule)))
  rule)

(defmacro deflower
  "Declare a tier rewrite: (deflower name tier (pattern) => (replacement)
   :when {?var fact}). Everything is data, quoted for you."
  [name tier pattern _arrow replacement & opts]
  (list 'def name
        (list 'lab.lower/register!
              (list 'quote (merge {:name name :tier tier
                                   :pattern pattern :replacement replacement}
                                  (apply hash-map opts))))))

(defn vars [form]
  (vec (distinct (filter #(and (symbol? %) (starts-with? (str %) "?"))
                         (tree-seq seq? seq form)))))

;; ── the shared pool, as source text ─────────────────────────────────
;;
;; Source text, not values: a probe embeds it verbatim, so a regex stays a
;; regex literal and nothing depends on printing and reading back.

(def pool
  ["\"a b\"" "\" a  b \"" "\"a,b\"" "\"\"" "\"日本 語\"" "\"b\""
   "#\"\\s+\"" "#\",\"" "\" \"" "\",\""
   "nil" "true" ":k" "'s" "0" "1" "-1" "2" "1.5" "-0.0" "2147483648"
   "[1 2]" "[]" "(list 1 2)" "{:a 1}" "#{1}"])


;; ── probes ──────────────────────────────────────────────────────────

(def calls 8)

(defn- subst [form bind]
  (cond (seq? form) (apply list (map #(subst % bind) form))
        (vector? form) (mapv #(subst % bind) form)
        :else (get bind form form)))

(defn- body [pattern bind] (pr-str (subst pattern bind)))

(defn- join [xs] (apply str (interpose " " xs)))

(defn- probe-fn
  "Source of one probe function and the arguments its call site passes."
  [id rule shape args]
  (let [pattern (:pattern rule)
        vs (vars pattern)
        params (fn [vs] (mapv #(symbol (subs (str %) 1)) vs))]
    (case (first shape)
      :params
      {:src (str "(defn probe-" id " " (pr-str (params vs)) " "
                 (body pattern (zipmap vs (params vs))) ")")
       :call (mapv #(get args %) vs)}
      :inline
      (let [v (second shape)
            rest-vs (vec (remove #(= v %) vs))]
        {:src (str "(defn probe-" id " " (pr-str (params rest-vs)) " "
                   (body pattern (assoc (zipmap rest-vs (params rest-vs)) v (symbol "LITERAL"))) ")")
         :literal (get args v)
         :call (mapv #(get args %) rest-vs)})
      :shadowed
      (let [op (first pattern)]
        {:src (str "(defn probe-" id " " (pr-str (vec (cons op (params vs)))) " "
                   (body pattern (zipmap vs (params vs))) ")")
         :call (vec (cons "(fn [& _] :mine)" (map #(get args %) vs)))}))))

(defn- shapes [rule]
  (let [vs (vars (:pattern rule))
        op (first (:pattern rule))]
    (concat [[:params]]
            (map (fn [v] [:inline v]) vs)
            (when (and (symbol? op) (nil? (namespace op))) [[:shadowed]]))))

(defn- every-choice
  "Every assignment of pool values to `vs`."
  [vs]
  (reduce (fn [acc v] (for [m acc src pool] (assoc m v src))) [{}] vs))

(defn cases
  "Probe cases for `rule`, in every shape. With at most two ?vars, every
   combination of pool values (a bug may need two inputs at once: a regex
   separator AND a string with a space). With more, every pool value at
   every position, the rest drawn at random."
  [rule seed]
  (let [r (c/rng seed)
        vs (vars (:pattern rule))
        choices (if (<= (count vs) 2)
                  (every-choice vs)
                  (for [v vs src pool]
                    (assoc (zipmap vs (map (fn [_] (c/pick! r pool)) vs)) v src)))]
    (for [args choices shape (shapes rule)]
      {:shape shape :args args})))

(defn program
  "One file that defines every probe and prints the cases whose calls
   disagree with their first call."
  [rule cs]
  (let [fns (map-indexed (fn [i cs] (assoc (probe-fn i rule (:shape cs) (:args cs)) :id i)) cs)]
    (str "(defn outcome [f] (try [:ok (pr-str (f))] (catch e [:threw])))\n"
         (apply str
                (for [f fns]
                  (str (String/replace (:src f) "LITERAL" (or (:literal f) "LITERAL")) "\n")))
         "(println (pr-str (vec (keep identity [\n"
         (apply str
                (for [f fns]
                  (str "  (let [rs (mapv (fn [_] (outcome #(probe-" (:id f) " "
                       (join (:call f)) "))) (range " calls "))]"
                       " (when-not (apply = rs) [" (:id f) " (first rs) (some #(when (not= % (first rs)) %) rs)]))\n")))
         "]))))\n")))

;; ── checking ────────────────────────────────────────────────────────

(defn run!
  "Run `src` with the runtime at `ec`; the printed vector, or an error."
  [ec src]
  (let [path (str "/tmp/lab-lower-" (System/system_time) ".ec")]
    (File/write! path src)
    (let [r (System/cmd ec ["--cold" "run" path])
          out (nth r 0)
          code (nth r 1)
          line (last (remove empty? (String/split (str out) "\n")))]
      (if (and (= 0 code) line (starts-with? line "["))
        (try (read-string line) (catch e {:error (str "unreadable output: " (subs line 0 (min 200 (count line))))}))
        {:error (str "exit " code ": " (subs (str out) 0 (min 300 (count (str out)))))}))))

(defn check
  "Evidence for one rule against the runtime at `ec`: its verdict and one
   witness per shape that broke."
  [ec rule]
  (let [cs (vec (cases rule (hash (:name rule))))
        result (run! ec (program rule cs))]
    (if (map? result)
      {:rule (:name rule) :verdict :error :detail (:error result)}
      (let [witnesses (->> result
                           (map (fn [[id first-call later-call]]
                                  (merge (nth cs id) {:first first-call :later later-call})))
                           (group-by #(first (:shape %)))
                           vals
                           (mapv first))]
        {:rule (:name rule) :tier (:tier rule) :cases (count cs)
         :verdict (if (empty? witnesses) :checked :refuted)
         :witnesses witnesses}))))

(defn check-all [ec] (mapv #(check ec %) @rules))
