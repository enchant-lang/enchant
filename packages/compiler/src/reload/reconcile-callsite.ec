; Compiler-owned constructor rewriting for canonical reconcile declarations.
; Returned data names only the declaration; native runtime rechecks authority.
(ns reload.reconcile-callsite (:require [system.ir :as ir] [anf :as anf]))
(defn- refuse [reason]
 (throw (ex-info "Reconcile callsite remains unproved" {:kind :unproved-reconcile-callsite :reason reason})))
(defn- lit [value] {:op :lit :val value :ann {}})
(defn- local [name] {:op :var :name name :ann {}})
(defn- argument-list [values]
 (reduce (fn [tail value] {:op :cons :head value :tail tail :ann {}})
   {:op :enil :ann {}} (reverse values)))
(defn- runtime-call [binding values]
 (anf/invoke {:op :global :ns "proc.reconcile-runtime" :name binding :lookup :exact :ann {}}
             (argument-list values)))
(defn specialize
 "Rewrite constructor candidates of actual canonical declarations. Resolved
  native calls specialize directly; scoped globals retain guarded dispatch.
  Other/composed/higher-order calls keep their original executable IR.
  This pass neither starts owners nor invokes a factory/reifier/Source callback.
  Context grants NO runtime authority: receiver must recheck the descriptor
  against its actual selected graph before invoking existing native Server APIs."
 [expression context]
 (let [left (atom 100000) serial (atom 0) changes (atom []) reserved (atom #{})]
  (letfn [(spend! [depth]
           (when (or (> depth 128) (neg? (swap! left dec))) (refuse :analysis-budget)))
          (names [value depth]
           (spend! depth)
           ;; Raw compiler data only. No protocol/Enumerable traversal or calls.
           (cond
            (ec.core.types/map? value)
             (do (when (and (maps/is_key :name value) (ec.core.types/binary? (maps/get :name value)))
                   (swap! reserved conj (maps/get :name value)))
                 (loop [it (maps/iterator value)]
                  (let [entry (maps/next it)]
                   (when-not (= :none entry)
                    (names (ec.core.collections.tuple/element-at-1 2 entry) (inc depth))
                    (recur (ec.core.collections.tuple/element-at-1 3 entry))))))
            (ec.core.types/list? value)
             (loop [values value]
              (when-not (= (list) values)
               (names (ec.core.collections.seq/first values) (inc depth)) (recur (ec.core.collections.seq/rest values))))
            (ec.core.types/tuple? value)
             (loop [index 1]
              (when (<= index (ec.core.collections.tuple/size value))
               (names (ec.core.collections.tuple/element-at-1 index value) (inc depth)) (recur (inc index))))))
          (fresh []
           (loop []
            (let [name (str "__reconcile_argument__" (swap! serial inc))]
             (if (contains? @reserved name) (recur)
              (do (swap! reserved conj name) name)))))
          (contract [call]
           (if (= :remote (:mode call))
            (get (:targets context) [(:mod call) (:fun call) (:arity call)])
            (let [callee (:callee call)]
             (when (= :global (:op callee))
              (or (when (= :exact (:lookup callee))
                    (get (:globals context) [(:ns callee) (:name callee) (:arity call)]))
                  ;; A spelling is only a speculative constructor candidate.
                  ;; The receiver compares the evaluated callable with the real
                  ;; SDK constructor; shadowed bindings keep ordinary dispatch.
                  (when-let [function (when (= :invoke (:mode call))
                                       (get {"start" :start "start-link" :start_link} (:name callee)))]
                   (when-let [route (get (:targets context) [:Elixir.BeamLisp.Server function (:arity call)])]
                    (assoc route :guard-callee true))))))))
          (rewrite-call [n]
           (when-let [call (ir/call-site n)]
            (when (some? (:arity call))
             (when-let [route (contract call)]
              (let [args (vec (:args call)) class (get args (:class-position route))
                    descriptor (when (and (= :global (:op class)) (contains? #{nil :exact} (:lookup class)))
                                 (get (:canonical context) [(:ns class) (:name class)]))]
               (when descriptor
                (when-not (and (string? (:declaration descriptor)) (<= 1 (ec.str/byte-size (:declaration descriptor)) 1024) (= 1 (:version descriptor))
                               (contains? #{:start :start-link :child-spec} (:operation route))
                               (= (:arity call) (:arity route))
                               (<= 1 (:arity call) 4)
                               (every? (fn [position]
                                         (or (nil? position)
                                             (and (ec.core.types/integer? position) (<= 0 position) (< position (:arity call)))))
                                 (map #(get route %) [:class-position :argument-position :options-position :id-position]))
                               (or (not= :child-spec (:operation route)) (some? (:id-position route))))
                 (refuse :invalid-private-constructor-contract))
                ;; Bare class symbols carry the actual compiler namespace but
                ;; no :lookup flag. Keep their original fetch as an operand;
                ;; runtime must compare its actual value to the sealed class.
                ;; Preserve the complete original packed argument expression for
                ;; Rt.invoke. Native remote/apply arguments preserve their order
                ;; as one tuple subject. The SDK call consumes bound values only.
                (let [packed? (= :invoke (:mode call))
                      guarded? (:guard-callee route)
                      packed (when packed? (:arguments (anf/callable-invocation n)))
                      callee-name (when guarded? (fresh))
                      subject (cond packed? packed
                                    :else {:op :tuple :elems (to-list args) :ann {}})
                      bound (mapv (fn [_] (fresh)) args)
                      arguments-pattern (if packed?
                                (reduce (fn [tail name] {:pop :pcons :head {:pop :pvar :name name} :tail tail})
                                  {:pop :pnil} (reverse bound))
                                {:pop :ptuple :elems (to-list (map #(hash-map :pop :pvar :name %) bound))})
                      argument (fn [position default]
                                 (if (some? position) (local (get bound position)) (lit default)))
                      class-value (argument (:class-position route) nil)
                      init-value (argument (:argument-position route) nil)
                      options (argument (:options-position route) {})
                      payload (lit (select-keys descriptor [:version :declaration]))
                      body (cond guarded?
                             (runtime-call "start-call!"
                              [(local callee-name) (argument-list (mapv local bound)) payload (lit (:operation route))])
                             (= :child-spec (:operation route))
                             (runtime-call "child-spec-declared!"
                               [(argument (:id-position route) nil) class-value init-value options payload])
                             :else
                             (runtime-call "start-declared!"
                               [class-value init-value options payload (lit (:operation route))]))]
                 (swap! changes conj {:declaration (:declaration descriptor) :operation (:operation route)})
                 (let [matched {:op :case :subj subject :ann (or (:ann n) {})
                                :clauses (list {:pats (list arguments-pattern) :guard nil :body body})}]
                  ;; Core aggregate operands are not a sequencing boundary.
                  ;; Keep the language invoke's explicit callee-before-args let.
                  (if guarded? (anf/lett callee-name (:callee call) matched) matched)))))))))
          (visit [n]
           (spend! 0)
           (cond
            (and (= :remote (:op n)) (= :Elixir.BeamLisp.Link (:mod n)) (= :defvar (:fun n)) (= 4 (count (:args n))))
             (let [payload (nth (:args n) 2)]
              (when-not (and (= :lit (:op payload)) (ec.core.types/list? (:val payload))) (refuse :invalid-definition-carrier))
              (let [entries (mapv (fn [entry]
                                  (when-not (and (ec.core.types/tuple? entry) (= 4 (ec.core.collections.tuple/size entry))
                                                 (= :defn-clause (:op (elem entry 3))))
                                   (refuse :invalid-definition-carrier))
                                  (let [clause (elem entry 3)]
                                   (ec.core.collections.tuple/replace-at-1 4 entry
                                    (cond-> (assoc clause :body (ir/rewrite visit (:body clause)))
                                      (:guard clause) (assoc :guard (ir/rewrite visit (:guard clause))))))) (:val payload))]
               (assoc n :args (to-list (assoc (vec (:args n)) 2 (assoc payload :val (to-list entries)))))))
            (and (= :remote (:op n)) (= :Elixir.BeamLisp.Ns.Lower (:mod n)) (= :reload-descriptor! (:fun n)) (= 1 (count (:args n))))
             (let [payload (first (:args n)) module (:val payload)]
              (when-not (and (= :lit (:op payload)) (= :module (:op module))) (refuse :invalid-module-carrier))
              (assoc n :args (list (assoc payload :val
                (assoc module :clauses (to-list (map (fn [clause]
                   (cond-> (assoc clause :body (ir/rewrite visit (:body clause)))
                     (:guard clause) (assoc :guard (ir/rewrite visit (:guard clause))))) (:clauses module))))))))
            :else (or (rewrite-call n) n)))]
   (names expression 0)
   ;; Shared ir/rewrite keeps quotes/annotations/patterns inert. Only the two
   ;; exact native compiler carriers above expose literal executable payloads.
   (let [result (ir/rewrite visit expression)]
    {:expression result :changes @changes}))))
