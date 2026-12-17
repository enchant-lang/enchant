;; Enchant-native `clojure.test` compatibility layer.
;; Pure Enchant implementation backed by atoms (no external runtime dependencies).

(ns ^:native clojure.test)

(def ^:private registry (atom {}))
(def ^:private fixtures (atom {}))
(def ^:private run-state (atom {:pass 0 :fail 0 :error 0 :failures [] :contexts []}))

(defn reset-registry!
  ([] (reset! registry {}) (reset! fixtures {}))
  ([ns-name]
   (swap! registry dissoc (str ns-name))
   (swap! fixtures dissoc (str ns-name))))

(defn register-test! [ns-name test-name f]
  (let [ns-s (str ns-name)
        t-s (str test-name)
        entry {:name t-s :test-fn f}]
    (swap! registry
           (fn [m]
             (let [cur (or (get m ns-s) [])
                   filtered (vec (filter (fn [e] (not= (:name e) t-s)) cur))]
               (assoc m ns-s (conj filtered entry)))))
    nil))

(defn registered-tests [ns-name]
  (or (get @registry (str ns-name)) []))

(defn registered-namespaces []
  (vec (keys @registry)))

(defn function? [x]
  (fn? x))

(defn use-fixtures* [ns-s kind & fns]
  (let [ns-str (str ns-s)]
    (swap! fixtures
           (fn [m]
             (let [cur (or (get m ns-str) {:once [] :each []})]
               (assoc m ns-str (assoc cur kind (vec fns))))))
    nil))

(defmacro use-fixtures [kind & fns]
  `(clojure.test/use-fixtures* (ec.env/current-ns) ~kind ~@fns))

(defn testing-contexts-str []
  (let [ctxs (:contexts @run-state)]
    (if (empty? ctxs)
      ""
      (apply str (interpose " " ctxs)))))

(defn with-context [desc f]
  (swap! run-state update :contexts conj (str desc))
  (try
    (f)
    (finally
      (swap! run-state update :contexts (fn [cs] (if (empty? cs) [] (vec (butlast cs))))))))

(defn record-pass! []
  (swap! run-state update :pass inc)
  true)

(defn record-fail! [form msg expected actual]
  (swap! run-state
         (fn [st]
           (-> st
               (update :fail inc)
               (update :failures conj {:type :fail
                                       :context (testing-contexts-str)
                                       :form form
                                       :msg msg
                                       :expected expected
                                       :actual actual}))))
  false)

(defn record-error! [form msg err]
  (swap! run-state
         (fn [st]
           (-> st
               (update :error inc)
               (update :failures conj {:type :error
                                       :context (testing-contexts-str)
                                       :form form
                                       :msg msg
                                       :actual err}))))
  false)

(defn do-report [m]
  (let [t (:type m)]
    (cond
      (= t :pass) (record-pass!)
      (= t :fail) (record-fail! (:form m) (:message m) (:expected m) (:actual m))
      (= t :error) (record-error! (:form m) (:message m) (:actual m))
      :else nil)))

(defmulti assert-expr (fn [msg form] (if (seq? form) (first form) :default)))
(defmethod assert-expr :default [_ _] nil)

(defmulti ^:dynamic report :type)
(defmethod report :default [m] (do-report m))

(defn is-eval [form msg thunk]
  (try
    (let [v (thunk)]
      (if v
        (report {:type :pass :message msg :expected form :actual v})
        (report {:type :fail :form form :message msg :expected form :actual v})))
    (catch e
      (report {:type :error :form form :message msg :expected form :actual e}))))

(defn is-eq-eval [form msg fa fb]
  (try
    (let [a (fa)
          b (fb)]
      (if (= a b)
        (report {:type :pass :message msg :expected a :actual b})
        (report {:type :fail :form form :message msg :expected a :actual b})))
    (catch e
      (report {:type :error :form form :message msg :expected form :actual e}))))

(defn is-thrown-eval [form msg thunk]
  (try
    (let [v (thunk)]
      (report {:type :fail :form form :message msg :expected :exception :actual v}))
    (catch _e
      (report {:type :pass :message msg :expected form :actual _e}))))

(defn is-thrown-with-msg-eval [form msg re thunk]
  (try
    (let [v (thunk)]
      (report {:type :fail :form form :message msg :expected [:exception re] :actual v}))
    (catch e
      (let [s (or (ex-message e) (str e))
            pat (if (string? re) (re-pattern re) re)]
        (if (re-find pat (str s))
          (report {:type :pass :message msg :expected pat :actual s})
          (report {:type :fail :form form :message msg :expected pat :actual s}))))))

(defn- subst-form [env form]
  (cond
    (symbol? form) (if (contains? env form) (get env form) form)
    (vector? form) (mapv (fn [x] (subst-form env x)) form)
    (set? form) (into #{} (map (fn [x] (subst-form env x)) form))
    (map? form) (into {} (map (fn [[k v]] [(subst-form env k) (subst-form env v)]) form))
    (seq? form) (apply list (map (fn [x] (subst-form env x)) form))
    :else form))

(defmacro deftest [name & body]
  (let [actual-body (if (and (> (count body) 1) (string? (first body)))
                      (rest body)
                      body)
        fn-form `(fn [] ~@actual-body)
        name-meta (with-meta name (assoc (or (meta name) {}) :test fn-form))]
    `(do
       (def ~name-meta ~fn-form)
       (clojure.test/register-test!
         (ec.env/current-ns)
         ~(str name)
         ~name)
       (var ~name))))

(defmacro testing [desc & body]
  `(clojure.test/with-context ~desc (fn [] ~@body)))

(defmacro is
  ([form] `(clojure.test/is ~form nil))
  ([form msg]
   (if (seq? form)
     (let [op (first form)
           op-name (when (symbol? op) (name op))
           args (rest form)]
       (cond
         (and (= op-name "=") (= (count args) 2))
         (let [[a b] args]
           `(clojure.test/is-eq-eval '~form ~msg (fn [] ~a) (fn [] ~b)))

         (= op-name "thrown?")
         (let [body (if (> (count args) 1) (rest args) args)]
           `(clojure.test/is-thrown-eval '~form ~msg (fn [] ~@body)))

         (= op-name "thrown-with-msg?")
         (if (>= (count args) 3)
           (let [re (second args)
                 body (drop 2 args)]
             `(clojure.test/is-thrown-with-msg-eval '~form ~msg ~re (fn [] ~@body)))
           (let [re (first args)
                 body (rest args)]
             `(clojure.test/is-thrown-with-msg-eval '~form ~msg ~re (fn [] ~@body))))

         :else
         `(clojure.test/is-eval '~form ~msg (fn [] ~form))))
     `(clojure.test/is-eval '~form ~msg (fn [] ~form)))))

(defmacro are [argv expr & rows]
  (if (empty? rows)
    `true
    (let [n (count argv)]
      (if (= n 0)
        `(do ~@(map (fn [_] `(clojure.test/is ~expr)) rows))
        (let [chunks (partition n rows)
              checks (map (fn [row]
                            (let [env (zipmap argv row)
                                  inst (subst-form env expr)]
                              `(clojure.test/is ~inst)))
                          chunks)]
          `(do ~@checks))))))

(defn- compose-fixtures [fs]
  (reduce (fn [f g] (fn [inner] (f (fn [] (g inner)))))
          (fn [inner] (inner))
          fs))

(defn test-var [v]
  (when-let [t (:test (meta v))]
    (report {:type :begin-test-var :var v})
    (try
      (t)
      (catch e
        (report {:type :error :message "Uncaught exception, not in assertion." :expected nil :actual e})))
    (report {:type :end-test-var :var v})))

(defn test-vars [vars]
  (doseq [[ns-s ns-vars] (group-by (fn [v] (or (namespace v) (ec.env/current-ns))) vars)]
    (let [with-test (filter (fn [v] (:test (meta v))) ns-vars)]
      (when (seq with-test)
        (let [ns-fix (or (get @fixtures ns-s) {:once [] :each []})
              each-wrap (compose-fixtures (:each ns-fix))]
          (doseq [v with-test]
            (each-wrap (fn [] (test-var v)))))))))

(defn run-ns-report
  "Run all registered tests for `ns-name`.
   Optional `opts` map: {:xfail #{\"test-name\" ...} :skip #{\"test-name\" ...}}."
  ([ns-name] (run-ns-report ns-name {}))
  ([ns-name opts]
   (let [ns-s (str ns-name)
         tests (registered-tests ns-s)
         xfail-set (or (:xfail opts) #{})
         skip-set (or (:skip opts) #{})
         ns-fix (or (get @fixtures ns-s) {:once [] :each []})
         once-wrap (compose-fixtures (:once ns-fix))
         each-wrap (compose-fixtures (:each ns-fix))
         acc (atom {:ns ns-s
                    :total (count tests)
                    :passed []
                    :failed []
                    :xfail []
                    :xpass []
                    :skipped []
                    :assertions 0
                    :failure-details []})]
     (once-wrap
       (fn []
         (doseq [{:keys [name test-fn]} tests]
           (if (contains? skip-set name)
             (swap! acc update :skipped conj name)
             (do
               (reset! run-state {:pass 0 :fail 0 :error 0 :failures [] :contexts []})
               (try
                 (each-wrap test-fn)
                 (catch e
                   (record-error! (list 'deftest name) "uncaught exception in deftest" e)))
               (let [st @run-state
                     ok? (and (= 0 (:fail st)) (= 0 (:error st)))
                     expected-fail? (contains? xfail-set name)]
                 (swap! acc update :assertions + (:pass st) (:fail st) (:error st))
                 (cond
                   (and ok? expected-fail?)
                   (swap! acc update :xpass conj name)

                   ok?
                   (swap! acc update :passed conj name)

                   expected-fail?
                   (swap! acc update :xfail conj name)

                   :else
                   (do
                     (swap! acc update :failed conj name)
                     (swap! acc update :failure-details conj
                            {:test name :failures (:failures st)})))))))))
     @acc)))

(defn run-tests
  ([] (run-tests (ec.env/current-ns)))
  ([ns-name]
   (let [r (run-ns-report ns-name)]
     {:test (:total r)
      :pass (count (:passed r))
      :fail (count (:failed r))
      :error 0
      :assertions (:assertions r)})))

(defn run-all-tests []
  (mapv run-ns-report (registered-namespaces)))
