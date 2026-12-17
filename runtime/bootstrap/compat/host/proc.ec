;; Enchant-native table lifecycle (`ec.table`) & actor servers (`proc.*`)

(ns proc.bus)

(def bus-clause :ec.proc/bus)

(defn init-state [opts]
  {:subs {}
   :demand (or (:demand opts) 64)
   :max-lag (or (:max-lag opts) 128)
   :seq 0})

(defn add-sub [st pid]
  (let [ref (ec.system.process/monitor pid)]
    (assoc-in st [:subs pid]
              {:pid pid :ref ref :demand 0 :queue [] :policy :drop-oldest :max-lag 64})))

(defn configure-sub [st pid id policy max-lag]
  (let [cur (or (get-in st [:subs pid])
                {:pid pid :ref (ec.system.process/monitor pid) :demand 0 :queue []})]
    (assoc-in st [:subs pid]
              (assoc cur :id id :policy (or policy :drop-oldest) :max-lag (or max-lag 64)))))

(defn- flush-sub [sub]
  (let [q (or (:queue sub) [])
        d (or (:demand sub) 0)]
    (if (and (pos? d) (seq q))
      (let [n (min d (count q))
            batch (vec (take n q))
            rem-q (vec (drop n q))]
        (ec.system.process/send (:pid sub) [:events batch])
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
  (let [ref (ec.system.process/monitor pid)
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

(ns ^:native ec.table)

;; Named tables created at module-load time in the root realm are recorded in
;; this SharedWorld atom so `.ecimg` loads and isolated Realms recreate them
;; purely in Enchant via `ec.system/boot!` (no hardcoded Rust table list).
(def ^:private *boot-tables* (atom #{}))

(defn new [name]
  (let [nm (ec.table/raw-new name)]
    (when (zero? (ec.realm/current-id))
      (swap! *boot-tables* conj nm))
    nm))

(defn drop [name]
  (when (zero? (ec.realm/current-id))
    (let [k (if (keyword? name) name (keyword (str name)))]
      (swap! *boot-tables* disj k)))
  (ec.table/raw-drop name))

(defn restore-boot-tables! []
  (reduce (fn [_ nm] (ec.table/raw-new nm) nil) nil @*boot-tables*)
  :ok)

(ns proc.server)
(defmacro extend-clause! [_head _f] nil)
(defn ok [state] [:ok state])
(defn reply [val state] [:reply val state])
(defn noreply [state] [:noreply state])
(defn stop
  ([pid] (stop pid :normal))
  ([pid reason]
   (when pid (try (ec.system.process/send pid [:$stop reason]) (catch _ nil)))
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
       (when caller (ec.system.process/send caller [:$start-err ready-ref (second init-res)]))
       (let [[_ user-st] (unwrap-reply (second init-res) {})
             base-st (merge
                       (if has-bus? (proc.bus/init-state init-arg) {})
                       (if has-reg? (proc.reg/init-state (:reg-keys spec)) {})
                       (if (map? user-st) user-st {:state user-st}))]
         (when caller (ec.system.process/send caller [:$started ready-ref (ec.system.process/self)]))
         (loop [st base-st]
           (let [next-st
                 (receive
                   [:$call from ref req]
                   (cond
                     (and has-reg? (vector? req) (or (= :proc.reg/register (first req)) (= :register (first req))))
                     (let [[res st2] (proc.reg/register-entry st (second req) (nth req 2))]
                       (ec.system.process/send from [:$reply ref res])
                       st2)
                     (and has-reg? (vector? req) (or (= :proc.reg/entries (first req)) (= :where (first req))))
                     (do
                       (ec.system.process/send from [:$reply ref (proc.reg/find-all st (second req))])
                       st)
                     (and has-reg? (vector? req) (= :whereis (first req)))
                     (do
                       (ec.system.process/send from [:$reply ref (proc.reg/find-one st (second req))])
                       st)
                     (and has-reg? (vector? req) (= :unregister (first req)))
                     (do
                       (ec.system.process/send from [:$reply ref :ok])
                       (proc.reg/remove-entry st (second req)))
                :else
                (let [res (if call-fn (call-fn req from st) [:reply :ok st])
                      [val st2] (unwrap-reply res st)]
                  (ec.system.process/send from [:$reply ref val])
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
           sup-pid (ec.system.process/spawn
                     (fn []
                       (loop []
                         (let [msg (receive [:$stop _] :stop _ :cont)]
                           (when-not (= msg :stop) (recur))))))]
       (ec.table/put __sup_children sup-pid started)
       sup-pid)
     (let [caller (ec.system.process/self)
           ready-ref (ec.system.process/make-ref)
           nm (when (map? opts) (:name opts))
           pid (ec.system.process/spawn
                 (fn []
                   (when nm
                     (if (tuple? nm)
                       (global/register_name (elem nm 1) (ec.system.process/self))
                       (ec.system.process/register nm (ec.system.process/self))))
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
    (ec.system.process/pid? server) server
    (tuple? server) (let [p (global/whereis_name (elem server 1))] (if (= p :undefined) nil p))
    :else (ec.system.process/whereis server)))

(defn call
  ([server req] (call server req 5000))
  ([server req timeout-ms]
   (let [target (resolve-target server)
         ref (ec.system.process/make-ref)
         me (ec.system.process/self)]
     (when (nil? target)
       (throw (ex-info "proc.server/call noproc" {:server server :req req})))
     (ec.system.process/send target [:$call me ref req])
     (receive
       [:$reply r val] :when (= r ref) val
       (after (or timeout-ms 5000)
         (throw (ex-info "proc.server/call timeout" {:req req})))))))

(defn cast [server msg]
  (ec.system.process/send server [:$cast msg])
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

(ns Task)
(defn async [f]
  (let [owner (ec.system.process/self)
        ref (ec.system.process/make-ref)
        pid (ec.system.process/spawn
              (fn []
                (try
                  (let [v (f)]
                    (ec.system.process/send owner (tuple :__task_res__ ref v)))
                  (catch e
                    (ec.system.process/send owner (tuple :__task_err__ ref e))))))]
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
     (try (ec.system.process/exit p :kill) (catch _ nil)))
   nil))

;; Bind `ec.core` actor convenience aliases AFTER `proc.server` functions exist so
;; they resolve to real `UserFn` closures (and survive `.ecimg` reachability shaking).
(ns ec.core)
(def start proc.server/start)
(def start-link proc.server/start-link)
(def call proc.server/call)
(def cast proc.server/cast)
(def stop proc.server/stop)
(def ok proc.server/ok)
(def reply proc.server/reply)
(def noreply proc.server/noreply)
