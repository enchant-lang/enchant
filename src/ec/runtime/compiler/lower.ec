(ns ^:native ec.runtime.compiler.lower)

;; ============================================================================
;; ec.runtime.compiler.lower — the tier's rewrites as rules, held to the binary
;;
;; After a few calls the bytecode tier replaces a call such as
;; (String/split s sep) with an opcode, and after more calls compiles it to
;; machine code. Each replacement claims "the opcode gives what the builtin
;; gives". In ec_vm.rs that claim is a match arm. Here it is a rule, shaped
;; like a Smell rule:
;;
;;   (deflower split-on-literal :safe
;;     (String/split ?s ?sep) => (%op str-split ?s ?sep)
;;     :when {?sep :literal-string})
;;
;; `check` holds the running binary to each rule. It writes the pattern into
;; ordinary functions in every shape a program can take,
;;
;;   :params    every ?var arrives as an argument
;;   :inline    one ?var is written in the source as a literal
;;   :shadowed  the operator is a local function that shadows the builtin
;;
;; over every pair of values from one shared pool, runs them in a fresh
;; process of this binary, and calls each function past both tier-ups. A
;; rule holds when every call gives what the first call gave. The pool
;; contains a regex separator: that is the input that broke String/split.
;;
;; Today the rules mirror arms in ec_vm.rs. The plan is for the arms to be
;; generated from them; see research/2612-checked-semantics.
;; ============================================================================

(def rules (atom []))

(defn register! [rule]
  (swap! rules (fn [rs] (conj (vec (remove #(= (:name %) (:name rule)) rs)) rule)))
  rule)

(defmacro deflower
  "Declare a tier rewrite: (deflower name tier (pattern) => (replacement)
   :when {?var fact}). Pattern, replacement and options are data, quoted
   for you; a rule changes no code by being declared."
  [name tier pattern _arrow replacement & opts]
  (list 'def name
        (list 'ec.runtime.compiler.lower/register!
              (list 'quote (merge {:name name :tier tier :pattern pattern :replacement replacement}
                                  (apply hash-map opts))))))

;; ── the rules (ec_vm.rs emit_call) ──────────────────────────────────────────

(deflower split-on-literal :safe
  (String/split ?s ?sep) => (%op str-split ?s ?sep)
  :when {?sep :literal-string})
(deflower starts-with :safe (starts-with? ?s ?prefix) => (%op str-starts-with ?s ?prefix))
(deflower slice-from  :safe (String/slice ?s ?i) => (%op str-slice2 ?s ?i))
(deflower max-of-two  :safe (max ?a ?b) => (%op max ?a ?b))
(deflower min-of-two  :safe (min ?a ?b) => (%op min ?a ?b))
(deflower conj-one    :safe (conj ?c ?x) => (%op conj-move ?c ?x))
(deflower count-of    :safe (count ?x) => (%op count ?x))
(deflower get-key     :safe (get ?m ?k) => (%op get ?m ?k))
(deflower contains    :safe (contains? ?m ?k) => (%op contains ?m ?k))
(deflower negate      :safe (not ?x) => (%op not ?x))
(deflower keyword-of  :safe (keyword ?x) => (%op keyword ?x))
(deflower first-of    :safe (first ?x) => (%op first ?x))
(deflower second-of   :safe (second ?x) => (%op second ?x))
(deflower nth-of      :safe (nth ?c ?i) => (%op nth ?c ?i))

;; ── probes ──────────────────────────────────────────────────────────────────

(def pool
  "Arguments as source text, so a regex stays a regex literal."
  ["\"a b\"" "\" a  b \"" "\"a,b\"" "\"\"" "\"日本 語\"" "\"b\""
   "#\"\\s+\"" "#\",\"" "\" \"" "\",\""
   "nil" "true" ":k" "'s" "0" "1" "-1" "2" "1.5" "-0.0" "2147483648"
   "[1 2]" "[]" "(list 1 2)" "{:a 1}" "#{1}" "{:a 1 :b 2}" "#{1 2}"])

(def calls
  "Past the bytecode tier (call 4) and the machine-code tier (call 64)."
  70)

(defn vars [form]
  (vec (distinct (filter #(and (symbol? %) (starts-with? (str %) "?"))
                         (tree-seq seq? seq form)))))

(defn- subst [form bind]
  (cond (seq? form) (apply list (map #(subst % bind) form))
        (vector? form) (mapv #(subst % bind) form)
        :else (get bind form form)))

(defn- param [v] (symbol (subs (str v) 1)))
(defn- spaced [xs] (apply str (interpose " " xs)))

(defn- shapes [rule]
  (let [op (first (:pattern rule))]
    (concat [[:params]]
            (map (fn [v] [:inline v]) (vars (:pattern rule)))
            (when (nil? (namespace op)) [[:shadowed]]))))

(defn- choices
  "Every assignment of pool values for up to two ?vars; with more, every
   value at every position and the rest from a fixed rotation."
  [vs]
  (if (<= (count vs) 2)
    (reduce (fn [acc v] (for [m acc src pool] (assoc m v src))) [{}] vs)
    (for [v vs [i src] (map-indexed vector pool)]
      (assoc (zipmap vs (map-indexed (fn [j _] (nth pool (mod (+ i j) (count pool)))) vs)) v src))))

(defn cases [rule]
  (for [args (choices (vars (:pattern rule))) shape (shapes rule)]
    {:shape shape :args args}))

(defn- probe
  "One probe function's source and the arguments its call site passes."
  [id rule {:keys [shape args]}]
  (let [pattern (:pattern rule)
        vs (vars pattern)
        kept (if (= :inline (first shape)) (vec (remove #(= (second shape) %) vs)) vs)
        bind (cond-> (zipmap kept (map param kept))
               (= :inline (first shape)) (assoc (second shape) (symbol "LITERAL")))
        params (cond->> (mapv param kept)
                 (= :shadowed (first shape)) (cons (first pattern)))
        src (str "(defn probe-" id " [" (spaced params) "] " (pr-str (subst pattern bind)) ")")]
    {:src (if (= :inline (first shape)) (String/replace src "LITERAL" (get args (second shape))) src)
     :call (cond->> (mapv #(get args %) kept)
             (= :shadowed (first shape)) (cons "(fn [& _] :mine)"))}))

(defn program
  "Source that defines every probe and prints, for each one whose calls
   disagree, [id first-outcome differing-outcome]."
  [rule cs]
  (let [ps (map-indexed (fn [i c] (probe i rule c)) cs)]
    (str "(defn outcome [f] (try [:ok (pr-str (f))] (catch e [:threw])))\n"
         (apply str (map #(str (:src %) "\n") ps))
         "(println (pr-str (vec (keep identity [\n"
         (apply str
                (map-indexed
                  (fn [i p]
                    (str "(let [rs (mapv (fn [_] (outcome #(probe-" i " " (spaced (:call p)) "))) (range " calls "))]"
                         " (when-not (apply = rs) [" i " (first rs) (some #(when (not= % (first rs)) %) rs)]))\n"))
                  ps))
         "]))))\n")))

(defn- spawn-probe
  "Run the probe file. A busy machine can refuse a new process for a moment
   (EAGAIN); try again a few times before reporting it."
  [path]
  (loop [attempt 1]
    (let [r (try (System/cmd "/proc/self/exe" ["--cold" "run" path])
                 (catch e (if (and (< attempt 5) (re-find #"temporarily unavailable" (str (ex-message e))))
                            ::retry
                            (throw e))))]
      (if (= ::retry r)
        (do (ec.runtime.process/sleep (* 200 attempt)) (recur (inc attempt)))
        r))))

(defn run-program!
  "Run `src` in a fresh process of this binary. The printed vector, or
   {:error ...}."
  [src]
  (let [path (str (ec.sys/tmp-dir) "/tier-probe-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ec")]
    (File/write! path src)
    (try
      (let [r (spawn-probe path)
            out (str (nth r 0))
            line (last (remove empty? (String/split out "\n")))]
        (if (and (= 0 (nth r 1)) line (starts-with? line "["))
          (try (read-string line) (catch _ {:error (str "unreadable probe output: " line)}))
          {:error (str "probe exited " (nth r 1) ": " (subs out 0 (min 400 (count out))))}))
      (finally (ec.io.fs/rm-rf path)))))

(defn check
  "Evidence for `rule` against this binary: {:rule :verdict :cases
   :witnesses}, one witness per shape that broke."
  [rule]
  (let [cs (vec (cases rule))
        result (run-program! (program rule cs))]
    (if (map? result)
      {:rule (:name rule) :verdict :error :detail (:error result)}
      (let [witnesses (->> result
                           (map (fn [[id a b]] (merge (nth cs id) {:first a :later b})))
                           (group-by #(first (:shape %)))
                           vals
                           (mapv first))]
        {:rule (:name rule) :cases (count cs)
         :verdict (if (empty? witnesses) :checked :refuted)
         :witnesses witnesses}))))

(defn check-all [] (mapv check @rules))
