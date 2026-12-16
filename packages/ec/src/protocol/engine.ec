(ns ec.protocol.engine
  "Pure-Enchant extensible protocol & custom dispatch engine (Frontier 6).

   Demonstrates replacing hidden Rust `SharedWorld.protocols` side-tables with
   first-class Enchant closures backed by immutable copy-on-write dispatch maps:
   - Single-type + `:extend-via-metadata` protocol dispatch
   - Multi-argument multiple dispatch (`[(type-tag a) (type-tag b)]`)
   - Priority-ordered predicate dispatch
   - Contract/spec-checked protocol wrappers
   All with zero Rust lock tables and 100% live REPL introspectability.")

(defn type-tag
  "Fast canonical runtime type tag for Enchant values (record `:__type`, map, vec, int, string, etc.)."
  [x]
  (cond
    (nil? x) :nil
    (map? x) (or (:__type x) :map)
    (vector? x) :vector
    (string? x) :string
    (int? x) :int
    (float? x) :float
    (keyword? x) :keyword
    (symbol? x) :symbol
    (set? x) :set
    (boolean? x) :bool
    :else :default))

(defn make-protocol
  "Create a first-class pure-Enchant protocol with named methods.
   Options: `:extend-via-metadata` (boolean), `:contracts` `{method-kw {:pre fn :post fn}}`.
   Returns a protocol descriptor map whose `:methods` holds callable dispatch closures."
  ([proto-name method-names] (make-protocol proto-name method-names {}))
  ([proto-name method-names opts]
   (let [meta-ext? (boolean (:extend-via-metadata opts))
         contracts (or (:contracts opts) {})
         table (atom {})
         methods
         (reduce
           (fn [acc mname]
             (let [mkey (keyword mname)
                   msym (symbol (str proto-name "/" (name mname)))
                   contract (get contracts mkey)
                   pre-fn (:pre contract)
                   post-fn (:post contract)
                   lookup-impl
                   (fn [target]
                     (let [m-impl (when meta-ext?
                                    (when-let [m (meta target)]
                                      (or (get m msym) (get m mkey))))]
                       (or m-impl
                           (let [tbl (get @table mkey)]
                             (or (get tbl (type-tag target))
                                 (get tbl :default)))
                           (throw (ex-info (str "No protocol implementation for " msym " on " (type-tag target))
                                           {:protocol proto-name :method mkey :type (type-tag target)})))))
                   dispatch
                   (if (and (nil? pre-fn) (nil? post-fn) (not meta-ext?))
                     ;; Fast arity-specialized path (zero variadic rest-arg allocation)
                     (fn
                       ([target]
                        (let [tbl (get @table mkey)
                              f (or (get tbl (type-tag target)) (get tbl :default))]
                          (if f
                            (f target)
                            (throw (ex-info (str "No protocol implementation for " msym " on " (type-tag target))
                                            {:protocol proto-name :method mkey :type (type-tag target)})))))
                       ([target a]
                        (let [tbl (get @table mkey)
                              f (or (get tbl (type-tag target)) (get tbl :default))]
                          (if f
                            (f target a)
                            (throw (ex-info (str "No protocol implementation for " msym " on " (type-tag target))
                                            {:protocol proto-name :method mkey :type (type-tag target)})))))
                       ([target a & more]
                        (apply (lookup-impl target) target a more)))
                     (fn [target & args]
                       (let [f (lookup-impl target)]
                         (when (and pre-fn (not (apply pre-fn target args)))
                           (throw (ex-info (str "Protocol precondition failed for " msym)
                                           {:protocol proto-name :method mkey :target target :args args})))
                         (let [res (if (empty? args)
                                     (f target)
                                     (apply f target args))]
                           (when (and post-fn (not (post-fn res)))
                             (throw (ex-info (str "Protocol postcondition failed for " msym)
                                             {:protocol proto-name :method mkey :result res})))
                           res))))]
               (assoc acc mkey
                 (with-meta dispatch
                   {:__ec_enchant_proto true
                    :protocol proto-name
                    :method mkey
                    :extend-via-metadata meta-ext?
                    :table table}))))
           {}
           method-names)]
     {:__type :ec.protocol/descriptor
      :name proto-name
      :extend-via-metadata meta-ext?
      :table table
      :methods methods})))

(defn extend-type!
  "Register method implementations for `tag` on a pure-Enchant protocol."
  [proto tag impl-map]
  (let [table (:table proto)]
    (swap! table
      (fn [t]
        (reduce (fn [acc [mkey f]]
                  (assoc acc (keyword mkey) (assoc (get acc (keyword mkey) {}) tag f)))
                t
                impl-map)))
    proto))

(defn implements?
  "True iff `proto` has an implementation for `tag` (or `:default`)."
  [proto tag]
  (let [t @(:table proto)]
    (boolean (some (fn [[_ m]] (or (contains? m tag) (contains? m :default))) t))))

(defn make-multi-dispatch
  "Create a multiple-dispatch generic function over the type tags of ALL arguments."
  [fn-name]
  (let [table (atom {})
        default-fn (atom nil)
        dispatch
        (fn [& args]
          (let [sig (mapv type-tag args)
                f (or (get @table sig) @default-fn)]
            (when-not f
              (throw (ex-info (str "No multiple-dispatch impl for " fn-name " on " sig)
                              {:fn fn-name :signature sig})))
            (apply f args)))]
    {:__type :ec.protocol/multi-dispatch
     :name fn-name
     :table table
     :default default-fn
     :fn dispatch}))

(defn extend-multi!
  "Register an implementation for argument-type signature vector `sig` (or `:default`)."
  [md sig impl-fn]
  (if (= sig :default)
    (reset! (:default md) impl-fn)
    (swap! (:table md) assoc (vec sig) impl-fn))
  md)

(defn make-predicate-dispatch
  "Create a priority-ordered predicate-dispatch generic function."
  [fn-name]
  (let [rules (atom [])
        dispatch
        (fn [& args]
          (let [matched (some (fn [rule]
                                (when (apply (:pred rule) args)
                                  (:impl rule)))
                              @rules)]
            (when-not matched
              (throw (ex-info (str "No predicate-dispatch rule matched for " fn-name)
                              {:fn fn-name :args args})))
            (apply matched args)))]
    {:__type :ec.protocol/predicate-dispatch
     :name fn-name
     :rules rules
     :fn dispatch}))

(defn extend-pred!
  "Add a predicate rule `{:priority N :pred f :impl g}` (higher priority runs first)."
  [pd priority pred-fn impl-fn]
  (swap! (:rules pd)
    (fn [rs]
      (vec (sort-by #(- (:priority %))
                    (conj rs {:priority priority :pred pred-fn :impl impl-fn})))))
  pd)
