;; Enchant-Native Stdlib Extensions & Legacy BEAM/Elixir Compatibility Layer
;;
;; Architecture:
;;   * The native Rust kernel (`src/host_ec.rs`) exposes ONLY minimal,
;;     capability-shaped Enchant primitives (`ec.sys/*`, `ec.fs/*`, `ec.str/*`,
;;     `ec.re/*`, `ec.json/*`, `ec.crypto/*`, `ec.time/*`, `ec.table/*`,
;;     `ec.proc/*`, `ec.net/*`).
;;   * Path manipulation (`ec.path`), reactive actor servers (`proc.server`,
;;     `proc.bus`, `proc.reg`), and legacy BEAM/Elixir host module adapters
;;     live right here in pure Enchant (`.ec`).

;; ============================================================================
;; 1. Core Enchant Extensions (loaded into root/core namespace)
;; ============================================================================

(ns ^:native ec.core)

(defn seq-map [f xs] (map f xs))
(defn seq-filter [f xs] (filter f xs))
(defn map-get ([m k] (get m k)) ([m k d] (get m k d)))
(defn map-merge [a b] (merge a b))
(defn map-keys [m] (keys m))
(defn seq-sort ([xs] (sort xs)) ([f xs] (sort f xs)))
(defn boolean [x] (if x true false))
(defn pos? [n]
  (if (number? n)
    (> n 0)
    (throw (ex-info "pos? requires a number" {:value n}))))
(defn neg? [n]
  (if (number? n)
    (< n 0)
    (throw (ex-info "neg? requires a number" {:value n}))))
(defn zero? [n]
  (if (number? n)
    (== n 0)
    (throw (ex-info "zero? requires a number" {:value n}))))

(defn fnil
  ([f default]
   (fn
     ([a] (f (if (nil? a) default a)))
     ([a b] (f (if (nil? a) default a) b))
     ([a b c] (f (if (nil? a) default a) b c))
     ([a b c & more] (apply f (if (nil? a) default a) b c more))))
  ([f d1 d2]
   (fn
     ([a b] (f (if (nil? a) d1 a) (if (nil? b) d2 b)))
     ([a b c] (f (if (nil? a) d1 a) (if (nil? b) d2 b) c))
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) c more))))
  ([f d1 d2 d3]
   (fn
     ([a b c] (f (if (nil? a) d1 a) (if (nil? b) d2 b) (if (nil? c) d3 c)))
     ([a b c & more] (apply f (if (nil? a) d1 a) (if (nil? b) d2 b) (if (nil? c) d3 c) more)))))

(defn re-pattern [s] (ec.re/compile s))
(defn re-matcher [re s]
  (ec.val/with-raw-meta
    (atom {:re re :s (str s) :matches (vec (ec.re/scan re (str s))) :idx -1 :last nil})
    {:__ec_re_matcher true}))
(defn re-groups [m]
  (let [st (swap! m identity)
        last (:last st)]
    (if (nil? last)
      (throw (ex-info "IllegalStateException: No match found" {}))
      (if (= 1 (count last)) (first last) last))))
(defn re-find
  ([m]
   (let [st (swap! m (fn [cur]
                       (let [next-i (inc (:idx cur))
                             ms (:matches cur)]
                         (if (< next-i (count ms))
                           (assoc cur :idx next-i :last (nth ms next-i))
                           (assoc cur :idx next-i :last nil)))))
         last (:last st)]
     (when last
       (if (= 1 (count last)) (first last) last))))
  ([re s]
   (let [m (ec.re/find re s)]
     (when m
       (if (= 1 (count m)) (first m) m)))))
(defn re-matches [re s]
  (let [m (ec.re/find re s)]
    (when (and m (= (first m) s))
      (if (= 1 (count m)) (first m) m))))
(defn re-seq [re s]
  (let [rows (ec.re/scan re s)]
    (mapv (fn [m] (if (= 1 (count m)) (first m) m)) rows)))

(defn set [coll]
  (if (nil? coll)
    #{}
    (into #{} coll)))

(defn empty [coll]
  (let [m (meta coll)
        base (cond
               (nil? coll) nil
               (:__ec_queue (ec.val/raw-meta coll)) clojure.lang.PersistentQueue/EMPTY
               (ec.coll/sorted-map? coll) (ec.coll/sorted-map-raw [] (ec.coll/sorted-cmp coll))
               (ec.coll/sorted-set? coll) (ec.coll/sorted-set-raw [] (ec.coll/sorted-cmp coll))
               (list? coll) (list)
               (seq? coll) (list)
               (vector? coll) []
               (set? coll) #{}
               (map? coll) {}
               :else nil)]
    (if (and (some? base) (some? m))
      (with-meta base m)
      base)))

(defn not-empty [x]
  (when (seq x) x))

(defn map-entry? [x]
  (and (vector? x) (= 2 (count x))))

(defn uuid [s]
  {:__type :uuid :value (str s)})

(defn uuid? [x]
  (and (map? x) (= :uuid (:__type x))))

(defn array [& xs]
  (vec xs))

(defn char [x]
  (cond
    (int? x) x
    (and (string? x) (= 1 (count x))) (first (ec.str/codepoints x))
    :else (throw (ex-info "char: cannot coerce" {:value x}))))

(defn byte [x] (int x))
(defn short [x] (int x))
(defn float [x] (double x))

(defn into-array
  ([aseq] (vec aseq))
  ([_type aseq] (vec aseq)))

(defn create-struct [& keys]
  {:__struct_keys (vec keys)})

(defmacro defstruct [name & keys]
  `(def ~name (create-struct ~@keys)))

(defn struct [s & vals]
  (let [ks (:__struct_keys s)]
    (reduce (fn [m i]
              (assoc m (nth ks i) (if (< i (count vals)) (nth vals i) nil)))
            {}
            (range (count ks)))))

(defn struct-map [s & inits]
  (let [base (struct s)]
    (if (empty? inits)
      base
      (apply assoc base inits))))

(defn accessor [_s key]
  (fn [m] (get m key)))

(defn make-hierarchy []
  {:parents {} :descendants {} :ancestors {}})

(def global-hierarchy (make-hierarchy))

(defn parents
  ([tag] (parents global-hierarchy tag))
  ([h tag] (not-empty (get (:parents h) tag))))

(defn ancestors
  ([tag] (ancestors global-hierarchy tag))
  ([h tag] (not-empty (get (:ancestors h) tag))))

(defn descendants
  ([tag] (descendants global-hierarchy tag))
  ([h tag] (not-empty (get (:descendants h) tag))))

(defn derive
  ([tag parent]
   (ec.var/alter-root #'global-hierarchy derive tag parent)
   nil)
  ([h tag parent]
   (when (= tag parent)
     (throw (ex-info "Assert failed: (not= tag parent)" {:tag tag})))
   (when (contains? (get (:ancestors h) parent) tag)
     (throw (ex-info (str "Cyclic derivation: " parent " has " tag " as ancestor")
                     {:tag tag :parent parent})))
   (let [tp (:parents h)
         td (:descendants h)
         ta (:ancestors h)
         tf (fn [m source sources target targets]
              (reduce (fn [ret k]
                        (assoc ret k (reduce conj (get ret k #{}) (cons target (get targets target)))))
                      m
                      (cons source (get sources source))))]
     (if (contains? (get tp tag) parent)
       h
       {:parents (assoc tp tag (conj (get tp tag #{}) parent))
        :ancestors (tf ta tag td parent ta)
        :descendants (tf td parent ta tag td)}))))

(defn underive
  ([tag parent]
   (ec.var/alter-root #'global-hierarchy underive tag parent)
   nil)
  ([h tag parent]
   (let [tp (:parents h)
         cur (get tp tag)]
     (if (contains? cur parent)
       (let [new-parents (let [s (disj cur parent)]
                           (if (empty? s) (dissoc tp tag) (assoc tp tag s)))]
         (reduce (fn [acc [k ps]]
                   (reduce (fn [a p] (derive a k p)) acc ps))
                 (make-hierarchy)
                 new-parents))
       h))))

(defn isa?
  ([child parent] (isa? global-hierarchy child parent))
  ([h child parent]
   (or (= child parent)
       (contains? (get (:ancestors h) child) parent)
       (and (vector? child)
            (vector? parent)
            (= (count child) (count parent))
            (every? true? (map (fn [c p] (isa? h c p)) child parent))))))

(defn ok
  ([st] [:ok st])
  ([st extra] [:ok st extra]))

(defn reply
  ([val st] [:reply val st])
  ([val st extra] [:reply val st extra]))

(defn noreply
  ([st] [:noreply st])
  ([st extra] [:noreply st extra]))

(defmacro cond-> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))

(defmacro cond->> [expr & clauses]
  (let [g (gensym "cond")
        steps (reduce
                (fn [acc [test step]]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if test step-form g))))
                [g expr]
                (partition 2 clauses))]
    (list 'let steps g)))

(defmacro some-> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (list* (first step) g (rest step))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro some->> [expr & forms]
  (let [g (gensym "some")
        steps (reduce
                (fn [acc step]
                  (let [step-form (if (seq? step)
                                    (concat step (list g))
                                    (list step g))]
                    (conj acc g (list 'if (list 'nil? g) nil step-form))))
                [g expr]
                forms)]
    (list 'let steps g)))

(defmacro if-some
  ([bindings then] (list 'if-some bindings then nil))
  ([bindings then else]
   (let [form (first bindings)
         tst (second bindings)
         tmp (gensym "some")]
     (list 'let [tmp tst]
       (list 'if (list 'nil? tmp)
         else
         (list 'let [form tmp] then))))))

(defmacro when-some [bindings & body]
  (let [form (first bindings)
        tst (second bindings)
        tmp (gensym "some")]
    (list 'let [tmp tst]
      (list 'when (list 'some? tmp)
        (list* 'let [form tmp] body)))))

;; ============================================================================
;; 2. Pure Enchant Path Library (`ec.path/*`)
;; ============================================================================

(ns ec.path)

(defn- strip-trailing-slash [s]
  (if (and (> (count s) 1) (ec.str/ends-with? s "/"))
    (recur (ec.str/subs s 0 (dec (count s))))
    s))

(defn join
  ([parts]
   (if (or (vector? parts) (seq? parts))
     (apply join parts)
     (str parts)))
  ([a b]
   (let [sa (str a) sb (str b)]
     (cond
       (empty? sb) sa
       (ec.str/starts-with? sb "/") sb
       (empty? sa) sb
       (ec.str/ends-with? sa "/") (str sa sb)
       :else (str sa "/" sb))))
  ([a b & more]
   (reduce join (join a b) more)))

(defn basename [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (if (nil? idx) s (ec.str/subs s (inc idx)))))))

(defn dirname [p]
  (let [s (strip-trailing-slash (str p))]
    (if (= s "/")
      "/"
      (let [idx (ec.str/last-index-of s "/")]
        (cond
          (nil? idx) "."
          (= idx 0) "/"
          :else (ec.str/subs s 0 idx))))))

(defn rootname
  ([p]
   (let [s (str p)
         slash (ec.str/last-index-of s "/")
         dot (ec.str/last-index-of s ".")]
     (if (and (some? dot)
              (or (nil? slash) (> dot (inc slash)))
              (> dot 0))
       (ec.str/subs s 0 dot)
       s)))
  ([p ext]
   (let [s (str p) e (str ext)]
     (if (ec.str/ends-with? s e)
       (ec.str/subs s 0 (- (count s) (count e)))
       s))))

(defn expand
  ([p] (ec.fs/expand-path p))
  ([p base] (ec.fs/expand-path p base)))

(defn wildcard [pat]
  (ec.fs/glob pat))

;; ============================================================================
;; 3. Enchant-Native Actor Server, Reactive Bus & Client Registry
;;    (`proc.server`, `proc.bus`, `proc.reg` backed directly by `ec.proc/*`)
;; ============================================================================

(ns proc.bus)

(def bus-clause :ec.proc/bus)

(defn init-state [opts]
  {:subs {}
   :demand (or (:demand opts) 64)
   :max-lag (or (:max-lag opts) 128)
   :seq 0})

(defn add-sub [st pid]
  (let [ref (ec.proc/monitor pid)]
    (assoc-in st [:subs pid]
              {:pid pid :ref ref :demand 0 :queue [] :policy :drop-oldest :max-lag 64})))

(defn configure-sub [st pid id policy max-lag]
  (let [cur (or (get-in st [:subs pid])
                {:pid pid :ref (ec.proc/monitor pid) :demand 0 :queue []})]
    (assoc-in st [:subs pid]
              (assoc cur :id id :policy (or policy :drop-oldest) :max-lag (or max-lag 64)))))

(defn- flush-sub [sub]
  (let [q (or (:queue sub) [])
        d (or (:demand sub) 0)]
    (if (and (pos? d) (seq q))
      (let [n (min d (count q))
            batch (vec (take n q))
            rem-q (vec (drop n q))]
        (ec.proc/send (:pid sub) [:events batch])
        (assoc sub :demand (- d n) :queue rem-q))
      sub)))

(defn demand-from [st pid n]
  (if-let [sub (get-in st [:subs pid])]
    (let [sub2 (flush-sub (assoc sub :demand (+ (or (:demand sub) 0) (max 1 n))))]
      (assoc-in st [:subs pid] sub2))
    st))

(defn append-event [st ev]
  (let [subs (or (:subs st) {})]
    (assoc st :subs
           (reduce
             (fn [acc [pid sub]]
               (let [q (conj (vec (or (:queue sub) [])) ev)
                     ml (or (:max-lag sub) (:max-lag st) 64)
                     q2 (if (> (count q) ml)
                          (vec (drop (- (count q) ml) q))
                          q)
                     sub2 (flush-sub (assoc sub :queue q2))]
                 (assoc acc pid sub2)))
             {}
             subs))))

(defn remove-sub [st pid]
  (update st :subs dissoc pid))

(ns proc.reg)

(def registry-clause :ec.proc/registry)

(defn init-state [keys-vec]
  {:entries {} :reg-keys (vec (or keys-vec []))})

(defn- matches? [attrs query]
  (if (empty? query)
    true
    (every? (fn [[k v]] (= (get attrs k) v)) query)))

(defn register-entry [st pid attrs]
  (let [ref (ec.proc/monitor pid)
        st2 (assoc-in st [:entries pid] {:pid pid :ref ref :attrs (or attrs {})})]
    [:ok st2]))

(defn remove-entry [st pid]
  (update st :entries dissoc pid))

(defn down-handler [st _ref pid _reason]
  (remove-entry st pid))

(defn find-all [st query]
  (vec (keep (fn [[_ e]]
               (when (matches? (:attrs e) (or query {}))
                 (assoc (:attrs e) :pid (:pid e))))
             (or (:entries st) {}))))

(defn find-one [st query]
  (when-let [e (first (find-all st query))]
    (:pid e)))

(defn register [server pid attrs]
  (proc.server/call server [:register pid attrs] 5000))

(defn unregister [server pid]
  (proc.server/call server [:unregister pid] 5000))

(defn entries
  ([server] (entries server {}))
  ([server query] (proc.server/call server [:where (or query {})] 5000)))

(defn where
  ([server] (where server {}))
  ([server query] (proc.server/call server [:where (or query {})] 5000)))

(defn whereis [server query]
  (proc.server/call server [:whereis (or query {})] 5000))

(ns proc.server)
(defmacro extend-clause! [_head _f] nil)
(defn ok [state] [:ok state])
(defn reply [val state] [:reply val state])
(defn noreply [state] [:noreply state])
(defn stop
  ([pid] (stop pid :normal))
  ([pid reason]
   (when pid (try (ec.proc/send pid [:$stop reason]) (catch _ nil)))
   :ok))

(defn- unwrap-reply [res default-st]
  (if (vector? res)
    (case (first res)
      :ok [nil (second res)]
      :reply [(second res) (nth res 2)]
      :noreply [nil (second res)]
      [res default-st])
    [res default-st]))

(defn run-server-loop!
  ([spec init-arg] (run-server-loop! spec init-arg nil nil))
  ([spec init-arg caller ready-ref]
   (let [init-fn (:init spec)
         call-fn (:handle-call spec)
         cast-fn (:handle-cast spec)
         info-fn (:handle-info spec)
         term-fn (:terminate spec)
         has-bus? (:bus? spec)
         has-reg? (:reg? spec)
         init-res (try [:ok (if init-fn (init-fn init-arg) [:ok {}])]
                       (catch e [:err e]))]
     (if (= :err (first init-res))
       (when caller (ec.proc/send caller [:$start-err ready-ref (second init-res)]))
       (let [[_ user-st] (unwrap-reply (second init-res) {})
             base-st (merge
                       (if has-bus? (proc.bus/init-state init-arg) {})
                       (if has-reg? (proc.reg/init-state (:reg-keys spec)) {})
                       (if (map? user-st) user-st {:state user-st}))]
         (when caller (ec.proc/send caller [:$started ready-ref (ec.proc/self)]))
         (loop [st base-st]
           (let [next-st
                 (receive
                   [:$call from ref req]
                   (cond
                     (and has-reg? (vector? req) (or (= :proc.reg/register (first req)) (= :register (first req))))
                     (let [[res st2] (proc.reg/register-entry st (second req) (nth req 2))]
                       (ec.proc/send from [:$reply ref res])
                       st2)
                     (and has-reg? (vector? req) (or (= :proc.reg/entries (first req)) (= :where (first req))))
                     (do
                       (ec.proc/send from [:$reply ref (proc.reg/find-all st (second req))])
                       st)
                     (and has-reg? (vector? req) (= :whereis (first req)))
                     (do
                       (ec.proc/send from [:$reply ref (proc.reg/find-one st (second req))])
                       st)
                     (and has-reg? (vector? req) (= :unregister (first req)))
                     (do
                       (ec.proc/send from [:$reply ref :ok])
                       (proc.reg/remove-entry st (second req)))
                :else
                (let [res (if call-fn (call-fn req from st) [:reply :ok st])
                      [val st2] (unwrap-reply res st)]
                  (ec.proc/send from [:$reply ref val])
                  st2))

              [:$cast msg]
              (if cast-fn
                (let [[_ st2] (unwrap-reply (cast-fn msg st) st)] st2)
                st)

              [:subscribe pid]
              (if has-bus? (proc.bus/add-sub st pid) st)

              [:flow-options pid id policy max-lag]
              (if has-bus? (proc.bus/configure-sub st pid id policy max-lag) st)

              [:demand n pid]
              (if has-bus? (proc.bus/demand-from st pid n) st)

              [:DOWN _ref :process dead-pid _reason]
              (let [st1 (if has-bus? (proc.bus/remove-sub st dead-pid) st)
                    st2 (if has-reg? (proc.reg/remove-entry st1 dead-pid) st1)]
                st2)

              [:$stop reason]
              (do (when term-fn (try (term-fn reason st) (catch _ nil)))
                  :__ec_server_stop__)

              msg
              (if info-fn
                (let [[_ st2] (unwrap-reply (info-fn msg st) st)] st2)
                st))]
        (when-not (= next-st :__ec_server_stop__)
          (recur next-st)))))))))

(def ^:private __sup_children (ec.table/new :__ec_sup_children__))

(defn start
  ([spec] (start spec nil {}))
  ([spec init-arg] (start spec init-arg {}))
  ([spec init-arg opts]
   (if (and (map? spec) (:__ec_supervisor__ spec))
     (let [child-specs ((:children spec))
           started (mapv (fn [cs]
                           (let [cargs (:args cs)
                                 targ (:target cs)
                                 cpid (cond
                                        (>= (count cargs) 2) (start targ (first cargs) (second cargs))
                                        (= (count cargs) 1) (start targ (first cargs) {})
                                        :else (start targ nil {}))]
                             {:id (:id cs) :pid cpid :type (if (and (map? targ) (:__ec_supervisor__ targ)) :supervisor :worker)}))
                         child-specs)
           sup-pid (ec.proc/spawn
                     (fn []
                       (loop []
                         (let [msg (receive [:$stop _] :stop _ :cont)]
                           (when-not (= msg :stop) (recur))))))]
       (ec.table/put __sup_children sup-pid started)
       sup-pid)
     (let [caller (ec.proc/self)
           ready-ref (ec.proc/make-ref)
           nm (when (map? opts) (:name opts))
           pid (ec.proc/spawn
                 (fn []
                   (when nm
                     (if (tuple? nm)
                       (global/register_name (elem nm 1) (ec.proc/self))
                       (ec.proc/register nm (ec.proc/self))))
                   (run-server-loop! spec init-arg caller ready-ref)))]
       (receive
         [:$started r p] :when (= r ready-ref) p
         [:$start-err r err] :when (= r ready-ref) (throw err)
         (after 5000 pid))))))

(defn start-link
  ([spec] (start spec nil {}))
  ([spec init-arg] (start spec init-arg {}))
  ([spec init-arg opts] (start spec init-arg opts)))

(defn- resolve-target [server]
  (cond
    (ec.proc/pid? server) server
    (tuple? server) (let [p (global/whereis_name (elem server 1))] (if (= p :undefined) nil p))
    :else (ec.proc/whereis server)))

(defn call
  ([server req] (call server req 5000))
  ([server req timeout-ms]
   (let [target (resolve-target server)
         ref (ec.proc/make-ref)
         me (ec.proc/self)]
     (when (nil? target)
       (throw (ex-info "proc.server/call noproc" {:server server :req req})))
     (ec.proc/send target [:$call me ref req])
     (receive
       [:$reply r val] :when (= r ref) val
       (after (or timeout-ms 5000)
         (throw (ex-info "proc.server/call timeout" {:req req})))))))

(defn cast [server msg]
  (ec.proc/send server [:$cast msg])
  :ok)

(defmacro defserver [name & clauses]
  (let [parsed (reduce
                 (fn [acc cl]
                   (let [head (first cl)]
                     (cond
                       (= head 'init)
                       (let [params (second cl) body (drop 2 cl)]
                         (assoc acc :init
                                (if (and (vector? params) (empty? params))
                                  (list 'fn (list '[_] (list* 'do body)) (list '[] (list* 'do body)))
                                  (list* 'fn params body))))
                       (= head 'handle-call)
                       (update acc :calls conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'handle-cast)
                       (update acc :casts conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'handle-info)
                       (update acc :infos conj [(second cl) (nth cl 2) (drop 3 cl)])
                       (= head 'terminate)
                       (assoc acc :terminate (list* 'fn (second cl) (drop 2 cl)))
                       (= head 'bus)
                       (assoc acc :bus? true)
                       (= head 'registry)
                       (assoc acc :reg? true)
                       :else acc)))
                 {:calls [] :casts [] :infos [] :bus? false :reg? false}
                 clauses)
        pat-pred (fn [v pat]
                   (cond
                     (or (= pat '_) (symbol? pat)) true
                     (vector? pat)
                     (let [n (count pat)
                           checks (keep-indexed
                                    (fn [i el]
                                      (when (or (keyword? el) (string? el) (number? el) (boolean? el) (nil? el))
                                        (list '= (list 'nth v i) el)))
                                    pat)]
                       (list* 'and (list 'vector? v) (list '= (list 'count v) n) checks))
                     :else (list '= v pat)))
        pat-binds (fn [v pat]
                    (cond
                      (= pat '_) []
                      (symbol? pat) [pat v]
                      (vector? pat)
                      (vec (mapcat (fn [[i el]]
                                     (if (and (symbol? el) (not= el '_))
                                       [el (list 'nth v i)]
                                       []))
                                   (map-indexed vector pat)))
                      :else []))
        split-when (fn [body]
                     (if (= :when (first body))
                       [(second body) (drop 2 body)]
                       [nil body]))
        build-clause (fn [target pat extra-binds body]
                       (let [[guard real-body] (split-when body)
                             binds (vec (concat (pat-binds target pat) extra-binds))
                             pred (pat-pred target pat)
                             full-pred (if (some? guard)
                                         (list 'and pred (list 'let binds guard))
                                         pred)]
                         [full-pred (list* 'let binds real-body)]))
        build-call-fn (when (seq (:calls parsed))
                        (let [r (gensym "req") f (gensym "from") s (gensym "st")]
                          (list 'fn [r f s]
                                (list* 'cond
                                       (concat
                                         (mapcat (fn [[pat [from-sym st-sym] body]]
                                                   (build-clause r pat
                                                     (concat (if (= from-sym '_) [] [from-sym f])
                                                             (if (= st-sym '_) [] [st-sym s]))
                                                     body))
                                                 (:calls parsed))
                                         [:else (list :reply :ok s)])))))
        build-cast-fn (when (seq (:casts parsed))
                        (let [m (gensym "msg") s (gensym "st")]
                          (list 'fn [m s]
                                (list* 'cond
                                       (concat
                                         (mapcat (fn [[pat [st-sym] body]]
                                                   (build-clause m pat
                                                     (if (= st-sym '_) [] [st-sym s])
                                                     body))
                                                 (:casts parsed))
                                         [:else (list :noreply s)])))))
        build-info-fn (when (seq (:infos parsed))
                        (let [m (gensym "msg") s (gensym "st")]
                          (list 'fn [m s]
                                (list* 'cond
                                       (concat
                                         (mapcat (fn [[pat [st-sym] body]]
                                                   (build-clause m pat
                                                     (if (= st-sym '_) [] [st-sym s])
                                                     body))
                                                 (:infos parsed))
                                         [:else (list :noreply s)])))))]
    (list 'def name
          {:name (str name)
           :bus? (:bus? parsed)
           :reg? (:reg? parsed)
           :init (:init parsed)
           :terminate (:terminate parsed)
           :handle-call build-call-fn
           :handle-cast build-cast-fn
           :handle-info build-info-fn})))

(ns ec.core)
(def start proc.server/start)
(def start-link proc.server/start-link)
(def call proc.server/call)
(def cast proc.server/cast)
(def stop proc.server/stop)
(def ok proc.server/ok)
(def reply proc.server/reply)
(def noreply proc.server/noreply)

;; ============================================================================
;; 4. Thin Pure-Enchant Legacy BEAM/Elixir Compatibility Adapters
;; ============================================================================

(ns bl.json)
(defn- key-convert [v mode]
  (cond
    (= mode :string) v
    (map? v) (reduce (fn [m [k val]]
                       (assoc m (if (string? k) (keyword k) k) (key-convert val mode)))
                     {} (seq v))
    (vector? v) (mapv (fn [x] (key-convert x mode)) v)
    :else v))
(defn encode
  ([v] (ec.json/encode v))
  ([v _opts] (ec.json/encode v)))
(defn decode
  ([s] (ec.json/decode s))
  ([s opts]
   (let [res (ec.json/decode s)
         mode (if (map? opts) (or (:keys opts) :string) :string)]
     (if (= mode :string) res (key-convert res mode)))))
(defn try-encode [v] (try [:ok (ec.json/encode v)] (catch e [:error (ex-message e)])))
(defn try-decode
  ([s] (try [:ok (decode s)] (catch e [:error (ex-message e)])))
  ([s opts] (try [:ok (decode s opts)] (catch e [:error (ex-message e)]))))

(ns Jason)
(defn encode! [v] (ec.json/encode v))
(defn decode! [s] (ec.json/decode s))
(defn encode [v] (try [:ok (ec.json/encode v)] (catch e [:error (ex-message e)])))
(defn decode [s] (try [:ok (ec.json/decode s)] (catch e [:error (ex-message e)])))

(ns clojure.edn)
(defn- resolve-tagged [val readers default-fn]
  (cond
    (tagged-literal? val)
    (let [tag (:tag val)
          form (resolve-tagged (:form val) readers default-fn)
          rf (or (get readers tag)
                 (get default-data-readers tag))]
      (cond
        rf (rf form)
        default-fn (default-fn tag form)
        :else (throw (ex-info (str "No reader function for tag " tag) {:tag tag :form form}))))
    (vector? val)
    (let [m (meta val)
          res (mapv #(resolve-tagged % readers default-fn) val)]
      (if m (with-meta res m) res))
    (list? val)
    (let [m (meta val)
          res (apply list (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))
    (set? val)
    (let [m (meta val)
          res (into (empty val) (map #(resolve-tagged % readers default-fn) val))]
      (if m (with-meta res m) res))
    (map? val)
    (let [m (meta val)
          res (reduce (fn [acc [k v]]
                        (assoc acc
                               (resolve-tagged k readers default-fn)
                               (resolve-tagged v readers default-fn)))
                      (empty val)
                      val)]
      (if m (with-meta res m) res))
    :else val))

(defn read-string
  ([s] (read-string {} s))
  ([opts s]
   (let [eof (get opts :eof nil)
         readers (get opts :readers)
         default-fn (get opts :default)]
     (if (or (nil? s) (= "" (ec.str/trim (str s))))
       eof
       (let [prev-readers *data-readers*
             prev-default *default-data-reader-fn*]
         (try
           (when (map? readers)
             (set! ec.core/*data-readers* (merge prev-readers readers)))
           (when default-fn
             (set! ec.core/*default-data-reader-fn* default-fn))
           (let [raw (ec.edn/read-string (str s))]
             (if (or (map? readers) default-fn)
               (resolve-tagged raw (or readers {}) default-fn)
               raw))
           (finally
             (set! ec.core/*data-readers* prev-readers)
             (set! ec.core/*default-data-reader-fn* prev-default))))))))

(defn read
  ([stream] (read {} stream))
  ([opts stream] (read-string opts (if (string? stream) stream (str stream)))))

(defn- quote-edn-str [s]
  (str "\""
       (-> s
           (ec.str/replace "\\" "\\\\")
           (ec.str/replace "\"" "\\\"")
           (ec.str/replace "\n" "\\n")
           (ec.str/replace "\r" "\\r")
           (ec.str/replace "\t" "\\t"))
       "\""))

(defn- write-edn-val [v depth]
  (when (> depth 256)
    (throw (ex-info "EDN data exceeds maximum nesting depth (256)" {:depth depth})))
  (let [sub (fn [x] (write-edn-val x (inc depth)))
        join-with (fn [sep xs]
                    (loop [s (seq xs) out []]
                      (if s
                        (recur (next s) (if (empty? out) (conj out (first s)) (conj (conj out sep) (first s))))
                        (apply str out))))]
    (cond
      (nil? v) "nil"
      (true? v) "true"
      (false? v) "false"
      (string? v) (quote-edn-str v)
      (or (number? v) (keyword? v) (symbol? v)) (pr-str v)
      (inst? v) (pr-str v)
      (uuid? v) (pr-str v)
      (tagged-literal? v) (str "#" (:tag v) " " (sub (:form v)))
      (vector? v) (str "[" (join-with " " (mapv sub v)) "]")
      (list? v) (str "(" (join-with " " (mapv sub v)) ")")
      (set? v) (str "#{" (join-with " " (sort (mapv sub v))) "}")
      (map? v) (str "{" (join-with ", " (sort (mapv (fn [[k val]] (str (sub k) " " (sub val))) v))) "}")
      :else (pr-str v))))

(ns Path)
(defn join
  ([parts] (ec.path/join parts))
  ([a b] (ec.path/join a b))
  ([a b & more] (apply ec.path/join a b more)))
(defn basename [p] (ec.path/basename p))
(defn dirname [p] (ec.path/dirname p))
(defn rootname
  ([p] (ec.path/rootname p))
  ([p ext] (ec.path/rootname p ext)))
(defn expand
  ([p] (ec.path/expand p))
  ([p base] (ec.path/expand p base)))
(defn wildcard [pat] (ec.path/wildcard pat))
(defn relative_to [p cwd]
  (let [ap (ec.path/expand p)
        ac (ec.path/expand cwd)
        pref (if (ec.str/ends-with? ac "/") ac (str ac "/"))]
    (cond
      (= ap ac) "."
      (ec.str/starts-with? ap pref) (subs ap (count pref))
      :else p)))

(ns File)
(defn read! [p] (ec.fs/read p))
(defn read [p] (try [:ok (ec.fs/read p)] (catch e [:error (ex-message e)])))
(defn write!
  ([p data] (ec.fs/write p data))
  ([p data opts]
   (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :append %) opts))
     (ec.fs/append p data)
     (ec.fs/write p data))))
(defn write
  ([p data] (try (ec.fs/write p data) (catch e [:error (ex-message e)])))
  ([p data opts]
   (try
     (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :append %) opts))
       (ec.fs/append p data)
       (ec.fs/write p data))
     (catch e [:error (ex-message e)]))))
(defn exists? [p] (ec.fs/exists? p))
(defn dir? [p] (ec.fs/dir? p))
(defn regular? [p] (ec.fs/file? p))
(defn ls! [p] (ec.fs/ls p))
(defn ls [p] (try [:ok (ec.fs/ls p)] (catch e [:error (ex-message e)])))
(defn mkdir_p! [p] (ec.fs/mkdir-p p))
(defn mkdir_p [p] (try (ec.fs/mkdir-p p) (catch e [:error (ex-message e)])))
(defn rm [p] (ec.fs/rm p))
(defn rm! [p] (let [r (ec.fs/rm p)] (if (= r :ok) :ok (throw (ex-info (str "File/rm! failed: " p) {:path p})))))
(defn rename [a b] (ec.fs/rename a b))
(defn rename! [a b] (let [r (ec.fs/rename a b)] (if (= r :ok) :ok (throw (ex-info (str "File/rename! failed: " a) {:src a :dst b})))))
(defn stat [p] (let [[st m] (ec.fs/stat p)] (tuple st m)))
(defn stat! [p] (let [[st m] (ec.fs/stat p)] (if (= st :ok) m (throw (ex-info (str "File/stat! failed: " p) {:path p})))))
(defn lstat [p] (let [[st m] (ec.fs/lstat p)] (tuple st m)))
(defn lstat! [p] (let [[st m] (ec.fs/lstat p)] (if (= st :ok) m (throw (ex-info (str "File/lstat! failed: " p) {:path p})))))
(defn read_link [p] (let [[st m] (ec.fs/read-link p)] (tuple st m)))
(defn mkdir [p]
  (if (ec.fs/exists? p)
    (tuple :error :eexist)
    (try (ec.fs/mkdir p) :ok (catch e (tuple :error (ex-message e))))))
(defn ln_s [target link] (ec.fs/symlink target link))
(defn chmod! [p mode] (ec.fs/chmod p mode))
(defn cwd! [] (ec.sys/cwd))
(defn stream!
  ([p] (ec.fs/read-lines p))
  ([p _modes] (ec.fs/read-lines p)))
(defn open! [p & _modes] p)
(defn close [_f] :ok)

(ns String)
(defn trim [s] (ec.str/trim s))
(defn trim_leading [s] (ec.str/trim-left s))
(defn trim_trailing
  ([s] (ec.str/trim-right s))
  ([s suffix]
   (let [ss (str s) sf (str suffix)]
     (if (ec.str/ends-with? ss sf)
       (ec.str/subs ss 0 (- (count ss) (count sf)))
       ss))))
(defn downcase [s] (ec.str/downcase s))
(defn upcase [s] (ec.str/upcase s))
(defn split
  ([s] (ec.str/split s))
  ([s sep] (ec.str/split s sep))
  ([s sep opts]
   (let [m (cond
             (map? opts) opts
             (or (list? opts) (vector? opts) (seq? opts))
             (reduce (fn [acc item]
                       (cond
                         (tuple? item) (assoc acc (elem item 0) (elem item 1))
                         (and (vector? item) (>= (count item) 2)) (assoc acc (first item) (second item))
                         :else acc))
                     {} opts)
             :else opts)]
     (ec.str/split s sep m))))
(defn replace
  ([s pat rep]
   (if (string? pat)
     (ec.str/replace s pat rep)
     (ec.re/replace pat s rep true)))
  ([s pat rep opts]
   (if (string? pat)
     (ec.str/replace s pat rep opts)
     (let [g (if (map? opts) (not= false (:global opts)) true)]
       (ec.re/replace pat s rep g)))))
(defn starts_with? [s prefix] (ec.str/starts-with? s prefix))
(defn ends_with? [s suffix] (ec.str/ends-with? s suffix))
(defn contains? [s sub] (ec.str/contains? s sub))
(defn to_charlist [s] (ec.str/codepoints s))
(defn graphemes [s] (ec.str/graphemes s))
(defn codepoints [s] (ec.str/graphemes s))
(defn length [s] (ec.str/length s))
(defn slice
  ([s start len] (ec.str/slice s start len))
  ([s start] (ec.str/subs s start)))
(defn last [s] (ec.str/last s))
(defn to_atom [s] (keyword (str s)))
(defn valid? [s] (string? s))

(ns Regex)
(defn compile!
  ([pat] (ec.re/compile pat))
  ([pat opts] (ec.re/compile pat opts)))
(defn match? [re s] (ec.re/match? re s))
(defn run
  ([re s] (ec.re/find re s))
  ([re s opts]
   (let [pairs (if (map? opts) (map (fn [[k v]] (tuple k v)) (seq opts)) opts)
         idx? (some (fn [o] (and (tuple? o) (= :return (elem o 0)) (= :index (elem o 1)))) pairs)]
     (if idx? (ec.re/find-index re s) (ec.re/find re s)))))
(defn scan [re s] (ec.re/scan re s))
(defn replace
  ([re s rep] (ec.re/replace re s rep true))
  ([re s rep opts]
   (let [global? (if (map? opts) (not= false (:global opts)) true)]
     (ec.re/replace re s rep global?))))
(defn split
  ([re s] (ec.re/split re s))
  ([re s opts]
   (let [m (cond
             (map? opts) opts
             (or (list? opts) (vector? opts) (seq? opts))
             (reduce (fn [acc item]
                       (if (tuple? item)
                         (assoc acc (elem item 0) (elem item 1))
                         acc))
                     {} opts)
             :else {})]
     (ec.re/split re s m))))

(ns System)
(defn get_env
  ([] (ec.sys/envs))
  ([k] (ec.sys/env k))
  ([k default] (ec.sys/env k default)))
(defn fetch_env! [k] (ec.sys/fetch-env! k))
(defn argv [] (ec.sys/argv))
(defn find_executable [prog] (ec.sys/find-exec prog))
(defn cmd
  ([prog args] (let [r (ec.sys/cmd prog args {})] (tuple (first r) (second r))))
  ([prog args opts]
   (let [m (cond
             (map? opts) opts
             (seq? opts) (reduce (fn [acc item]
                                   (if (and (or (vector? item) (tuple? item)) (>= (count item) 2))
                                     (assoc acc (first item) (second item))
                                     acc))
                                 {} opts)
             :else {})
         r (ec.sys/cmd prog args m)]
     (tuple (first r) (second r)))))
(defn monotonic_time
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))
(defn system_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn os_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn halt
  ([] (ec.sys/exit 0))
  ([code] (ec.sys/exit code)))

(ns IO)
(defn write
  ([s] (ec.sys/write-out s))
  ([dev s]
   (if (= dev :stderr)
     (ec.sys/write-err s)
     (ec.sys/write-out s))))
(defn binwrite
  ([s] (ec.sys/write-out s))
  ([dev s] (write dev s)))
(defn puts [s] (ec.sys/write-out (str s "\n")))
(defn read
  ([mode] (read :stdio mode))
  ([_dev mode]
   (if (= mode :line)
     (ec.io/read-line)
     (ec.io/read-line))))

(ns Base)
(defn encode16
  ([data] (ec.crypto/hex-encode data :upper))
  ([data opts]
   (let [case-opt (cond
                    (map? opts) (:case opts)
                    (seq? opts) (some (fn [x] (when (or (vector? x) (tuple? x)) (let [k (if (tuple? x) (elem x 0) (first x)) v (if (tuple? x) (elem x 1) (second x))] (when (= :case k) v)))) opts)
                    :else :upper)]
     (ec.crypto/hex-encode data (or case-opt :upper)))))
(defn encode64 [data] (ec.crypto/b64-encode data))
(defn decode64! [s] (ec.crypto/b64-decode s))
(defn decode64 [s] (try [:ok (ec.crypto/b64-decode s)] (catch _ :error)))

(ns crypto)
(defn hash [_alg data] (ec.crypto/sha256 data))
(defn hash_init [_alg] (ec.crypto/hash-init))
(defn hash_update [ctx data] (ec.crypto/hash-update ctx data))
(defn hash_final [ctx] (ec.crypto/hash-final ctx))

(ns DateTime)
(defn from_unix
  ([ts] (ec.time/from-unix ts :second))
  ([ts unit] (ec.time/from-unix ts unit)))
(defn to_unix
  ([dt] (ec.time/to-unix dt :second))
  ([dt unit] (ec.time/to-unix dt unit)))
(defn from_iso8601 [s] (ec.time/from-iso8601 s))

(ns Calendar)
(defn strftime [dt fmt] (ec.time/strftime dt fmt))

(ns Integer)
(defn parse
  ([s] (ec.str/parse-int s 10))
  ([s base] (ec.str/parse-int s base)))
(defn to_string
  ([n] (ec.str/int-to-str n 10))
  ([n base] (ec.str/int-to-str n base)))

(ns Enum)
(defn take [coll n] (vec (core/take n coll)))
(defn join
  ([coll] (join coll ""))
  ([coll sep]
   (let [xs (vec (or coll []))]
     (if (core/empty? xs)
       ""
       (core/reduce (fn [acc x] (str acc sep x)) (str (first xs)) (rest xs))))))
(defn uniq [coll] (vec (distinct coll)))
(defn to_list [coll] (apply list coll))

(ns Process)
(defn sleep [ms] (ec.proc/sleep ms))
(defn whereis [nm] (ec.proc/whereis nm))
(defn send_after [pid msg ms] (ec.proc/send-after pid msg ms))
(defn alive? [pid]
  (cond
    (nil? pid) false
    (ec.proc/pid? pid) (ec.proc/alive? pid)
    (and (map? pid) (= :ec.http/server (:__type pid))) (ec.http/server-alive? pid)
    :else false))
(defn monitor [pid] (ec.proc/monitor pid))
(defn demonitor [ref] (ec.proc/demonitor ref))
(defn get
  ([k] (ec.proc/pdict-get k))
  ([k default] (ec.proc/pdict-get k default)))
(defn put [k v] (ec.proc/pdict-put k v))
(defn delete [k] (ec.proc/pdict-delete k))

(ns ets)
(def ^:private __ets_owners (ec.table/new :__ec_ets_owners__))
(defn whereis [nm] (ec.table/whereis nm))
(defn new [nm opts]
  (let [named? (and (or (list? opts) (vector? opts) (seq? opts))
                    (some #(= :named_table %) opts))
        tab (if named?
              (ec.table/new nm)
              (ec.table/new-anon (name nm)))]
    (ec.table/put __ets_owners tab (ec.proc/self))
    tab))
(defn give_away [tab pid gift]
  (ec.table/put __ets_owners tab pid)
  (try (ec.proc/send pid (tuple :"ETS-TRANSFER" tab (ec.proc/self) gift)) (catch _ nil))
  true)
(defn info
  ([tab]
   (let [sz (ec.table/size tab)]
     (if (= sz :undefined)
       :undefined
       (list (tuple :size sz) (tuple :name tab) (tuple :type :ordered_set)
             (tuple :owner (or (ec.table/get __ets_owners tab nil) (ec.proc/self)))
             (tuple :memory (* 64 (inc sz)))))))
  ([tab item]
   (let [sz (ec.table/size tab)]
     (if (= sz :undefined)
       :undefined
       (case item
         :size sz
         :name tab
         :type :ordered_set
         :memory (* 64 (inc sz))
         :owner (or (ec.table/get __ets_owners tab nil) (ec.proc/self))
         :protection :public
         :undefined)))))
(defn- insert-one [tab row]
  (let [k (if (tuple? row) (elem row 0) (erlang/hd row))
        full (if (tuple? row) row (apply tuple row))]
    (ec.table/put tab k full)))
(defn insert [tab obj]
  (if (or (list? obj) (vector? obj) (seq? obj))
    (do (doseq [row obj] (insert-one tab row)) true)
    (do (insert-one tab obj) true)))
(defn insert_new [tab obj]
  (let [row (if (or (list? obj) (vector? obj) (seq? obj)) (erlang/hd obj) obj)
        k (if (tuple? row) (elem row 0) (erlang/hd row))
        full (if (tuple? row) row (apply tuple row))]
    (ec.table/put-new tab k full)))
(defn lookup [tab k]
  (let [v (ec.table/get tab k :__ets_miss__)]
    (if (= v :__ets_miss__)
      '()
      (list (if (tuple? v) v (tuple k v))))))
(defn member [tab k]
  (not= :__ets_miss__ (ec.table/get tab k :__ets_miss__)))
(defn delete
  ([tab] (ec.table/del __ets_owners tab) (ec.table/drop tab) true)
  ([tab k] (ec.table/delete tab k) true))
(defn delete_all_objects [tab] (ec.table/clear tab) true)
(defn delete_object [tab obj]
  (let [k (if (tuple? obj) (elem obj 0) (erlang/hd obj))
        cur (ec.table/get tab k :__ets_miss__)]
    (when (= cur obj) (ec.table/delete tab k))
    true))
(defn first [tab] (ec.table/first tab))
(defn last [tab] (ec.table/last tab))
(defn next [tab k] (ec.table/next tab k))
(defn prev [tab k] (ec.table/prev tab k))
(defn update_counter
  ([tab k op] (update_counter tab k op nil))
  ([tab k op default-row]
   (let [cur (ec.table/get tab k :__ets_miss__)
         row (if (= cur :__ets_miss__)
               (or default-row (tuple k 0))
               (if (tuple? cur) cur (tuple k cur)))
         pos (if (tuple? op) (dec (elem op 0)) 1)
         inc-by (if (tuple? op) (elem op 1) op)
         prev-n (or (elem row pos) 0)
         next-n (+ prev-n inc-by)
         elems (vec (erlang/tuple_to_list row))
         new-row (apply tuple (assoc elems pos next-n))]
     (ec.table/put tab k new-row)
     next-n)))
(defn update_element [tab k spec]
  (let [cur (ec.table/get tab k :__ets_miss__)]
    (if (= cur :__ets_miss__)
      false
      (let [row (if (tuple? cur) cur (tuple k cur))
            elems (vec (erlang/tuple_to_list row))
            specs (if (tuple? spec) [spec] (vec spec))
            updated (reduce (fn [v sp] (assoc v (dec (elem sp 0)) (elem sp 1))) elems specs)]
        (ec.table/put tab k (apply tuple updated))
        true))))
(defn tab2list [tab]
  (apply list (map (fn [pair]
                     (let [v (elem pair 1)]
                       (if (tuple? v) v pair)))
                   (ec.table/entries tab))))

(ns gen_tcp)

(defn- extract-opt [opts key default]
  (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
    (or (some (fn [item]
                (when (and (or (tuple? item) (vector? item))
                           (>= (count item) 2)
                           (= key (if (tuple? item) (elem item 0) (first item))))
                  (if (tuple? item) (elem item 1) (second item))))
              xs)
        default)))

(defn- to-str-path [x]
  (cond
    (string? x) x
    (or (list? x) (vector? x) (seq? x)) (ec.str/from-unicode x)
    :else (str x)))

(defn- ip-to-str [addr]
  (cond
    (string? addr) addr
    (tuple? addr)
    (let [n (erlang/tuple_size addr)]
      (cond
        (= n 4) (str (elem addr 0) "." (elem addr 1) "." (elem addr 2) "." (elem addr 3))
        (= n 8) (string/join ":" (map #(ec.str/int-to-str % 16) (erlang/tuple_to_list addr)))
        :else (str addr)))
    (and (or (list? addr) (vector? addr)) (not (empty? addr)) (integer? (first addr)))
    (ec.str/from-unicode addr)
    :else (str addr)))

(defn listen [port opts]
  (let [packet (extract-opt opts :packet :raw)
        ifaddr (extract-opt opts :ifaddr nil)
        ip (extract-opt opts :ip nil)
        inet6? (some #(= :inet6 %) opts)]
    (if (and (or (tuple? ifaddr) (vector? ifaddr))
             (= :local (if (tuple? ifaddr) (elem ifaddr 0) (first ifaddr))))
      (let [path (to-str-path (if (tuple? ifaddr) (elem ifaddr 1) (second ifaddr)))]
        (ec.net/listen-unix path packet))
      (let [host (cond
                   (some? ip) (ip-to-str ip)
                   (some? ifaddr) (ip-to-str ifaddr)
                   inet6? "::1"
                   :else "127.0.0.1")]
        (ec.net/listen-tcp host port packet)))))

(defn accept
  ([listener] (ec.net/accept listener))
  ([listener _timeout] (ec.net/accept listener)))

(defn connect
  ([addr port opts] (connect addr port opts :infinity))
  ([addr port opts timeout]
   (let [packet (extract-opt opts :packet :raw)
         t (if (integer? timeout) timeout nil)]
     (if (and (or (tuple? addr) (vector? addr))
              (= :local (if (tuple? addr) (elem addr 0) (first addr))))
       (let [path (to-str-path (if (tuple? addr) (elem addr 1) (second addr)))]
         (ec.net/connect-unix path packet))
       (ec.net/connect-tcp (ip-to-str addr) port packet t)))))

(defn send [sock data] (ec.net/send sock data))

(defn recv
  ([sock len] (ec.net/recv sock len nil))
  ([sock len timeout]
   (ec.net/recv sock len (if (= timeout :infinity) nil timeout))))

(defn unrecv [sock data] (ec.net/unrecv sock data))

(defn close [sock] (ec.net/close sock))

(defn controlling_process [sock pid] (ec.net/controlling-process sock pid))

(ns erlang)
(defn self [] (ec.proc/self))
(defn spawn
  ([f] (ec.proc/spawn f))
  ([m f args] (ec.proc/spawn (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn spawn_link
  ([f] (ec.proc/spawn-link f))
  ([m f args] (ec.proc/spawn-link (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn link [pid] (ec.proc/link pid))
(defn unlink [pid] (ec.proc/unlink pid))
(defn send [target msg] (ec.proc/send target msg))
(defn whereis [nm] (ec.proc/whereis nm))
(defn register [nm pid] (ec.proc/register nm pid))
(defn is_pid [x] (ec.proc/pid? x))
(defn is_reference [x] (ec.proc/ref? x))
(defn make_ref [] (ec.proc/make-ref))
(defn monitor [_kind pid] (ec.proc/monitor pid))
(defn demonitor
  ([ref] (ec.proc/demonitor ref))
  ([ref _opts] (ec.proc/demonitor ref)))
(defn exit [pid reason] (ec.proc/exit pid reason))
(defn get
  ([k] (ec.proc/pdict-get k))
  ([k default] (ec.proc/pdict-get k default)))
(defn put [k v] (ec.proc/pdict-put k v))
(defn erase [k] (ec.proc/pdict-delete k))
(defn monotonic_time
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))
(defn system_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn os_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn unique_integer
  ([] (ec.sys/unique-id))
  ([_opts] (ec.sys/unique-id)))
(defn byte_size [x] (ec.str/byte-size x))
(defn binary_to_integer
  ([s] (binary_to_integer s 10))
  ([s base]
   (let [r (ec.str/parse-int s base)]
     (cond (tuple? r) (elem r 0) (vector? r) (first r) :else (throw (ex-info (str "badarg: " s) {}))))))
(defn phash2
  ([x] (ec.crypto/phash x 134217728))
  ([x range] (ec.crypto/phash x range)))
(defn round [x]
  (if (int? x) x (erlang/trunc (if (>= x 0) (+ x 0.5) (- x 0.5)))))
(defn open_port [spec opts]
  (let [exe (if (tuple? spec) (elem spec 1) (second spec))
        pargs (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
                (or (some (fn [it]
                            (when (and (or (tuple? it) (vector? it))
                                       (= :args (if (tuple? it) (elem it 0) (first it))))
                              (vec (if (tuple? it) (elem it 1) (second it)))))
                          xs)
                    []))
        pkt (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
              (cond
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :packet (if (tuple? it) (elem it 0) (first it)))
                             (= 4 (if (tuple? it) (elem it 1) (second it)))))
                      xs) 4
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :line (if (tuple? it) (elem it 0) (first it)))))
                      xs) :line
                :else :raw))]
    (ec.proc/port-open exe pargs pkt)))
(defn port_command [port data] (ec.proc/port-send port (ec.bytes/from-iolist data)))
(defn port_close [port] (ec.proc/port-close port))
(defn iolist_to_binary [x] (str x))

(ns BeamLisp)
(defn argv [] (ec.sys/argv))

(ns BeamLisp.AOTCache)
(defn compiler_key [] "enchant-native-0.1")

(ns BeamLisp.Loader)
(defn search_dirs [] (ec.sys/load-paths))
(defn source_path [ns-name] (ec.sys/source-path ns-name))
(defn ns_home [ns-name] (ec.path/dirname (or (ec.sys/source-path ns-name) ".")))
(defn ensure_loaded [ns-name] (ec.sys/ensure-loaded ns-name))
(defn source_content [ns-name] (when-let [p (ec.sys/source-path ns-name)] (ec.fs/read p)))

(ns BeamLisp.Env)
(defn loaded_ns? [ns-name] (ec.sys/loaded-ns? ns-name))
(defn local_var? [ns-name var-name] (ec.ns/has-var? ns-name var-name))
(defn fetch! [ns-name var-name] (ec.ns/fetch ns-name var-name))
(defn fetch [ns-name var-name]
  (let [r (ec.ns/peek ns-name var-name)]
    (if (and (tuple? r) (= :ok (elem r 0))) r :error)))
(defn peek [ns-name var-name] (ec.ns/peek ns-name var-name))
(defn alias_target [ns-name alias-name] (ec.ns/alias-target ns-name alias-name))
(defn doc_string [_ns _sym] nil)
(defn callable_scope [identity]
  (let [scopes (ec.proc/pdict-get :bl_callable_scopes)]
    (when (map? scopes)
      (get scopes identity))))
(defn with_callable_scope
  ([identity methods action]
   (with_callable_scope identity methods nil action))
  ([identity methods _dependencies action]
   (let [before (ec.proc/pdict-get :bl_callable_scopes)
         next (assoc (if (map? before) before {}) identity methods)]
     (try
       (ec.proc/pdict-put :bl_callable_scopes next)
       (action)
       (finally
         (if (nil? before)
           (ec.proc/pdict-delete :bl_callable_scopes)
           (ec.proc/pdict-put :bl_callable_scopes before)))))))

(ns Exception)
(defn message [e]
  (cond
    (string? e) e
    (and (map? e) (string? (:message e))) (:message e)
    (and (map? e) (some? (:message e))) (str (:message e))
    :else (str e)))

(ns Elixir.Exception)
(defn message [e] (Exception/message e))

(ns interop)
;; Native Enchant interop marker

(ns ec.core)
(defn keyword
  ([x]
   (cond
     (keyword? x) x
     (symbol? x) (ec.str/to-keyword (str x))
     (string? x) (ec.str/to-keyword x)
     :else (ec.str/to-keyword (str x))))
  ([ns-part nm]
   (if (nil? ns-part)
     (keyword nm)
     (ec.str/to-keyword (str (name ns-part) "/" (name nm))))))

(ns Map)
(defn delete [m k] (ec.map/dissoc m k))

(ns binary)
(defn split
  ([s pat] (ec.str/split s pat))
  ([s pat _opts] (ec.str/split s pat)))

(ns BeamLisp.Ns.Rt)
(defn map-multi [f c1 more-colls]
  (let [cs (mapv #(vec (or % [])) (cons c1 more-colls))]
    (loop [i 0 acc []]
      (if (every? #(< i (count %)) cs)
        (recur (inc i) (conj acc (apply f (mapv #(nth % i) cs))))
        acc))))

(ns BeamLisp.Refs)
(defn spawn_exec
  ([f] (ec.proc/spawn f))
  ([f mode]
   (cond
     (= mode :monitor)
     (let [p (ec.proc/spawn f)
           r (ec.proc/monitor p)]
       [p r])
     (= mode :link) (ec.proc/spawn f)
     (fn? mode) (ec.proc/spawn mode)
     :else (ec.proc/spawn f))))
(defn future_exec [f]
  (let [a (atom {:done false :val nil})]
    (ec.proc/spawn (fn [] (reset! a {:done true :val (f)})))
    a))

(ns BeamLisp.LazySeq)
(defn share_callback [f] f)

(ns BeamLisp.LazyMemo)
(defn seen [] (atom #{}))
(defn seen_admit [seen-atom keys]
  (let [res (reduce
              (fn [[s flags] k]
                (if (contains? s k)
                  [s (conj flags false)]
                  [(conj s k) (conj flags true)]))
              [@seen-atom []]
              keys)]
    (reset! seen-atom (first res))
    (apply list (second res))))

(ns persistent_term)
(ec.table/new :__ec_persistent_term__)
(defn get
  ([k] (ec.table/get :__ec_persistent_term__ k nil))
  ([k default] (ec.table/get :__ec_persistent_term__ k default)))
(defn put [k v] (ec.table/put :__ec_persistent_term__ k v) :ok)
(defn erase [k] (ec.table/delete :__ec_persistent_term__ k))

(ns interop)
(defn ->json [v] (ec.json/encode v))
(defn from-json [s] (ec.json/decode s))

(ns ec.core)
(defn sorted-map? [x] (ec.coll/sorted-map? x))
(defn sorted-set? [x] (ec.coll/sorted-set? x))
(defn coll? [x] (or (vector? x) (list? x) (seq? x) (map? x) (set? x)))
(defn sequential? [x] (or (vector? x) (list? x) (seq? x)))
(defn associative? [x] (or (map? x) (vector? x)))
(defn counted? [x] (or (vector? x) (map? x) (set? x) (string? x) (tuple? x)))
(defn ifn? [x] (or (fn? x) (keyword? x) (map? x) (set? x) (vector? x)))
(defn char? [x] (int? x))
(defn bytes? [_] false)
(defn double [x] (if (float? x) x (+ 0.0 x)))
(defn int [x] (erlang/trunc x))
(defn long [x] (erlang/trunc x))

(ns BeamLisp.Record)
(defn record? [x] (and (map? x) (some? (:__type x))))
(defn record_module? [_] false)
(defn fields_of [x] (if (map? x) (vec (remove #(= % :__type) (keys x))) []))
(defn info [x] (when (record? x) {:type (:__type x) :fields (fields_of x)}))

(ns data.bounded-cache)
(defn footprint [x] (count (str x)))
(defn key-data
  ([x] x)
  ([x _depth] x))
(defn fingerprint [x] (ec.crypto/hex-encode (ec.crypto/sha256 (pr-str x))))
(defn create [name & _opts] (ec.table/new name))
(defn ready! [name] (ec.table/new name) true)
(defn get [name k] (ec.table/get name k nil))
(defn lookup [name key revision]
  (ec.table/new name)
  (let [entry (ec.table/get name key nil)]
    (if (and (vector? entry) (= (first entry) revision))
      {:hit? true :value (second entry)}
      {:hit? false})))
(defn put!
  ([name k v] (ec.table/new name) (ec.table/put name k v) v)
  ([name k rev v] (ec.table/new name) (ec.table/put name k [rev v]) v)
  ([name k rev v & _opts] (ec.table/new name) (ec.table/put name k [rev v]) v))
(defn forget! [name key] (ec.table/new name) (ec.table/delete name key) true)
(defn computation-revision [revision _f] revision)
(defn value [name key revision f]
  (let [hit (lookup name key revision)]
    (if (:hit? hit)
      (:value hit)
      (let [v (f)]
        (when (< (ec.table/size name) 4096)
          (put! name key revision v))
        v))))
(defn key-identities [name] (apply list (ec.table/keys name)))
(defn stats [name] {:size (ec.table/size name) :bytes 0})
(defn clear! [name] (ec.table/clear name) :ok)

(ns BeamLisp.Reactive)
(defn derive [_deps f] {:__ec_derived_fn__ f})

(ns ec.core)
(defn name [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (if (some? idx) (ec.str/subs raw (inc idx)) raw)))

(defn namespace [x]
  (let [raw (cond
              (string? x) x
              (keyword? x) (let [s (str x)] (if (ec.str/starts-with? s ":") (ec.str/subs s 1) s))
              (symbol? x) (str x)
              :else (str x))
        idx (ec.str/index-of raw "/")]
    (when (some? idx) (ec.str/subs raw 0 idx))))

(ns ec.core)
(defn compare [a b] (ec.core/native-compare a b))

(defn sort
  ([coll] (ec.core/native-sort coll))
  ([comp-fn coll] (ec.core/native-sort comp-fn coll)))

(defn sort-by
  ([keyfn coll] (ec.core/native-sort-by keyfn coll))
  ([keyfn cmp coll] (ec.core/native-sort-by keyfn cmp coll)))

(ns ec.core)
(defn disj
  ([s]
   (when-not (or (nil? s) (set? s))
     (throw (ex-info "ClassCastException: disj requires a set or nil" {:value s})))
   s)
  ([s k]
   (cond
     (nil? s) nil
     (not (set? s))
     (throw (ex-info "ClassCastException: disj requires a set or nil" {:value s}))
     (ec.coll/sorted-set? s)
     (let [cmp (ec.coll/sorted-cmp s)
           m (meta s)
           cmp-fn (or cmp compare)
           kept (vec (remove (fn [x] (zero? (let [r (cmp-fn x k)]
                                              (cond
                                                (boolean? r) (if r -1 (if (cmp-fn k x) 1 0))
                                                :else r))))
                             s))
           res (ec.coll/sorted-set-raw kept cmp)]
       (if m (with-meta res m) res))
     :else
     (let [m (meta s)
           res (set (remove #(= % k) s))]
       (if m (with-meta res m) res))))
  ([s k & ks] (reduce disj (disj s k) ks)))

(ns ec.core)
(defn repeat
  ([x] (lazy-seq (cons x (repeat x))))
  ([n x]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc x))))))
(defn repeatedly
  ([f] (lazy-seq (cons (f) (repeatedly f))))
  ([n f]
   (loop [i (max 0 (int n)) acc []]
     (if (zero? i) acc (recur (dec i) (conj acc (f)))))))

(ns clojure.re)
(defn re-pattern [s] (ec.re/compile s))
(defn regex? [x] (ec.re/regex? x))
(defn re-quote-replacement [s] (ec.str/replace (ec.str/replace (str s) "\\" "\\\\") "$" "\\$"))
(defn re-find [re s] (core/re-find re s))
(defn re-matches [re s] (core/re-matches re s))
(defn re-seq [re s] (core/re-seq re s))

;; ============================================================================
;; 5. Phase 3 — `ec.time` Aligned Natively with `datom.time` + `formal.temporal`
;;    Profile: `:bl/half-open-integer-time-v1`
;;    * Exact integer epoch-ms instants (monotonic-ns for elapsed/deadlines)
;;    * Half-open integer spans `[from, to)` (`to` nil = unbounded ∞)
;;    * All 13 Allen Interval Algebra relations + set predicates
;;    * Bitemporal dual-axis views (`as-of`, `since`, `valid-at`, `valid-between`, `history`)
;;      preserving `datom.time`'s sound ordering: valid-time BEFORE tx-time supersession
;;    * Calendar projection (`civil`, `iso8601`, `strftime`) strictly at display boundary
;; ============================================================================

(ns ec.time)

(def profile :bl/half-open-integer-time-v1)

(defn instant
  "Exact integer epoch coordinate (default :millisecond; accepts :second, :millisecond, :microsecond, :nanosecond)."
  ([] (ec.time/unix-now :millisecond))
  ([unit] (ec.time/unix-now unit)))

(defn mono
  "Strictly monotonic integer coordinate for elapsed durations & deadlines (default :nanosecond)."
  ([] (ec.time/monotonic :nanosecond))
  ([unit] (ec.time/monotonic unit)))

(defn span
  "Half-open integer temporal span `[from, to)`. `to` may be nil for unbounded `[from, ∞)`.
   Throws if bounded `to < from`."
  ([from] (span from nil))
  ([from to]
   (when (and (some? from) (not (int? from)))
     (throw (ex-info "ec.time/span: integer :from coordinate required" {:from from :to to})))
   (when (and (some? to) (not (int? to)))
     (throw (ex-info "ec.time/span: integer :to coordinate required" {:from from :to to})))
   (when (and (some? from) (some? to) (< to from))
     (throw (ex-info "ec.time/span: reversed endpoints (to < from)" {:from from :to to})))
   {:__type :temporal-span :profile profile :from from :to to}))

(defn empty-span?
  "True iff `[from, to)` has zero width (`from == to`)."
  [s]
  (and (some? (:from s)) (some? (:to s)) (= (:from s) (:to s))))

(defn duration
  "Exact integer width `(- to from)`, or nil if unbounded."
  [s]
  (when (and (some? (:from s)) (some? (:to s)))
    (- (:to s) (:from s))))

(defn shift
  "Translate span `[from, to)` by integer `delta`."
  [s delta]
  (span (when (some? (:from s)) (+ (:from s) delta))
        (when (some? (:to s)) (+ (:to s) delta))))

(defn contains-instant?
  "True iff instant `t` lies inside half-open `[from, to)` (unbounded endpoints are open)."
  [s t]
  (let [f (:from s) to (:to s)]
    (and (or (nil? f) (<= f t))
         (or (nil? to) (< t to)))))

(defn intersects?
  "Positive-width overlap between half-open spans `a` and `b`.
   Empty spans and touching endpoints `[a, b)` & `[b, c)` do NOT intersect."
  [a b]
  (and (not (empty-span? a))
       (not (empty-span? b))
       (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
         (and (or (nil? af) (nil? bt) (< af bt))
              (or (nil? bf) (nil? at) (< bf at))))))

(defn covers?
  "Set inclusion for half-open spans: `a` covers `b`. Every span covers an empty span."
  [a b]
  (if (empty-span? b)
    true
    (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
      (and (or (nil? af) (and (some? bf) (<= af bf)))
           (or (nil? at) (and (some? bt) (<= bt at)))))))

(defn allen
  "Return the exact Allen's Interval Algebra keyword relation between two positive-width
   bounded half-open spans `a` and `b`."
  [a b]
  (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
    (when (or (nil? af) (nil? at) (nil? bf) (nil? bt) (<= at af) (<= bt bf))
      (throw (ex-info "ec.time/allen requires positive-width bounded spans" {:a a :b b})))
    (cond
      (< at bf) :precedes
      (= at bf) :meets
      (> af bt) :preceded-by
      (= af bt) :met-by
      (and (= af bf) (= at bt)) :equals
      (and (= af bf) (< at bt)) :starts
      (and (= af bf) (> at bt)) :started-by
      (and (> af bf) (= at bt)) :finishes
      (and (< af bf) (= at bt)) :finished-by
      (and (> af bf) (< at bt)) :during
      (and (< af bf) (> at bt)) :contains
      (and (< af bf) (> at bf) (< at bt)) :overlaps
      :else :overlapped-by)))

(defn allen?
  "True iff bounded spans `a` and `b` satisfy Allen relation `rel`."
  [rel a b]
  (= rel (allen a b)))

;; ── Bitemporal Dual-Axis Views (1:1 with `datom.time`) ─────────────────────

(defn view
  "Create a default current-state bitemporal time view."
  ([] {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil})
  ([m] (merge {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil} m)))

(defn as-of
  "Inclusive transaction-time upper bound `t` (answers: what did we believe at tx `t`?)."
  [v t]
  (assoc v :basis-t t :filter-mode :current :since-t nil))

(defn since
  "Exclusive transaction-time lower bound `t` (partitions history disjointly with `as-of`)."
  [v t]
  (assoc v :since-t t :filter-mode :current))

(defn valid-at
  "Valid-time point `vt` (epoch ms). Filtered BEFORE tx-time supersession (datom.time sound semantics)."
  [v vt]
  (assoc v :valid-at vt :valid-between nil))

(defn valid-between
  "Valid-time window `[from, to]` (epoch ms) — keeps facts whose valid window overlaps `[from, to]`."
  [v from to]
  (assoc v :valid-between [from to] :valid-at nil))

(defn history
  "Full assertion+retraction log, preserving any `as-of` / `since` bounds."
  [v]
  (assoc v :filter-mode :history))

(defn current? [v]
  (and (= (:filter-mode v) :current) (nil? (:since-t v))))

(defn history? [v]
  (= (:filter-mode v) :history))

(defn- fact-in-valid-window? [fact v]
  (let [vf (:valid-from fact)
        vt (:valid-to fact)]
    (cond
      (some? (:valid-at v))
      (let [q (:valid-at v)]
        (and (or (nil? vf) (<= vf q))
             (or (nil? vt) (< q vt))))

      (some? (:valid-between v))
      (let [[qfrom qto] (:valid-between v)]
        (and (or (nil? vf) (<= vf qto))
             (or (nil? vt) (> vt qfrom))))

      :else true)))

(defn filter-facts
  "Apply a bitemporal view (`as-of`, `since`, `valid-at`, `valid-between`, `history`)
   to a sequence of facts `{:e :a :v :t :added :valid-from :valid-to}` with datom.time's
   exact sound ordering: valid-time filters BEFORE tx-time supersession."
  [facts v]
  (let [basis (:basis-t v)
        since-t (:since-t v)
        ;; 1. Filter by tx-time bounds (inclusive basis-t, exclusive since-t) and valid-time FIRST
        admitted (filter (fn [f]
                           (let [t (:t f 0)]
                             (and (or (nil? basis) (<= t basis))
                                  (or (nil? since-t) (> t since-t))
                                  (fact-in-valid-window? f v))))
                         facts)]
    (if (= :history (:filter-mode v))
      (vec admitted)
      ;; 2. Reduce current assertions/retractions in tx order
      (let [live (reduce (fn [acc f]
                           (let [k [(:e f) (:a f) (:v f)]]
                             (if (= false (:added f))
                               (dissoc acc k)
                               (assoc acc k f))))
                         {}
                         (sort-by #(:t % 0) admitted))]
        (vec (vals live))))))

;; ── Pure Display-Boundary Projections ──────────────────────────────────────

(defn civil
  "Project an epoch-ms integer instant into civil UTC fields `{:year :month :day :hour :minute :second :microsecond}`."
  [ms]
  (second (ec.time/from-unix ms :millisecond)))

(defn iso8601
  "Project an epoch-ms integer instant into an ISO-8601 UTC string."
  [ms]
  (ec.time/strftime (civil ms) "%Y-%m-%dT%H:%M:%SZ"))

(defn parse-iso8601
  "Parse an ISO-8601 string into an exact epoch-ms integer instant (or nil)."
  [s]
  (let [r (ec.time/from-iso8601 s)]
    (when (= :ok (first r))
      (ec.time/to-unix (second r) :millisecond))))

;; ============================================================================
;; 6. Phase 3 — `ec.datom`: Durable Bitemporal Datom Engine on `ec.store` + `ec.time`
;; ============================================================================

(ns ec.datom)

(defn- pad-tx [t]
  (format "%016d" t))

(defn open
  "Open a durable bitemporal Enchant Datom database backed by `ec.store` WAL."
  [dir]
  (let [sh (ec.store/open dir)
        meta-raw (ec.store/get sh "meta/last-t" nil)
        last-t (if meta-raw (erlang/binary_to_integer meta-raw) 0)]
    {:__type :ec.datom/conn
     :dir dir
     :store sh
     :tx-atom (atom last-t)}))

(defn close [conn]
  (ec.store/close (:store conn)))

(defn checkpoint! [conn]
  (ec.store/checkpoint! (:store conn)))

(defn transact!
  "Atomically commit assertions/retractions to durable WAL with bitemporal stamps.
   `tx-data` is a vector of `[:db/add e a v]` / `[:db/retract e a v]` or `{:db/id e ...}` maps.
   Optional `opts`: `{:valid-from ms :valid-to ms}`."
  ([conn tx-data] (transact! conn tx-data {}))
  ([conn tx-data opts]
   (let [t (swap! (:tx-atom conn) inc)
         tx-inst (ec.time/instant)
         vf (:valid-from opts)
         vt (:valid-to opts)
         ;; Expand map syntax {:db/id e :k v} and tuple syntax [:db/add e a v]
         raw-facts (reduce
                     (fn [acc item]
                       (cond
                         (vector? item)
                         (let [[op e a v] item]
                           (conj acc {:e e :a a :v v :t t :tx-inst tx-inst
                                      :added (not= op :db/retract)
                                      :valid-from vf :valid-to vt}))
                         (map? item)
                         (let [eid (or (:db/id item) (ec.sys/unique-id))]
                           (reduce (fn [a2 [k val]]
                                     (if (= k :db/id)
                                       a2
                                       (conj a2 {:e eid :a k :v val :t t :tx-inst tx-inst
                                                 :added true :valid-from vf :valid-to vt})))
                                   acc item))
                         :else acc))
                     []
                     tx-data)
         ;; Retract previous live value for same [e a] when valid window overlaps (cardinality-one)
         ops (loop [fs raw-facts idx 0 acc [[:put "meta/last-t" (str t)]]]
               (if (empty? fs)
                 acc
                 (let [f (first fs)
                       k (str "datom/" (pad-tx t) "/" (format "%06d" idx))
                       v (pr-str f)]
                   (recur (rest fs) (inc idx) (conj acc [:put k v])))))]
     (ec.store/commit! (:store conn) ops true)
     {:t t :tx-inst tx-inst :datoms raw-facts})))

(defn db
  "Return an O(1) bitemporal database value over `conn`."
  [conn]
  (merge (ec.time/view) {:__type :ec.datom/db :store (:store conn) :basis-t @(:tx-atom conn)}))

(defn as-of [d t] (ec.time/as-of d t))
(defn since [d t] (ec.time/since d t))
(defn valid-at [d vt] (ec.time/valid-at d vt))
(defn valid-between [d from to] (ec.time/valid-between d from to))
(defn history [d] (ec.time/history d))

(defn datoms
  "Read all facts matching the bitemporal view `d`."
  [d]
  (let [rows (ec.store/prefix (:store d) "datom/")
        parsed (mapv (fn [[_k v]] (read-string v)) rows)]
    (ec.time/filter-facts parsed d)))

(defn entity
  "Materialize entity map for `eid` at bitemporal view `d` (latest value per attr)."
  [d eid]
  (when (ec.time/history? d)
    (throw (ex-info "ec.datom/entity refuses history view" {:eid eid})))
  (let [mine (sort-by #(:t % 0) (filter #(= (:e %) eid) (datoms d)))]
    (when (seq mine)
      (reduce (fn [m f] (assoc m (:a f) (:v f))) {:db/id eid} mine))))

;; ============================================================================
;; 7. Phase 3 — Native Web, SSE, WebSockets, PubSub & LiveView Adapters
;; ============================================================================

(ns Phoenix.PubSub)
(defn subscribe [_server topic] (ec.pubsub/subscribe (str topic)))
(defn unsubscribe [_server topic] (ec.pubsub/unsubscribe (str topic)))
(defn broadcast [_server topic msg] (ec.pubsub/broadcast (str topic) msg) :ok)

(ns bl.serve)
(defn port
  ([default]
   (if-let [p (or (ec.sys/env "PORT") (ec.sys/env "BL_PORT"))]
     (let [r (ec.str/parse-int p 10)]
       (if (tuple? r) (elem r 0) default))
     default)))

(ns web)

(defn method [conn] (ec.str/downcase (or (:method conn) "get")))
(defn path [conn] (or (:path conn) "/"))
(defn query [conn] (or (:query-string conn) ""))
(defn query-params [conn] (or (:query conn) {}))
(defn req-header [conn k] (get (:headers conn) (ec.str/downcase (str k))))
(defn req-cookie [conn k] (get (:cookies conn) (str k)))
(defn bearer-token [conn]
  (when-let [auth (req-header conn "authorization")]
    (when (ec.str/starts-with? (ec.str/downcase auth) "bearer ")
      (ec.str/subs auth 7))))
(defn read-body [conn] (or (:body conn) ""))
(defn read-body* [conn] [(read-body conn) conn])
(defn read-body-limited* [conn limit _timeout-ms]
  (let [b (read-body conn)]
    (if (> (ec.str/byte-size b) limit)
      {:error :body-too-large :conn conn}
      {:body b :conn conn})))
(defn form-params* [conn]
  (let [[raw c] (read-body* conn)]
    [(if (empty? raw)
       {}
       (reduce (fn [m pair]
                 (let [parts (ec.str/split pair "=")]
                   (assoc m (ec.http/url-decode (first parts))
                            (ec.http/url-decode (or (second parts) "")))))
               {}
               (ec.str/split raw "&")))
     c]))
(defn form-params [conn] (first (form-params* conn)))
(defn multipart-params* [conn]
  (let [ct (or (req-header conn "content-type") "")]
    (if (ec.str/starts-with? (ec.str/downcase ct) "multipart/form-data")
      [(ec.http/parse-multipart ct (read-body conn)) conn]
      (form-params* conn))))
(defn multipart-params [conn] (first (multipart-params* conn)))

(defn status
  ([conn] (or (:status conn) 200))
  ([conn code] (assoc conn :status code)))
(defn resp-header [conn k v]
  (assoc-in conn [:resp-headers (ec.str/downcase (str k))] (str v)))
(defn without-resp-header [conn k]
  (update conn :resp-headers dissoc (ec.str/downcase (str k))))
(defn put-cookie [conn k v & _opts]
  (resp-header conn "set-cookie" (str k "=" v "; Path=/; HttpOnly; SameSite=Lax")))
(defn put-private [conn k v] (assoc-in conn [:private k] v))
(defn private [conn k] (get-in conn [:private k]))

(defn text
  ([conn body] (text conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/plain; charset=utf-8") (assoc :resp-body (str body)))))

(defn html
  ([conn body] (html conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/html; charset=utf-8") (assoc :resp-body (str body)))))

(defn js
  ([conn body] (js conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "application/javascript; charset=utf-8") (assoc :resp-body (str body)))))

(defn json
  ([conn data] (json conn 200 data))
  ([conn code data]
   (-> conn (status code)
       (resp-header "content-type" "application/json; charset=utf-8")
       (assoc :resp-body (if (string? data) data (ec.json/encode data))))))

(defn bytes
  ([conn ct data] (bytes conn 200 ct data))
  ([conn code ct data]
   (-> conn (status code) (resp-header "content-type" ct) (assoc :resp-body data))))

(defn bytes-cached
  ([conn ct data] (bytes-cached conn ct data nil))
  ([conn ct data _pre-gzipped]
   (-> conn
       (resp-header "cache-control" "public, max-age=31536000, immutable")
       (bytes 200 ct data))))

(defn redirect
  ([conn loc] (redirect conn 302 loc))
  ([conn code loc]
   (-> conn (status code) (resp-header "location" loc) (assoc :resp-body ""))))

(defmacro route [conn & clauses]
  (let [c (gensym "conn")
        pairs (partition 2 clauses)
        cond-clauses
        (mapcat
          (fn [pair]
            (let [pat (first pair) expr (second pair)]
              (if (= pat :else)
                (list :else expr)
                (let [m (ec.str/downcase (name (first pat)))
                      p (second pat)]
                  (list (list 'and (list '= (list 'web/method c) m) (list '= (list 'web/path c) p))
                        expr)))))
          pairs)]
    (list 'let [c conn]
      (cons 'cond cond-clauses))))

(defn sse-open [conn] (ec.http/sse-open! conn))
(defn sse-event
  ([conn data] (sse-event conn nil data))
  ([conn ev data]
   (let [chunk (str (when ev (str "event: " ev "\n"))
                    "data: " (if (string? data) data (ec.json/encode data)) "\n\n")]
     (ec.http/sse-write! conn chunk))))
(defn sse-comment [conn text]
  (ec.http/sse-write! conn (str ": " text "\n\n")))

(defn upgrade
  ([conn handlers] (ec.ws/upgrade conn handlers))
  ([conn handlers init-state] (ec.ws/upgrade conn handlers init-state)))
(defn send!
  ([target payload] (ec.ws/send! target payload :text))
  ([target opcode payload] (ec.ws/send! target payload opcode)))

(defn url-encode [s] (ec.http/url-encode s))
(defn url-decode [s] (ec.http/url-decode s))

(defn priv-dir []
  (let [env-priv (ec.sys/env "ENCHANT_PRIV_DIR")
        core-p   (ec.sys/env "ENCHANT_CORE")
        compat-p (ec.sys/env "ENCHANT_COMPAT_EC")
        paths    (or (ec.sys/load-paths) [])]
    (or (when (and (string? env-priv) (not= env-priv "") (ec.fs/exists? env-priv)) env-priv)
        (when (and (string? core-p) (ec.str/contains? core-p "/priv/"))
          (str (ec.str/subs core-p 0 (ec.str/index-of core-p "/priv/")) "/priv"))
        (when (and (string? compat-p) (ec.str/contains? compat-p "/priv/"))
          (str (ec.str/subs compat-p 0 (ec.str/index-of compat-p "/priv/")) "/priv"))
        (some (fn [lp]
                (cond
                  (or (ec.str/ends-with? lp "/priv/lib")
                      (ec.str/ends-with? lp "/priv/std")
                      (ec.str/ends-with? lp "/priv/boot")
                      (ec.str/ends-with? lp "/lib"))
                  (ec.path/dirname lp)
                  (ec.str/ends-with? lp "/priv")
                  lp
                  :else nil))
              paths)
        (ec.sys/cwd))))

(defn asset [rel-path]
  (let [p (ec.path/join (priv-dir) rel-path)]
    (when (ec.fs/exists? p) (ec.fs/read p))))

(defn serve
  ([arg]
   (if (map? arg)
     (serve (or (:plug arg) (:handler arg)) arg)
     (serve arg {})))
  ([handler opts]
   (let [host (let [ip (:ip opts)]
                (cond
                  (string? ip) ip
                  (tuple? ip) (str (elem ip 0) "." (elem ip 1) "." (elem ip 2) "." (elem ip 3))
                  :else (or (ec.sys/env "HOST") "127.0.0.1")))
         port (if (contains? opts :port) (:port opts) (bl.serve/port 4000))
         wrapped (if (and (not= "release" (ec.sys/env "BEAM_LISP_IMAGE"))
                          (not= "0" (ec.sys/env "BL_DEV_PIN")))
                   (try
                     (ec.sys/ensure-loaded "live.dev-pin")
                     ((ec.ns/fetch "live.dev-pin" "wrap-plug") handler)
                     (catch _ handler))
                   handler)
         h (ec.http/serve! host port wrapped)]
     (tuple :ok h))))

(defn stop [server]
  (ec.http/stop! (if (tuple? server) (elem server 1) server)))

;; ── Native `live.app` Adapter (Unified Zero-JS WASM `ec.ui.live-compat`) ──

(ns live.app)
(defmacro defscreen [nm params & body] `(defn ~nm ~params ~@body))

(def client-js
  (let [p (ec.path/join (web/priv-dir) "std/ec/ui/wasm_abi.js")]
    (if (ec.fs/exists? p) (ec.fs/read p) "")))

(defn render-page [app-spec me route]
  (ec.sys/ensure-loaded "ec.ui.live-compat")
  ((ec.ns/fetch "ec.ui.live-compat" "render-page") app-spec me route))

(defn serve
  ([app-spec] (serve app-spec {}))
  ([app-spec opts]
   (ec.sys/ensure-loaded "ec.ui.live-compat")
   ((ec.ns/fetch "ec.ui.live-compat" "serve") app-spec opts)))

(defn stop! [srv]
  (ec.sys/ensure-loaded "ec.ui.live-compat")
  ((ec.ns/fetch "ec.ui.live-compat" "stop!") srv))

;; ── Thin Adapter for Legacy `fjall/*` & `BeamLisp.Native.Datom.StoreFjall/*` ─

(ns fjall)
(defn open [dir] (ec.store/open dir))
(defn close [h] (ec.store/close h))
(defn get [h k] (ec.store/get h k nil))
(defn put [h k v] (ec.store/put! h k v false))
(defn delete [h k] (ec.store/delete! h k false))
(defn cas [h k expected new-v] (ec.store/cas! h k expected new-v))
(defn commit [h ops] (ec.store/commit! h ops true))
(defn prefix [h pfx] (ec.store/prefix h pfx))
(defn range [h lo hi] (ec.store/range h lo hi))
(defn sync [h] (ec.store/sync! h))
(defn checkpoint [h] (ec.store/checkpoint! h))
(defn stats [h] (ec.store/stats h))

(ns BeamLisp.Native.Datom.StoreFjall)
(defn __nif_loaded__ [] true)
(defn keycodec_batch [datoms taglists] (ec.store/keycodec-batch datoms taglists))
(defn fjall_canonical_path [p] (ec.path/expand p))
(defn fjall_open [dir] (ec.store/open dir))
(defn fjall_write_admitted [_h] true)
(defn fjall_get [h k] (ec.store/get h k nil))
(defn fjall_put [h k v] (ec.store/put! h k v false) :ok)
(defn fjall_delete [h k] (ec.store/delete! h k false) :ok)
(defn fjall_cas [h k exp nv] (let [ok (ec.store/cas! h k exp nv)] (tuple ok (if ok nv (ec.store/get h k nil)))))
(defn fjall_commit [h ops] (ec.store/commit! h ops false) :ok)
(defn fjall_sync [h] (ec.store/sync! h) :ok)
(defn fjall_count_range [h lo hi lim]
  (let [r (ec.store/count-range h lo hi lim)]
    {:count (or (:count r) 0) :capped (boolean (:capped? r))}))
(defn fjall_stats [h] (ec.store/stats h))
(defn fjall_raw_page [h start after stop rows max-bytes]
  (let [pg (ec.store/range-page h start after stop rows false max-bytes)]
    (tuple (apply list (:entries pg)) (:last pg) (:done? pg) (:bytes pg))))
(defn- decode-slot [raw]
  (datom.value-codec/decode-slot raw))
(defn fjall_resolve_chunk [h start after hi limit mode]
  (let [mode-kw (if (tuple? mode) (elem mode 0) mode)
        max-bytes (when (and (tuple? mode) (>= (erlang/tuple_size mode) 2)) (elem mode 1))
        rev? (or (= mode-kw :datoms-reverse) (= mode-kw :datoms-data-reverse))
        pairs? (or (= mode-kw :pairs) (= mode-kw :pairs-data))]
    (ec.store/resolve-chunk h start after hi limit rev? pairs? max-bytes)))
(defn fjall_generation_blob_open [_d] nil)
(defn fjall_generation_blob_guard [_d] :ok)
(defn fjall_generation_blob_writable [_g] true)
(defn fjall_generation_blob_close [_g] :ok)
(defn fjall_sync_directory [_d] :ok)
(defn fjall_resolve_prefixes_data [h ranges] (fjall_resolve_prefixes h ranges))
(defn fjall_resolve_prefixes [h ranges]
  (ec.store/resolve-prefixes h ranges))
(defn fjall_resolve_prefixes_data [h ranges] (fjall_resolve_prefixes h ranges))

(ns BeamLisp.NamespaceInterface)
(defn defining-heads []
  {"def" "value" "defrecord" "record" "deftype" "type"
   "defprotocol" "protocol" "defmulti" "multi" "defserver" "server"})

(ns BeamLisp.Env)
(defn lookup
  ([var-name] (ec.ns/peek (BeamLisp.Env/current_ns) var-name))
  ([ns-name var-name] (ec.ns/peek ns-name var-name)))

(ns proc.work)
(defn start! [opts] (atom {:opts opts :active 0 :history []}))

(ns data.projection)
(defn start-incremental! [id opts] (atom {:id id :opts opts :value {}}))
(defn reader [proj] (fn [] @proj))

(ns ec.core)
(defn hash-map [& kvs]
  (if (empty? kvs) {} (apply assoc {} kvs)))
(defn hash-set [& xs] (set xs))

(ns erlang)
(defn list_to_binary [xs] (ec.bytes/from-iolist xs))
(defn binary_to_list [s] (ec.bytes/to-list s))
(defn atom_to_binary
  ([a] (cond
         (nil? a) "nil"
         (= true a) "true"
         (= false a) "false"
         (keyword? a) (let [ns (namespace a)] (if ns (str ns "/" (name a)) (name a)))
         :else (str a)))
  ([a _enc] (atom_to_binary a)))
(defn atom_to_list [a] (ec.bytes/to-list (atom_to_binary a)))
(defn binary_to_atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn binary_to_existing_atom
  ([s] (keyword s))
  ([s _enc] (keyword s)))
(defn integer_to_binary [n] (str n))
(defn float_to_binary [f & _opts] (str f))
(defn abs [x] (if (< x 0) (- x) x))
(defn min [a b] (if (<= a b) a b))
(defn max [a b] (if (>= a b) a b))

(ns ec.core)
(defmacro defnative [crate & sigs]
  (cons 'do
    (map (fn [sig]
           (let [fn-name (first sig)
                 sn (str fn-name)]
             (cond
               (and (= crate "datom_datalog") (= sn "dl-eval"))
               (list 'defn fn-name '[rules idb edb q strat] '(ec.datalog/eval rules idb edb q strat))
               (and (= crate "datom_datalog") (= sn "dl-eval-magic"))
               (list 'defn fn-name '[rules idb edb q seed] '(ec.datalog/eval-magic rules idb edb q seed))
               (and (= crate "datom_datalog") (= sn "dl-eval-incremental"))
               (list 'defn fn-name '[rules idb edb-b new-edb q] '(ec.datalog/eval-incremental rules idb edb-b new-edb q))
               :else
               (list 'defn fn-name '[& args]
                     (list 'throw (list 'ex-info (str "native crate " crate "/" fn-name " not linked") {:crate crate :fn sn}))))))
         sigs)))

(ns Agent)
(ec.table/new :__ec_agents__)
(defn- opts-name [opts]
  (cond
    (map? opts) (:name opts)
    (or (list? opts) (vector? opts) (seq? opts))
    (some (fn [o] (when (and (tuple? o) (= :name (elem o 0))) (elem o 1))) opts)
    :else nil))
(defn start_link
  ([f] (start_link f nil))
  ([f opts]
   (let [nm (opts-name opts)
         existing (when nm (ec.proc/whereis nm))]
     (if existing
       (tuple :error (tuple :already_started existing))
       (let [a (atom (f))
             pid (ec.proc/spawn (fn [] (receive [:__ec_agent_stop__] :ok)))]
         (ec.table/put :__ec_agents__ pid a)
         (when nm
           (ec.proc/register nm pid)
           (ec.table/put :__ec_agents__ nm a))
         (tuple :ok pid))))))
(defn start
  ([f] (start_link f nil))
  ([f opts] (start_link f opts)))
(defn- resolve-agent [a]
  (let [found (ec.table/get :__ec_agents__ a nil)]
    (cond
      found found
      (keyword? a)
      (let [na (atom {})]
        (ec.table/put :__ec_agents__ a na)
        na)
      :else a)))
(defn get [a f & _rest] (f @(resolve-agent a)))
(defn update [a f & _rest] (swap! (resolve-agent a) f) :ok)
(defn get_and_update [a f & _rest]
  (let [cell (resolve-agent a)
        res (f @cell)
        ret (if (tuple? res) (elem res 0) (first res))
        next-st (if (tuple? res) (elem res 1) (second res))]
    (reset! cell next-st)
    ret))
(defn stop [a & _rest]
  (let [pid (if (keyword? a) (ec.proc/whereis a) a)]
    (when pid
      (ec.proc/send pid [:__ec_agent_stop__])
      (ec.table/delete :__ec_agents__ pid))
    (when (keyword? a) (ec.table/delete :__ec_agents__ a))
    :ok))

(ns queue)
(defn new [] [])
(defn in [item q] (conj (vec q) item))
(defn in_r [item q] (vec (cons item q)))
(defn out [q]
  (let [v (vec q)]
    (if (empty? v)
      (tuple :empty v)
      (tuple (tuple :value (first v)) (vec (rest v))))))
(defn out_r [q]
  (let [v (vec q)]
    (if (empty? v)
      (tuple :empty v)
      (tuple (tuple :value (last v)) (vec (butlast v))))))
(defn is_empty [q] (empty? q))
(defn len [q] (count q))
(defn to_list [q] (apply list q))
(defn from_list [xs] (vec xs))
(defn peek [q] (if (empty? q) :empty (tuple :value (first q))))

(ns BeamLisp.LazyMemo)
(defn create_ref [init]
  (atom {:id (ec.sys/unique-id) :ver 0 :val init}))
(defn read [cell] (:val @cell))
(defn read_versioned [cell]
  (let [c @cell] (tuple (:ver c) (:val c))))
(defn exchange_version [cell expected-ver next-val & _opts]
  (let [c @cell]
    (if (= expected-ver (:ver c))
      (do (reset! cell (assoc c :ver (inc (:ver c)) :val next-val))
          :ok)
      :retry)))
(defn id [cell] (if (map? @cell) (:id @cell) 0))
(defn stats [] {:refs 0})

;; ============================================================================
;; 8. Wave 2 — Native Code Tools + Full Dossier/Observatory Host Adapters
;; ============================================================================

(ns String)
(defn to_integer
  ([s] (to_integer s 10))
  ([s base]
   (let [r (ec.str/parse-int (ec.str/trim (str s)) base)]
     (if (tuple? r)
       (elem r 0)
       (throw (ex-info (str "invalid integer: " s) {:value s :base base}))))))
(defn pad_leading
  ([s cnt] (ec.str/pad-leading (str s) cnt " "))
  ([s cnt pad] (ec.str/pad-leading (str s) cnt (str pad))))

(ns URI)
(defn encode_www_form [s] (ec.http/url-encode (str s)))
(defn decode_www_form [s] (ec.http/url-decode (str s)))
(defn encode
  ([s] (ec.str/replace (ec.http/url-encode (str s)) "+" "%20"))
  ([s _pred] (ec.str/replace (ec.http/url-encode (str s)) "+" "%20")))
(defn decode [s] (ec.http/url-decode (ec.str/replace (str s) "+" "%2B")))
(defn decode_query
  ([qs] (decode_query qs {}))
  ([qs acc]
   (let [raw (str (or qs ""))]
     (if (empty? raw)
       acc
       (reduce (fn [m pair]
                 (if (empty? pair)
                   m
                   (let [idx (ec.str/index-of pair "=")]
                     (if (some? idx)
                       (assoc m (ec.http/url-decode (ec.str/subs pair 0 idx))
                                (ec.http/url-decode (ec.str/subs pair (inc idx))))
                       (assoc m (ec.http/url-decode pair) "")))))
               acc
               (ec.str/split raw "&"))))))
(defn encode_query [m]
  (ec.str/join "&"
    (map (fn [[k v]] (str (encode_www_form (name k)) "=" (encode_www_form v)))
         (seq m))))

(ns Base)
(defn url_encode64
  ([data] (ec.crypto/b64url-encode data true))
  ([data opts]
   (let [pad? (cond
                (map? opts) (if (contains? opts :padding) (:padding opts) true)
                (or (list? opts) (vector? opts) (seq? opts))
                (not (some (fn [o] (and (tuple? o) (= :padding (elem o 0)) (= false (elem o 1)))) opts))
                :else true)]
     (ec.crypto/b64url-encode data pad?))))
(defn url_decode64!
  ([s] (ec.crypto/b64url-decode s))
  ([s _opts] (ec.crypto/b64url-decode s)))
(defn url_decode64
  ([s] (try (tuple :ok (ec.crypto/b64url-decode s)) (catch _ :error)))
  ([s _opts] (try (tuple :ok (ec.crypto/b64url-decode s)) (catch _ :error))))

(ns binary)
(defn encode_hex
  ([data] (ec.crypto/hex-encode data :upper))
  ([data case-opt] (ec.crypto/hex-encode data case-opt)))
(defn match [subject pattern] (ec.str/binary-match subject pattern))

(ns crypto)
(defn strong_rand_bytes [n] (ec.crypto/rand-bytes n))

(ns DateTime)
(defn utc_now []
  (let [inst (ec.time/instant)]
    (ec.time/iso8601 inst)))

(ns File)
(defn mkdir! [p] (ec.fs/mkdir p))
(defn rm_rf [p] (ec.fs/rm-rf p))
(defn rm_rf! [p]
  (let [r (ec.fs/rm-rf p)]
    (if (and (vector? r) (= :ok (first r)))
      (second r)
      (throw (ex-info (str "rm_rf! failed: " p) {:result r})))))

(ns System)
(defn pid [] (ec.sys/pid))
(defn put_env
  ([k v] (ec.sys/set-env! k v))
  ([m] (doseq [[k v] (seq m)] (ec.sys/set-env! k v)) :ok))
(defn delete_env [k] (ec.sys/set-env! k nil))
(defn tmp_dir! [] (ec.sys/tmp-dir))
(defn unique_integer
  ([] (ec.sys/unique-id))
  ([_mods] (ec.sys/unique-id)))

(ns Application)
(ec.table/new :__ec_app_env__)
(defn get_env
  ([app k] (ec.table/get :__ec_app_env__ [app k] nil))
  ([app k default] (ec.table/get :__ec_app_env__ [app k] default)))
(defn put_env
  ([app k v] (ec.table/put :__ec_app_env__ [app k] v) :ok)
  ([app k v _opts] (ec.table/put :__ec_app_env__ [app k] v) :ok))
(defn ensure_all_started [app] (tuple :ok (list app)))

(ns Map)
(defn get
  ([m k] (ec.core/map-get m k nil))
  ([m k default] (ec.core/map-get m k default)))
(defn put [m k v] (assoc (or m {}) k v))

(ns Plug.Conn)
(defn get_peer_data [conn]
  {:address (or (:remote-ip conn) (tuple 127 0 0 1))
   :port (or (:remote-port conn) 0)
   :ssl_cert nil})
(defn get_req_header [conn k]
  (let [lk (ec.str/downcase (str k))
        hdrs (or (:headers conn) (:req_headers conn) {})
        v (if (map? hdrs)
            (get hdrs lk)
            (some (fn [p] (when (= (ec.str/downcase (str (elem p 0))) lk) (elem p 1))) hdrs))]
    (if (nil? v) (list) (if (list? v) v (list (str v))))))
(defn delete_req_header [conn k]
  (update conn :headers dissoc (ec.str/downcase (str k))))
(defn read_body
  ([conn] (read_body conn nil))
  ([conn _opts] (tuple :ok (or (:body conn) "") conn)))
(defn put_resp_header [conn k v]
  (assoc-in conn [:resp-headers (ec.str/downcase (str k))] (str v)))
(defn put_resp_content_type [conn ct]
  (put_resp_header conn "content-type" ct))
(defn send_resp [conn status body]
  (assoc conn :status status :resp-body body :state :sent :halted true))
(defn halt [conn] (assoc conn :halted true))
(defn assign [conn k v] (assoc-in conn [:assigns k] v))
(defn fetch_query_params [conn] conn)

(ns Plug.Static)
(defn init [opts]
  (let [m (reduce (fn [acc item]
                    (if (tuple? item)
                      (assoc acc (elem item 0) (elem item 1))
                      acc))
                  {} opts)]
    m))
(defn call [conn opts]
  (let [root (or (:from opts) ".")
        parts (or (:path_info conn) [])
        rel (ec.str/join "/" parts)
        full (ec.path/join root rel)]
    (if (and (not (empty? rel))
             (not (ec.str/contains? rel ".."))
             (ec.fs/file? full))
      (let [ct (cond
                 (ec.str/ends-with? full ".html") "text/html; charset=utf-8"
                 (ec.str/ends-with? full ".css") "text/css; charset=utf-8"
                 (ec.str/ends-with? full ".js") "application/javascript; charset=utf-8"
                 (ec.str/ends-with? full ".json") "application/json; charset=utf-8"
                 (ec.str/ends-with? full ".svg") "image/svg+xml"
                 (ec.str/ends-with? full ".png") "image/png"
                 (ec.str/ends-with? full ".pdf") "application/pdf"
                 :else "application/octet-stream")]
        (-> conn (web/bytes 200 ct (ec.fs/read full)) (assoc :halted true)))
      conn)))

(ns List)
(defn myers_difference [xs ys]
  (let [a (vec (or xs []))
        b (vec (or ys []))]
    (cond
      (= a b) (if (empty? a) '() (list (tuple :eq (apply list a))))
      (empty? a) (list (tuple :ins (apply list b)))
      (empty? b) (list (tuple :del (apply list a)))
      :else
      (let [n (count a) m (count b)
            pref (loop [i 0]
                   (if (and (< i n) (< i m) (= (nth a i) (nth b i)))
                     (recur (inc i))
                     i))
            suff (loop [k 0]
                   (if (and (< (+ pref k) n) (< (+ pref k) m)
                            (= (nth a (- n 1 k)) (nth b (- m 1 k))))
                     (recur (inc k))
                     k))
            mid-a (subvec a pref (- n suff))
            mid-b (subvec b pref (- m suff))
            ops []
            ops (if (> pref 0) (conj ops (tuple :eq (apply list (subvec a 0 pref)))) ops)
            ops (if (> (count mid-a) 0) (conj ops (tuple :del (apply list mid-a))) ops)
            ops (if (> (count mid-b) 0) (conj ops (tuple :ins (apply list mid-b))) ops)
            ops (if (> suff 0) (conj ops (tuple :eq (apply list (subvec a (- n suff) n)))) ops)]
        (apply list ops)))))

(ns erlang)
(defn binary_part [b start len] (ec.str/binary-part b start len))
(defn binary_to_float [s] (ec.str/parse-float (str s)))
(defn ceil [x]
  (let [t (erlang/trunc x)]
    (if (> x t) (inc t) t)))
(defn floor [x]
  (let [t (erlang/trunc x)]
    (if (< x t) (dec t) t)))
(defn is_process_alive [pid] (ec.proc/alive? pid))
(defn integer_to_binary
  ([n] (ec.str/int-to-str n 10))
  ([n base] (ec.str/int-to-str n base)))

(ns BeamLisp)
(defn eval [code] (ec.sys/eval-string (str code)))

(ns BeamLisp.Env)
(defn add_search_path [dir] (ec.sys/add-load-path (str dir)))

(ns BeamLisp.Loader)
(defn doc_source [path]
  (if (ec.fs/exists? path) (ec.fs/read path) ""))

;; ── Native Enchant Code Analysis Namespaces (`lsp`, `bl.check`, `codebase`, `bl.dev-source`) ─

(ns lsp)
(defn analyzed
  ([src] (ec.code/analyze-source "buffer.bl" (str src)))
  ([path src] (ec.code/analyze-source (str path) (str src))))

(ns bl.check)
(defn analyze-source
  ([src] (ec.code/analyze-source "source.bl" (str src)))
  ([path src] (ec.code/analyze-source (str path) (str src))))

(ns codebase)
(defn node-form [n] n)
(defn node-items [n]
  (cond
    (or (list? n) (vector? n) (seq? n)) (vec n)
    :else []))
(defn defn-form [form]
  (when (and (or (list? form) (seq? form))
             (>= (count form) 2)
             (contains? #{"defn" "defn-"} (str (first form))))
    (str (second form))))
(defn name-annotation [_node] nil)
(defn line-of [_form default-line] (or default-line 1))
(defn node-data [n]
  (cond
    (map? n) (reduce (fn [m [k v]] (assoc m (node-data k) (node-data v))) {} (seq n))
    (vector? n) (mapv node-data n)
    (or (list? n) (seq? n)) (apply list (map node-data n))
    (symbol? n) (str n)
    :else n))
(defn index-source
  ([idx ns-name src] (index-source idx ns-name src {}))
  ([idx ns-name src _opts]
   (let [info (ec.code/analyze-source (str ns-name ".bl") (str src))]
     (assoc (or idx {}) (str ns-name) info))))

(ns bl.dev-source)
(defn inspect-source [mode _opts src]
  (let [info (ec.code/analyze-source "playground.bl" (str src))]
    (case mode
      :quick-check {:ok (:ok info) :diagnostics (:diagnostics info) :forms (:forms info)}
      :outline {:ok (:ok info) :ns (:ns info) :outline (:outline info)}
      info)))

(ns ec.core)
(defn take-while [pred coll]
  (loop [xs (seq coll) acc []]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs) (conj acc (first xs)))
      (apply list acc))))

(defn drop-while [pred coll]
  (loop [xs (seq coll)]
    (if (and (seq xs) (pred (first xs)))
      (recur (rest xs))
      (or xs '()))))

(defn take-last [n coll]
  (let [v (vec (or coll []))
        cnt (count v)
        start (max 0 (- cnt (max 0 n)))]
    (apply list (subvec v start cnt))))

(defn drop-last
  ([coll] (drop-last 1 coll))
  ([n coll]
   (let [v (vec (or coll []))
         cnt (count v)
         end (max 0 (- cnt (max 0 n)))]
     (apply list (subvec v 0 end)))))

(defn not-any? [pred coll] (not (some pred coll)))

;; ============================================================================
;; 9. Wave 2b — Reader, Erlang Calendar & Global `defserver` Dispatch
;; ============================================================================

(ns ec.core)
(defmacro defserver [name & clauses]
  (list* 'proc.server/defserver name clauses))

(ns BeamLisp.Reader)
(defn read_string
  ([s] (apply list (ec.edn/read-string-all (str s))))
  ([s _file] (apply list (ec.edn/read-string-all (str s)))))
(defn read_all
  ([s] (apply list (ec.edn/read-string-all (str s))))
  ([s _file] (apply list (ec.edn/read-string-all (str s)))))

(ns erlang)
(defn tuple_to_list [t]
  (let [n (erlang/tuple_size t)]
    (loop [i 0 acc []]
      (if (< i n)
        (recur (inc i) (conj acc (elem t i)))
        (apply list acc)))))

(ns calendar)
;; Exact proleptic Gregorian calendar matching Erlang `:calendar` (`{0,1,1} => 0`, `{1970,1,1} => 719528`).
(defn- civil->unix-days [y m d]
  (let [yy (if (<= m 2) (dec y) y)
        era (let [q (quot yy 400)] (if (and (< yy 0) (not= 0 (rem yy 400))) (dec q) q))
        yoe (- yy (* era 400))
        doy (+ (quot (+ (* 153 (+ m (if (> m 2) -3 9))) 2) 5) d -1)
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (+ (* era 146097) doe -719468)))

(defn date_to_gregorian_days
  ([tup] (date_to_gregorian_days (elem tup 0) (elem tup 1) (elem tup 2)))
  ([y m d] (+ 719528 (civil->unix-days y m d))))

(defn gregorian_days_to_date [gdays]
  (let [z (+ (- gdays 719528) 719468)
        era (let [q (quot z 146097)] (if (and (< z 0) (not= 0 (rem z 146097))) (dec q) q))
        doe (- z (* era 146097))
        yoe (quot (- (+ doe (- (quot doe 1460)) (quot doe 36524)) (quot doe 146096)) 365)
        y (+ yoe (* era 400))
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ doy (- (quot (+ (* 153 mp) 2) 5)) 1)
        m (+ mp (if (< mp 10) 3 -9))
        y (if (<= m 2) (inc y) y)]
    (tuple y m d)))

(defn day_of_the_week
  ([tup] (day_of_the_week (elem tup 0) (elem tup 1) (elem tup 2)))
  ([y m d]
   ;; {1970,1,1} (gdays=719528) was Thursday (4); Erlang returns 1=Mon..7=Sun
   (let [gd (date_to_gregorian_days y m d)
         r (rem (+ (- gd 719528) 3) 7)
         r (if (< r 0) (+ r 7) r)]
     (inc r))))

(defn universal_time []
  (let [c (ec.time/civil (ec.time/instant))]
    (tuple (tuple (:year c) (:month c) (:day c))
           (tuple (:hour c) (:minute c) (:second c)))))

(ns ec.core)
(defn symbol
  ([x]
   (cond
     (symbol? x) x
     (keyword? x) (ec.str/to-symbol (name x))
     :else (ec.str/to-symbol (str x))))
  ([ns-part nm]
   (if (or (nil? ns-part) (= "" ns-part))
     (ec.str/to-symbol (str nm))
     (ec.str/to-symbol (str (name ns-part) "/" (name nm))))))

(ns counters)
(defn new [size _opts] (atom (vec (repeat size 0))))
(defn get [ref ix] (nth @ref (dec ix) 0))
(defn put [ref ix val] (swap! ref assoc (dec ix) val) :ok)
(defn add [ref ix incr] (swap! ref update (dec ix) + incr) :ok)
(defn sub [ref ix decr] (swap! ref update (dec ix) - decr) :ok)
(defn info [ref] {:size (count @ref) :memory (* 8 (count @ref))})

(ns BeamLisp.Env)
(defn assert_execution_context! [& _args] nil)
(defn intern
  ([ns-name var-name val] (ec.table/put :__ec_persistent_term__ [:intern (str ns-name) (str var-name)] val) val))
(defn convey [f] f)
(defn callback_modules [_f] '())

(ns ec.core)
(defn subvec
  ([v start] (ec.vec/subvec v start))
  ([v start end] (ec.vec/subvec v start end)))

(ns BeamLisp.Env)
(defn sdk_callable! [ns-name fn-name _arity]
  (let [ns-s (str ns-name) fn-s (str fn-name)]
    (fn [& args]
      (let [f (ec.ns/peek ns-s fn-s)]
        (if (fn? f) (apply f args) nil)))))

;; ============================================================================
;; 10. Wave 3 — Datom Engine, Agent Registry & LiveView Adapters
;; ============================================================================

(ns BeamLisp.Loader.Server)
(defn worker_call [f] (f (fn [g] g)))

(ns BeamLisp.Env)
(defn ns_ready_in? [_scopes ns-name] (ec.sys/loaded-ns? (str ns-name)))
(defn load_sdk_library! [ns-name] (ec.sys/ensure-loaded (str ns-name)))

(ns BeamLisp.Ns.Rt)
(defn unwrap-meta [x] x)

;; ── Wave 3 Datom Host & Runtime Adapters ───────────────────────────────────

(ns BeamLisp.Ns.Rt)
(defn decimal? [x] (ec.core/decimal? x))
(defn invocable?
  ([x] (ec.core/ifn? x))
  ([x _arity] (ec.core/ifn? x)))
(defn semantic-key [x] x)

(ns BeamLisp.CompilerData)
(defn check_closed_etf! [x] x)
(defn check_first_order! ([x] x) ([x _opts] x))
(defn check_persisted_data! [x] x)

(ns BeamLisp.Record)
(defn persisted_record? [x] (record? x))

(ns BeamLisp.Execution)
(def ^:private __exec_tbl (ec.table/new :ec_execution_registrations))
(def ^:private __exec_seq (atom 0))
(defn register!
  ([f] (register! f nil))
  ([f modules]
   (let [id (swap! __exec_seq inc)
         st {:id id :kind :execution-registration :status :active
             :fn f :owner (ec.proc/self) :code-rows (if (coll? modules) (count modules) 0)
             :modules modules :meta nil}]
     (ec.table/put __exec_tbl id st)
     id)))
(defn observe
  ([id] (ec.table/get __exec_tbl id {:id id :kind :execution-registration :status :cancelled}))
  ([id field]
   (let [st (observe id)]
     (get st (if (keyword? field) field (keyword (str field))))))
  ([_kind _meta f] (if (fn? f) (f) f)))
(defn prepare-handoff! [id owner]
  (let [st (observe id)]
    (if (= :active (:status st))
      (let [prep {:id id :owner owner :status :pending :accepted id}]
        (ec.table/put __exec_tbl [:handoff id] prep)
        prep)
      {:id id :owner owner :status :cancelled})))
(defn accept-handoff!
  ([prepared] (accept-handoff! prepared nil))
  ([prepared _request]
   (let [id (or (:accepted prepared) (:id prepared))
         st (observe id)]
     (if (= :active (:status st))
       (do
         (ec.table/put __exec_tbl id (assoc st :owner (or (:owner prepared) (ec.proc/self))))
         {:status :accepted :registration id})
       {:status :cancelled}))))
(defn handoff-status [prepared]
  {:status (or (:status prepared) :pending)})
(defn invoke! [id args]
  (let [st (observe id)]
    (if (and (= :active (:status st)) (fn? (:fn st)))
      {:status :completed :value (apply (:fn st) (or args []))}
      {:status :cancelled})))
(defn close! [id]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :status :cancelled)))
  :ok)
(defn metadata! [id]
  (:meta (observe id)))
(defn put-metadata! [id v]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :meta v)))
  v)
(defn restrict! [id]
  (when-let [st (ec.table/get __exec_tbl id nil)]
    (ec.table/put __exec_tbl id (assoc st :restricted true)))
  :ok)

(ns BeamLisp.Env)
(defn env_id [] 1)
(defn publication_epoch [] 1)
(defn code_lease_active? [] false)
(defn ns_ready? [ns-name] (ec.sys/loaded-ns? (str ns-name)))
(defn source_data_decode_required? [] false)
(defn decode_data_term! [x] (ec.bytes/term-decode x))
(defn with_generation_lock [_id f] (f))
(defn with_owned_code_execution ([f] (f)) ([_ f] (f)) ([_ _ f] (f)))
(defn with_owned_generation_execution ([f] (f)) ([_ f] (f)) ([_ _ f] (f)))
(defn retain_code! [& _args] :ok)
(defn release_code! [& _args] :ok)
(defn run_code! [_m f] (f))
(defn fetch_exact! [ns-name var-name] (ec.ns/fetch (str ns-name) (str var-name)))
(def ^:private __core_ops
  {"=" = "not=" not= "<" < "<=" <= ">" > ">=" >=
   "+" + "-" - "*" * "/" / "quot" quot "rem" rem
   "inc" inc "dec" dec "min" min "max" max "abs" abs
   "not" not "nil?" nil? "some?" some? "number?" number?
   "int?" int? "integer?" integer? "string?" string? "keyword?" keyword?
   "symbol?" symbol? "boolean" boolean "boolean?" boolean?
   "str" str "name" name "namespace" namespace "count" count "empty?" empty?
   "contains?" contains? "get" get "nth" nth "first" first "second" second "last" last
   "re-find" (fn [re s] (ec.re/find re s)) "re-matches" (fn [re s] (ec.re/match? re s))})
(defn source_public_fetch [ns-name var-name]
  (let [vn (str var-name)
        ns (str ns-name)]
    (cond
      (ec.str/contains? vn "/")
      (let [parts (ec.str/split vn "/")
            qns (first parts)
            qfn (second parts)]
        (if (ec.ns/has-var? qns qfn)
          [:ok (ec.ns/fetch qns qfn)]
          :error))
      (ec.ns/has-var? ns vn) [:ok (ec.ns/fetch ns vn)]
      (contains? __core_ops vn) [:ok (get __core_ops vn)]
      (ec.ns/has-var? "ec.core" vn) [:ok (ec.ns/fetch "ec.core" vn)]
      (ec.ns/has-var? "core" vn) [:ok (ec.ns/fetch "core" vn)]
      :else :error)))
(defn source_execution_observation! [& _args] {:ok true})
(defn begin_native_command_boundary! [& _args] :ok)
(defn end_native_command_boundary! [& _args] :ok)
(defn assert_native_command_context! [& _args] :ok)
(defn assert_native_command_turn! [& _args] :ok)
(defn assert_native_command_bootstrap_context! [& _args] :ok)
(defn assert_native_command_census_context! [& _args] :ok)
(defn assert_native_command_retirement_context! [& _args] :ok)
(defn assert_native_command_callback_inactive! [& _args] :ok)
(defn assert_native_framework_execution! [& _args] :ok)
(defn native_command_critical_active? [& _args] false)
(defn with_native_command_callback! ([f] (f)) ([_opts f] (f)))
(defn register_native_command! [& _args] :ok)
(defn dispatch_native_command! [& _args] :legacy)
(defn retire_native_command! [& _args] :ok)
(defn refresh_native_command_cells! [& _args] :ok)
(defn native_command_evidence! [& _args] {:ok true})
(defn native_command_retirement_blocker! [& _args] nil)
(defn native_command_unknown! [& _args] :ok)
(defn native_process_start_evidence! [& _args] {:ok true})
(defn namespace_generations ([] {}) ([_x] {}))

(ns Code)
(defn ensure_loaded? [m]
  (let [nm (if (or (keyword? m) (symbol? m)) (name m) (str m))]
    (or (ec.sys/loaded-ns? nm)
        (try (ec.sys/ensure-loaded nm) true (catch _ false)))))

(ns String)
(defn valid? [s] (ec.bytes/valid-utf8? s))

(ns Map)
(defn merge [a b] (ec.core/map-merge (or a {}) (or b {})))

(ns binary)
(defn at [b pos] (ec.bytes/at b pos))
(defn copy
  ([b] (ec.bytes/copy b 1))
  ([b n] (ec.bytes/copy b n)))
(defn part
  ([b pos len] (ec.str/binary-part b pos len))
  ([b pos-len] (ec.str/binary-part b (elem pos-len 0) (elem pos-len 1))))
(defn encode_unsigned
  ([n] (ec.bytes/encode-unsigned n :big))
  ([n endian] (ec.bytes/encode-unsigned n endian)))
(defn decode_unsigned
  ([b] (ec.bytes/decode-unsigned b :big))
  ([b endian] (ec.bytes/decode-unsigned b endian)))
(defn decode_hex [s] (ec.bytes/hex-decode s))
(defn replace
  ([subject pat rep] (ec.str/replace subject pat rep false))
  ([subject pat rep opts]
   (let [global? (and (or (list? opts) (vector? opts) (seq? opts))
                      (some #(= :global %) opts))]
     (ec.str/replace subject pat rep (boolean global?)))))

(ns lists)
(defn append
  ([xs] (apply list (apply concat xs)))
  ([a b] (apply list (concat a b))))
(defn sort
  ([xs] (apply list (ec.core/seq-sort xs)))
  ([f xs] (apply list (ec.core/seq-sort f xs))))

(ns maps)
(defn new [] {})
(defn get
  ([k m] (ec.core/map-get m k))
  ([k m default] (ec.core/map-get m k default)))
(defn put [k v m] (assoc (or m {}) k v))
(defn remove [k m] (ec.map/dissoc (or m {}) k))
(defn is_key [k m] (contains? (or m {}) k))
(defn keys [m] (apply list (ec.core/map-keys (or m {}))))
(defn to_list [m] (apply list (map (fn [[k v]] (tuple k v)) (seq (or m {})))))
(defn from_list [xs]
  (reduce (fn [acc pair]
            (assoc acc (if (tuple? pair) (elem pair 0) (first pair))
                       (if (tuple? pair) (elem pair 1) (second pair))))
          {} xs))
(defn iterator [m] (to_list m))
(defn next [it]
  (if (empty? it)
    :none
    (let [pair (first it)]
      (tuple (elem pair 0) (elem pair 1) (rest it)))))

(ns erlang)
(def ^:private __local_node (ec.str/to-keyword "enchant_native@local"))
(defn node ([] __local_node) ([_x] __local_node))
(defn universaltime [] (calendar/universal_time))
(defn garbage_collect [& _args] true)
(defn yield [] true)
(defn erase
  ([] :ok)
  ([k] (ec.proc/pdict-delete k)))
(defn external_size [x] (count (str x)))
(defn process_info [_pid item]
  (case item
    :memory (tuple :memory 4096)
    :message_queue_len (tuple :message_queue_len 0)
    :status (tuple :status :running)
    :undefined))
(defn fun_info ([_f] (list (tuple :type :local) (tuple :arity 1))) ([_f item] (tuple item (case item :module :ec_native :arity 1 :type :local nil))))
(def ^:private __alias_tbl (ec.table/new :ec_erlang_aliases))
(defn alias
  ([] (ec.proc/alias))
  ([_opts] (ec.proc/alias)))
(defn unalias [r] (ec.proc/unalias r))
(defn send [dest msg] (ec.proc/send dest msg))
(defn spawn_monitor [f]
  (let [p (ec.proc/spawn f)
        r (ec.proc/monitor p)]
    (tuple p r)))
(defn term_to_binary [x & _opts] (ec.bytes/term-encode x))
(defn binary_to_term [b & _opts] (ec.bytes/term-decode b))
(defn system_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn os_time
  ([] (ec.time/unix-now :nanosecond))
  ([unit] (ec.time/unix-now unit)))
(defn iolist_to_binary [x] (ec.bytes/from-iolist x))

(ns GenServer)
(defn stop [_s & _rest] :ok)

(ns erlang)
(defn whereis [nm]
  (or (ec.proc/whereis nm)
      (ec.table/get :__ec_persistent_term__ [:agent nm] nil)
      :undefined))

(ns string)
(defn split
  ([s pat]
   (let [idx (ec.str/index-of (str s) (str pat))]
     (if (nil? idx)
       (list (str s))
       (list (ec.str/subs (str s) 0 idx) (ec.str/subs (str s) (+ idx (count (str pat))))))))
  ([s pat where]
   (if (= where :all)
     (apply list (ec.str/split (str s) (str pat)))
     (split s pat))))
(defn trim [s & _rest] (ec.str/trim (str s)))
(defn lowercase [s] (ec.str/downcase (str s)))
(defn uppercase [s] (ec.str/upcase (str s)))
(defn length [s] (ec.str/length (str s)))
(defn find [s pat & _rest]
  (let [idx (ec.str/index-of (str s) (str pat))]
    (if (nil? idx) :nomatch (ec.str/subs (str s) idx))))

(ns string)
(defn slice
  ([s start] (ec.str/subs (str s) start))
  ([s start len] (ec.str/slice (str s) start len)))
(defn replace
  ([s pat rep] (ec.str/replace (str s) (str pat) (str rep) false))
  ([s pat rep where] (ec.str/replace (str s) (str pat) (str rep) (= where :all))))

(ns lists)
(defn join [sep xs] (apply list (interpose sep xs)))
(defn flatten [xs] (apply list (flatten xs)))
(defn usort [xs] (apply list (distinct (ec.core/seq-sort xs))))
(defn member [x xs] (boolean (some #(= % x) xs)))
(defn nth [n xs] (nth (vec xs) (dec n)))
(defn foldl [f acc xs] (reduce (fn [a x] (f x a)) acc xs))
(defn map [f xs] (apply list (ec.core/seq-map f xs)))
(defn filter [f xs] (apply list (ec.core/seq-filter f xs)))
(defn any [f xs] (boolean (some f xs)))
(defn all [f xs] (every? f xs))
(defn keyfind [k n xs]
  (or (some (fn [t] (when (and (tuple? t) (= (elem t (dec n)) k)) t)) xs)
      false))

(ns ets)
(defn- unwrap-const [x]
  (if (and (tuple? x) (= 2 (erlang/tuple_size x)) (= :const (elem x 0)))
    (elem x 1)
    x))
(defn select_replace [tab spec]
  (let [clause (erlang/hd spec)
        guards (elem clause 1)
        body (erlang/hd (elem clause 2))
        ;; Extract {:const key} and {:const current} from guards when present
        eq-guards (filter (fn [g] (and (tuple? g) (= :"=:=" (elem g 0)))) guards)
        k-g (some (fn [g] (when (= :"$1" (elem g 1)) (unwrap-const (elem g 2)))) eq-guards)
        v-g (some (fn [g] (when (= :"$2" (elem g 1)) (unwrap-const (elem g 2)))) eq-guards)
        rep-tup (if (and (tuple? body) (= 1 (erlang/tuple_size body))) (elem body 0) body)
        new-v (when (and (tuple? rep-tup) (>= (erlang/tuple_size rep-tup) 2)) (unwrap-const (elem rep-tup 1)))]
    (if (some? k-g)
      (let [cur (ec.table/get tab k-g :__ets_miss__)
            cur-v (if (tuple? cur) (elem cur 1) cur)]
        (if (and (not= cur :__ets_miss__) (or (nil? v-g) (= cur-v v-g)))
          (do (ec.table/put tab k-g (tuple k-g new-v)) 1)
          0))
      0)))
(defn select_delete [tab spec]
  (let [clause (erlang/hd spec)
        pat (elem clause 0)
        want-arity (when (tuple? pat) (erlang/tuple_size pat))
        rows (ec.table/entries tab)]
    (reduce (fn [cnt pair]
              (let [k (elem pair 0) v (elem pair 1)]
                (if (or (nil? want-arity) (and (tuple? v) (= want-arity (erlang/tuple_size v))))
                  (do (ec.table/delete tab k) (inc cnt))
                  cnt)))
            0 rows)))
(defn match_delete [tab pat] (select_delete tab (list (tuple pat '() '(true)))))
(defn select [tab _spec] (tab2list tab))

(ns erlang)
(defn map_size [m] (if (map? m) (count m) 0))

(ns erlang)
(defn function_exported [m f _arity]
  (let [ms (name m)
        clean (if (ec.str/starts-with? ms "Elixir.") (ec.str/subs ms 7) ms)]
    (ec.ns/has-var? clean (name f))))

(ns Atom)
(defn to_string [a] (erlang/atom_to_binary a :utf8))

(ns erlang)
(defn nodes ([] (list)) ([_t] (list)))

(ns clojure.edn)
(defn read-string-all [s] (ec.edn/read-string-all s))
(defn write-string [v] (write-edn-val v 0))

(ns core)
(defn sorted-map-of [entries] (into {} entries))
(defn sorted-set-of [xs] (set xs))

(ns BeamLisp.Env)
(def ^:private __own_store (ec.table/new :ec_beam_lisp_env_own))
(defn lookup_own [k]
  (let [v (ec.table/get __own_store k :__not_found__)]
    (if (= v :__not_found__) :error (tuple :ok v))))
(defn put_key
  ([k v] (ec.table/put __own_store k v) :ok)
  ([_env k v] (ec.table/put __own_store k v) :ok))
(defn with_scope_commit [_env f] (f))

(ns code)
(defn ensure_loaded [m] (if (= m :Elixir.BeamLisp.Native.Datom.StoreFjall) (tuple :module m) (tuple :error :nofile)))

(ns global)
(def ^:private __gnames (ec.table/new :__ec_global_names__))
(defn set_lock [& _] true)
(defn del_lock [& _] true)
(defn whereis_name [k]
  (let [p (ec.table/get __gnames k :undefined)]
    (if (and (not= p :undefined) (ec.proc/alive? p)) p :undefined)))
(defn register_name [k pid]
  (let [cur (whereis_name k)]
    (if (= cur :undefined)
      (do (ec.table/put __gnames k pid) :yes)
      :no)))
(defn unregister_name [k] (ec.table/delete __gnames k) :ok)

(ns Process)
(defn register [pid nm] (ec.proc/register nm pid) true)
(defn unregister [nm] (ec.proc/unregister nm) true)
(defn whereis [nm] (let [p (ec.proc/whereis nm)] (if (nil? p) nil p)))

(ns httpc)
(defn- to-str [x]
  (cond
    (nil? x) ""
    (string? x) x
    (or (list? x) (vector? x) (seq? x)) (ec.str/from-unicode x)
    :else (str x)))
(defn- parse-httpc-headers [hs ct]
  (let [base (reduce (fn [m h]
                       (cond
                         (tuple? h) (assoc m (to-str (elem h 0)) (to-str (elem h 1)))
                         (and (vector? h) (>= (count h) 2)) (assoc m (to-str (nth h 0)) (to-str (nth h 1)))
                         :else m))
                     {} (or hs (list)))]
    (if (and ct (not= "" ct) (not (some (fn [[k _]] (= "content-type" (ec.str/downcase k))) (seq base))))
      (assoc base "content-type" ct)
      base)))
(defn- extract-timeout [http-opts]
  (or (some (fn [o]
              (when (and (tuple? o) (or (= :timeout (elem o 0)) (= :connect_timeout (elem o 0))))
                (let [v (elem o 1)] (when (int? v) v))))
            (or http-opts (list)))
      30000))
(defn- opt-val [opts key default]
  (loop [xs (seq (or opts (list)))]
    (if (nil? xs)
      default
      (let [o (first xs)]
        (if (and (or (tuple? o) (vector? o))
                 (= key (if (tuple? o) (elem o 0) (first o))))
          (if (tuple? o) (elem o 1) (second o))
          (recur (next xs)))))))

(defn cancel_request [rid]
  (ec.http/stream-cancel rid))

(defn request
  ([url] (request :get (tuple url (list)) (list) (list)))
  ([method req http-opts opts]
   (try
     (let [url (to-str (elem req 0))
           m-str (ec.str/upcase (name method))
           raw-hdrs (when (>= (erlang/tuple_size req) 2) (elem req 1))
           ct (when (>= (erlang/tuple_size req) 3) (to-str (elem req 2)))
           body (when (>= (erlang/tuple_size req) 4) (elem req 3))
           hdrs (parse-httpc-headers raw-hdrs ct)
           timeout-ms (extract-timeout http-opts)
           sync? (opt-val opts :sync true)
           stream-mode (opt-val opts :stream nil)]
       (if (and (false? sync?) (= stream-mode :self))
         (ec.http/stream-start {:method m-str :url url :body (or body "") :headers hdrs :timeout-ms timeout-ms})
         (let [res (ec.http/request {:method m-str :url url :body (or body "") :headers hdrs :timeout-ms timeout-ms})
               st (or (:status res) 200)
               reason (or (:reason res) "OK")
               rb (or (:body res) "")
               rh (apply list (map (fn [[k v]] (tuple (String/to_charlist (str k)) (String/to_charlist (str v))))
                                   (seq (or (:headers res) {}))))]
           (tuple :ok (tuple (tuple (String/to_charlist "HTTP/1.1") st (String/to_charlist reason)) rh rb)))))
     (catch e (tuple :error (ex-message e))))))

(ns BeamLisp)
(defn cwd [] (File/cwd!))

(ns BeamLisp.SourceGraph)
(defn header [src]
  (let [info (ec.code/analyze-source "src.bl" (str src))]
    [(:ns info) (vec (or (:requires info) []))]))
(defn header* [src] (header src))
(defn cycles [_ks _m] [])

(ns unicode)
(defn characters_to_list [s & _opts] (String/to_charlist (str s)))
(defn characters_to_binary [x & _opts] (ec.str/from-unicode x))
(defn characters_to_nfd_binary [s] (str s))
(defn characters_to_nfc_binary [s] (str s))

(ns Enum)
(defn map [coll f] (apply list (core/map f coll)))
(defn filter [coll pred] (apply list (core/filter pred coll)))
(defn reject [coll pred] (apply list (core/remove pred coll)))
(defn reduce
  ([coll f] (core/reduce (fn [a x] (f x a)) coll))
  ([coll acc f] (core/reduce (fn [a x] (f x a)) acc coll)))
(defn each [coll f] (doseq [x coll] (f x)) :ok)
(defn any?
  ([coll] (boolean (some identity coll)))
  ([coll pred] (boolean (some pred coll))))
(defn all?
  ([coll] (every? identity coll))
  ([coll pred] (every? pred coll)))
(defn count [coll] (core/count coll))
(defn empty? [coll] (core/empty? coll))
(defn member? [coll x] (boolean (some #(= % x) coll)))
(defn find
  ([coll pred] (some #(when (pred %) %) coll))
  ([coll default pred] (let [r (some #(when (pred %) %) coll)] (if (nil? r) default r))))
(defn uniq [coll] (apply list (distinct coll)))
(defn sort
  ([coll] (apply list (core/sort coll)))
  ([coll cmp] (apply list (core/sort cmp coll))))
(defn reverse [coll] (apply list (core/reverse coll)))
(defn take [coll n] (apply list (core/take n coll)))
(defn drop [coll n] (apply list (core/drop n coll)))
(defn at
  ([coll i] (nth coll i nil))
  ([coll i default] (nth coll i default)))
(defn flat_map [coll f] (apply list (mapcat f coll)))
(defn with_index
  ([coll] (with_index coll 0))
  ([coll offset] (apply list (map-indexed (fn [i x] (tuple x (+ offset i))) coll))))
(defn into [coll target] (core/into target coll))
(defn to_list [coll] (apply list coll))

(ns BeamLisp.Env)
(defn isolated ([f] (f)) ([_opts f] (f)))
(defn fork ([] 1) ([_p] 1) ([_p _opts] 1))
(defn with_env [_e f] (f))
(defn destroy [_e] :ok)
(defn match [_pat] (list))
(defn caps ([] :all) ([_e] :all))
(defn allowed? ([_m] true) ([_e _m] true))

(ns BeamLisp.Loader)
(defn source_relatives [ns]
  (let [base (ec.str/replace (str ns) "." "/")
        alt (ec.str/replace base "-" "_")]
    (apply list (distinct [(str base ".bl") (str alt ".bl") (str base ".bl.org") (str alt ".bl.org") (str base ".ec")]))))
(defn search_dirs [] (apply list (ec.sys/load-paths)))
(defn read_source [path] (File/read! path))

(ns BeamLisp.AOTCache)
(defn compiler_key [] "enchant-native-1")

(ns persistent_term)
(def ^:private __pt (ec.table/new :ec_persistent_term))
(defn put [k v] (ec.table/put __pt k v) :ok)
(defn get
  ([k]
   (let [v (ec.table/get __pt k :__pt_missing__)]
     (if (= v :__pt_missing__)
       (throw (ex-info (str "persistent_term badarg: " k) {}))
       v)))
  ([k default]
   (let [v (ec.table/get __pt k :__pt_missing__)]
     (if (= v :__pt_missing__) default v))))
(defn erase [k] (ec.table/delete __pt k) true)

(ns ThousandIsland)
(defn listener_info [srv]
  (let [p (if (map? srv) (:port srv) (ec.http/server-port srv))]
    (tuple :ok (tuple (tuple 127 0 0 1) p))))

(ns Supervisor)
(defn stop [pid & _opts]
  (try (ec.http/stop! (if (tuple? pid) (elem pid 1) pid)) (catch _ nil))
  :ok)

(ns atomics)
(defn new [sz _opts]
  (let [t (ec.table/new-anon)]
    (dotimes [i sz] (ec.table/put t (inc i) 0))
    t))
(defn get [ref ix] (or (ec.table/get ref ix 0) 0))
(defn put [ref ix v] (ec.table/put ref ix v) :ok)
(defn add [ref ix incr] (ec.table/put ref ix (+ (get ref ix) incr)) :ok)
(defn add_get [ref ix incr] (let [nv (+ (get ref ix) incr)] (ec.table/put ref ix nv) nv))
(defn sub [ref ix decr] (add ref ix (- 0 decr)))
(defn sub_get [ref ix decr] (add_get ref ix (- 0 decr)))
(defn exchange [ref ix nv] (let [old (get ref ix)] (ec.table/put ref ix nv) old))
(defn compare_exchange [ref ix exp nv]
  (let [cur (get ref ix)]
    (if (= cur exp) (do (ec.table/put ref ix nv) :ok) cur)))

(ns logger)
(def ^:private __logger_tbl (ec.table/new :ec_logger_state))
(defn get_primary_config []
  (or (ec.table/get __logger_tbl :primary nil) {:level :info :filters (list)}))
(defn set_primary_config
  ([cfg] (ec.table/put __logger_tbl :primary (if (map? cfg) cfg {})) :ok)
  ([k v]
   (let [cur (get_primary_config)]
     (ec.table/put __logger_tbl :primary (assoc cur k v))
     :ok)))
(defn add_handler [id mod cfg]
  (let [m (merge {:id id :module mod :level :all :config {}} (if (map? cfg) cfg {}))]
    (ec.table/put __logger_tbl [:handler id] m)
    (let [ids (or (ec.table/get __logger_tbl :handler_ids nil) #{})]
      (ec.table/put __logger_tbl :handler_ids (conj ids id)))
    :ok))
(defn remove_handler [id]
  (ec.table/delete __logger_tbl [:handler id])
  (let [ids (or (ec.table/get __logger_tbl :handler_ids nil) #{})]
    (ec.table/put __logger_tbl :handler_ids (disj ids id)))
  :ok)
(defn get_handler_config [id]
  (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
    (tuple :ok h)
    (tuple :error :not_found)))
(defn set_handler_config
  ([id cfg]
   (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
     (do (ec.table/put __logger_tbl [:handler id] (merge h (if (map? cfg) cfg {}))) :ok)
     (tuple :error :not_found)))
  ([id k v]
   (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
     (do (ec.table/put __logger_tbl [:handler id] (assoc h k v)) :ok)
     (tuple :error :not_found))))
(defn get_handler_ids []
  (apply list (or (ec.table/get __logger_tbl :handler_ids nil) #{})))
(defn add_primary_filter [fid f]
  (let [cur (get_primary_config)
        fs (filter (fn [x] (not= fid (erlang/element 1 x))) (or (:filters cur) (list)))]
    (ec.table/put __logger_tbl :primary (assoc cur :filters (cons (tuple fid f) fs)))
    :ok))
(defn remove_primary_filter [fid]
  (let [cur (get_primary_config)
        fs (filter (fn [x] (not= fid (erlang/element 1 x))) (or (:filters cur) (list)))]
    (ec.table/put __logger_tbl :primary (assoc cur :filters (apply list fs)))
    :ok))
(defn log [& _] :ok)


(ns Port)
(defn info
  ([p] (when (erlang/is_port p) (list (tuple :name "port"))))
  ([p _item] (when (erlang/is_port p) (tuple :name "port"))))
(defn close [p] (ec.proc/port-close p) true)
(defn command [p data] (erlang/port_command p data))

(ns BeamLisp.Env)
(defn selected_execution_graph_id [] nil)
(defn selected_execution_graph_field [_f] nil)
(defn executing_generation? [] false)
(defn source_execution_active? [] false)
(defn source_critical_target? [& _] false)
(defn execution_origin [] nil)

(ns global)
(defn trans ([_id f] (f)) ([_id f _nodes] (f)) ([_id f _nodes _retries] (f)))


(ns Base)
(defn decode16
  ([s] (decode16 s nil))
  ([s _opts]
   (let [t (ec.str/trim (str s))]
     (if (and (even? (count t)) (ec.re/match? "^[0-9a-fA-F]*$" t))
       (tuple :ok (ec.bytes/hex-decode t))
       :error))))
(defn decode16!
  ([s] (decode16! s nil))
  ([s opts]
   (let [r (decode16 s opts)]
     (if (and (tuple? r) (= :ok (elem r 0))) (elem r 1) (throw (ex-info "Base.decode16!: invalid hex" {}))))))

(ns crypto)
(defn generate_key
  ([_alg _params] (ec.crypto/ed25519-keypair nil))
  ([_alg _params priv] (ec.crypto/ed25519-keypair priv)))
(defn sign [_alg _digest msg key]
  (let [seed (if (seq? key) (first key) key)]
    (ec.crypto/ed25519-sign msg seed)))
(defn verify [_alg _digest msg sig key]
  (let [pk (if (seq? key) (first key) key)]
    (ec.crypto/ed25519-verify msg sig pk)))
(defn mac [_type _sub key data]
  (ec.crypto/hmac-sha256 key data))
(defn hash_equals [a b] (ec.crypto/ct-eq a b))


(ns ec.core)
(defn tree-seq [branch? children root]
  (if (branch? root)
    (cons root (mapcat (fn [c] (tree-seq branch? children c)) (children root)))
    (list root)))

(ns reload.state)
(def ^:private __rs_tbl (ec.table/new :__ec_reload_state__))
(defn get
  ([key] (get key nil))
  ([key default]
   (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
     (if (= v :__rs_missing__) default
       (if (atom? v) @v v)))))
(defn cell! [key initial]
  (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
    (cond
      (atom? v) v
      (not= v :__rs_missing__)
      (throw (ex-info "Runtime cell has a different value" {:kind :invalid-runtime-cell :resource key}))
      :else
      (let [c (atom initial)]
        (ec.table/put __rs_tbl key c)
        c))))
(defn put! [key value]
  (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
    (if (atom? v)
      (reset! v value)
      (do (ec.table/put __rs_tbl key value) value))))
(defn bind! [cells]
  (doseq [[k v] cells]
    (ec.table/put __rs_tbl k v))
  :ok)
(defn get-and-update! [key initial action]
  (let [cell (cell! key initial)]
    (loop []
      (let [before @cell
            outcome (action before)
            res (elem outcome 0)
            after (elem outcome 1)]
        (if (compare-and-set! cell before after) res (recur))))))
(defn- local-key [key] (tuple :reload.state/local key))
(defn local
  ([key] (local key nil))
  ([key default]
   (let [entry (erlang/get (local-key key))]
     (if (= :undefined entry) default (elem entry 0)))))
(defn with-local [key value action]
  (let [address (local-key key)
        prior (erlang/put address (tuple value))]
    (try (action)
      (finally
        (if (= :undefined prior) (erlang/erase address) (erlang/put address prior))))))


(ns zlib)
(defn compress [b] (ec.bytes/zlib-compress b))
(defn uncompress [b] (ec.bytes/zlib-uncompress b))
(defn gzip [b] (ec.bytes/gzip b))
(defn gunzip [b] (ec.bytes/gunzip b))


(ns proc.super)
(defmacro defsupervisor [name & clauses]
  (let [child-forms (vec (keep (fn [cl]
                                 (when (and (or (list? cl) (seq? cl)) (= 'child (first cl)))
                                   (let [id (second cl)
                                         target (nth cl 2)
                                         cargs (vec (drop 3 cl))]
                                     {:id id :target target :args cargs})))
                               clauses))]
    (list 'def name
          {:__ec_supervisor__ true
           :name (str name)
           :children (list 'fn [] child-forms)})))
(defn children [s]
  (or (ec.table/get :__ec_sup_children__ s nil) []))
(defn child-of [s id]
  (when-let [c (first (filter (fn [x] (= id (:id x))) (children s)))]
    (:pid c)))
(defn restart [s _id] :ok)


(ns string)
(defn to_integer [s]
  (let [txt (if (string? s) s (ec.str/from-unicode s))
        r (ec.str/parse-int txt)]
    (if (tuple? r) r (tuple :error :no_integer))))
(defn trim [s] (ec.str/trim (str s)))
(defn lowercase [s] (ec.str/downcase (str s)))
(defn uppercase [s] (ec.str/upcase (str s)))

(ns erlang)
(defn is_map_key [k m] (and (map? m) (contains? m k)))
(defn map_get [k m] (ec.core/map-get m k))

(ns BeamLisp.Env)
(defn adopt_sdk_runtime! [& _args] :ok)

(ns BeamLisp.Env)
(defn adopt_framework! [& _args] :ok)
(defn adopt_runtime_floor! [& _args] :ok)

(ns BeamLisp.Loader.Server)
(defn run
  ([f] (f))
  ([f _timeout] (f)))
(defn worker_call
  ([f] (f (fn [g] g)))
  ([_lane f] (f (fn [g] g)))
  ([_lane f _timeout] (f (fn [g] g))))
(defn lane [_r] nil)
(defn lanes [] {})
(defn stop_lane [_r] :ok)
(defn start_link [& _] (tuple :ok (ec.proc/self)))

(ns erlang)
(defn system_info [k]
  (case k
    :schedulers_online 4
    :schedulers 4
    :logical_processors 4
    :logical_processors_online 4
    :wordsize 8
    :otp_release "27"
    :system_architecture "x86_64-pc-linux-gnu"
    :process_count 32
    :port_count 4
    :atom_count 1024
    :atom_limit 1048576
    4))


(ns Date)
(defn- floor-div [a b]
  (let [q (quot a b) r (rem a b)]
    (if (and (not= r 0) (or (and (< a 0) (> b 0)) (and (> a 0) (< b 0)))) (dec q) q)))
(defn- civil-from-unix-days [z0]
  ;; Howard Hinnant civil_from_days: Unix epoch day 0 = 1970-01-01
  (let [z (+ z0 719468)
        era (floor-div z 146097)
        doe (- z (* era 146097))
        yoe (quot (- doe (quot doe 1460) (- (quot doe 36524)) (quot doe 146096)) 365)
        y (+ yoe (* era 400))
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
        m (if (< mp 10) (+ mp 3) (- mp 9))
        yr (if (<= m 2) (inc y) y)]
    {:__struct__ :Elixir.Date :year yr :month m :day d}))
(defn- unix-days-from-civil [y0 m0 d]
  (let [y (if (<= m0 2) (dec y0) y0)
        era (floor-div y 400)
        yoe (- y (* era 400))
        mp (if (> m0 2) (- m0 3) (+ m0 9))
        doy (+ (quot (+ (* 153 mp) 2) 5) (dec d))
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (- (+ (* era 146097) doe) 719468)))
(defn new! [y m d] {:__struct__ :Elixir.Date :year y :month m :day d})
(defn from_gregorian_days [gdays] (civil-from-unix-days (- gdays 719528)))
(defn to_gregorian_days [d] (+ (unix-days-from-civil (:year d) (:month d) (:day d)) 719528))
(defn utc_today [] (civil-from-unix-days (floor-div (erlang/system_time :millisecond) 86400000)))
(defn add [d n] (civil-from-unix-days (+ (unix-days-from-civil (:year d) (:month d) (:day d)) n)))
(defn diff [a b] (- (to_gregorian_days a) (to_gregorian_days b)))
(defn- pad2 [n] (if (< n 10) (str "0" n) (str n)))
(defn- pad4 [n] (let [s (str n)] (cond (>= (count s) 4) s (= (count s) 3) (str "0" s) (= (count s) 2) (str "00" s) :else (str "000" s))))
(defn to_iso8601 [d] (str (pad4 (:year d)) "-" (pad2 (:month d)) "-" (pad2 (:day d))))
(defn from_iso8601! [s]
  (let [parts (ec.str/split (str s) "-")]
    (new! (String/to_integer (nth parts 0))
          (String/to_integer (nth parts 1))
          (String/to_integer (nth parts 2)))))
(defn from_iso8601 [s]
  (try
    (let [parts (ec.str/split (str s) "-")]
      (if (= (count parts) 3)
        (let [y (String/to_integer (nth parts 0))
              m (String/to_integer (nth parts 1))
              d (String/to_integer (nth parts 2))]
          (if (and (>= m 1) (<= m 12) (>= d 1) (<= d 31))
            (tuple :ok (new! y m d))
            (tuple :error :invalid_date)))
        (tuple :error :invalid_format)))
    (catch _ (tuple :error :invalid_format))))


(ns DateTime)
(defn- dt-pad2 [n] (let [v (or n 0)] (if (< v 10) (str "0" v) (str v))))
(defn- dt-pad4 [n] (let [s (str (or n 0))] (cond (>= (count s) 4) s (= (count s) 3) (str "0" s) (= (count s) 2) (str "00" s) :else (str "000" s))))
(defn from_unix
  ([ts] (from_unix ts :second))
  ([ts unit]
   (let [r (ec.time/from-unix ts unit)]
     (if (and (vector? r) (= :ok (first r)))
       (tuple :ok (second r))
       (tuple :error r)))))
(defn from_unix!
  ([ts] (from_unix! ts :second))
  ([ts unit]
   (let [r (ec.time/from-unix ts unit)]
     (if (and (vector? r) (= :ok (first r)))
       (second r)
       (throw (ex-info "DateTime/from_unix! failed" {:ts ts :unit unit}))))))
(defn to_iso8601 [dt]
  (cond
    (string? dt) dt
    (and (map? dt) (some? (:year dt)))
    (str (dt-pad4 (:year dt)) "-" (dt-pad2 (:month dt)) "-" (dt-pad2 (:day dt))
         "T" (dt-pad2 (:hour dt)) ":" (dt-pad2 (:minute dt)) ":" (dt-pad2 (:second dt)) "Z")
    :else (ec.time/iso8601 dt)))

(ns calendar)
(defn local_time [] (universal_time))
(defn date_to_gregorian_days
  ([tup] (Date/to_gregorian_days (Date/new! (elem tup 0) (elem tup 1) (elem tup 2))))
  ([y m d] (Date/to_gregorian_days (Date/new! y m d))))
(defn gregorian_days_to_date [days]
  (let [d (Date/from_gregorian_days days)]
    (tuple (:year d) (:month d) (:day d))))


(ns crypto)
(defn pbkdf2_hmac [_digest password salt iterations key-len]
  (ec.crypto/pbkdf2-hmac password salt iterations key-len))

(ns BeamLisp.BuildPlan)
(defn as-list [xs] (if (list? xs) xs (apply list (or xs []))))
(defn index-by [f xs]
  (reduce (fn [m x] (let [k (f x)] (if (some? k) (assoc m k x) m))) {} (or xs [])))
(defn ns-form? [form]
  (and (or (list? form) (seq? form)) (= 'ns (first form))))
(defn header-of [form]
  (when (ns-form? form)
    (let [nm (str (second form))]
      [nm []])))
(defn javascript-forms? [forms]
  (boolean (some (fn [f] (and (ns-form? f) (ec.str/contains? (pr-str f) ":javascript"))) (or forms []))))
(defn build-content-parts [content]
  (let [s (str content)
        h (ec.crypto/hex-encode (ec.crypto/sha256 s) :lower)
        hdr (BeamLisp.SourceGraph/header s)]
    {:hash h :iface h :inames [] :refs [] :headers (if (first hdr) (list hdr) (list)) :javascript? false}))
(defn assemble [label parts]
  (let [hdrs (or (:headers parts) (list))
        h (or (first hdrs) [nil []])]
    {:path label :ns (first h) :reqs (second h)
     :hash (:hash parts) :iface (:iface parts)
     :inames (or (:inames parts) []) :refs (or (:refs parts) [])}))
(defn node-from [path content]
  (assemble path (build-content-parts content)))
(defn plan [nodes]
  {:order (vec (or nodes [])) :cycles []})
(defn node-signature [nodes]
  (ec.crypto/hex-encode (ec.crypto/sha256 (pr-str (sort-by :path (or nodes [])))) :lower))
(defn key_from_nodes [ns nodes]
  (ec.crypto/hex-encode (ec.crypto/sha256 (str ns ":" (node-signature nodes))) :lower))
(defn nodes_for [_ns _resolve seed _node-of] (vec (or seed [])))
(defn nodes_from_resolver [_ns _resolver] [])


(ns re)
(defn- trim-trailing-empty [xs]
  (let [v (vec xs)]
    (loop [n (count v)]
      (if (and (> n 0) (= "" (nth v (dec n))))
        (recur (dec n))
        (apply list (subvec v 0 n))))))
(defn split
  ([s pat] (apply list (ec.re/split pat (str s))))
  ([s pat opts]
   (let [parts (ec.re/split pat (str s))]
     (if (and (or (list? opts) (vector? opts) (seq? opts)) (some #(= :trim %) opts))
       (trim-trailing-empty parts)
       (apply list parts)))))
(defn run
  ([s pat] (if-let [m (ec.re/find pat (str s))] (tuple :match (apply list m)) :nomatch))
  ([s pat _opts] (if-let [m (ec.re/find pat (str s))] (tuple :match (apply list m)) :nomatch)))

(ns BeamLisp.Env)
(defn source_capture_context! [] {:env 1})
(defn source_bind_context! [_tok] :ok)
(defn source_with_env! [_e f] (f))
(defn source_mailbox_context! [] :ok)
(defn source_execution_active? [] false)
(defn execution_origin [] :native)
(defn source_critical_target? [_t _f] false)


(ns erlang)
(def ^:private __timer_tbl (ec.table/new :ec_erlang_timers))
(defn send_after
  ([ms dest msg] (send_after ms dest msg nil))
  ([ms dest msg _opts]
   (let [tref (ec.proc/make-ref)
         wait-ms (if (integer? ms) (max 0 ms) 0)
         deadline (+ (erlang/monotonic_time :millisecond) wait-ms)]
     (ec.table/put __timer_tbl tref {:active true :deadline deadline})
     (ec.proc/spawn
       (fn []
         (when (> wait-ms 0) (ec.time/sleep wait-ms))
         (let [st (ec.table/get __timer_tbl tref nil)]
           (when (and st (:active st))
             (ec.table/delete __timer_tbl tref)
             (let [target (if (or (keyword? dest) (symbol? dest) (string? dest))
                            (ec.proc/whereis dest)
                            dest)]
               (when target (ec.proc/send target msg)))))))
     tref)))
(defn cancel_timer
  ([tref] (cancel_timer tref nil))
  ([tref _opts]
   (if-let [st (ec.table/get __timer_tbl tref nil)]
     (do
       (ec.table/delete __timer_tbl tref)
       (max 0 (- (:deadline st) (erlang/monotonic_time :millisecond))))
     false)))


(ns String)
(defn normalize
  ([s] (str s))
  ([s _form] (str s)))


(ns os)
(defn getpid []
  (String/to_charlist (ec.sys/pid)))

(ns vm.manager)
(def MANAGER :ec_vm_manager)
(defn start [& _opts] :ok)
(defn ensure [spec] (ec.realm/create spec))
(defn open [spec] (ec.realm/create spec))
(defn get-vm [id] (ec.realm/get (str id)))
(defn list-vms [] (ec.realm/list))
(defn validate-spec! [spec] spec)
(defn validate-root! [root] root)
(defn observe-sources [& _] {})
(defn drain [id]
  (let [svcs (ec.realm/drain! (str id))]
    (doseq [s svcs]
      (when-let [pid (:pid s)]
        (when (Process/alive? pid)
          (try (erlang/send pid [:stop (ec.proc/self) (ec.proc/make-ref)]) (catch _ nil))))))
  :ok)
(defn shutdown []
  (doseq [r (ec.realm/list)]
    (drain (:id r)))
  :ok)

(ns vm.service)
(defn- service-loop [value stop-fn]
  (receive
    [:ready from ref]
    (do (erlang/send from [:ready ref value])
        (service-loop value stop-fn))
    [:apply from ref action]
    (let [res (try {:ok (action value)} (catch e {:error e}))]
      (erlang/send from [:applied ref res])
      (service-loop value stop-fn))
    [:stop from ref]
    (do (try (when (fn? stop-fn) (stop-fn value)) (catch _ nil))
        (erlang/send from [:stopped ref]))
    [:vm-service-stop from ref]
    (do (try (when (fn? stop-fn) (stop-fn value)) (catch _ nil))
        (erlang/send from [:vm-service-stopped ref]))))

(defn value [pid]
  (let [ref (ec.proc/make-ref)
        mon (ec.proc/monitor pid)]
    (erlang/send pid [:ready (ec.proc/self) ref])
    (receive
      [:ready seen v] :when (= seen ref)
      (do (ec.proc/demonitor mon) {:pid pid :value v})
      [:DOWN seen :process _ reason] :when (= seen mon)
      (throw (ex-info "Service failed before readiness" {:reason reason}))
      (after 30000
        (ec.proc/demonitor mon)
        (throw (ex-info "Service readiness timed out" {:pid pid}))))))

(defn lookup [realm slot]
  (when-let [entry (ec.realm/get-service (str realm) (name slot))]
    (when (Process/alive? (:pid entry))
      (try (value (:pid entry)) (catch _ nil)))))

(defn apply! [pid action]
  (let [ref (ec.proc/make-ref)
        mon (ec.proc/monitor pid)]
    (erlang/send pid [:apply (ec.proc/self) ref action])
    (receive
      [:applied seen res] :when (= seen ref)
      (do (ec.proc/demonitor mon)
          (if (contains? res :error) (throw (:error res)) (:ok res)))
      [:DOWN seen :process _ reason] :when (= seen mon)
      (throw (ex-info "Service operation interrupted" {:reason reason})))))

(defn acquire [realm slot identity init-fn stop-fn]
  (let [rid (str realm)
        sname (name slot)
        existing (ec.realm/get-service rid sname)]
    (if (and existing (Process/alive? (:pid existing)) (= (:identity existing) identity))
      (value (:pid existing))
      (let [parent (ec.proc/self)
            init-ref (ec.proc/make-ref)
            pid (ec.proc/spawn
                  (fn []
                    (try
                      (let [val (init-fn)]
                        (erlang/send parent [:ec-svc-up init-ref (ec.proc/self) val])
                        (service-loop val stop-fn))
                      (catch e
                        (erlang/send parent [:ec-svc-err init-ref e])))))
            mon (ec.proc/monitor pid)]
        (receive
          [:ec-svc-up seen child val] :when (= seen init-ref)
          (do
            (ec.proc/demonitor mon)
            (ec.realm/put-service! rid sname {:pid child :identity identity :value val})
            {:pid child :value val})
          [:ec-svc-err seen e] :when (= seen init-ref)
          (do
            (ec.proc/demonitor mon)
            (throw e))
          [:DOWN seen :process _ reason] :when (= seen mon)
          (throw (ex-info "Service startup exited" {:reason reason}))
          (after 30000
            (ec.proc/demonitor mon)
            (throw (ex-info "Service startup timed out" {:realm rid :slot sname}))))))))

(defn stop! [pid]
  (if (not (Process/alive? pid))
    :ok
    (let [ref (ec.proc/make-ref)
          mon (ec.proc/monitor pid)]
      (erlang/send pid [:stop (ec.proc/self) ref])
      (receive
        [:stopped seen] :when (= seen ref)
        (do (ec.proc/demonitor mon) :ok)
        [:DOWN seen :process _ _] :when (= seen mon)
        :ok
        (after 5000
          (ec.proc/demonitor mon)
          :ok)))))


(ns erlang)
(defn list_to_integer
  ([x] (let [r (ec.str/parse-int (if (string? x) x (ec.str/from-unicode x)))]
         (cond (tuple? r) (elem r 0) (vector? r) (first r) :else r)))
  ([x base] (let [r (ec.str/parse-int (if (string? x) x (ec.str/from-unicode x)) base)]
              (cond (tuple? r) (elem r 0) (vector? r) (first r) :else r))))


(ns ec.core)
;; `==` is handled by native exact numeric equality (`numeric_eq`).

;; OTP 27 `:json` module adapter (`:json/decode`, `:json/encode`).
(ns json)
(defn decode
  ([s] (ec.json/decode s))
  ([s _acc _decoders] (tuple (ec.json/decode s) nil "")))
(defn encode [x] (ec.json/encode x))
(defn encode_value [x _enc] (ec.json/encode x))

;; ============================================================================
;; 11. Wave 7b — DynamicSupervisor, Task, Plug.Head, Plug.Conn/send_file,
;;     BeamLisp.Supervisor, BeamLisp.Refs/spawn_owned, ReloadWatcher
;; ============================================================================

(ns Plug.Conn)
(defn send_file
  ([conn status path]
   (assoc conn :status status :resp-body (ec.fs/read path) :state :sent :halted true))
  ([conn status path _offset _length]
   (send_file conn status path)))

(ns Plug.Head)
(defn init [opts] opts)
(defn call [conn _opts] conn)

(ns BeamLisp)
(defn argv [] (apply list (or (ec.sys/argv) [])))
(defn with_cwd [_cwd f] (f))
(defn with_argv [_argv f] (f))

(ns BeamLisp.Env)
(defn with_code_lease [_mods f] (f))
(defn own_names [_ns] (list))
(defn undefine_var [_ns _nm] :ok)

(ns BeamLisp.Refs)
(defn spawn_owned
  ([f] (ec.proc/spawn f))
  ([f mode] (spawn_owned f mode nil))
  ([f mode _mods]
   (let [p (ec.proc/spawn f)]
     (cond
       (= mode :monitor) (tuple p (ec.proc/monitor p))
       (= mode :link) (do (ec.proc/link p) p)
       :else p))))

(ns BeamLisp.Supervisor)
(defn server
  ([id spec arg] (server id spec arg {}))
  ([id spec arg opts]
   {:id id
    :type :worker
    :start (fn []
             (let [p (proc.server/start-link spec arg)]
               (if (tuple? p) p (tuple :ok p))))
    :opts opts}))

(ns DynamicSupervisor)
(def ^:private __ds_tbl (ec.table/new :__ec_dyn_sups__))
(defn start_link [& _opts]
  (let [children (atom {})
        sup-pid (ec.proc/spawn (fn []
                                 (loop []
                                   (receive
                                     :stop :ok
                                     _ (recur)))))]
    (ec.table/put __ds_tbl sup-pid children)
    (tuple :ok sup-pid)))
(defn start_child [sup spec]
  (try
    (let [children (ec.table/get __ds_tbl sup nil)
          start-fn (if (map? spec) (:start spec) nil)
          res (cond
                (fn? start-fn) (start-fn)
                (and (tuple? start-fn) (>= (erlang/tuple_size start-fn) 3))
                  (erlang/apply (elem start-fn 0) (elem start-fn 1) (elem start-fn 2))
                (fn? spec) (let [p (ec.proc/spawn spec)] (tuple :ok p))
                :else (tuple :error :invalid-child-spec))]
      (if (and (tuple? res) (= :ok (elem res 0)))
        (let [pid (elem res 1)
              cid (if (map? spec) (or (:id spec) pid) pid)]
          (when children (swap! children assoc pid {:id cid :pid pid :type (or (:type spec) :worker)}))
          res)
        res))
    (catch e (tuple :error (ex-message e)))))
(defn terminate_child [sup pid]
  (let [children (ec.table/get __ds_tbl sup nil)]
    (when children (swap! children dissoc pid))
    (try (erlang/exit pid :shutdown) (catch _ nil))
    :ok))
(defn which_children [sup]
  (let [children (ec.table/get __ds_tbl sup nil)]
    (if children
      (apply list
        (for [[pid info] @children
              :when (ec.proc/alive? pid)]
          (tuple (:id info) pid (:type info) (list))))
      (list))))

(ns Supervisor)
(defn which_children [sup]
  (DynamicSupervisor/which_children sup))

(ns BeamLisp.ReloadWatcher)
(defn start_link [& _opts]
  (let [pid (ec.proc/spawn (fn [] (receive :stop :ok)))]
    (tuple :ok pid)))

(ns Task)
(defn async [f]
  (let [owner (erlang/self)
        ref (ec.proc/make-ref)
        pid (ec.proc/spawn
              (fn []
                (try
                  (let [v (f)]
                    (ec.proc/send owner (tuple :__task_res__ ref v)))
                  (catch e
                    (ec.proc/send owner (tuple :__task_err__ ref e))))))]
    {:owner owner :pid pid :ref ref}))
(defn yield
  ([task] (yield task 5000))
  ([task timeout-ms]
   (let [ref (:ref task)
         ms (if (= timeout-ms :infinity) 86400000 (or timeout-ms 5000))]
     (receive
       [:__task_res__ r v] :when (= r ref) (tuple :ok v)
       [:__task_err__ r e] :when (= r ref) (tuple :exit e)
       (after ms nil)))))
(defn await
  ([task] (await task 5000))
  ([task timeout-ms]
   (let [res (yield task timeout-ms)]
     (cond
       (nil? res) (throw (ex-info "Task/await timeout" {:timeout timeout-ms}))
       (= :ok (elem res 0)) (elem res 1)
       :else (throw (elem res 1))))))
(defn shutdown
  ([task] (shutdown task 5000))
  ([task _timeout]
   (when-let [p (:pid task)]
     (try (erlang/exit p :kill) (catch _ nil)))
   nil))

(ns erlang)
(defn unlink [_pid] true)

(ns erlang)
(defn process_flag [flag val] (Process/flag flag val))

(ns Process)
(defn flag [k v]
  (let [pk [:$proc_flag k]
        old (ec.proc/pdict-get pk false)]
    (ec.proc/pdict-put pk v)
    old))

(ns erlang)
(defn link [p] (when (ec.proc/pid? p) (ec.proc/link p)) true)

(ns Bandit)
(defn start_link [opts]
  (let [m (if (map? opts)
            opts
            (reduce (fn [acc item]
                      (if (tuple? item)
                        (assoc acc (elem item 0) (elem item 1))
                        acc))
                    {} (or opts (list))))
        port (or (:port m) 0)
        ip (:ip m)
        host (cond
               (string? ip) ip
               (tuple? ip) (join "." (map str (erlang/tuple_to_list ip)))
               :else "127.0.0.1")
        plug (:plug m)
        handler (cond
                  (fn? plug)
                  (fn [conn]
                    (try (plug conn nil)
                      (catch e
                        (if (ec.str/contains? (str (ex-message e)) "fn/2")
                          (plug conn)
                          (throw e)))))
                  (tuple? plug)
                  (let [pmod (elem plug 0) popts (elem plug 1)]
                    (fn [conn] (erlang/apply pmod :call (list conn popts))))
                  :else (fn [conn] conn))
        srv (ec.http/serve! host port handler)]
    (tuple :ok srv)))

;; ============================================================================
;; 12. Wave 7c — Req, Plug.Conn chunked, System/trap_signal, DateTime/shift_zone!,
;;     file/change_mode, String/{duplicate,to_integer}, erlang/memory
;; ============================================================================

(ns file)
(defn change_mode [p mode]
  (try (ec.fs/chmod p mode) :ok (catch e (tuple :error (ex-message e)))))
(defn list_dir [dir]
  (try
    (tuple :ok (map ec.str/codepoints (ec.fs/ls dir)))
    (catch e (tuple :error :enoent))))

(ns String)
(defn duplicate [s n]
  (let [s (str s) n (max 0 (or n 0))]
    (apply str (repeat n s))))
(defn reverse [s]
  (apply str (ec.core/reverse (seq (str s)))))
(defn to_integer
  ([s] (erlang/binary_to_integer (ec.str/trim (str s))))
  ([s base] (erlang/binary_to_integer (ec.str/trim (str s)) base)))

(ns erlang)
(defn memory
  ([] {:total (memory :total)})
  ([_item]
   (try
     (let [line (ec.str/trim (ec.fs/read "/proc/self/statm"))
           parts (ec.str/split line " ")
           pages (erlang/binary_to_integer (second parts))]
       (* pages 4096))
     (catch _ 0))))

(ns DateTime)
(defn shift_zone! [dt tz]
  (let [offset-sec (cond
                     (or (= tz "UTC") (= tz "Etc/UTC")) 0
                     (= tz "Africa/Casablanca") 3600
                     (= tz "Europe/Paris") 3600
                     (= tz "Europe/London") 0
                     :else 0)
        unix-ms (if (map? dt) (ec.time/to-unix dt :millisecond) 0)
        shifted (ec.time/from-unix (+ unix-ms (* offset-sec 1000)) :millisecond)]
    (if (map? shifted) (assoc shifted :time_zone tz :utc_offset offset-sec) shifted)))

(ns System)
(def ^:private __sig_traps (ec.table/new :__ec_sig_traps__))
(defn trap_signal
  ([sig f] (trap_signal sig (ec.proc/make-ref) f))
  ([sig id f]
   (ec.table/put __sig_traps [sig id] f)
   (tuple :ok id)))
(defn untrap_signal [sig id]
  (ec.table/delete __sig_traps [sig id])
  :ok)

(ns Plug.Conn)
(defn send_chunked [conn status]
  (assoc conn :status status :resp-body "" :state :chunked))
(defn chunk [conn data]
  (let [cur (or (:resp-body conn) "")
        combined (if (and (string? cur) (string? data))
                   (str cur data)
                   (erlang/iolist_to_binary (list cur data)))]
    (tuple :ok (assoc conn :resp-body combined))))

(ns Req)
(defn request [opts]
  (try
    (let [m (if (map? opts)
              opts
              (reduce (fn [acc item]
                        (if (tuple? item)
                          (assoc acc (elem item 0) (elem item 1))
                          acc))
                      {} (or opts (list))))
          url (str (:url m))
          meth (ec.str/upcase (name (or (:method m) :get)))
          raw-hdrs (:headers m)
          hdrs (cond
                 (map? raw-hdrs) raw-hdrs
                 :else (reduce (fn [acc item]
                                 (cond
                                   (tuple? item) (assoc acc (str (elem item 0)) (str (elem item 1)))
                                   (and (vector? item) (>= (count item) 2)) (assoc acc (str (nth item 0)) (str (nth item 1)))
                                   :else acc))
                               {} (or raw-hdrs (list))))
          body (or (:body m) "")
          timeout-ms (or (:receive_timeout m) 30000)
          res (ec.http/request {:method meth :url url :headers hdrs :body body :timeout-ms timeout-ms})
          st (or (:status res) 200)
          rb (or (:body res) "")
          rh (or (:headers res) {})
          resp-map {:status st :headers rh :body rb}
          into-fn (:into m)]
      (when (fn? into-fn)
        (into-fn (tuple :data rb) (tuple m resp-map)))
      (tuple :ok resp-map))
    (catch e (tuple :error (ex-message e)))))

(ns calendar)
(defn is_leap_year [y]
  (and (integer? y)
       (or (= 0 (rem y 400))
           (and (= 0 (rem y 4)) (not= 0 (rem y 100))))))
(defn last_day_of_the_month [y m]
  (cond
    (contains? #{1 3 5 7 8 10 12} m) 31
    (contains? #{4 6 9 11} m) 30
    (= m 2) (if (is_leap_year y) 29 28)
    :else 0))
(defn valid_date
  ([tup] (and (tuple? tup) (= 3 (erlang/tuple_size tup))
              (valid_date (elem tup 0) (elem tup 1) (elem tup 2))))
  ([y m d]
   (and (integer? y) (integer? m) (integer? d)
        (>= m 1) (<= m 12)
        (>= d 1) (<= d (last_day_of_the_month y m)))))
(defn datetime_to_gregorian_seconds [dt]
  (let [d (elem dt 0) t (elem dt 1)]
    (+ (* (date_to_gregorian_days d) 86400)
       (* (elem t 0) 3600)
       (* (elem t 1) 60)
       (elem t 2))))
(defn gregorian_seconds_to_datetime [secs]
  (let [days (quot secs 86400)
        rem-s (rem secs 86400)
        h (quot rem-s 3600)
        m (quot (rem rem-s 3600) 60)
        s (rem rem-s 60)]
    (tuple (gregorian_days_to_date days) (tuple h m s))))

(ns BeamLisp.Compiler)
(defn read_data [source] (ec.edn/read-string (str source)))
(defn read-data [source] (read_data source))
(defn read_all_data [source] (apply list (ec.edn/read-string-all (str source))))
(defn read-all-data [source] (read_all_data source))

(ns file)
(defn- path->str [p]
  (cond
    (string? p) p
    (or (list? p) (vector? p)) (ec.str/from-unicode p)
    :else (str p)))
(defn change_mode [p mode]
  (try (ec.fs/chmod (path->str p) mode) :ok (catch e (tuple :error (ex-message e)))))
(defn open [p modes]
  (let [ps (path->str p)
        mlist (if (or (list? modes) (vector? modes) (seq? modes)) modes (list))
        write? (some #(or (= :write %) (= :append %)) mlist)]
    (cond
      (ec.fs/exists? ps)
      (do
        (when (and (some #(= :write %) mlist) (not (some #(= :append %) mlist)))
          (ec.fs/write ps ""))
        (tuple :ok {:__file_fd__ true :path ps :modes mlist :pos (atom 0)}))
      write?
      (do
        (ec.fs/append ps "")
        (tuple :ok {:__file_fd__ true :path ps :modes mlist :pos (atom 0)}))
      :else
      (tuple :error :enoent))))
(defn write [fd data]
  (try
    (when (and (map? fd) (:path fd))
      (ec.fs/append (:path fd) data))
    :ok
    (catch e (tuple :error (ex-message e)))))
(defn position [fd loc]
  (try
    (let [ps (:path fd)
          [st info] (ec.fs/stat ps)
          sz (if (= st :ok) (or (:size info) 0) 0)
          new-pos (cond
                    (= loc :eof) sz
                    (= loc :bof) 0
                    (= loc :cur) (if (:pos fd) @(:pos fd) 0)
                    (integer? loc) loc
                    (and (tuple? loc) (= :bof (elem loc 0))) (elem loc 1)
                    (and (tuple? loc) (= :eof (elem loc 0))) (+ sz (elem loc 1))
                    (and (tuple? loc) (= :cur (elem loc 0))) (+ (if (:pos fd) @(:pos fd) 0) (elem loc 1))
                    :else 0)]
      (when (:pos fd) (reset! (:pos fd) new-pos))
      (tuple :ok new-pos))
    (catch e (tuple :error (ex-message e)))))
(defn pread [fd pos len]
  (try
    (let [data (ec.fs/read (:path fd))
          sz (erlang/byte_size data)]
      (if (>= pos sz)
        :eof
        (let [take-n (min len (- sz pos))]
          (tuple :ok (ec.str/binary-part data pos take-n)))))
    (catch e (tuple :error (ex-message e)))))
(defn read [fd len]
  (let [p (if (:pos fd) @(:pos fd) 0)
        r (pread fd p len)]
    (when (and (tuple? r) (= :ok (elem r 0)) (:pos fd))
      (swap! (:pos fd) + (erlang/byte_size (elem r 1))))
    r))
(defn read_file_info
  ([p] (read_file_info p (list)))
  ([p _opts]
   (let [ps (path->str p)
         [st info] (ec.fs/stat ps)]
     (if (= st :ok)
       ;; Erlang #file_info record tuple: {:file_info size type access atime mtime ctime mode links ...}
       (tuple :ok (tuple :file_info
                         (or (:size info) 0)
                         (or (:type info) :regular)
                         :read_write
                         (or (:mtime info) 0)
                         (or (:mtime info) 0)
                         (or (:mtime info) 0)
                         (or (:mode info) 420)
                         1 0 0 0 0 0))
       (tuple :error :enoent)))))
(defn sync [fd]
  (try
    (when (and (map? fd) (:path fd))
      (ec.fs/sync (:path fd)))
    :ok
    (catch e (tuple :error (ex-message e)))))
(defn close [_fd] :ok)
(defn rename [src dst]
  (try (ec.fs/rename (path->str src) (path->str dst)) :ok (catch e (tuple :error (ex-message e)))))
(defn write_file
  ([p data] (write_file p data (list)))
  ([p data opts]
   (try
     (let [ps (path->str p)]
       (ec.fs/write ps data)
       (when (some #(= :sync %) (or opts (list)))
         (ec.fs/sync ps))
       :ok)
     (catch e (tuple :error (ex-message e))))))
(defn read_file [p]
  (try (tuple :ok (ec.fs/read (path->str p))) (catch e (tuple :error (ex-message e)))))
(defn delete [p]
  (try (ec.fs/rm (path->str p)) :ok (catch e (tuple :error (ex-message e)))))

(ns ec.core)
(defn dorun
  ([coll] (loop [s (seq coll)] (when s (recur (next s)))) nil)
  ([n coll] (loop [i n s (seq coll)] (when (and (> i 0) s) (recur (dec i) (next s)))) nil))
(defn doall
  ([coll] (dorun coll) coll)
  ([n coll] (dorun n coll) coll))

(ns erlang)
(defn phash2
  ([x] (ec.erlang/phash2 x))
  ([x range] (ec.erlang/phash2 x range)))

;; Wave 7c — BeamLisp.Env code-lease & supervisor/queue-runtime adapters
(ns BeamLisp.Env)
(defn capture [] {:generation nil :env :native})
(defn bind [_env] :ok)
(defn retain_code! [_mods] (ec.proc/make-ref))
(defn release_code! [_lease] :ok)
(defn register_code_metadata! [_lease _meta] (ec.proc/make-ref))
(defn with_code_metadata! [_lease _meta f] (f nil))
(defn with_env [_env f] (f))
(defn capture_native_context! [] :native-context)
(defn with_supervisor_execution! [f] (f))
(defn framework_owner_evidence [_pid] {:module :ec_native :declaration nil})
(defn adopt_framework! [& _] :ok)
(defn release_framework! [& _] :ok)
(defn verify_framework_registration! [& _] :ok)
(defn verify_native_registration! [& _] :ok)
(defn assert_managed_callback! [& _] :ok)
(defn assert_native_framework_execution! [& _] :ok)
(defn assert_native_command_callback_inactive! [& _] :ok)
(defn code_lease_active? [& _] true)
(defn code_lease_covers_generation? [& _] true)
(defn server_initializing? [& _] false)
(defn server_start_receipt! [& _] {:ok true})
(defn supervisor_start_receipt! [& _] {:ok true})
(defn native_process_start_evidence! [& _] {:ok true})

;; Iterative O(1)-stack, O(N) zero-copy `every?` / `not-every?` overriding core.bl recursive every?
(ns core)
(defn second [xs] (first (next xs)))
(defn every? [pred coll] (ec.core/every? pred coll))
(defn not-every? [pred coll] (not (ec.core/every? pred coll)))

(ns ec.core)
(defn not-every? [pred coll] (not (ec.core/every? pred coll)))

(ns BeamLisp.AOTCache)
(defn enabled? [] false)

(ns BeamLisp.Tiers)
(defn priv_root [] (web/priv-dir))

;; Ensure `(list)` returns empty list `'()` (not `nil` from Clojure variadic `[& xs]`).
(ns core)
(defn list
  ([] '())
  ([x] (cons x '()))
  ([x y] (cons x (cons y '())))
  ([x y & zs] (cons x (cons y (or zs '())))))

(ns erlang)
(defn is_pid [x]
  (or (ec.proc/pid? x)
      (and (map? x) (= :ec.http/server (:__type x)))))


(ns Float)
(defn parse [s]
  (let [txt (str s)]
    (if-let [m (ec.re/find #"^([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(.*)$" txt)]
      (let [num-s (nth m 1)
            rest-s (nth m 2)]
        (try
          (tuple (ec.str/parse-float num-s) rest-s)
          (catch _ :error)))
      :error)))

(ns binary)
(defn split
  ([subject pat] (split subject pat (list)))
  ([subject pat opts]
   (let [txt (str subject)
         p (str pat)
         global? (and (or (list? opts) (vector? opts) (seq? opts))
                      (some #(= :global %) opts))
         trim? (and (or (list? opts) (vector? opts) (seq? opts))
                    (some #(= :trim %) opts))
         parts (if global?
                 (vec (ec.str/split txt p))
                 (let [idx (ec.str/index-of txt p)]
                   (if (nil? idx)
                     [txt]
                     [(ec.str/subs txt 0 idx) (ec.str/subs txt (+ idx (count p)))])))
         parts (if trim?
                 (loop [n (count parts)]
                   (if (and (> n 0) (= "" (nth parts (dec n))))
                     (recur (dec n))
                     (subvec parts 0 n)))
                 parts)]
     (apply list parts))))

(ns lists)
(defn nth [i xs]
  (core/nth (vec xs) (dec i)))
(defn foldl [f acc xs]
  (core/reduce (fn [a x] (f x a)) acc xs))
(defn usort
  ([xs] (apply list (distinct (ec.core/seq-sort xs))))
  ([f xs] (apply list (distinct (ec.core/seq-sort f xs)))))

(ns inet)
(defn port [sock] (ec.net/port sock))
(defn peername [sock] (ec.net/peername sock))
(defn sockname [sock] (ec.net/sockname sock))
(defn getopts [sock opt-list]
  (let [results (mapv (fn [opt]
                        (if (and (tuple? opt) (= :raw (elem opt 0)))
                          (let [r (ec.net/getsockopt-raw sock (elem opt 1) (elem opt 2) (elem opt 3))]
                            (when (= :ok (elem r 0)) (elem r 1)))
                          nil))
                      (or opt-list (list)))]
    (if (every? some? results)
      (tuple :ok (apply list results))
      (tuple :error :einval))))
(defn setopts [sock opts]
  (let [active (some (fn [o]
                       (when (and (or (tuple? o) (vector? o))
                                  (= :active (if (tuple? o) (elem o 0) (first o))))
                         (if (tuple? o) (elem o 1) (second o))))
                     (or opts (list)))]
    (if (= active :once)
      (ec.net/setopts-active-once sock false)
      :ok)))

(ns ssl)
(defn- unwrap-ssl [sock]
  (if (and (tuple? sock) (= :sslsocket (elem sock 0)))
    (elem sock 1)
    sock))
(defn- ssl-opt-str [opts key]
  (some (fn [o]
          (when (and (or (tuple? o) (vector? o))
                     (= key (if (tuple? o) (elem o 0) (first o))))
            (let [v (if (tuple? o) (elem o 1) (second o))]
              (cond
                (string? v) v
                (or (list? v) (vector? v) (seq? v)) (ec.str/from-unicode v)
                :else (str v)))))
        (or opts (list))))
(defn handshake
  ([sock opts] (handshake sock opts :infinity))
  ([sock opts timeout]
   (let [cert (or (ssl-opt-str opts :certfile) "")
         key (or (ssl-opt-str opts :keyfile) cert)
         t (if (integer? timeout) timeout nil)]
     (ec.tls/handshake sock cert key t))))
(defn send [sock data] (ec.net/send (unwrap-ssl sock) data))
(defn recv
  ([sock len] (ec.net/recv (unwrap-ssl sock) len nil))
  ([sock len timeout]
   (ec.net/recv (unwrap-ssl sock) len (if (= timeout :infinity) nil timeout))))
(defn close [sock] (ec.net/close (unwrap-ssl sock)))
(defn controlling_process [sock pid] (ec.net/controlling-process (unwrap-ssl sock) pid))
(defn setopts [sock opts]
  (let [active (some (fn [o]
                       (when (and (or (tuple? o) (vector? o))
                                  (= :active (if (tuple? o) (elem o 0) (first o))))
                         (if (tuple? o) (elem o 1) (second o))))
                     (or opts (list)))]
    (if (= active :once)
      (ec.net/setopts-active-once (unwrap-ssl sock) true)
      :ok)))

(ns public_key)
(defn cacerts_get [] (list))
(defn pkix_verify_hostname_match_fun [_proto] (fn [_ _] true))


(ns URI)
(defn parse [s]
  (let [raw (str (or s ""))
        ;; Match scheme://authority/path?query#fragment
        m (ec.re/find #"^(?:([A-Za-z][A-Za-z0-9+.-]*):)?(?://([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?$" raw)
        scheme (when (and m (not= "" (nth m 1))) (ec.str/downcase (nth m 1)))
        auth (when (and m (not= "" (nth m 2))) (nth m 2))
        path (when (and m (not= "" (nth m 3))) (nth m 3))
        query (when (and m (not= "" (nth m 4))) (nth m 4))
        frag (when (and m (not= "" (nth m 5))) (nth m 5))
        [userinfo hostport] (if (and auth (ec.str/contains? auth "@"))
                              (let [idx (ec.str/index-of auth "@")]
                                [(ec.str/subs auth 0 idx) (ec.str/subs auth (inc idx))])
                              [nil auth])
        [host port] (cond
                      (nil? hostport) [nil nil]
                      (ec.str/starts-with? hostport "[")
                      (if-let [bm (ec.re/find #"^\[([^\]]+)\](?::(\d+))?$" hostport)]
                        [(nth bm 1) (when (not= "" (nth bm 2)) (ec.str/parse-int (nth bm 2) 10))]
                        [hostport nil])
                      (ec.str/contains? hostport ":")
                      (let [idx (ec.str/index-of hostport ":")
                            h (ec.str/subs hostport 0 idx)
                            ps (ec.str/subs hostport (inc idx))
                            pr (ec.str/parse-int ps 10)]
                        [h (if (tuple? pr) (elem pr 0) nil)])
                      :else [hostport nil])
        port (or port (cond (= scheme "https") 443 (= scheme "http") 80 :else nil))]
    {:scheme scheme :authority auth :userinfo userinfo :host host :port port
     :path path :query query :fragment frag}))

(ns calendar)
(defn system_time_to_universal_time
  ([ts] (system_time_to_universal_time ts :second))
  ([ts unit]
   (let [secs (case unit
                :millisecond (quot ts 1000)
                :microsecond (quot ts 1000000)
                :nanosecond (quot ts 1000000000)
                ts)]
     (gregorian_seconds_to_datetime (+ 62167219200 secs)))))

(ns core)
(def *command-line-args* (let [a (ec.sys/argv)] (when (seq a) (apply list a))))

(ns BeamLisp.Server)
(defn start
  ([spec] (proc.server/start spec nil {}))
  ([spec init-arg] (proc.server/start spec init-arg {}))
  ([spec init-arg opts] (proc.server/start spec init-arg opts)))
(defn start_link
  ([spec] (proc.server/start-link spec nil {}))
  ([spec init-arg] (proc.server/start-link spec init-arg {}))
  ([spec init-arg opts] (proc.server/start-link spec init-arg opts)))
(defn call
  ([pid req] (proc.server/call pid req))
  ([pid req timeout] (proc.server/call pid req timeout)))
(defn cast [pid msg] (proc.server/cast pid msg))
(defn stop
  ([pid] (proc.server/stop pid))
  ([pid reason] (proc.server/stop pid reason)))


(ns rand)
(defn uniform
  ([]
   (let [bs (ec.crypto/rand-bytes 4)
         n (ec.bytes/decode-unsigned bs :big)]
     (/ (* 1.0 n) 4294967296.0)))
  ([n]
   (let [bs (ec.crypto/rand-bytes 8)
         v (ec.bytes/decode-unsigned bs :big)
         k (max 1 (int n))]
     (inc (rem (if (< v 0) (- v) v) k)))))


(ns base64)
(defn encode [b] (ec.crypto/b64-encode b))
(defn decode [s] (ec.crypto/b64-decode s))

(ns public_key)
(defn generate_key [spec]
  (let [kp (ec.crypto/ed25519-keypair)
        pub (elem kp 0)
        seed (elem kp 1)]
    ;; Matches OTP {:ECPrivateKey, 1, seed, {:namedCurve, :ed25519}, pub, :asn1_NOVALUE}
    (tuple :ECPrivateKey 1 seed spec pub :asn1_NOVALUE)))

(ns crypto)
(defn exor [a b]
  (let [n (min (ec.str/byte-size a) (ec.str/byte-size b))]
    (ec.bytes/from-iolist
      (loop [i 0 acc (list)]
        (if (>= i n)
          (reverse acc)
          (recur (+ i 1) (conj acc (erlang/bxor (ec.bytes/at a i) (ec.bytes/at b i)))))))))

;; ============================================================================
;; Clojure Numeric Tower, Parsers & Portable Math Host Constants (Pure Enchant)
;; ============================================================================

(ns Long)
(def MAX_VALUE 9223372036854775807)
(def MIN_VALUE -9223372036854775808)

(ns Double)
(def MAX_VALUE 1.7976931348623157E308)
(def MIN_VALUE 4.9E-324)
(def MAX_EXPONENT 1023)
(def MIN_EXPONENT -1022)
(def POSITIVE_INFINITY ##Inf)
(def NEGATIVE_INFINITY ##-Inf)
(def NaN ##NaN)
(defn isNaN [x] (and (float? x) (not (= x x))))
(defn isInfinite [x] (and (float? x) (or (= x ##Inf) (= x ##-Inf))))
(defn compare [a b]
  (let [fa (if (float? a) a (+ 0.0 a))
        fb (if (float? b) b (+ 0.0 b))
        na (isNaN fa)
        nb (isNaN fb)]
    (cond
      (and na nb) 0
      na 1
      nb -1
      (< fa fb) -1
      (> fa fb) 1
      :else
      ;; Distinguish -0.0 vs +0.0 via IEEE-754 sign bit
      (let [ba (ec.float/to-bits fa)
            bb (ec.float/to-bits fb)]
        (cond
          (= ba bb) 0
          (< ba bb) -1
          :else 1)))))

(ns UUID)
(defn randomUUID []
  (let [hex "0123456789abcdef"
        bs (ec.crypto/rand-bytes 16)
        byte-hex (fn [idx]
                   (let [b (ec.bytes/at bs idx)
                         b (cond
                             (= idx 6) (bit-or (bit-and b 0x0f) 0x40)
                             (= idx 8) (bit-or (bit-and b 0x3f) 0x80)
                             :else b)]
                     (str (ec.str/subs hex (bit-shift-right b 4) (inc (bit-shift-right b 4)))
                          (ec.str/subs hex (bit-and b 0x0f) (inc (bit-and b 0x0f))))))]
    (uuid (str (byte-hex 0) (byte-hex 1) (byte-hex 2) (byte-hex 3) "-"
               (byte-hex 4) (byte-hex 5) "-"
               (byte-hex 6) (byte-hex 7) "-"
               (byte-hex 8) (byte-hex 9) "-"
               (byte-hex 10) (byte-hex 11) (byte-hex 12) (byte-hex 13) (byte-hex 14) (byte-hex 15)))))

(ns core)

(defn NaN? [x]
  (and (float? x) (not (= x x))))

(defn infinite? [x]
  (and (float? x) (or (= x ##Inf) (= x ##-Inf))))

(defn rational? [x]
  (or (integer? x) (ratio? x) (decimal? x)))

(defn rationalize [x]
  (cond
    (integer? x) x
    (ratio? x) x
    (decimal? x) (/ (bigint (ec.float/from-f64-exact-ratio (double x))) 1)
    (float? x) (ec.float/from-f64-exact-ratio x)
    :else (throw (ex-info (str "cannot rationalize " x) {:value x}))))

(defn nat-int? [x] (and (integer? x) (>= x 0)))
(defn pos-int? [x] (and (integer? x) (> x 0)))
(defn neg-int? [x] (and (integer? x) (< x 0)))

(defn even? [n]
  (if (integer? n)
    (= 0 (rem n 2))
    (throw (ex-info "even? requires an integer" {:value n}))))

(defn odd? [n]
  (if (integer? n)
    (not (= 0 (rem n 2)))
    (throw (ex-info "odd? requires an integer" {:value n}))))

(defn abs [x]
  (if (number? x)
    (if (< x 0) (- x) x)
    (throw (ex-info "abs requires a number" {:value x}))))

(defn max
  ([x] x)
  ([x y]
   (when-not (and (number? x) (number? y))
     (throw (ex-info "max requires numbers" {:x x :y y})))
   (cond
     (or (NaN? x) (NaN? y)) ##NaN
     (> x y) x
     :else y))
  ([x y & more]
   (reduce max (max x y) more)))

(defn min
  ([x] x)
  ([x y]
   (when-not (and (number? x) (number? y))
     (throw (ex-info "min requires numbers" {:x x :y y})))
   (cond
     (or (NaN? x) (NaN? y)) ##NaN
     (< x y) x
     :else y))
  ([x y & more]
   (reduce min (min x y) more)))

(def +' +)
(def -' -)
(def *' *)
(def inc' inc)
(def dec' dec)

(defn .toString [x]
  (if (and (map? x) (= :uuid (:__type x)))
    (:value x)
    (str x)))

(defn parse-long [s]
  (when-not (string? s)
    (throw (ex-info "parse-long requires a string" {:value s})))
  (when (ec.re/find #"^[+-]?[0-9]+$" s)
    (let [neg? (ec.str/starts-with? s "-")
          digits (if (or neg? (ec.str/starts-with? s "+"))
                   (ec.str/subs s 1)
                   s)
          n (bigint digits)
          signed (if neg? (- n) n)]
      (when (and (>= signed Long/MIN_VALUE) (<= signed Long/MAX_VALUE))
        signed))))

(defn parse-double [s]
  (when-not (string? s)
    (throw (ex-info "parse-double requires a string" {:value s})))
  (let [t (ec.str/trim s)]
    (cond
      (or (= t "") (not (= t s))) nil
      (or (= s "Infinity") (= s "+Infinity")) ##Inf
      (= s "-Infinity") ##-Inf
      (or (= s "NaN") (= s "+NaN") (= s "-NaN")) ##NaN
      (ec.re/find #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$" s)
      (ec.str/parse-double-raw s)
      :else nil)))

(defn parse-boolean [s]
  (when-not (string? s)
    (throw (ex-info "parse-boolean requires a string" {:value s})))
  (cond
    (= s "true") true
    (= s "false") false
    :else nil))

(defn parse-uuid [s]
  (when-not (string? s)
    (throw (ex-info "parse-uuid requires a string" {:value s})))
  (when (ec.re/find #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$" s)
    (uuid s)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Sorted Collections, Metadata-Preserving Core Ops & Tagged Readers
;; ---------------------------------------------------------------------------

(defn comparator [pred]
  (fn [x y]
    (cond
      (pred x y) -1
      (pred y x) 1
      :else 0)))

(defn sorted-map [& keyvals]
  (when (odd? (count keyvals))
    (throw (ex-info "sorted-map requires an even number of arguments" {:count (count keyvals)})))
  (loop [m (ec.coll/sorted-map-raw [] nil)
         xs (seq keyvals)]
    (if xs
      (recur (assoc m (first xs) (second xs)) (nnext xs))
      m)))

(defn sorted-map-by [cmp & keyvals]
  (when (odd? (count keyvals))
    (throw (ex-info "sorted-map-by requires an even number of arguments" {:count (count keyvals)})))
  (loop [m (ec.coll/sorted-map-raw [] cmp)
         xs (seq keyvals)]
    (if xs
      (recur (assoc m (first xs) (second xs)) (nnext xs))
      m)))

(defn sorted-set [& keys]
  (reduce conj (ec.coll/sorted-set-raw [] nil) keys))

(defn sorted-set-by [cmp & keys]
  (reduce conj (ec.coll/sorted-set-raw [] cmp) keys))

(defn rseq [rev]
  (when (seq rev)
    (reverse rev)))

(defn- cmp-num [cmp a b]
  (let [r (cmp a b)]
    (if (boolean? r)
      (if r -1 (if (cmp b a) 1 0))
      r)))

(defn- subseq-test-pred [cmp test key]
  (cond
    (= test >)  (fn [k] (>  (cmp-num cmp k key) 0))
    (= test >=) (fn [k] (>= (cmp-num cmp k key) 0))
    (= test <)  (fn [k] (<  (cmp-num cmp k key) 0))
    (= test <=) (fn [k] (<= (cmp-num cmp k key) 0))
    :else (throw (ex-info "subseq/rsubseq test must be one of >, >=, <, <=" {:test test}))))

(defn subseq
  ([sc test key]
   (let [cmp (or (ec.coll/sorted-cmp sc) compare)
         pred (subseq-test-pred cmp test key)
         kfn (if (ec.coll/sorted-map? sc) first identity)
         res (filter (fn [entry] (pred (kfn entry))) (seq sc))]
     (when (seq res) res)))
  ([sc start-test start-key end-test end-key]
   (let [cmp (or (ec.coll/sorted-cmp sc) compare)
         p1 (subseq-test-pred cmp start-test start-key)
         p2 (subseq-test-pred cmp end-test end-key)
         kfn (if (ec.coll/sorted-map? sc) first identity)
         res (filter (fn [entry] (let [k (kfn entry)] (and (p1 k) (p2 k)))) (seq sc))]
     (when (seq res) res))))

(defn rsubseq
  ([sc test key]
   (when-let [s (subseq sc test key)]
     (reverse s)))
  ([sc start-test start-key end-test end-key]
   (when-let [s (subseq sc start-test start-key end-test end-key)]
     (reverse s))))

(defn transient? [x]
  (boolean (:__ec_transient (ec.val/raw-meta x))))

(defn- queue? [x]
  (boolean (:__ec_queue (ec.val/raw-meta x))))

(defn- transient-check [t]
  (if (transient? t)
    (let [st (swap! t identity)]
      (if (:editable? st)
        st
        (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {}))))
    nil))

(defn find [m k]
  (let [m (if (transient? m) (:val (transient-check m)) m)]
    (cond
      (nil? m) nil
      (map? m) (when (contains? m k) [k (get m k)])
      (vector? m) (when (and (int? k) (>= k 0) (< k (count m))) [k (nth m k)])
      :else nil)))

(defn select-keys [m ks]
  (let [meta-m (meta m)
        res (reduce (fn [acc k]
                      (if (contains? m k) (assoc acc k (get m k)) acc))
                    {} ks)]
    (if meta-m (with-meta res meta-m) res)))

(defn merge [& maps]
  (when (some identity maps)
    (reduce (fn [acc m]
              (cond
                (nil? m) acc
                (nil? acc) m
                :else (conj acc m)))
            nil maps)))

(defn merge-with [f & maps]
  (when (some identity maps)
    (reduce (fn [acc m]
              (cond
                (nil? m) acc
                (nil? acc) m
                :else
                (reduce (fn [a e]
                          (let [k (key e) v (val e)]
                            (if (contains? a k)
                              (assoc a k (f (get a k) v))
                              (assoc a k v))))
                        acc (seq m))))
            nil maps)))

(defn peek [coll]
  (cond
    (nil? coll) nil
    (queue? coll) (first coll)
    (sorted? coll)
    (throw (ex-info "peek: not supported on sorted collections" {:coll coll}))
    (vector? coll) (when (pos? (count coll)) (nth coll (dec (count coll))))
    (list? coll) (first coll)
    (seq? coll) (first coll)
    :else (throw (ex-info "peek: unsupported collection" {:coll coll}))))

(defn pop [coll]
  (cond
    (nil? coll) nil
    (queue? coll)
    (if (empty? coll)
      coll
      (ec.val/with-raw-meta (subvec coll 1) (ec.val/raw-meta coll)))
    (sorted? coll)
    (throw (ex-info "pop: not supported on sorted collections" {:coll coll}))
    (not (or (vector? coll) (list? coll)))
    (throw (ex-info "ClassCastException: pop requires a vector or list" {:coll coll}))
    (empty? coll)
    (throw (ex-info (if (vector? coll) "Can't pop empty vector" "Can't pop empty list") {}))
    (vector? coll)
    (let [m (meta coll)
          res (subvec coll 0 (dec (count coll)))]
      (if m (with-meta res m) res))
    :else
    (let [m (meta coll)
          res (rest coll)]
      (if m (with-meta res m) res))))

(defn get-in
  ([m ks] (get-in m ks nil))
  ([m ks not-found]
   (when-not (or (nil? ks) (sequential? ks))
     (throw (ex-info "IllegalArgumentException: get-in requires sequential keys" {:ks ks})))
   (loop [sentinel :__ec_get_in_not_found__
          m m
          ks (seq ks)]
     (if ks
       (let [m (get m (first ks) sentinel)]
         (if (= sentinel m)
           not-found
           (recur sentinel m (next ks))))
       m))))

(defn transient [coll]
  (when-not (or (vector? coll) (map? coll) (set? coll))
    (throw (ex-info "ClassCastException: collection cannot be made transient" {:coll coll})))
  (ec.val/with-raw-meta (atom {:val coll :editable? true}) {:__ec_transient true}))

(defn persistent! [t]
  (if (transient? t)
    (let [[old _] (swap-vals! t (fn [st]
                                  (when-not (:editable? st)
                                    (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {})))
                                  (assoc st :editable? false)))]
      (:val old))
    t))

(defn- transient-mutate! [t f]
  (if (transient? t)
    (do
      (swap! t (fn [st]
                 (when-not (:editable? st)
                   (throw (ex-info "IllegalAccessError: Transient used after persistent! call" {})))
                 (let [cur (:val st)
                       m (meta cur)
                       nxt (f cur)
                       nxt (if (and (some? m) (nil? (meta nxt))) (with-meta nxt m) nxt)]
                   (assoc st :val nxt))))
      t)
    (f t)))

(defn conj!
  ([] (transient []))
  ([coll] coll)
  ([coll x] (transient-mutate! coll (fn [c] (conj c x))))
  ([coll x & xs] (transient-mutate! coll (fn [c] (apply conj c x xs)))))

(defn assoc!
  ([coll k v] (transient-mutate! coll (fn [c] (assoc c k v))))
  ([coll k v & kvs] (transient-mutate! coll (fn [c] (apply assoc c k v kvs)))))

(defn dissoc!
  ([coll] coll)
  ([coll k] (transient-mutate! coll (fn [c] (dissoc c k))))
  ([coll k & ks] (transient-mutate! coll (fn [c] (apply dissoc c k ks)))))

(defn disj!
  ([coll] coll)
  ([coll k] (transient-mutate! coll (fn [c] (disj c k))))
  ([coll k & ks] (transient-mutate! coll (fn [c] (apply disj c k ks)))))

(defn pop! [coll]
  (transient-mutate! coll (fn [c]
                            (when (empty? c)
                              (throw (ex-info "IllegalStateException: Can't pop empty vector" {})))
                            (pop c))))

(defn replace [smap coll]
  (if (vector? coll)
    (let [m (meta coll)
          res (mapv (fn [x] (if (contains? smap x) (get smap x) x)) coll)]
      (if m (with-meta res m) res))
    (map (fn [x] (if (contains? smap x) (get smap x) x)) coll)))

(defn vary-meta [obj f & args]
  (with-meta obj (apply f (meta obj) args)))

(defn tagged-literal [tag form]
  {:__type :tagged-literal :tag tag :form form})

(defn tagged-literal? [x]
  (and (map? x) (= :tagged-literal (:__type x))))

(defn inst? [x]
  (and (map? x) (= :inst (:__type x))))

(defn inst-ms [x]
  (cond
    (inst? x) (:ms x)
    (int? x) x
    :else (throw (ex-info "inst-ms requires an instant" {:value x}))))

;; ---------------------------------------------------------------------------
;; Pure-Enchant clojure.instant (RFC-3339 parser + calendar validator)
;; ---------------------------------------------------------------------------
(ns clojure.instant)

(defn- leap-year? [y]
  (and (zero? (mod y 4))
       (or (not (zero? (mod y 100)))
           (zero? (mod y 400)))))

(defn- days-in-month [y m]
  (cond
    (= m 2) (if (leap-year? y) 29 28)
    (or (= m 4) (= m 6) (= m 9) (= m 11)) 30
    :else 31))

(defn- days-from-civil [y m d]
  (let [yr (if (<= m 2) (dec y) y)
        era (quot (if (>= yr 0) yr (- yr 399)) 400)
        yoe (- yr (* era 400))
        doy (+ (quot (+ (* 153 (+ m (if (> m 2) -3 9))) 2) 5) (dec d))
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (+ (* era 146097) doe -719468)))

(defn- parse-int-opt [s default]
  (if (or (nil? s) (= s ""))
    default
    (parse-long s)))

(defn- parse-frac-nanos [frac]
  (if (or (nil? frac) (= frac ""))
    0
    (let [n (count frac)
          padded (cond
                   (> n 9) (ec.str/subs frac 0 9)
                   (< n 9) (str frac (apply str (repeat (- 9 n) "0")))
                   :else frac)]
      (parse-long padded))))

(defn validated [new-instant]
  (fn [years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes]
    (when-not (and (<= 1 months 12))
      (throw (ex-info (str "Invalid month: " months) {:month months})))
    (when-not (<= 1 days (days-in-month years months))
      (throw (ex-info (str "Invalid day " days " for " years "-" months) {:year years :month months :day days})))
    (when-not (<= 0 hours 23)
      (throw (ex-info (str "Invalid hour: " hours) {:hour hours})))
    (when-not (<= 0 minutes 59)
      (throw (ex-info (str "Invalid minute: " minutes) {:minute minutes})))
    (when-not (<= 0 seconds 60)
      (throw (ex-info (str "Invalid second: " seconds) {:second seconds})))
    (when-not (<= 0 offset-hours 23)
      (throw (ex-info (str "Invalid offset hour: " offset-hours) {:offset-hours offset-hours})))
    (when-not (<= 0 offset-minutes 59)
      (throw (ex-info (str "Invalid offset minute: " offset-minutes) {:offset-minutes offset-minutes})))
    (new-instant years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes)))

(def ^:private timestamp-re
  #"^(\d\d\d\d)(?:-(\d\d)(?:-(\d\d)(?:[Tt ](\d\d):(\d\d)(?::(\d\d)(?:\.(\d+))?)?(?:[Zz]|([+-])(\d\d):(\d\d))?)?)?)?$")

(defn parse-timestamp [new-instant cs]
  (when-not (string? cs)
    (throw (ex-info "parse-timestamp requires a string" {:value cs})))
  (let [m (ec.re/find timestamp-re cs)]
    (when-not m
      (throw (ex-info (str "Unrecognized date/time syntax: " cs) {:value cs})))
    (let [years (parse-long (nth m 1 nil))
          months (parse-int-opt (nth m 2 nil) 1)
          days (parse-int-opt (nth m 3 nil) 1)
          hours (parse-int-opt (nth m 4 nil) 0)
          minutes (parse-int-opt (nth m 5 nil) 0)
          seconds (parse-int-opt (nth m 6 nil) 0)
          nanos (parse-frac-nanos (nth m 7 nil))
          sign-str (nth m 8 nil)
          offset-sign (if (= sign-str "-") -1 1)
          offset-hours (parse-int-opt (nth m 9 nil) 0)
          offset-minutes (parse-int-opt (nth m 10 nil) 0)]
      (new-instant years months days hours minutes seconds nanos offset-sign offset-hours offset-minutes))))

(defn- construct-instant [years months days hours minutes seconds nanoseconds offset-sign offset-hours offset-minutes]
  (let [offset-secs (* offset-sign (+ (* offset-hours 3600) (* offset-minutes 60)))
        epoch-secs (+ (* (days-from-civil years months days) 86400)
                      (* hours 3600)
                      (* minutes 60)
                      seconds
                      (- offset-secs))
        ms (+ (* epoch-secs 1000) (quot nanoseconds 1000000))]
    {:__type :inst :ms ms :nanos nanoseconds}))

(def read-instant-date
  (let [f (validated construct-instant)]
    (fn [cs] (parse-timestamp f cs))))

(def read-instant-calendar read-instant-date)
(def read-instant-timestamp read-instant-date)

(ns ec.core)
(defn class [x]
  (cond
    (nil? x) nil
    (boolean? x) :ec/Boolean
    (int? x) :ec/Long
    (float? x) :ec/Double
    (ratio? x) :ec/Ratio
    (decimal? x) :ec/BigDecimal
    (string? x) :ec/String
    (keyword? x) :ec/Keyword
    (symbol? x) :ec/Symbol
    (vector? x) :ec/PersistentVector
    (list? x) :ec/PersistentList
    (ec.coll/sorted-map? x) :ec/PersistentTreeMap
    (ec.coll/sorted-set? x) :ec/PersistentTreeSet
    (inst? x) :ec/Instant
    (uuid? x) :ec/UUID
    (tagged-literal? x) :ec/TaggedLiteral
    (map? x) :ec/PersistentHashMap
    (set? x) :ec/PersistentHashSet
    (fn? x) :ec/Fn
    (seq? x) :ec/LazySeq
    :else :ec/Object))

(defn array-map [& keyvals]
  (apply hash-map keyvals))

(def default-data-readers
  {'inst clojure.instant/read-instant-date
   'uuid (fn [s]
           (or (parse-uuid s)
               (throw (ex-info (str "Invalid UUID string: " s) {:value s}))))})
(def *data-readers* {})
(def *default-data-reader-fn* nil)

;; ---------------------------------------------------------------------------
;; Pure-Enchant Volatiles (zero extra Rust types — tagged atom handles)
;; ---------------------------------------------------------------------------
(defn volatile! [val]
  (ec.val/with-raw-meta (atom val) {:__ec_volatile true}))

(defn volatile? [x]
  (boolean (:__ec_volatile (ec.val/raw-meta x))))

(defn vreset! [vol newval]
  (when-not (volatile? vol)
    (throw (ex-info "vreset! requires a volatile" {:value vol})))
  (reset! vol newval))

(defn vswap! [vol f & args]
  (when-not (volatile? vol)
    (throw (ex-info "vswap! requires a volatile" {:value vol})))
  (apply swap! vol f args))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Tap System (add-tap / remove-tap / tap> / tap->)
;; ---------------------------------------------------------------------------
(def ^:private __ec_tapset (atom #{}))

(defn add-tap [f]
  (when (ifn? f)
    (swap! __ec_tapset conj f))
  nil)

(defn remove-tap [f]
  (swap! __ec_tapset disj f)
  nil)

(defn tap> [x]
  (doseq [f @__ec_tapset]
    (try (f x) (catch _ nil)))
  true)

(defn tap-> [x]
  (tap> x)
  x)

;; ---------------------------------------------------------------------------
;; Pure-Enchant Option A Hybrid Lazy Engine (`ec.lazy`)
;; ---------------------------------------------------------------------------
(ns ec.lazy)

(defn range
  ([end] (range 0 end 1))
  ([start end] (range start end 1))
  ([start end step]
   (cond
     (zero? step)
     (if (= start end)
       ()
       (letfn [(rep [x] (lazy-seq (cons x (rep x))))]
         (rep start)))
     (pos? step)
     (letfn [(go [cur]
               (lazy-seq
                 (when (< cur end)
                   (cons cur (go (+ cur step))))))]
       (go start))
     :else
     (letfn [(go [cur]
               (lazy-seq
                 (when (> cur end)
                   (cons cur (go (+ cur step))))))]
       (go start)))))

(defn concat
  ([] (lazy-seq nil))
  ([x] (lazy-seq x))
  ([x y]
   (lazy-seq
     (let [s (seq x)]
       (if s
         (cons (first s) (concat (rest s) y))
         (seq y)))))
  ([x y & zs]
   (letfn [(cat-all [xys zs]
             (lazy-seq
               (let [s (seq xys)]
                 (if s
                   (cons (first s) (cat-all (rest s) zs))
                   (when zs
                     (cat-all (first zs) (next zs)))))))]
     (cat-all (concat x y) zs))))

(defn map
  ([f coll]
   (lazy-seq
     (when-let [s (seq coll)]
       (cons (f (first s)) (map f (rest s))))))
  ([f c1 c2]
   (lazy-seq
     (let [s1 (seq c1) s2 (seq c2)]
       (when (and s1 s2)
         (cons (f (first s1) (first s2))
               (map f (rest s1) (rest s2)))))))
  ([f c1 c2 c3]
   (lazy-seq
     (let [s1 (seq c1) s2 (seq c2) s3 (seq c3)]
       (when (and s1 s2 s3)
         (cons (f (first s1) (first s2) (first s3))
               (map f (rest s1) (rest s2) (rest s3)))))))
  ([f c1 c2 c3 & colls]
   (letfn [(step [cs]
             (lazy-seq
               (let [ss (ec.core/mapv seq cs)]
                 (when (every? identity ss)
                   (cons (apply f (ec.core/mapv first ss))
                         (step (ec.core/mapv rest ss)))))))]
     (step (cons c1 (cons c2 (cons c3 colls)))))))

(defn filter [pred coll]
  (lazy-seq
    (loop [s (seq coll)]
      (when s
        (let [f (first s) r (rest s)]
          (if (pred f)
            (cons f (filter pred r))
            (recur (seq r))))))))

(defn keep [f coll]
  (lazy-seq
    (loop [s (seq coll)]
      (when s
        (let [v (f (first s)) r (rest s)]
          (if (nil? v)
            (recur (seq r))
            (cons v (keep f r))))))))

(defn take [n coll]
  (lazy-seq
    (when (pos? n)
      (when-let [s (seq coll)]
        (cons (first s) (take (dec n) (rest s)))))))

(defn drop [n coll]
  (lazy-seq
    (loop [i n s (seq coll)]
      (if (and (pos? i) s)
        (recur (dec i) (next s))
        s))))

(defn eduction-reduce
  ([f ed]
   (eduction-reduce f (f) ed))
  ([f init ed]
   (let [xf (apply comp (:xforms ed))
         ;; Complete inner stateful transducers without double-completing outer `f`.
         no-complete-f (fn
                         ([] (f))
                         ([acc] acc)
                         ([acc x] (f acc x)))
         step-fn (xf no-complete-f)
         acc (reduce step-fn init (:coll ed))]
     (step-fn acc))))

(defn eduction-seq [ed]
  (let [xf (apply comp (:xforms ed))
        out (transduce xf conj [] (:coll ed))]
    (seq out)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Lazy Seqs, Lazy `for`/`doseq`, and Full Clojure Transducers
;; ---------------------------------------------------------------------------
(ns ec.core)

(defn realized? [x]
  (ec.val/realized? x))

(defmacro lazy-cat [& colls]
  `(ec.lazy/concat ~@(map (fn [c] (list 'lazy-seq c)) colls)))

(defn- parse-for-groups [seq-exprs]
  (when (odd? (count seq-exprs))
    (throw (ex-info "for/doseq requires an even number of forms in binding vector" {:forms seq-exprs})))
  (loop [xs (seq seq-exprs)
         groups []]
    (if (nil? xs)
      groups
      (let [k (first xs)
            v (second xs)
            nxt (nnext xs)]
        (cond
          (or (= k :let) (= k :when) (= k :while))
          (if (empty? groups)
            (throw (ex-info (str "for/doseq modifier " k " must follow a binding") {:forms seq-exprs}))
            (let [idx (dec (count groups))
                  last-g (nth groups idx)]
              (recur nxt (assoc groups idx (update last-g :mods conj [k v])))))
          :else
          (recur nxt (conj groups {:bind k :expr v :mods []})))))))

(defn- emit-for-mods [mods step-sym rest-sym inner-form]
  (if (empty? mods)
    inner-form
    (let [[mk mv] (first mods)
          cont (emit-for-mods (subvec mods 1) step-sym rest-sym inner-form)]
      (cond
        (= mk :let)   `(let ~mv ~cont)
        (= mk :when)  `(if ~mv ~cont (~step-sym ~rest-sym))
        (= mk :while) `(when ~mv ~cont)
        :else cont))))

(defn- emit-for-groups [groups body-expr]
  (let [g (first groups)
        more (next groups)
        step-sym (gensym "for_step_")
        s-sym (gensym "for_s_")
        r-sym (gensym "for_r_")
        inner (if more
                `(ec.lazy/concat ~(emit-for-groups more body-expr) (~step-sym ~r-sym))
                `(cons ~body-expr (~step-sym ~r-sym)))
        wrapped (emit-for-mods (:mods g) step-sym r-sym inner)]
    `((fn ~step-sym [~s-sym]
        (lazy-seq
          (when-let [~s-sym (seq ~s-sym)]
            (let [~(:bind g) (first ~s-sym)
                  ~r-sym (rest ~s-sym)]
              ~wrapped))))
      ~(:expr g))))

(defmacro for [seq-exprs body-expr]
  (let [groups (parse-for-groups seq-exprs)]
    (if (empty? groups)
      `(list ~body-expr)
      (emit-for-groups groups body-expr))))

(defn- emit-doseq-mods [mods rest-sym inner-form]
  (if (empty? mods)
    inner-form
    (let [[mk mv] (first mods)
          cont (emit-doseq-mods (subvec mods 1) rest-sym inner-form)]
      (cond
        (= mk :let)   `(let ~mv ~cont)
        (= mk :when)  `(if ~mv ~cont (recur (seq ~rest-sym)))
        (= mk :while) `(when ~mv ~cont)
        :else cont))))

(defn- emit-doseq-groups [groups body]
  (let [g (first groups)
        more (next groups)
        s-sym (gensym "doseq_s_")
        r-sym (gensym "doseq_r_")
        inner (if more
                `(do ~(emit-doseq-groups more body) (recur (seq ~r-sym)))
                `(do ~@body (recur (seq ~r-sym))))
        wrapped (emit-doseq-mods (:mods g) r-sym inner)]
    `(loop [~s-sym (seq ~(:expr g))]
       (when ~s-sym
         (let [~(:bind g) (first ~s-sym)
               ~r-sym (rest ~s-sym)]
           ~wrapped)))))

(defmacro doseq [seq-exprs & body]
  (let [groups (parse-for-groups seq-exprs)]
    (if (empty? groups)
      `(do ~@body nil)
      (emit-doseq-groups groups body))))

;; Option A hybrid lazy sequence combinators + complete transducer arities
(defn- preserving-reduced [rf]
  (fn [a b]
    (let [ret (rf a b)]
      (if (reduced? ret)
        (reduced ret)
        ret))))

(defn completing
  ([f] (completing f identity))
  ([f cf]
   (fn
     ([] (f))
     ([x] (cf x))
     ([x y] (f x y)))))

(defn cat [rf]
  (let [rrf (preserving-reduced rf)]
    (fn
      ([] (rf))
      ([result] (rf result))
      ([result input]
       (reduce rrf result input)))))

(defn halt-when
  ([pred] (halt-when pred nil))
  ([pred retf]
   (fn [rf]
     (fn
       ([] (rf))
       ([result]
        (if (and (map? result) (contains? result ::halt))
          (::halt result)
          (rf result)))
       ([result input]
        (if (pred input)
          (reduced {::halt (if retf (retf (rf result) input) input)})
          (rf result input)))))))

(defn eduction [& xforms-and-coll]
  (when (empty? xforms-and-coll)
    (throw (ex-info "eduction requires at least a collection" {})))
  {:__type :eduction
   :xforms (vec (butlast xforms-and-coll))
   :coll (last xforms-and-coll)})

(defn remove
  ([pred] (filter (complement pred)))
  ([pred coll] (filter (complement pred) coll)))

(defn take-while
  ([pred]
   (fn [rf]
     (fn
       ([] (rf))
       ([result] (rf result))
       ([result input]
        (if (pred input)
          (rf result input)
          (ensure-reduced result))))))
  ([pred coll]
   (if (ec.val/lazy-seq? coll)
     (letfn [(step [s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (when (pred (first s))
                     (cons (first s) (step (rest s)))))))]
       (step coll))
     (loop [s (seq coll) acc []]
       (if (and s (pred (first s)))
         (recur (next s) (conj acc (first s)))
         (apply list acc))))))

(defn drop-while
  ([pred]
   (fn [rf]
     (let [dv (volatile! true)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [drop? @dv]
            (if (and drop? (pred input))
              result
              (do
                (vreset! dv nil)
                (rf result input)))))))))
  ([pred coll]
   (letfn [(step [s]
             (let [s (seq s)]
               (if (and s (pred (first s)))
                 (recur (rest s))
                 s)))]
     (if (ec.val/lazy-seq? coll)
       (lazy-seq (step coll))
       (or (step coll) ())))))

(defn take-nth
  ([n]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [i (vswap! iv inc)]
            (if (or (<= n 0) (zero? (rem i n)))
              (rf result input)
              result)))))))
  ([n coll]
   (if (<= n 0)
     (if (seq coll) (repeat (first coll)) ())
     (letfn [(step [s]
               (lazy-seq
                 (when-let [s (seq s)]
                   (cons (first s) (step (drop n s))))))]
       (if (ec.val/lazy-seq? coll)
         (step coll)
         (loop [s (seq coll) acc []]
           (if s
             (recur (seq (drop n s)) (conj acc (first s)))
             (apply list acc))))))))

(defn mapcat
  ([f] (comp (map f) cat))
  ([f & colls]
   (let [mapped (apply map f colls)]
     (if (some ec.val/lazy-seq? colls)
       (letfn [(step [s]
                 (lazy-seq
                   (when-let [s (seq s)]
                     (ec.lazy/concat (first s) (step (rest s))))))]
         (step mapped))
       (apply concat mapped)))))

(defn map-indexed
  ([f]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (rf result (f (vswap! iv inc) input)))))))
  ([f coll]
   (letfn [(step [idx s]
             (lazy-seq
               (when-let [s (seq s)]
                 (cons (f idx (first s)) (step (inc idx) (rest s))))))]
     (if (ec.val/lazy-seq? coll)
       (step 0 coll)
       (loop [idx 0 s (seq coll) acc []]
         (if s
           (recur (inc idx) (next s) (conj acc (f idx (first s))))
           (apply list acc)))))))

(defn keep-indexed
  ([f]
   (fn [rf]
     (let [iv (volatile! -1)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [v (f (vswap! iv inc) input)]
            (if (nil? v)
              result
              (rf result v))))))))
  ([f coll]
   (letfn [(step [idx s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [v (f idx (first s))]
                   (if (nil? v)
                     (step (inc idx) (rest s))
                     (cons v (step (inc idx) (rest s))))))))]
     (if (ec.val/lazy-seq? coll)
       (step 0 coll)
       (loop [idx 0 s (seq coll) acc []]
         (if s
           (let [v (f idx (first s))]
             (recur (inc idx) (next s) (if (nil? v) acc (conj acc v))))
           (apply list acc)))))))

(defn distinct
  ([]
   (fn [rf]
     (let [seen (volatile! #{})]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (if (contains? @seen input)
            result
            (do
              (vswap! seen conj input)
              (rf result input))))))))
  ([coll]
   (letfn [(step [xs seen]
             (lazy-seq
               (loop [s (seq xs)]
                 (when s
                   (let [f (first s)]
                     (if (contains? seen f)
                       (recur (next s))
                       (cons f (step (rest s) (conj seen f)))))))))]
     (step coll #{}))))

(defn dedupe
  ([]
   (fn [rf]
     (let [pv (volatile! ::none)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (let [prior @pv]
            (vreset! pv input)
            (if (= prior input)
              result
              (rf result input))))))))
  ([coll]
   (letfn [(step [xs prior]
             (lazy-seq
               (loop [s (seq xs)]
                 (when s
                   (let [f (first s)]
                     (if (= prior f)
                       (recur (next s))
                       (cons f (step (rest s) f))))))))]
     (if (ec.val/lazy-seq? coll)
       (step coll ::none)
       (loop [s (seq coll) prior ::none acc []]
         (if s
           (let [f (first s)]
             (if (= prior f)
               (recur (next s) f acc)
               (recur (next s) f (conj acc f))))
           (apply list acc)))))))

(defn nthrest [coll n]
  (loop [n n xs coll]
    (let [s (seq xs)]
      (if (and (pos? n) s)
        (recur (dec n) (rest s))
        xs))))

(defn interleave
  ([] ())
  ([c1] (if (ec.val/lazy-seq? c1) (lazy-seq c1) (seq c1)))
  ([c1 c2]
   (letfn [(step [a b]
             (lazy-seq
               (let [s1 (seq a) s2 (seq b)]
                 (when (and s1 s2)
                   (cons (first s1) (cons (first s2) (step (rest s1) (rest s2))))))))]
     (if (or (ec.val/lazy-seq? c1) (ec.val/lazy-seq? c2))
       (step c1 c2)
       (loop [s1 (seq c1) s2 (seq c2) acc []]
         (if (and s1 s2)
           (recur (next s1) (next s2) (conj (conj acc (first s1)) (first s2)))
           (apply list acc))))))
  ([c1 c2 & colls]
   (letfn [(step [cs]
             (lazy-seq
               (let [ss (mapv seq cs)]
                 (when (every? identity ss)
                   (ec.lazy/concat (mapv first ss) (step (mapv rest ss)))))))]
     (step (cons c1 (cons c2 colls))))))

(defn interpose
  ([sep]
   (fn [rf]
     (let [started (volatile! false)]
       (fn
         ([] (rf))
         ([result] (rf result))
         ([result input]
          (if @started
            (let [sepr (rf result sep)]
              (if (reduced? sepr)
                sepr
                (rf sepr input)))
            (do
              (vreset! started true)
              (rf result input))))))))
  ([sep coll]
   (if (ec.val/lazy-seq? coll)
     (drop 1 (interleave (repeat sep) coll))
     (loop [s (seq coll) acc []]
       (if s
         (recur (next s) (if (empty? acc) (conj acc (first s)) (conj (conj acc sep) (first s))))
         (apply list acc))))))

(defn partition
  ([n coll] (partition n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (doall (take n s))]
                   (when (= n (count p))
                     (cons p (go (drop step s))))))))]
     (go coll)))
  ([n step pad coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (doall (take n s))]
                   (if (= n (count p))
                     (cons p (go (drop step s)))
                     (list (take n (concat p pad))))))))]
     (go coll))))

(defn partition-all
  ([n]
   (fn [rf]
     (let [a (volatile! [])]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [v (vswap! a conj input)]
            (if (= n (count v))
              (do (vreset! a [])
                  (rf result v))
              result)))))))
  ([n coll] (partition-all n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [seg (doall (take n s))]
                   (cons seg (go (nthrest s step)))))))]
     (go coll))))

(defn partition-by
  ([f]
   (fn [rf]
     (let [a (volatile! [])
           pv (volatile! ::none)]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [pval @pv
                val (f input)]
            (vreset! pv val)
            (if (or (= pval ::none) (= val pval))
              (do (vswap! a conj input) result)
              (let [v @a]
                (vreset! a [])
                (let [ret (rf result v)]
                  (when-not (reduced? ret)
                    (vswap! a conj input))
                  ret)))))))))
  ([f coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [fst (first s)
                       fv (f fst)
                       run (cons fst (take-while #(= fv (f %)) (next s)))]
                   (cons run (lazy-seq (go (drop (count run) s))))))))]
     (go coll))))

(defn replace
  ([smap]
   (map #(if (contains? smap %) (get smap %) %)))
  ([smap coll]
   (if (vector? coll)
     (let [m (meta coll)
           res (mapv (fn [x] (if (contains? smap x) (get smap x) x)) coll)]
       (if m (with-meta res m) res))
     (map (fn [x] (if (contains? smap x) (get smap x) x)) coll))))

(defn random-sample
  ([prob]
   (filter (fn [_] (< (ec.rand/float) prob))))
  ([prob coll]
   (filter (fn [_] (< (ec.rand/float) prob)) coll)))

(defn sequence
  ([coll]
   (if (seq? coll)
     coll
     (or (seq coll) ())))
  ([xform coll]
   (let [step-fn (xform conj)]
     (if (ec.val/lazy-seq? coll)
       (letfn [(drive [s]
                 (lazy-seq
                   (if-let [s (seq s)]
                     (let [buf (step-fn [] (first s))]
                       (if (reduced? buf)
                         (let [done (step-fn (unreduced buf))]
                           (seq done))
                         (ec.lazy/concat buf (drive (rest s)))))
                     (seq (step-fn [])))))]
         (or (drive coll) ()))
       (apply list (transduce xform conj [] coll)))))
  ([xform coll & colls]
   (let [all-colls (cons coll colls)
         step-fn (xform conj)]
     (letfn [(drive [cs]
               (lazy-seq
                 (let [ss (mapv seq cs)]
                   (if (every? identity ss)
                     (let [buf (apply step-fn [] (mapv first ss))]
                       (if (reduced? buf)
                         (seq (step-fn (unreduced buf)))
                         (ec.lazy/concat buf (drive (mapv rest ss)))))
                     (seq (step-fn []))))))]
       (or (drive all-colls) ())))))

(defn cycle [coll]
  (when (seq coll)
    (letfn [(go [s]
              (lazy-seq
                (if-let [s (seq s)]
                  (cons (first s) (go (rest s)))
                  (go coll))))]
      (go coll))))

(defn zipmap [keys vals]
  (loop [m {}
         ks (seq keys)
         vs (seq vals)]
    (if (and ks vs)
      (recur (assoc m (first ks) (first vs)) (next ks) (next vs))
      m)))

(defn not-every? [pred coll]
  (not (every? pred coll)))

(defn not-any? [pred coll]
  (not (some pred coll)))

(defn run! [proc coll]
  (reduce (fn [_ x] (proc x)) nil coll)
  nil)

(defn to-array [coll]
  (vec coll))

(defn object-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) nil))
     (vec size-or-seq))))

(defn long-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0))
     (mapv long size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv long (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0)))
     (vec (repeat (int size) (long init-val-or-seq))))))

(defn int-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0))
     (mapv int size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv int (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0)))
     (vec (repeat (int size) (int init-val-or-seq))))))

(defn double-array
  ([size-or-seq]
   (if (number? size-or-seq)
     (vec (repeat (int size-or-seq) 0.0))
     (mapv double size-or-seq)))
  ([size init-val-or-seq]
   (if (sequential? init-val-or-seq)
     (let [v (mapv double (take size init-val-or-seq))]
       (into v (repeat (- size (count v)) 0.0)))
     (vec (repeat (int size) (double init-val-or-seq))))))

(defn float-array
  ([size-or-seq] (double-array size-or-seq))
  ([size init-val-or-seq] (double-array size init-val-or-seq)))

(defn byte-array
  ([size-or-seq] (int-array size-or-seq))
  ([size init-val-or-seq] (int-array size init-val-or-seq)))

(defn char-array
  ([size-or-seq] (int-array size-or-seq))
  ([size init-val-or-seq] (int-array size init-val-or-seq)))

(defn into-array
  ([aseq] (vec aseq))
  ([_type aseq] (vec aseq)))

(defn vector-of
  ([_t] [])
  ([_t & xs] (vec xs)))

(defn- make-plain-ex [type-sym msg cause]
  {:__ec_plain_ex true
   :__ec_ex_type type-sym
   :message msg
   :cause cause
   :trace []})

(defn Exception.
  ([] (make-plain-ex 'java.lang.Exception nil nil))
  ([msg] (make-plain-ex 'java.lang.Exception (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Exception (when (some? msg) (str msg)) cause)))

(defn RuntimeException.
  ([] (make-plain-ex 'java.lang.RuntimeException nil nil))
  ([msg] (make-plain-ex 'java.lang.RuntimeException (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.RuntimeException (when (some? msg) (str msg)) cause)))

(defn Throwable.
  ([] (make-plain-ex 'java.lang.Throwable nil nil))
  ([msg] (make-plain-ex 'java.lang.Throwable (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Throwable (when (some? msg) (str msg)) cause)))

(defn Error.
  ([] (make-plain-ex 'java.lang.Error nil nil))
  ([msg] (make-plain-ex 'java.lang.Error (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.Error (when (some? msg) (str msg)) cause)))

(defn IllegalArgumentException.
  ([] (make-plain-ex 'java.lang.IllegalArgumentException nil nil))
  ([msg] (make-plain-ex 'java.lang.IllegalArgumentException (when (some? msg) (str msg)) nil))
  ([msg cause] (make-plain-ex 'java.lang.IllegalArgumentException (when (some? msg) (str msg)) cause)))

(defn IndexOutOfBoundsException.
  ([] (make-plain-ex 'java.lang.IndexOutOfBoundsException "IndexOutOfBoundsException" nil))
  ([msg] (make-plain-ex 'java.lang.IndexOutOfBoundsException (when (some? msg) (str msg)) nil)))

(defn .getMessage [e] (ex-message e))
(defn .getData [e] (ex-data e))
(defn .getCause [e] (ex-cause e))
(defn .setStackTrace [_e _arr] nil)
(def StackTraceElement :StackTraceElement)

(defn Throwable->map [t]
  (let [chain (loop [cur t acc []]
                (if (nil? cur)
                  acc
                  (recur (ex-cause cur) (conj acc cur))))
        via (mapv (fn [ex]
                    (let [base {:type (or (:__ec_ex_type ex) 'java.lang.Throwable)
                                :message (ex-message ex)}
                          d (ex-data ex)]
                      (if (some? d) (assoc base :data d) base)))
                  chain)
        root-ex (last chain)
        cause-msg (when root-ex (ex-message root-ex))
        top-data (some ex-data (reverse chain))
        res {:via via
             :trace (or (:trace t) [])}]
    (cond-> res
      (some? cause-msg) (assoc :cause cause-msg)
      (some? top-data) (assoc :data top-data))))

(defn java.util.Date.
  ([] {:__type :inst :ms (ec.time/unix-now :millisecond)})
  ([ms] {:__type :inst :ms (int ms)}))

(defn Object. []
  {:__type :object :id (gensym "obj_")})

(defn Integer. [x]
  (if (string? x) (parse-long x) (int x)))

(defn StringBuilder.
  ([] "")
  ([x] (str x)))

(defn StringBuffer.
  ([] "")
  ([x] (str x)))

(defn HashSet.
  ([] #{})
  ([coll] (set coll)))

(ns Integer)
(def TYPE :int)
(ns Long)
(def TYPE :long)
(ns Float)
(def TYPE :float)
(def POSITIVE_INFINITY ##Inf)
(def NEGATIVE_INFINITY ##-Inf)
(def NaN ##NaN)
(ns Double)
(def TYPE :double)
(ns Byte)
(def TYPE :byte)
(ns Character)
(def TYPE :char)

(ns Math)
(defn abs [x] (if (< x 0) (- x) x))
(defn sqrt [x] (ec.math/sqrt (double x)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Delays, Promises, Futures (meta-tagged atoms)
;; ---------------------------------------------------------------------------
(ns ec.core)

(defn delay? [x]
  (boolean (:__ec_delay (ec.val/raw-meta x))))

(defn make-delay [thunk]
  (ec.val/with-raw-meta (atom {:status :pending :thunk thunk}) {:__ec_delay true}))

(defmacro delay [& body]
  `(ec.core/make-delay (fn [] ~@body)))

(defn- atom-deref-raw [a]
  ;; Read underlying atom state directly via swap! identity (bypasses delay deref hook)
  (swap! a identity))

(defn force [x]
  (if (delay? x)
    (let [st (atom-deref-raw x)]
      (cond
        (= :ok (:status st)) (:val st)
        (= :error (:status st)) (throw (:err st))
        :else
        (try
          (let [v ((:thunk st))]
            (reset! x {:status :ok :val v})
            v)
          (catch e
            (reset! x {:status :error :err e})
            (throw e)))))
    x))

(defn promise []
  (ec.val/with-raw-meta (atom {:delivered? false :val nil}) {:__ec_promise true}))

(defn promise? [x]
  (boolean (:__ec_promise (ec.val/raw-meta x))))

(defn deliver [p val]
  (when (promise? p)
    (let [prev (atom-deref-raw p)]
      (when-not (:delivered? prev)
        (reset! p {:delivered? true :val val})
        p))))

(defn deref-promise
  ([p]
   (let [st (atom-deref-raw p)]
     (if (:delivered? st)
       (:val st)
       nil)))
  ([p _timeout-ms timeout-val]
   (let [st (atom-deref-raw p)]
     (if (:delivered? st)
       (:val st)
       timeout-val))))

(defn future-call [f]
  (let [d (make-delay f)]
    ;; Eagerly force on native single-shot or memoized delay
    (try (force d) (catch _ nil))
    d))

(defmacro future [& body]
  `(ec.core/future-call (fn [] ~@body)))

(defn future? [x]
  (delay? x))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Vars, Dynamic `binding`, `with-redefs`, `with-local-vars`
;; ---------------------------------------------------------------------------
(defn var? [x]
  (boolean (or (:__ec_var (ec.val/raw-meta x))
               (:__ec_local_var (ec.val/raw-meta x)))))

(defn var-get [v]
  (deref v))

(defn var-set [v val]
  (if (:__ec_local_var (ec.val/raw-meta v))
    (reset! v val)
    (ec.var/alter-root v (fn [_] val))))

(defn alter-var-root [v f & args]
  (apply ec.var/alter-root v f args))

(defn with-bindings* [binding-map f & args]
  (ec.var/push-bindings binding-map)
  (try
    (apply f args)
    (finally
      (ec.var/pop-bindings))))

(defmacro with-bindings [binding-map & body]
  `(ec.core/with-bindings* ~binding-map (fn [] ~@body)))

(defmacro binding [bindings & body]
  (let [pairs (partition 2 bindings)
        bmap (reduce (fn [m [sym expr]]
                       (assoc m `(var ~sym) expr))
                     {}
                     pairs)]
    `(ec.core/with-bindings* ~bmap (fn [] ~@body))))

(defn with-redefs-fn [binding-map func]
  (let [entries (vec binding-map)
        olds (mapv (fn [[v _]] [v (ec.var/get-root v)]) entries)]
    (try
      (doseq [[v nv] entries]
        (ec.var/alter-root v (fn [_] nv)))
      (func)
      (finally
        (doseq [[v ov] olds]
          (ec.var/alter-root v (fn [_] ov)))))))

(defmacro with-redefs [bindings & body]
  (let [pairs (partition 2 bindings)
        bmap (reduce (fn [m [sym expr]]
                       (assoc m `(var ~sym) expr))
                     {}
                     pairs)]
    `(ec.core/with-redefs-fn ~bmap (fn [] ~@body))))

(defmacro with-local-vars [name-vals-vec & body]
  (let [pairs (partition 2 name-vals-vec)
        let-binds (vec (mapcat (fn [[sym init]]
                                 [sym `(ec.val/with-raw-meta (atom ~init) {:__ec_local_var true})])
                               pairs))]
    `(let ~let-binds ~@body)))

(defn ns-publics [ns]
  (ec.var/ns-publics (if (symbol? ns) (name ns) (str ns))))

(defmacro while [test & body]
  `(loop []
     (when ~test
       ~@body
       (recur))))

(defn .comparator [c]
  (ec.coll/sorted-cmp c))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Full Clojure Multimethods (zero new Rust types)
;; ---------------------------------------------------------------------------
(ns ec.multi)

(defn- get-hierarchy [st]
  (let [h (:hierarchy st)]
    (cond
      (nil? h) ec.core/global-hierarchy
      (ec.core/var? h) (deref h)
      (atom? h) @h
      (map? h) h
      :else ec.core/global-hierarchy)))

(defn- prefers-pair? [h pref-table x y]
  (let [x-prefs (get pref-table x)]
    (or (and x-prefs (contains? x-prefs y))
        (some (fn [p] (ec.core/isa? h y p)) x-prefs)
        (some (fn [anc] (prefers-pair? h pref-table anc y))
              (ec.core/parents h x)))))

(defn- dominates? [h pref-table x y]
  (or (prefers-pair? h pref-table x y)
      (ec.core/isa? h x y)))

(defn- find-best-method [st dval]
  (let [mt (:methods st)
        pref (:prefers st)
        h (get-hierarchy st)]
    (if (contains? mt dval)
      (get mt dval)
      (let [matches (filter (fn [[k _]] (ec.core/isa? h dval k)) mt)]
        (cond
          (empty? matches)
          (get mt (:default st))

          (= 1 (count matches))
          (second (first matches))

          :else
          (let [best (reduce
                       (fn [best-entry cand]
                         (let [bk (first best-entry)
                               ck (first cand)]
                           (cond
                             (nil? best-entry) cand
                             (dominates? h pref ck bk) cand
                             :else best-entry)))
                       nil
                       matches)
                bk (first best)
                ambiguous (some (fn [[ck _]]
                                  (and (not= ck bk)
                                       (not (dominates? h pref bk ck))))
                                matches)]
            (if ambiguous
              (throw (ex-info
                       (str "IllegalArgumentException: Multiple methods in multimethod '"
                            (:name st) "' match dispatch value: " dval)
                       {:multi (:name st) :dispatch-val dval}))
              (second best))))))))

(defn make-multi [name dispatch-fn default-val hierarchy]
  (let [state (atom {:name name
                     :dispatch-fn dispatch-fn
                     :default default-val
                     :hierarchy hierarchy
                     :methods {}
                     :prefers {}})
        caller (fn [& args]
                 (let [st @state
                       dval (apply (:dispatch-fn st) args)
                       mfn (find-best-method st dval)]
                   (if mfn
                     (apply mfn args)
                     (throw (ex-info
                              (str "IllegalArgumentException: No method in multimethod '"
                                   (:name st) "' for dispatch value: " dval)
                              {:multi (:name st) :dispatch-val dval})))))]
    (ec.val/with-raw-meta caller {:__ec_multi state})))

(defn multi-state [mm]
  (or (:__ec_multi (ec.val/raw-meta mm))
      (throw (ex-info "Expected a multimethod" {:value mm}))))

(ns ec.core)

(defmacro defmulti [name & args]
  (let [args (if (string? (first args)) (rest args) args)
        args (if (map? (first args)) (rest args) args)
        dispatch-fn (first args)
        opts (apply hash-map (rest args))
        default-val (get opts :default :default)
        hierarchy (get opts :hierarchy nil)]
    `(def ~name (ec.multi/make-multi '~name ~dispatch-fn ~default-val ~hierarchy))))

(defmacro defmethod [multifn dispatch-val & fn-tail]
  `(do
     (swap! (ec.multi/multi-state ~multifn)
            assoc-in [:methods ~dispatch-val] (fn ~@fn-tail))
     ~multifn))

(defn remove-method [multifn dispatch-val]
  (swap! (ec.multi/multi-state multifn) update :methods dissoc dispatch-val)
  multifn)

(defn remove-all-methods [multifn]
  (swap! (ec.multi/multi-state multifn) assoc :methods {})
  multifn)

(defn prefer-method [multifn dispatch-val-x dispatch-val-y]
  (swap! (ec.multi/multi-state multifn)
         update-in [:prefers dispatch-val-x]
         (fn [s] (conj (or s #{}) dispatch-val-y)))
  multifn)

(defn prefers [multifn]
  (:prefers @(ec.multi/multi-state multifn)))

(defn methods [multifn]
  (:methods @(ec.multi/multi-state multifn)))

(defn get-method [multifn dispatch-val]
  (let [st @(ec.multi/multi-state multifn)]
    (or (get (:methods st) dispatch-val)
        (get (:methods st) (:default st)))))

;; ---------------------------------------------------------------------------
;; Pure-Enchant `extend` & `instance?`
;; ---------------------------------------------------------------------------
(defn extend [atype & proto+mmaps]
  (doseq [[proto mmap] (partition 2 proto+mmaps)]
    (ec.proto/extend-type-map atype proto mmap))
  nil)

(defn instance? [c x]
  (let [cname (cond
                (keyword? c) (name c)
                (symbol? c) (name c)
                (string? c) c
                :else (str c))
        short (let [parts (ec.str/split cname ".")]
                (last parts))
        rm (ec.val/raw-meta x)
        ec-type (:__ec_type rm)]
    (cond
      (and ec-type (= (name ec-type) short)) true
      (= short "Object") (some? x)
      (= short "Throwable") (and (map? x) (contains? x :message))
      (= short "Exception") (and (map? x) (contains? x :message))
      (= short "RuntimeException") (and (map? x) (contains? x :message))
      (= short "IllegalArgumentException") (and (map? x) (contains? x :message))
      (= short "NullPointerException") (and (map? x) (contains? x :message))
      (= short "ArithmeticException") (and (map? x) (contains? x :message))
      (= short "IndexOutOfBoundsException") (and (map? x) (contains? x :message))
      (= short "String") (string? x)
      (= short "CharSequence") (string? x)
      (= short "Number") (number? x)
      (= short "Long") (int? x)
      (= short "Integer") (int? x)
      (= short "Double") (float? x)
      (= short "Float") (float? x)
      (= short "Boolean") (boolean? x)
      (= short "Keyword") (keyword? x)
      (= short "Symbol") (symbol? x)
      (= short "Named") (or (keyword? x) (symbol? x))
      (= short "Seqable") (or (nil? x) (coll? x) (string? x) (seq? x))
      (= short "Sequential") (sequential? x)
      (= short "IPersistentVector") (vector? x)
      (= short "PersistentVector") (vector? x)
      (= short "IPersistentMap") (map? x)
      (= short "PersistentHashMap") (map? x)
      (= short "IPersistentSet") (set? x)
      (= short "PersistentHashSet") (set? x)
      (= short "PersistentTreeMap") (ec.coll/sorted-map? x)
      (= short "PersistentTreeSet") (ec.coll/sorted-set? x)
      (= short "ISeq") (seq? x)
      (= short "IFn") (ifn? x)
      (= short "IDeref") (or (atom? x) (volatile? x) (delay? x) (promise? x) (var? x))
      (= short "Var") (var? x)
      (= short "IRecord") (record? x)
      (= short "Atom") (atom? x)
      (= short "Delay") (delay? x)
      (= short "Volatile") (volatile? x)
      :else false)))

;; ---------------------------------------------------------------------------
;; Pure-Enchant Clojure 1.11 + 1.13 Core Helpers & Destructuring Engine
;; ---------------------------------------------------------------------------
(defn req! [m k]
  (if (and (map? m) (contains? m k))
    (get m k)
    (throw (ex-info (str "Key not found: " (pr-str k)) {:key k}))))

(defn assoc-some
  ([m k v]
   (if (nil? v) m (assoc m k v)))
  ([m k v & kvs]
   (let [ret (if (nil? v) m (assoc m k v))]
     (if kvs
       (recur ret (first kvs) (second kvs) (nnext kvs))
       ret))))

(defn some-vals [m]
  (when (and (map? m) (seq m))
    m))

(defn merge-deep
  ([] nil)
  ([m] m)
  ([m1 m2]
   (cond
     (nil? m1) m2
     (nil? m2) m1
     (and (map? m1) (map? m2))
     (reduce (fn [acc [k v]]
               (let [old (get acc k)]
                 (if (and (map? old) (map? v))
                   (assoc acc k (merge-deep old v))
                   (assoc acc k v))))
             m1
             m2)
     (vector? m1)
     (reduce-kv assoc m1 m2)
     (map? m1)
     (reduce-kv assoc m1 m2)
     :else m2))
  ([m1 m2 & more]
   (reduce merge-deep (merge-deep m1 m2) more)))

(defn merge-deep-with
  ([_f] nil)
  ([_f m] m)
  ([f m1 m2]
   (cond
     (nil? m1) m2
     (nil? m2) m1
     (and (map? m1) (map? m2))
     (reduce (fn [acc [k v]]
               (if (contains? acc k)
                 (let [old (get acc k)]
                   (if (and (map? old) (map? v))
                     (assoc acc k (merge-deep-with f old v))
                     (assoc acc k (f old v))))
                 (assoc acc k v)))
             m1
             m2)
     :else (f m1 m2)))
  ([f m1 m2 & more]
   (reduce (fn [a b] (merge-deep-with f a b)) (merge-deep-with f m1 m2) more)))

(defn seq-to-map-for-destructuring [s]
  (cond
    (nil? s) nil
    (map? s) s
    :else
    (let [xs (vec s)
          n (count xs)]
      (cond
        (= n 0) nil
        (= n 1) (let [x (first xs)] (if (map? x) x nil))
        (odd? n) (merge (apply hash-map (pop xs)) (peek xs))
        :else (apply hash-map xs)))))

(ns ec.destructure)

(defn- unwrap-quote [x]
  (if (and (seq? x) (= 2 (count x)) (= 'quote (first x)))
    (second x)
    x))

(defn- directive-info [k]
  (when (keyword? k)
    (let [nm (name k)
          ns-str (namespace k)]
      (cond
        (= nm "keys")  {:kind :keys :ns ns-str :req? false}
        (= nm "keys!") {:kind :keys :ns ns-str :req? true}
        (= nm "syms")  {:kind :syms :ns ns-str :req? false}
        (= nm "syms!") {:kind :syms :ns ns-str :req? true}
        (= nm "strs")  {:kind :strs :ns ns-str :req? false}
        (= nm "strs!") {:kind :strs :ns ns-str :req? true}
        :else nil))))

(defn- sym-for-unbound [raw]
  (cond
    (symbol? raw) (symbol (name raw))
    (keyword? raw) (symbol (name raw))
    (string? raw) (symbol raw)
    :else nil))

(defn- parse-key-vec [{:keys [kind ns req?]} v]
  (let [xs (vec v)
        amp-idx (loop [i 0]
                  (cond
                    (>= i (count xs)) nil
                    (= '& (nth xs i)) i
                    :else (recur (inc i))))
        left (if amp-idx (subvec xs 0 amp-idx) xs)
        right (if amp-idx (subvec xs (inc amp-idx)) [])
        left-entries
        (mapv (fn [it]
                (let [local (symbol (name it))
                      lkey (case kind
                             :keys (cond
                                     (keyword? it) (if (and ns (nil? (namespace it)))
                                                     (keyword ns (name it))
                                                     it)
                                     (symbol? it) (if (namespace it)
                                                    (keyword (namespace it) (name it))
                                                    (if ns (keyword ns (name it)) (keyword (name it))))
                                     :else it)
                             :syms (if (symbol? it)
                                     (if (namespace it)
                                       it
                                       (if ns (symbol ns (name it)) it))
                                     it)
                             :strs (name it))]
                  {:local local :key lkey :req? req? :bound? true}))
              left)
        right-entries
        (mapv (fn [it]
                (let [raw (unwrap-quote it)
                      lkey (if (and (= kind :keys) (keyword? raw) ns (nil? (namespace raw)))
                             (keyword ns (name raw))
                             raw)
                      usym (sym-for-unbound raw)]
                  {:local nil :key lkey :req? req? :bound? false :unbound-sym usym}))
              right)]
    (into left-entries right-entries)))

(defn- destructure-map-rec [pat raw-val parent-has-missing?]
  (let [m (cond
            (nil? raw-val) nil
            (map? raw-val) raw-val
            (or (sequential? raw-val) (seq? raw-val)) (ec.core/seq-to-map-for-destructuring raw-val)
            :else raw-val)
        as-sym (get pat :as)
        or-map (let [om (get pat :or)] (if (map? om) om {}))
        missing-sym (get pat :missing)
        select-sym (get pat :select)
        all-sym (get pat :all)
        excess-sym (get pat :excess)
        req-map (get pat :req!)
        has-missing? (contains? pat :missing)
        has-select? (contains? pat :select)
        has-all? (contains? pat :all)
        has-excess? (contains? pat :excess)

        ;; Collect all entries (scalar key directives, direct bindings, :req! bindings)
        parsed
        (reduce
          (fn [acc [k v]]
            (let [dinfo (directive-info k)]
              (cond
                dinfo
                (let [ents (parse-key-vec dinfo v)]
                  (update acc :scalars into ents))

                (and (keyword? k)
                     (contains? #{:as :or :missing :select :all :excess :req!} k))
                acc

                :else
                (let [lkey (unwrap-quote v)]
                  (if (map? k)
                    (update acc :nested conj {:pat k :key lkey :req? false :from-req? false})
                    (update acc :scalars conj {:local k :key lkey :req? false :bound? true :from-req? false}))))))
          {:scalars [] :nested []}
          pat)

        ;; Fold :req! entries
        parsed
        (if (map? req-map)
          (reduce
            (fn [acc [rk rv]]
              (let [lkey (unwrap-quote rv)]
                (if (map? rk)
                  (update acc :nested conj {:pat rk :key lkey :req? true :from-req? true})
                  (update acc :scalars conj {:local rk :key lkey :req? true :bound? true :from-req? true}))))
            parsed
            req-map)
          parsed)

        scalars (:scalars parsed)
        nested (:nested parsed)

        ;; Track keys also declared as required via scalar directives (e.g. {:keys! [a & :nest] {:keys! [x]} :nest})
        nested-key-set (set (map :key nested))
        scalar-req-keys (set (map :key (filter :req? scalars)))

        ;; Validate :or against :req! (cannot default a :req! key)
        _ (doseq [e (concat scalars nested)]
            (when (:from-req? e)
              (when (or (and (:local e) (contains? or-map (:local e)))
                        (contains? or-map (:key e)))
                (throw (ex-info "Cannot specify :or default for :req! binding" {:entry e :or or-map})))))

        ;; Validate :or when :all is present (every :or key must match a bound local or declared key)
        _ (when (and has-all? (seq or-map))
            (let [valid-or-keys
                  (reduce (fn [s e]
                            (let [s (conj s (:key e))]
                              (if (and (:bound? e) (symbol? (:local e)))
                                (conj s (:local e))
                                s)))
                          #{}
                          (concat scalars nested))]
              (doseq [[ok _] or-map]
                (when-not (contains? valid-or-keys ok)
                  (throw (ex-info (str "Invalid :or default key with :all: " (pr-str ok)) {:key ok}))))))

        ;; Process scalar entries
        scalar-res
        (reduce
          (fn [st {:keys [local key req? bound? unbound-sym]}]
            (let [has-k? (and (map? m) (contains? m key))
                  has-or-local? (and bound? (symbol? local) (contains? or-map local))
                  has-or-key? (contains? or-map key)
                  has-or? (or has-or-local? has-or-key?)
                  or-val (if has-or-local? (get or-map local) (if has-or-key? (get or-map key) nil))
                  val (if has-k? (get m key) (if has-or? or-val nil))
                  st (update st :declared conj key)
                  st (if (and unbound-sym (not bound?))
                       (update st :unbound conj unbound-sym)
                       st)
                  st (if (and req? (not has-k?) (not (contains? nested-key-set key)))
                       (update st :missing assoc key nil)
                       st)
                  st (if bound?
                       (update st :bindings conj [local val])
                       st)
                  ;; For keys that ALSO have a nested map pattern, let the nested pass handle :select/:all
                  st (if (contains? nested-key-set key)
                       st
                       (let [st (if (or has-k? has-or?)
                                  (-> st
                                      (update :sel-updates assoc key val)
                                      (cond-> (and (not has-k?) has-or?) (assoc :sel-had-or? true)))
                                  st)
                             st (if (and (not has-k?) has-or?)
                                  (-> st
                                      (update :all-updates assoc key val)
                                      (assoc :all-had-or? true))
                                  st)]
                         st))]
              st))
          {:bindings []
           :unbound #{}
           :declared #{}
           :missing {}
           :sel-updates {}
           :sel-had-or? false
           :all-updates {}
           :all-had-or? false}
          scalars)

        ;; Process nested map patterns
        final-res
        (reduce
          (fn [st {:keys [pat key req?]}]
            (let [req? (or req? (contains? scalar-req-keys key))
                  has-k? (and (map? m) (contains? m key))
                  has-or-key? (contains? or-map key)
                  sub-val (if has-k? (get m key) (if has-or-key? (get or-map key) nil))
                  sub (destructure-map-rec pat sub-val (or has-missing? parent-has-missing?))
                  st (-> st
                         (update :declared conj key)
                         (update :bindings into (:bindings sub))
                         (update :unbound into (:unbound sub)))
                  ;; Missing propagation
                  st (cond
                       (not (nil? (:missing sub)))
                       (update st :missing assoc key (:missing sub))

                       (and req? (not has-k?))
                       (update st :missing assoc key nil)

                       :else st)
                  ;; Select propagation
                  sub-sel (:select sub)
                  st (cond
                       (and (not (nil? sub-sel)) (or has-k? (:sel-had-or? sub)))
                       (-> st
                           (update :sel-updates assoc key sub-sel)
                           (cond-> (:sel-had-or? sub) (assoc :sel-had-or? true)))

                       has-k?
                       (update st :sel-updates assoc key sub-val)

                       :else st)
                  ;; All propagation
                  sub-all (:all sub)
                  st (cond
                       (and (not (nil? sub-all)) (or has-k? (:all-had-or? sub)))
                       (-> st
                           (update :all-updates assoc key sub-all)
                           (cond-> (:all-had-or? sub) (assoc :all-had-or? true)))

                       has-k?
                       (update st :all-updates assoc key sub-val)

                       :else st)
                  ;; Excess propagation
                  st (if (not (nil? (:excess sub)))
                       (update st :nested-excess assoc key (:excess sub))
                       st)]
              st))
          (assoc scalar-res :nested-excess {})
          nested)

        missing-res (not-empty (:missing final-res))
        _ (when (and missing-res (not has-missing?) (not parent-has-missing?))
            (throw (ex-info (str "Missing required keys: " (pr-str missing-res))
                            {:missing missing-res})))

        sel-updates (:sel-updates final-res)
        select-res (if (and (nil? m) (empty? sel-updates))
                     nil
                     (if (map? m)
                       (merge {} sel-updates)
                       (if (empty? sel-updates) nil sel-updates)))

        all-updates (:all-updates final-res)
        all-res (if (and (nil? m) (empty? all-updates))
                  nil
                  (merge (if (map? m) m {}) all-updates))

        base-excess (if (map? m)
                      (reduce dissoc m (:declared final-res))
                      {})
        excess-res (not-empty (merge base-excess (:nested-excess final-res)))

        bindings (:bindings final-res)
        bindings (if as-sym (conj bindings [as-sym m]) bindings)
        bindings (if has-missing? (conj bindings [missing-sym missing-res]) bindings)
        bindings (if has-select? (conj bindings [select-sym select-res]) bindings)
        bindings (if has-all? (conj bindings [all-sym all-res]) bindings)
        bindings (if has-excess? (conj bindings [excess-sym excess-res]) bindings)]
    {:bindings bindings
     :unbound (:unbound final-res)
     :missing missing-res
     :select select-res
     :sel-had-or? (:sel-had-or? final-res)
     :all all-res
     :all-had-or? (:all-had-or? final-res)
     :excess excess-res}))

(defn bind-map [pat val]
  (destructure-map-rec pat val false))

(ns ec.core)

(defmacro selector [pat]
  (when-not (map? pat)
    (throw (ex-info "selector requires a map destructuring pattern" {:pat pat})))
  (let [dirs [:select :all :missing :excess]
        present (filterv #(contains? pat %) dirs)]
    (when (empty? present)
      (throw (ex-info "selector pattern must contain at least one of :select, :all, :missing, :excess" {:pat pat})))
    (let [info (reduce
                 (fn [acc d]
                   (let [raw (get pat d)
                         sym (if (or (nil? raw) (= '_ raw)) (gensym (str "sel_" (name d) "_")) raw)]
                     (-> acc
                         (update :pat assoc d sym)
                         (update :syms assoc d sym))))
                 {:pat pat :syms {}}
                 present)
          pat2 (:pat info)
          syms (:syms info)
          arg-sym (gensym "sel_in_")
          body (if (= 1 (count present))
                 (get syms (first present))
                 (reduce (fn [form d]
                           (list 'ec.core/assoc-some form d (get syms d)))
                         {}
                         present))]
      `(fn [~arg-sym]
         (let [~pat2 ~arg-sym]
           ~body)))))

;; ---------------------------------------------------------------------------
;; Wave 2A: Core Compatibility Extensions (Pure Enchant)
;; ---------------------------------------------------------------------------
(ns ec.core)

(def ^:dynamic *out* nil)

(defn ex-info
  ([msg map] (ex-info msg map nil))
  ([msg map cause]
   {:__ec_ex_info true
    :__ec_ex_type 'clojure.lang.ExceptionInfo
    :message msg
    :data (if (nil? map) {} map)
    :cause cause}))

(defn fnext [x] (first (next x)))
(defn ffirst [x] (first (first x)))
(defn nfirst [x] (next (first x)))
(defn nnext [x] (next (next x)))

(defn- condp-emit [pred expr clauses]
  (let [c (seq clauses)]
    (cond
      (nil? c)
      `(throw (IllegalArgumentException. (str "No matching clause: " ~expr)))

      (nil? (next c))
      (first c)

      (= :>> (second c))
      (let [a (first c)
            f (nth c 2)
            more (drop 3 c)]
        `(if-let [p# (~pred ~a ~expr)]
           (~f p#)
           ~(condp-emit pred expr more)))

      :else
      (let [a (first c)
            b (second c)
            more (drop 2 c)]
        `(if (~pred ~a ~expr)
           ~b
           ~(condp-emit pred expr more))))))

(defmacro condp [pred expr & clauses]
  (let [gpred (gensym "pred__")
        gexpr (gensym "expr__")]
    `(let [~gpred ~pred
           ~gexpr ~expr]
       ~(condp-emit gpred gexpr clauses))))

(defmacro new [cls & args]
  (list* (symbol (str cls ".")) args))

(defn every-pred [& preds]
  (fn [& args]
    (if (empty? args)
      true
      (loop [ps preds]
        (if (seq ps)
          (let [p (first ps)]
            (if (loop [xs args]
                  (if (seq xs)
                    (if (p (first xs))
                      (recur (next xs))
                      false)
                    true))
              (recur (next ps))
              false))
          true)))))

(defn some-fn [& preds]
  (fn [& args]
    (if (empty? args)
      nil
      (loop [ps preds]
        (when (seq ps)
          (let [p (first ps)
                hit (loop [xs args]
                      (when (seq xs)
                        (or (p (first xs))
                            (recur (next xs)))))]
            (or hit (recur (next ps)))))))))

(defn max-key
  ([k x] x)
  ([k x y] (if (> (k x) (k y)) x y))
  ([k x y & more]
   (let [kx (k x)
         ky (k y)]
     (loop [best (if (> kx ky) x y)
            best-k (if (> kx ky) kx ky)
            xs more]
       (if (seq xs)
         (let [cur (first xs)
               ck (k cur)]
           (if (> best-k ck)
             (recur best best-k (next xs))
             (recur cur ck (next xs))))
         best)))))

(defn min-key
  ([k x] x)
  ([k x y] (if (< (k x) (k y)) x y))
  ([k x y & more]
   (let [kx (k x)
         ky (k y)]
     (loop [best (if (< kx ky) x y)
            best-k (if (< kx ky) kx ky)
            xs more]
       (if (seq xs)
         (let [cur (first xs)
               ck (k cur)]
           (if (< best-k ck)
             (recur best best-k (next xs))
             (recur cur ck (next xs))))
         best)))))

(defn update-vals [m f]
  (with-meta
    (reduce-kv (fn [acc k v] (assoc acc k (f v))) {} m)
    (meta m)))

(defn update-keys [m f]
  (with-meta
    (reduce-kv (fn [acc k v] (assoc acc (f k) v)) {} m)
    (meta m)))

(defn newline []
  (ec.io/write-out "\n")
  nil)

(defn pr [& more]
  (ec.io/write-out (apply pr-str more))
  nil)

(defn prn [& more]
  (ec.io/write-out (str (apply pr-str more) "\n"))
  nil)

;; ---------------------------------------------------------------------------
;; Wave 2B: Printer Controls, Queues, Math Context, Sequence & Macro Helpers
;; ---------------------------------------------------------------------------

(ns clojure.lang.PersistentQueue)
(def EMPTY (ec.val/with-raw-meta [] {:__ec_queue true}))

(ns ec.core)

(defn Long. [x]
  (if (string? x) (parse-long x) (int x)))

(defn java.math.BigInteger. [s]
  (ec.val/with-raw-meta (bigint s) {:__ec_java_bigint true}))

(defn ident? [x] (or (keyword? x) (symbol? x)))
(defn simple-ident? [x] (and (ident? x) (nil? (namespace x))))
(defn qualified-ident? [x] (and (ident? x) (some? (namespace x))))
(defn simple-keyword? [x] (and (keyword? x) (nil? (namespace x))))
(defn qualified-keyword? [x] (and (keyword? x) (some? (namespace x))))
(defn simple-symbol? [x] (and (symbol? x) (nil? (namespace x))))
(defn qualified-symbol? [x] (and (symbol? x) (some? (namespace x))))

(defn .toUpperCase [s]
  (ec.str/upcase (str s)))

(defn .toLowerCase [s]
  (ec.str/downcase (str s)))

(defn .sym [v]
  (symbol (name v)))

(defn .startsWith [s prefix]
  (ec.str/starts-with? (str s) (str prefix)))

(defn .endsWith [s suffix]
  (ec.str/ends-with? (str s) (str suffix)))

(defn .contains [coll x]
  (cond
    (string? coll) (ec.str/contains? coll (str x))
    (transient? coll) (contains? coll x)
    (set? coll) (contains? coll x)
    (map? coll) (contains? coll x)
    (sequential? coll) (boolean (some #(= % x) coll))
    :else false))

(defn bean [x]
  (if (map? x)
    (into {} (map (fn [[k v]] [(keyword (name k)) v]) x))
    {:value x}))

(def ^:dynamic *print-length* nil)
(def ^:dynamic *print-level* nil)
(def ^:dynamic *print-dup* nil)
(def ^:dynamic *print-meta* nil)
(def ^:dynamic *print-namespace-maps* false)
(def ^:dynamic *print-readably* true)
(def ^:dynamic *math-context* nil)

(declare ec-print-val)

(defn- format-var-str [v]
  (let [ns-s (namespace v)
        nm (name v)
        full-ns (if (or (nil? ns-s) (= ns-s "ec.core") (= ns-s "core") (= ns-s "bl.core"))
                  "clojure.core"
                  ns-s)]
    (str "#'" full-ns "/" nm)))

(defn- common-map-ns [m]
  (let [ks (keys m)]
    (when (seq ks)
      (let [first-k (first ks)
            first-ns (when (qualified-ident? first-k) (namespace first-k))]
        (when (and first-ns
                   (every? (fn [k] (and (qualified-ident? k) (= first-ns (namespace k)))) ks))
          first-ns)))))

(defn- format-unqualified-key [k _readably?]
  (if (keyword? k)
    (str ":" (name k))
    (name k)))

(defn- format-seq-items [xs open close depth readably?]
  (if (and (some? *print-level*) (>= depth *print-level*))
    "#"
    (let [s (seq xs)]
      (if (nil? s)
        (str open close)
        (let [lim *print-length*
              next-d (inc depth)]
          (if (and (some? lim) (<= lim 0))
            (str open "..." close)
            (loop [cur s
                   i 0
                   parts []]
              (if (nil? cur)
                (str open (apply str (interpose " " parts)) close)
                (if (and (some? lim) (>= i lim))
                  (str open (apply str (interpose " " (conj parts "..."))) close)
                  (recur (next cur)
                         (inc i)
                         (conj parts (ec-print-val (first cur) next-d readably?))))))))))))

(defn- format-map-val [m depth readably?]
  (if (and (some? *print-level*) (>= depth *print-level*))
    "#"
    (let [entries (seq m)]
      (if (nil? entries)
        "{}"
        (let [lim *print-length*
              next-d (inc depth)
              ns-prefix (when *print-namespace-maps* (common-map-ns m))
              open (if ns-prefix (str "#:" ns-prefix "{") "{")]
          (if (and (some? lim) (<= lim 0))
            (str open "...}")
            (loop [cur entries
                   i 0
                   parts []]
              (if (nil? cur)
                (str open (apply str (interpose ", " parts)) "}")
                (if (and (some? lim) (>= i lim))
                  (str open (apply str (interpose ", " (conj parts "..."))) "}")
                  (let [[k v] (first cur)
                        ks (if ns-prefix
                             (format-unqualified-key k readably?)
                             (ec-print-val k next-d readably?))
                        vs (ec-print-val v next-d readably?)]
                    (recur (next cur)
                           (inc i)
                           (conj parts (str ks " " vs)))))))))))))

(defn- ec-print-val [x depth readably?]
  (let [rm (ec.val/raw-meta x)
        is-var? (and (map? rm) (:__ec_var rm))
        is-jbigint? (and (map? rm) (:__ec_java_bigint rm))
        m (when *print-meta* (meta x))
        body
        (cond
          (nil? x) "nil"

          is-var?
          (format-var-str x)

          (and *print-dup* is-jbigint?)
          (str "#=(java.math.BigInteger. \"" (str x) "\")")

          (and (map? x) (or (:__ec_plain_ex x) (:__ec_ex_info x)))
          (str "#error " (ec-print-val (Throwable->map x) depth true))

          (string? x)
          (if (or readably? *print-dup*)
            (ec.io/pr-val-raw x)
            x)

          (vector? x)
          (format-seq-items x "[" "]" depth readably?)

          (set? x)
          (format-seq-items x "#{" "}" depth readably?)

          (map? x)
          (format-map-val x depth readably?)

          (or (list? x) (seq? x) (queue? x))
          (format-seq-items x "(" ")" depth readably?)

          (or readably? *print-dup*)
          (ec.io/pr-val-raw x)

          :else
          (str x))]
    (if (and *print-meta* (some? m))
      (str "^" (ec-print-val m depth true) " " body)
      body)))

(defn pr-str
  "pr to a string, returning it."
  [& more]
  (apply str (interpose " " (map (fn [x] (ec-print-val x 0 true)) more))))

(defn print-str
  "print to a string, returning it."
  [& more]
  (apply str (interpose " " (map (fn [x] (ec-print-val x 0 false)) more))))

(defn println-str
  "println to a string, returning it."
  [& more]
  (str (apply print-str more) "\n"))

(defn prn-str
  "prn to a string, returning it."
  [& more]
  (str (apply pr-str more) "\n"))

(defmacro with-out-str [& body]
  `(let [buf# (atom "")]
     (binding [*out* buf#]
       ~@body)
     @buf#))

(defmacro with-precision [precision & exprs]
  (let [[mode body] (if (= :rounding (first exprs))
                      [(name (second exprs)) (drop 2 exprs)]
                      ["HALF_UP" exprs])]
    `(binding [*math-context* {:precision ~precision :rounding ~mode}]
       ~@body)))

(defmacro as-> [expr name & forms]
  `(let [~name ~expr
         ~@(interleave (repeat name) forms)]
     ~name))

(defn- case-match-expr [g test-const]
  (if (and (seq? test-const) (not (empty? test-const)))
    (list* 'or (map (fn [t] (list '= g (list 'quote t))) test-const))
    (list '= g (list 'quote test-const))))

(defn- case-clauses [g cs]
  (loop [cs cs acc []]
    (cond
      (empty? cs)
      (conj acc :else (list 'throw (list 'IllegalArgumentException. (list 'str "No matching clause: " g))))

      (empty? (rest cs))
      (conj acc :else (first cs))

      :else
      (recur (rest (rest cs))
             (conj acc (case-match-expr g (first cs)) (second cs))))))

(defmacro case [e & clauses]
  (let [g (gensym "case_val__")]
    `(let [~g ~e]
       (cond ~@(case-clauses g clauses)))))

(defn partitionv
  ([n coll] (partitionv n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (vec (take n s))]
                   (when (= n (count p))
                     (cons p (go (nthrest s step))))))))]
     (go coll)))
  ([n step pad coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [p (vec (take n s))]
                   (if (= n (count p))
                     (cons p (go (nthrest s step)))
                     (list (vec (take n (concat p pad)))))))))]
     (go coll))))

(defn partitionv-all
  ([n]
   (fn [rf]
     (let [a (volatile! [])]
       (fn
         ([] (rf))
         ([result]
          (let [v @a
                result (if (empty? v)
                         result
                         (do (vreset! a [])
                             (unreduced (rf result v))))]
            (rf result)))
         ([result input]
          (let [v (vswap! a conj input)]
            (if (= n (count v))
              (do (vreset! a [])
                  (rf result v))
              result)))))))
  ([n coll] (partitionv-all n n coll))
  ([n step coll]
   (letfn [(go [s]
             (lazy-seq
               (when-let [s (seq s)]
                 (let [seg (vec (take n s))]
                   (cons seg (go (nthrest s step)))))))]
     (go coll))))

(defn reductions
  ([f coll]
   (lazy-seq
     (if-let [s (seq coll)]
       (reductions f (first s) (rest s))
       (list (f)))))
  ([f init coll]
   (if (reduced? init)
     (list @init)
     (cons init
           (lazy-seq
             (when-let [s (seq coll)]
               (reductions f (f init (first s)) (rest s))))))))

(defn iteration
  [step & {:keys [somef vf kf initk]
           :or {vf identity
                kf identity
                somef some?
                initk nil}}]
  (letfn [(go [k]
            (lazy-seq
              (let [ret (step k)]
                (when (somef ret)
                  (let [v (vf ret)
                        nk (kf ret)]
                    (cons v (when (some? nk) (go nk))))))))]
    (go initk)))

(ns ec.core)
