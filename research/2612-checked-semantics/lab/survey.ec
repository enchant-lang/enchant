;; lab.survey — what the tier rewrites today, read from the Rust source,
;; and which of those rewrites survive a local that shadows the operator.
;;
;; No rules are declared here. The survey reads every builtin-lowering arm
;; in ec_vm.rs, so it covers the whole tier, and asks one question of each
;; unqualified operator: if a program binds that name locally,
;;
;;   (defn probe [count x] (count x))      ; count is the caller's function
;;
;; does the tiered function still call the local? Clojure scoping says it
;; must. The answer is the size of the bug class, not one instance of it.

(ns lab.survey
  (:require [lab.lower :as l]))

(def special-forms
  "Names a local cannot shadow, so a rewrite of them is always right."
  #{"quote" "do" "if" "let" "let*" "loop" "loop*" "recur" "fn" "fn*"
    "def" "var" "throw" "try" "case" "deref"})

(defn- emit-call-lines
  "The lines of ec_vm.rs's emit_call, where call heads become opcodes."
  [path]
  (let [lines (vec (String/split (File/read! path) "\n"))
        start (first (keep-indexed (fn [i l] (when (re-find #"fn emit_call\(" l) i)) lines))
        end (first (keep-indexed (fn [i l] (when (and (> i start) (re-find #"^    fn " l)) i)) lines))]
    (map-indexed (fn [i l] [(+ start i) l]) (subvec lines start end))))

(defn arms
  "[{:line n :names [...] :arity k}] for the builtin-lowering arms of
   ec_vm.rs. An arity guard (args.len() == k or >= k) gives the arity."
  [path]
  (vec (keep
           (fn [[i line]]
             (when-let [[_ head guard] (re-find #"^\s+((?:\"[^\"]+\"\s*\|\s*)*\"[^\"]+\")\s*(?:if\s+(.*?))?\s*=>" line)]
               (let [arity (some-> (re-find #"args\.len\(\) (?:==|>=|>) (\d+)" (or guard "")) second read-string)]
                 {:line (inc i)
                  :names (mapv second (re-seq #"\"([^\"]+)\"" head))
                  :arity (cond (nil? arity) 1
                               (re-find #"args\.len\(\) > " (or guard "")) (inc arity)
                               :else arity)})))
           (emit-call-lines path))))

(defn operators
  "Unqualified operator names a program could shadow, with an arity."
  [path]
  (->> (arms path)
       (mapcat (fn [a] (map (fn [n] [n (:arity a)]) (:names a))))
       (filter (fn [[n _]] (re-find #"^[a-z*+!<>=?-][a-z0-9*+!<>=?-]*$" n)))
       (remove (fn [[n _]] (contains? special-forms n)))
       (into (sorted-map))))

(defn program [ops]
  (str "(defn outcome [f] (try [:ok (pr-str (f))] (catch e [:threw])))\n"
       (apply str
              (map-indexed
                (fn [i [op arity]]
                  (let [xs (mapv #(str "x" %) (range arity))]
                    (str "(defn probe-" i " [" op " " (apply str (interpose " " xs)) "] ("
                         op " " (apply str (interpose " " xs)) "))\n")))
                ops))
       "(println (pr-str (vec (keep identity [\n"
       (apply str
              (map-indexed
                (fn [i [op arity]]
                  (str "  (let [rs (mapv (fn [_] (outcome #(probe-" i " (fn [& _] :mine) "
                       (apply str (interpose " " (repeat arity "1"))) "))) (range " l/calls "))]"
                       " (when-not (every? #(= [:ok \":mine\"] %) rs) [" (pr-str op) " (some #(when (not= [:ok \":mine\"] %) %) rs)]))\n"))
                ops))
       "]))))\n"))

(defn shadowing
  "{:operators n :rewrites-a-local [[op what-the-tier-returned] ...]}"
  [ec path]
  (let [ops (vec (operators path))
        result (l/run! ec (program ops))]
    (if (map? result)
      result
      {:operators (count ops) :rewrites-a-local result})))
