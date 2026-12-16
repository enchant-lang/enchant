(ns dev.verify.internal.main
  (:require [dev.verify.law :as law] [dev.verify.affine :as affine]
            [dev.build.jobs.cli :as cli] [logic.question :as question]
            [logic.kernel :as kernel] [datom :as d]))

(def ^:private options
  {"--assume" {:key :assumptions :type :multi}
   "--cases" {:key :cases :type :string}})

(defn- finite [f text]
  (let [cases (ec.data.json/decode text)]
    (when-not (and (vector? cases) (seq cases) (every? vector? cases))
      (throw "Expected a nonempty array of argument arrays"))
    (question/execute
      {:kind :forall
       :run (fn [] (mapv (fn [args] [args (question/decide (apply f args))]) cases))})))

(defn- arithmetic [root namespace name assumptions]
  (let [base (str (ec.data.bytes/gunzip (File/read! (str root "/normalize.ndjson.gz")))
                  (ec.data.bytes/gunzip (File/read! (str root "/transfer.tail.gz"))))
        result (affine/check namespace assumptions name base kernel/propext)]
    (assoc (dissoc result :definitions) :model
           (select-keys (:model result) [:status :checked :axioms :reason :message]))))

(defn- list-law [root namespace name]
  (let [conn (law/open ".enchant-cache/laws")]
    (try
      (let [r (law/check! conn namespace name (File/read! (str root "/program.ndjson")))]
        (if (and (= :refuted (:status r)) (not (contains? r :counterexample)))
          (assoc r :counterexample [(:input r)] :expected (:input r)) r))
      (finally (d/close! conn)))))

(defn- decided? [r]
  (contains? #{:conditional :holds :refuted} (:status r)))

(defn- check-target [root target {:keys [assumptions cases]}]
  (let [[namespace name :as parts] (ec.str/split target "/")]
    (when-not (and (= 2 (count parts)) (seq namespace) (seq name) (not (and cases assumptions)))
      (throw "Expected ns/fn with either --cases or --assume"))
    (when-not (ec.sys/loaded-ns? namespace)
      (ec.sys/load-file (or (ec.sys/source-path namespace) (throw (str "No namespace " namespace)))))
    (let [f (ec.ns/fetch namespace name)]
      (when-not (fn? f) (throw (str "No function " target)))
      (cond
        cases (finite f cases)
        assumptions (assoc (or (affine/counterexample namespace assumptions name)
                               (arithmetic root namespace name assumptions))
                           :premises assumptions)
        :else
        (let [form (get-in (ec.fn/definition f []) [:clauses 0 :body 0])
              op (when (list? form) (first form))]
          (if (contains? #{'= '<= '>= '< '> 'let 'if 'and} op)
            (let [poly (affine/check-polynomial namespace name)]
              (if (decided? poly)
                poly
                (let [sym (law/check-symmetry namespace name)]
                  (if (decided? sym)
                    sym
                    (if (= '= op)
                      (let [ll (list-law root namespace name)]
                        (if (decided? ll) ll poly))
                      poly)))))
            (let [ll (list-law root namespace name)]
              (if (decided? ll)
                ll
                (let [sym (law/check-symmetry namespace name)]
                  (if (decided? sym) sym ll))))))))))

(defn- run [root index args]
  (let [{:keys [ok error]} (cli/parse-args args options)
        target (first (:verb ok))]
    (if (or error (not= 1 (count (:verb ok))))
      {:status :unknown :reason :usage :message (or error "Expected ec prove ns/fn")}
      (let [callers (try (mapv :qname (ec.idx/impact target index)) (catch Exception _ nil))
            result (try (check-target root target (:args ok))
                        (catch Exception e {:status :unknown :reason :resolution :message (str e)}))]
        (assoc result :target target :affected-callers callers :compiler-proof-authority false)))))

(defn- display [result]
  (println (or (:target result) "prove") (name (:status result)))
  (doseq [field [:scope :premises :semantics :method :assumptions :assumes :checked :cache :counterexample
                 :expected :observed :left :right :reason :message]]
    (when (contains? result field) (println " " (name field) (pr-str (get result field)))))
  (when-let [status (get-in result [:model :status])]
    (println "  kernel" status (get-in result [:model :checked]) "declarations"))
  (println "  possible affected callers" (or (:affected-callers result) "index unavailable")))

(let [[root index & args] (ec.sys/argv)
      result (run root index (remove #{"--json"} args))]
  (if (some #{"--json"} args) (println (ec.data.json/encode result)) (display result))
  (when-not (contains? #{:conditional :holds} (:status result)) (ec.sys/exit 1)))
