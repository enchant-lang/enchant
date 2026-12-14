; Compiler-only Source IR adapter. Returned syntax is not execution authority.
; Invoked ONLY on actual application Source after native literal-apply expansion.
(ns reload.source-producer (:require [anf :as anf] [compiler] [reload.system-bridge :as system-bridge] [reload.server-entry :as server-entry] [reload.native-call :as native-call]))
(defn- refuse [kind] (throw (ex-info "Source producer specialization refused" {:kind kind})))
(defn- argv [arguments]
 (reduce (fn [tail argument] {:op :cons :head argument :tail tail :ann {}})
  {:op :enil :ann {}} (reverse arguments)))
(defn- source-body
 ;; Named entries and instance-bound closures use the same restrictive native
 ;; owner. The instance operand is compiler lexical data, never author metadata.
 ([body] (source-body body nil))
 ([body instance-target]
  (let [action {:op :fn :clauses (list {:pats (list) :guard nil :body body}) :ann {}}]
   {:op :remote :mod :Elixir.BeamLisp.Env :fun :with_source_execution!
    :args (if instance-target (list instance-target action) (list action))
    :ann (or (:ann body) {})})))
(defn initialization-body
 "Inspect a compiler-owned function's eager body without executing its runtime
  Source ingress. Delayed functions inside that body remain guarded."
 [body]
 (let [action (first (:args body)) clause (first (:clauses action))]
  (if (and (= :remote (:op body)) (= :Elixir.BeamLisp.Env (:mod body))
           (= :with_source_execution! (:fun body)) (= 1 (count (:args body)))
           (= :fn (:op action)) (= 1 (count (:clauses action)))
           (empty? (:pats clause)) (nil? (:guard clause)))
   (:body clause) body)))

(defn analysis-node
 "Project fixed compiler restrictions for nonexecuting analysis. No authority
  follows from this view; callers still prove the actual target and operands."
 [node]
 (let [node (initialization-body node)]
  (or (native-call/original-source-call node) node)))

(defn compiler-data-call?
 "Pure constructors emitted by audited macros, after explicit Source target
  checks. These build spec data; they confer no execution or starter authority."
 [module function arity]
 (and (= :Elixir.BeamLisp.Supervisor module) (= :server function)
      (contains? #{2 3 4} arity)))
(defn compiler-runtime-call?
 "Fixed language control emitted after original Source interop checks:
  future retains its Source thunk/graph; catch normalizes and reraises locally.
  These mechanics add no native IO or arbitrary callback target."
 [module function arity]
 (or (and (= :Elixir.BeamLisp.Refs module) (= :future_exec function) (= 1 arity))
     ;; Compiler lowering of .-field/.field. Read only the registered deftype
     ;; schema and tuple storage; explicit Source interop is checked earlier.
     (and (= :Elixir.BeamLisp.Record module) (= :deftype_field function) (= 2 arity))
     (contains? #{[:erlang :raise 3] [:Elixir.Exception :normalize 3]} [module function arity])))

(defn- compiler-call? [node]
 ;; Fixed compiler mechanics. Explicit reflective Source spellings are rejected
 ;; before compilation; these routes grant no native callback/target authority.
 (let [module (:mod node) function (:fun node) arity (count (:args node))]
  (or (compiler-data-call? module function arity)
      (compiler-runtime-call? module function arity)
      (and (= :Elixir.BeamLisp.Ns.Rt module)
           (contains? #{[:invoke 2] [:remote_fun 2] [:hash_key 1] [:map_lit 1] [:invocable? 2]
                        [:get 2] [:get 3] [:nth 2] [:nth 3] [:drop 2] [:splice 1]} [function arity]))
      (and (= :erlang module)
           ;; Native guard/BIF lowering is side-effect free. Hand-written native
           ;; calls still require explicit grants in the existing Source pass.
           (contains? #{:== :=:= :/= :=/= :< :> :=< :>= :is_map :is_map_key :map_get
                        :is_atom :is_binary :is_integer :is_float :is_number :is_tuple :tuple_size
                        :is_list :is_function :element :hd :tl :length :not :and :or :xor} function))
      (and (= :Elixir.BeamLisp.Set module) (= :new function) (= 1 arity))
      (and (= :Elixir.BeamLisp.Vector module) (= :new function) (= 1 arity))
      (and (= :Elixir.BeamLisp.ExceptionInfo module) (= :raise_payload function) (= 1 arity))
      (and (= :Elixir.BeamLisp.Loader module) (= :ensure_ready function) (= 1 arity))
      ;; These are the compiler's actual managed class prologues/stubs. Their
      ;; native bodies validate original class/scope/lease; Source spellings of
      ;; privileged Env/Server operations are rejected before this pass.
      (and (= :Elixir.BeamLisp.Env module)
           (= :check_server_inputs! function) (= 3 arity))
      (and (compiler/server-execution-target? module function) (= 3 arity))
      (and (= :Elixir.BeamLisp.Server module)
           (contains? #{[:bind_init 1] [:start 3] [:start_link 3]} [function arity])))))
(defn- source-call [node]
 {:op :remote :mod :Elixir.BeamLisp.Env :fun :invoke_source_native!
  :args (list {:op :lit :val (:mod node) :ann {}}
              {:op :lit :val (:fun node) :ann {}} (argv (:args node)))
  :ann (or (:ann node) {})})
(defn- compiler-input-guard? [node module]
 ;; Reuse the canonical actor model. Rewriting its Process.get would change
 ;; both the runtime input check and the exact static proof of that check.
 (let [guard (first (:stmts node)) check (:else guard)
       key (:val (second (:args check)))]
  (and module (= :do (:op node)) (= 2 (count (:stmts node)))
       (= :if (:op guard)) (= :remote (:op check))
       (= :Elixir.BeamLisp.Env (:mod check)) (= :check_server_inputs! (:fun check))
       (ec.core.types/list? key) (= 3 (count key))
       (:enforced (server-entry/input-body module
                    {:fname (first key) :params (second key) :guard (nth key 2) :body node})))))

(defn- specialize*
 "Rewrite actual resolved HTTP native calls, including compiler-carried
  definition/module bodies and executable pattern keys. Literal data, pattern
  binders and annotations remain inert.
  Original arguments evaluate exactly once, left-to-right in one proper list."
 [expression context instance-target]
 (let [remaining (atom 100000) changes (atom 0)]
  (letfn [(walk [node depth in-body? class-module]
           (when (or (> depth 256) (neg? (swap! remaining dec))) (refuse :source-producer-budget))
           (cond
            ;; Persistent vectors are BEAM maps too. Dispatch by language
            ;; collection kind so a vector of IR nodes is never destructured
            ;; as a map's key/value entries.
            (map? node)
             (do
              ;; Closed unit factories never publish declarations or generate
              ;; actor/class modules through the named-Source carrier adapter.
              (when (and instance-target (= :remote (:op node))
                         (or (and (= :Elixir.BeamLisp.Link (:mod node)) (= :defvar (:fun node)))
                             (and (contains? #{:Elixir.BeamLisp.Ns.Lower :Elixir.BeamLisp.Ns.Body.Lower} (:mod node))
                                  (= :reload-descriptor! (:fun node)))))
               (refuse :runtime-unit-declaration-carrier))
             (if (= :lit (:op node)) node
              (if (:pop node)
               (anf/map-pattern-expressions #(walk % (inc depth) in-body? class-module) node)
              (if (compiler-input-guard? node class-module)
               (assoc node :stmts (list (first (:stmts node))
                                  (walk (second (:stmts node)) (inc depth) true class-module)))
              (if (and class-module (= :remote (:op node))
                       (compiler/server-execution-target? (:mod node) (:fun node))
                       (= 3 (count (:args node)))
                       (= class-module (:val (first (:args node))))
                       (= :lit (:op (first (:args node))))
                       (contains? #{:init :handle_call :handle_cast :handle_info :handle_continue :terminate}
                                  (:val (second (:args node)))))
               ;; Preserve the compiler-owned entry and input-check prologue.
               ;; Native bind_init must run before Source ingress; Env enters
               ;; the Source domain using the authenticated class ticket.
               (let [action (nth (:args node) 2) clause (first (:clauses action))]
                (when-not (and (= :fn (:op action)) (= 1 (count (:clauses action)))
                               (empty? (:pats clause)) (nil? (:guard clause)))
                 (refuse :invalid-source-server-entry))
                (assoc node :args (list (first (:args node)) (second (:args node))
                  (assoc action :clauses (list (assoc clause :body
                    (walk (:body clause) (+ depth 2) true class-module)))))))
              (if-let [factory (BeamLisp.CompilerData/self_application_parts node)]
               ;; Applying the compiler's outer fixed-point function only
               ;; constructs the callable. Restrict its actual inner body,
               ;; while permitting inert construction during preparation.
               (assoc node
                :init (assoc (:outer factory) :clauses
                        (list (assoc (:clause factory) :body
                                (walk (:inner factory) (+ depth 2) in-body? class-module))))
                :body (walk (:body node) (inc depth) in-body? class-module))
              (let [node (or (system-bridge/original-call node (:native-modules context)) node)
                    next (reduce (fn [out [k v]]
                                  (assoc out k (if (contains? #{:ann :meta :attrs :exports :guard} k) v
                                                (walk v (inc depth) (or in-body? (contains? #{:fn :defn-clause} (:op node))) class-module)))) {} node)]
               (cond
                (and (:source-ingress context) (nil? class-module) (= :defn-clause (:op next)))
                 (assoc next :body (source-body (:body next)))
                (and (:source-ingress context) (= :fn (:op next)))
                 (assoc next :clauses
                   (to-list (mapv (fn [clause] (assoc clause :body (source-body (:body clause) instance-target))) (:clauses next))))
                (and (= :remote (:op next)) (= :Elixir.BeamLisp.Link (:mod next))
                     (= :defvar (:fun next)) (= 4 (count (:args next))))
                 (let [payload (nth (:args next) 2)]
                  (when-not (and (= :lit (:op payload)) (ec.core.types/list? (:val payload)))
                   (refuse :invalid-source-producer-definition))
                  (let [entries (mapv (fn [entry]
                                  (when-not (and (ec.core.types/tuple? entry) (= 4 (ec.core.collections.tuple/size entry))
                                                 (= :defn-clause (:op (elem entry 3))))
                                   (refuse :invalid-source-producer-definition))
                                  (ec.core.collections.tuple/replace-at-1 4 entry (walk (elem entry 3) (inc depth) false nil))) (:val payload))]
                   (assoc next :args (to-list (assoc (vec (:args next)) 2 (assoc payload :val (to-list entries)))))))
                (and (= :remote (:op next))
                     (contains? #{:Elixir.BeamLisp.Ns.Lower :Elixir.BeamLisp.Ns.Body.Lower} (:mod next))
                     (= :reload-descriptor! (:fun next)) (= 1 (count (:args next))))
                 (let [payload (first (:args next))]
                  (when-not (and (= :lit (:op payload)) (= :module (:op (:val payload))))
                   (refuse :invalid-source-producer-definition))
                  (assoc next :args (list (assoc payload :val (walk (:val payload) (inc depth) false (:name (:val payload)))))))
                (and (= :remote (:op next)) (= :httpc (:mod next)) (= :request (:fun next)))
                 (do
                  (when-not (contains? #{1 2 4 5} (count (:args next))) (refuse :invalid-managed-http-arity))
                  (when-not (contains? (:native-modules context) "httpc")
                   (refuse :undeclared-native-target))
                  (swap! changes inc)
                  {:op :remote :mod (:guard-module context) :fun (:guard-function context)
                   :args (list (argv (:args next))) :ann (or (:ann next) {})})
                (and instance-target (= :remote (:op next)) (= :Elixir.BeamLisp.Record (:mod next))
                     (contains? #{:positional_ctor :map_ctor} (:fun next)) (= 1 (count (:args next))))
                 (assoc next :mod :Elixir.BeamLisp.Env :fun :source_class_constructor!
                  :args (list (first (:args next)) {:op :lit :val (:fun next) :ann {}}))
                (and instance-target (= :remote (:op next)) (= :Elixir.BeamLisp.Record (:mod next))
                     (= :replay_declaration! (:fun next)))
                 ;; Only emitted literal replay sites select this fixed native
                 ;; boundary. Native custody still checks actual graph/schema.
                 (do
                  (when-not (and (= 2 (count (:args next)))
                                 (every? #(= :lit (:op %)) (:args next)))
                   (refuse :invalid-contextual-class-replay))
                  (assoc next :mod :Elixir.BeamLisp.Env :fun :replay_source_class!))
                (and (:source-ingress context) in-body? (= :remote (:op next))
                     (not (compiler-call? next)))
                 (source-call next)
                :else next))))))))
            (vector? node) (mapv #(walk % (inc depth) in-body? class-module) node)
            (ec.core.types/list? node) (to-list (mapv #(walk % (inc depth) in-body? class-module) node))
            (ec.core.types/tuple? node) (ec.core.collections.tuple/from-list (to-list (mapv #(walk % (inc depth) in-body? class-module) (ec.core.collections.tuple/to-list node))))
            :else node))]
   (let [result (walk expression 0 (some? instance-target) nil)]
    {:expression result :changes @changes}))))


(defn specialize
 "Specialize compiler-owned named Source declarations. Closed runtime units
  use specialize-unit, whose closures carry their actual instance marker."
 [expression context] (specialize* expression context nil))

(defn- instance-slot [expression]
 ;; Choose a deterministic internal lexical name disjoint from every actual
 ;; variable and pattern binder, using the canonical executable grammar.
 (let [names
       (loop [pending (list expression) names #{} left 100000]
        (if (empty? pending) names
         (let [node (first pending)]
          (when (zero? left) (refuse :source-producer-budget))
          (let [names (if (contains? #{:let :var} (:op node)) (conj names (:name node)) names)
                names (reduce (fn [out clause]
                                (reduce (fn [out pattern] (into out (anf/pattern-vars pattern))) out (:pats clause)))
                        names (Enum/concat (:clauses node (list)) (:catch node (list))))]
           (recur (Enum/concat (anf/executable-children node) (rest pending)) names (dec left))))))]
  (loop [index 0]
   (let [name (str "__bl_source_instance_" index)]
    (if (contains? names name) (recur (inc index)) name)))))

(defn specialize-unit
 "Project one validated canonical runtime unit to an instance-bound factory.
  Capture one actual graph marker before initialization; all runtime closures
  retain it lexically. This returns ANF, not admission or instance ownership."
 [unit context]
 (let [factory (anf/contextual-unit-factory unit)
       slot (instance-slot factory) target (anf/var slot)
       result (specialize* factory (assoc context :source-ingress true) target)
       capture (anf/remote :Elixir.BeamLisp.Env :selected_execution_graph_id (list))
       expression {:op :do
                   :stmts (list (anf/remote :Elixir.BeamLisp.Env :consume_generation_factory! (list))
                                (anf/lett slot capture (source-body (:expression result) target)))
                   :ann {}}]
  ;; Check the actual enclosing lexical image before any backend emission.
  (anf/validate-contextual-unit!
   {:version 2 :kind :compiled-contextual-unit :initializers (list) :steps (list)
    :entry expression :exports (list)})
  (assoc result :expression expression)))
