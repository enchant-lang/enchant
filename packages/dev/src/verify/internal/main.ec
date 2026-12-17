(ns dev.verify.internal.main
  (:require [compiler.optimize :as optimize]
            [dev.verify.law :as law] [dev.verify.affine :as affine]
            [dev.build.jobs.cli :as cli] [logic.question :as question]
            [logic.kernel :as kernel] [datom :as d]))

(def ^:private options
  {"--assume" {:key :assumptions :type :multi}
   "--cases" {:key :cases :type :string}
   "--machine" {:key :machine :type :bool}
   "--pass" {:key :pass :type :string}
   "--policy" {:key :policy :type :string}})

(defn- finite [f text]
  (let [cases (ec.data.json/decode text)]
    (when-not (and (vector? cases) (seq cases) (every? vector? cases))
      (throw "Expected a nonempty array of argument arrays"))
    (question/execute
      {:kind :forall
       :run (fn [] (mapv (fn [args] [args (question/decide (apply f args))]) cases))})))

(defn- resolve-policy [policy-name default-name]
  (let [chosen (or policy-name default-name)]
    [chosen (kernel/policy chosen)]))

(defn- arithmetic [conn root namespace name assumptions machine? policy-name]
  (let [[policy-label policy] (resolve-policy policy-name (if machine? "quot" "propext"))
        prefix (str (ec.data.bytes/gunzip (File/read! (str root "/normalize.ndjson.gz")))
                    (ec.data.bytes/gunzip (File/read! (str root "/transfer.tail.gz"))))
        base (if machine?
               (str prefix (ec.data.bytes/gunzip (File/read! (str root "/tree.tail.gz"))))
               prefix)
        result (if machine?
                 (affine/check-machine namespace assumptions name base policy conn)
                 (affine/check namespace assumptions name base policy conn))
        model-keys (if machine?
                     [:status :checked :axioms :reason :message :source-connection]
                     [:status :checked :axioms :reason :message])]
    (assoc (dissoc result :definitions)
           :policy policy-label
           :semantics (if machine? :signed-64-bit-word-with-bigint-fallback :mathematical-integers)
           :model (select-keys (:model result) model-keys))))

(defn- list-law [conn root namespace name policy-name]
  (let [[policy-label policy] (resolve-policy policy-name "none")
        r (law/check! conn namespace name (File/read! (str root "/program.ndjson")) policy)
        r (assoc r :policy policy-label)]
    (if (and (= :refuted (:status r)) (not (contains? r :counterexample)))
      (assoc r :counterexample [(:input r)] :expected (:input r)) r)))

(defn- polynomial [conn root namespace name policy-name]
  (let [[policy-label policy] (resolve-policy policy-name "propext")
        linear-loader (fn [] (ec.data.bytes/gunzip (File/read! (str root "/linear.ndjson.gz"))))
        r (affine/check-polynomial namespace name {:conn conn :linear-base linear-loader :policy policy})]
    (if (:model r)
      (assoc r :policy policy-label
             :model (select-keys (:model r) [:status :checked :branches :axioms :reason :message]))
      r)))

(defn- pass-validation [conn root namespace name pass-name policy-name]
  (when-not (contains? #{"optimize" "egraph"} pass-name)
    (throw (str "Unsupported --pass " pass-name " (expected optimize or egraph)")))
  (let [[policy-label policy] (resolve-policy policy-name "propext")
        linear-loader (fn [] (ec.data.bytes/gunzip (File/read! (str root "/linear.ndjson.gz"))))
        pass-opts (if (= "egraph" pass-name)
                    {:conn conn :linear-base linear-loader :policy policy
                     :pass-fn optimize/saturate-form-in
                     :pass-name "compiler.optimize/saturate-form-in"}
                    {:conn conn :linear-base linear-loader :policy policy})
        r (affine/validate-pass namespace name pass-opts)]
    (if (:model r)
      (assoc r :policy policy-label
             :model (select-keys (:model r) [:status :checked :branches :axioms :reason :message]))
      r)))

(defn- decided? [r]
  (contains? #{:conditional :holds :refuted} (:status r)))

(defn- check-target [conn root target {:keys [assumptions cases machine pass policy]}]
  (let [[namespace name :as parts] (ec.str/split target "/")]
    (when-not (and (= 2 (count parts)) (seq namespace) (seq name) (not (and cases assumptions)))
      (throw "Expected ns/fn with either --cases or --assume"))
    (when (and machine (not assumptions))
      (throw "--machine requires at least one --assume predicate"))
    (when (and pass (or cases assumptions machine))
      (throw "--pass cannot be combined with --cases, --assume or --machine"))
    (when policy (kernel/policy policy))
    (when-not (ec.sys/loaded-ns? namespace)
      (ec.sys/load-file (or (ec.sys/source-path namespace) (throw (str "No namespace " namespace)))))
    (let [f (ec.ns/fetch namespace name)]
      (when-not (fn? f) (throw (str "No function " target)))
      (cond
        cases (finite f cases)
        pass (pass-validation conn root namespace name pass policy)
        assumptions (assoc (or (affine/counterexample namespace assumptions name)
                               (arithmetic conn root namespace name assumptions machine policy))
                           :premises assumptions)
        :else
        (let [form (get-in (ec.fn/definition f []) [:clauses 0 :body 0])
              op (when (list? form) (first form))]
          (if (contains? #{'= '<= '>= '< '> 'let 'if 'and} op)
            (let [poly (polynomial conn root namespace name policy)]
              (if (or (decided? poly) (:model poly))
                poly
                (let [sym (law/check-symmetry namespace name conn)]
                  (if (decided? sym)
                    sym
                    (if (= '= op)
                      (let [ll (list-law conn root namespace name policy)]
                        (if (decided? ll) ll poly))
                      poly)))))
            (let [ll (list-law conn root namespace name policy)]
              (if (decided? ll)
                ll
                (let [sym (law/check-symmetry namespace name conn)]
                  (if (decided? sym) sym ll))))))))))

(defn- run [root index args]
  (let [{:keys [ok error]} (cli/parse-args args options)
        target (first (:verb ok))]
    (if (or error (not= 1 (count (:verb ok))))
      {:status :unknown :reason :usage :message (or error "Expected ec prove ns/fn")}
      (let [callers (try (mapv :qname (ec.idx/impact target index)) (catch Exception _ nil))
            conn (law/open ".enchant-cache/laws")]
        (try
          (let [result (try (check-target conn root target (:args ok))
                            (catch Exception e {:status :unknown :reason :resolution :message (str e)}))
                cached-deps (law/dependents conn target)]
            (assoc result :target target :affected-callers callers
                   :cached-dependents cached-deps :compiler-proof-authority false))
          (finally (d/close! conn)))))))

(defn- display [result]
  (println (or (:target result) "prove") (name (:status result)))
  (doseq [field [:scope :pass :changed? :premises :policy :semantics :method :assumptions :assumes
                 :checked :cache :counterexample :expected :observed :left :right
                 :raw-value :optimized-value :reason :message]]
    (when (contains? result field) (println " " (name field) (pr-str (get result field)))))
  (when-let [status (get-in result [:model :status])]
    (println "  kernel" status (get-in result [:model :checked]) "declarations"))
  (println "  possible affected callers" (or (:affected-callers result) "index unavailable"))
  (when (seq (:cached-dependents result))
    (println "  cached dependents" (:cached-dependents result))))

(let [[root index & args] (ec.sys/argv)
      result (run root index (remove #{"--json"} args))]
  (if (some #{"--json"} args) (println (ec.data.json/encode result)) (display result))
  (when-not (contains? #{:conditional :holds} (:status result)) (ec.sys/exit 1)))
