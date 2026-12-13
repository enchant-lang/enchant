(ns ^:native ec.dev.live.realm.revision
  (:require [ec.dev.build.image :as build]))

;; Service callbacks use the pure first-order subset of Enchant. Resolve every
;; application call to a lexical binding in the artifact so an archived caller
;; cannot silently pick up a helper from the live REPL.
(def ^:private primitives
  '#{+ - * quot mod inc dec min max = not= < <= > >= and or not if nil? some?
     int? string? keyword? vector? map? contains? get get-in assoc assoc-in
     dissoc conj count first second nth empty? str})

(defn- binder? [s]
  (and (symbol? s) (re-matches #"[A-Za-z_][A-Za-z0-9_?!-]*" (str s))
       (not (contains? primitives s)) (not (contains? '#{let fn defn nil true false} s))))

(defn- check-expr [expr locals functions]
  (cond
    (symbol? expr)
    (when-not (contains? locals expr) (throw (str "unbound revision value " expr)))

    (list? expr)
    (let [[op & args] expr]
      (if (= op 'let)
        (let [[bindings body] args]
          (when-not (and (= 2 (count args)) (vector? bindings) (even? (count bindings)))
            (throw "invalid revision let"))
          (loop [bs bindings scope locals]
            (if (seq bs)
              (let [[name rhs] bs]
                (when-not (and (binder? name) (not (contains? functions name))) (throw "invalid local name"))
                (check-expr rhs scope functions)
                (recur (drop 2 bs) (conj scope name)))
              (check-expr body scope functions))))
        (do
          (when-not (or (keyword? op) (contains? primitives op) (contains? functions op))
            (throw (str "unresolved revision call " op)))
          (doseq [arg args] (check-expr arg locals functions)))))

    (map? expr)
    (doseq [[k v] expr] (check-expr k locals functions) (check-expr v locals functions))
    (vector? expr) (doseq [v expr] (check-expr v locals functions))
    (or (nil? expr) (boolean? expr) (number? expr) (keyword? expr) (string? expr)) true
    :else (throw "unsupported revision literal")))

(defn- compile-files [files]
  (when-not (and (vector? files) (seq files)
                 (= (count files) (count (set (mapv first files)))))
    (throw "expected ordered revision files with distinct paths"))
  (loop [remaining files functions #{} bindings [] exports {}]
    (if (empty? remaining)
      (pr-str (list 'let bindings exports))
      (let [[path source] (first remaining)
            forms (ec.edn/read-string-all source)
            [tag name params body :as form] (first forms)
            info (ec.anf/inspect source)]
        (when-not (and (string? path) (string? source) (= 1 (count forms)) (= tag 'defn)
                       (= 4 (count form)) (binder? name) (not (contains? functions name))
                       (vector? params) (= (count params) (count (set params)))
                       (every? (fn [p] (and (binder? p) (not (contains? functions p)))) params)
                       (empty? (:witnesses (:deep info))))
          (throw (str "revision definition refused in " path)))
        (check-expr body (set params) functions)
        (recur (rest remaining) (conj functions name)
               (conj (conj bindings name) (list 'fn params body))
               (assoc exports (keyword (str name)) name))))))

(defn- identity-of [runtime files artifact]
  (build/hash-source (pr-str [1 runtime files (build/hash-source artifact)])))

(defn- execute [artifact entry args]
  (ec.realm/run-isolated
    {:reap? true :fuel-limit 100000 :max-heap-bytes 1048576
     :caps {:cmd false :net false :fs-roots [] :max-actors 0}}
    (fn []
      (let [f (get (ec.sys/eval-string artifact) entry)]
        (when-not f (throw (str "missing revision entry " entry)))
        (apply f args)))))

(defn prepare
  "Compile the ordered source closure, run every [entry args expected] example,
   and return data that can be archived and independently verified."
  [files examples]
  (when-not (and (vector? examples) (seq examples)) (throw "revision requires a canary"))
  (let [artifact (compile-files files)
        runtime (ec.sys/runtime-id)
        id (identity-of runtime files artifact)]
    (doseq [[entry args expected :as test] examples]
      (when-not (and (= 3 (count test)) (keyword? entry) (vector? args)
                     (= expected (execute artifact entry args)))
        (throw (str "candidate failed " entry))))
    {:id id :runtime runtime :files files :artifact artifact :evidence (build/hash-source (pr-str examples)) :examples examples}))

(defn verify [revision]
  (when-not (= (:runtime revision) (ec.sys/runtime-id)) (throw "historical runtime unavailable"))
  (let [checked (prepare (:files revision) (:examples revision))]
    (when-not (= checked revision) (throw "revision identity or evidence mismatch"))
    checked))

(defn invoke
  "Run an archived callback in a fresh realm with its original lexical dependencies."
  [revision entry args]
  (when-not (= (:runtime revision) (ec.sys/runtime-id)) (throw "historical runtime unavailable"))
  (when-not (= (:id revision) (identity-of (:runtime revision) (:files revision) (:artifact revision)))
    (throw "revision identity mismatch"))
  ;; Reproduce the executable from source before allowing an imported artifact to run.
  (when-not (= (compile-files (:files revision)) (:artifact revision))
    (throw "revision artifact mismatch"))
  (execute (:artifact revision) entry args))

(defn bind
  "Check a stored revision once and return a process-local callable."
  [candidate]
  (let [checked (verify candidate)
        artifact (:artifact checked)]
    (fn [entry args] (execute artifact entry args))))
