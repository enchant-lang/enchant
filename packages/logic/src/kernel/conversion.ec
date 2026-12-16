(ns logic.kernel.conversion (:require [logic.kernel.memo :as memo] [logic.kernel.level :as level]
                                     [logic.kernel.decimal :as decimal]))

(defn ensure! [ok reason data]
  (when-not ok (throw (ex-info (str "Kernel rejected " reason) (assoc data :reason reason)))))

;; Descend left to right. Capture depends on first use, and only the
;; body of a binder sees the extra index. A frame retains its parent
;; depth even when a child traverses several more binders.
;; Use the same explicit stack for specializing polymorphic terms. A
;; shared node carries both free variables and its own universe arguments.
(defn- rewrite [root initial levels change]
  (loop [t root depth initial stack nil returning false]
    (if returning
      (if-let [[op parent d a b c] stack]
        (case op
          :right (recur b d [:pair parent d a t] false)
          :pair (recur [a b t] d parent true)
          :value (recur a d [:body parent d t b] false)
          :body (recur b (inc d) [:let parent d a t] false)
          :let (recur [:let a b t] d parent true)
          :project (recur [:project a b t] d parent true)
          :shared (let [slots (conj c t) i (count slots)]
                    (if (= i (count b))
                      (recur [:shared (second a) slots (nth a 3)] d parent true)
                      (recur (nth b i) d [:shared parent d a b slots] false))))
        t)
      (let [[op a b c] t]
        (case op
          :var (recur (if (or levels (< a depth)) t (change a depth)) depth stack true)
          :sort (recur (if levels [:sort (levels a)] t) depth stack true)
          :const (recur (if levels [:const a (mapv levels b)] t) depth stack true)
          :metadata (if levels (recur a depth stack false) (recur t depth stack true))
          :pi (recur a depth [:right stack (inc depth) op b] false)
          :lambda (recur a depth [:right stack (inc depth) op b] false)
          :app (recur a depth [:right stack depth op b] false)
          :let (recur a depth [:value stack depth b c] false)
          :project (recur c depth [:project stack depth a b] false)
          :shared (let [node (if levels [:shared a b (mapv levels c)] t)]
                    (if (seq b)
                      (recur (first b) depth [:shared stack depth node b []] false)
                      (recur node depth stack true)))
          (recur t depth stack true))))))

(defn lift [t n]
  (if (zero? n) t (rewrite t 0 nil (fn [i _] [:var (+ i n)]))))

;; Count occurrences in the result before lifting. A value comes from
;; the caller's scope, so count it without substituting into it again.
;; Shared templates stay closed and only their bindings are traversed.
;; A slice contains the argument vector, half-open range and slot order.
;; Measure each non-atomic argument once per slot, then charge that
;; size for every use. The slot order stays fixed for this substitution.
;; Lifting changes indices only. The nested charge has nil bindings, so
;; caller variables cannot trigger another substitution or recursion.
;; With bindings return nil for a closed body, else slot measurements.
;; Without bindings return [size closed?] for this argument.
;; Only indices at or above their binder depth can change when
;; lifting an argument.
(defn- charge [remaining root initial bindings]
  (loop [budget remaining pending [root initial nil] closed? true weights {}]
    (if-let [[t depth tail] pending]
      (do
        (when-not (pos? budget)
          (ensure! false :expansion-budget {:phase :substitution}))
        (let [[op a b c] t n (dec budget)]
          (case op
            :var
            (if bindings
              (let [[args start end forward?] bindings j (- a depth)]
                (if (and (<= 0 j) (< j (- end start)))
                  (let [arg (nth args (if forward? (+ start j) (- (dec end) j)))]
                    (if (case (first arg) (:const :nat :sort :string :var) true false)
                      (recur n tail false weights)
                      (let [cached (get weights j)
                            entry (or cached (charge budget arg 0 nil))
                            size (first entry)]
                        (ensure! (<= size budget) :expansion-budget {:phase :substitution})
                        (recur (- budget size) tail false (if cached weights (assoc weights j entry))))))
                  (recur n tail (and closed? (< j 0)) weights)))
              (recur n tail (and closed? (< a depth)) weights))
            :app (recur n [a depth [b depth tail]] closed? weights)
            :pi (recur n [a depth [b (inc depth) tail]] closed? weights)
            :lambda (recur n [a depth [b (inc depth) tail]] closed? weights)
            :let (recur n [a depth [b depth [c (inc depth) tail]]] closed? weights)
            :project (recur n [c depth tail] closed? weights)
            :shared (do (ensure! (<= (count b) n) :expansion-budget {:phase :substitution})
                        (recur n (reduce (fn [pending v] [v depth pending]) tail b) closed? weights))
            (recur n tail closed? weights))))
      (if bindings (when-not closed? weights) [(- remaining budget) closed?]))))

;; Telescope arguments run from outermost to innermost. Closure bindings
;; are already in slot order and must cover every free index.
;; A closed body still pays for every node. Only the second walk
;; can be skipped. An escaping index needs renumbering even when
;; it refers to a variable outside the substituted range.
(defn- substitute-tree [body args start end forward?]
  (if-let [weights (charge 50000 body 0 [args start end forward?])]
    (let [n (- end start) lifts (atom nil)]
      (rewrite body 0 nil
        (fn [i depth]
          (let [j (- i depth)]
            (cond
              (>= j n) (do (ensure! (not forward?) :invalid-shared-node {})
                           [:var (- i n)])
              :else (let [arg (nth args (if forward? (+ start j) (- (dec end) j)))]
                      (if (or (zero? depth) (second (get weights j)))
                        arg
                        (let [key [j depth]
                              m @lifts]
                          (or (when m (get m key))
                              (let [v (lift arg depth)]
                                (swap! lifts assoc key v)
                                v))))))))))
    body))

(defn- substitute [body args start end forward?]
  (case (first body)
    :sort body
    :const body
    :string body
    :nat body
    :var (let [i (second body)
               n (- end start)]
           (if (< i n)
             (nth args (if forward? (+ start i) (- (dec end) i)))
             (do (ensure! (not forward?) :invalid-shared-node {})
                 [:var (- i n)])))
    (substitute-tree body args start end forward?)))

(declare delayed-substitution)
(defn open
  ([body value] (substitute body [value] 0 1 false))
  ([env body value] (delayed-substitution env body [value] 0 1 false)))

;; Compact free indices into slots, in first-use order. Traversing nested
;; handles visits their argument vectors without expanding their templates.
;; This prevents an unused binder from growing every delayed substitution.
(defn capture [body]
  (let [slots (atom {}) args (atom [])
        compact (rewrite body 0 nil
                  (fn [i depth]
                    (let [index (- i depth)
                          slot (or (get @slots index)
                                   (let [n (count @args)]
                                     (swap! slots assoc index n)
                                     (swap! args conj [:var index])
                                     n))]
                      [:var (+ depth slot)])))]
    [compact @args]))

;; Restrict a variable substitution to its transitive support. Entries
;; refer only to the tail of the context, so one scan from newest to
;; oldest suffices. Preserve local definitions as well as their types.
(defn- dependencies [cache entry]
  (or (memo/lookup cache entry)
      (let [parts (if (= :binding (first entry)) (rest entry) [entry])
            free (mapcat (fn [x] (map second (second (capture x)))) parts)]
        (memo/remember! cache entry (vec free)))))

(defn- renumber [t old new positions]
  (rewrite t 0 nil (fn [i d]
                 (let [j (get positions (+ old (- i d)))]
                   (ensure! (and (some? j) (>= j new)) :scope {:index i})
                   [:var (+ d (- j new))]))))

(defn restrict [cache ctx args]
  (when (and (seq ctx) (vector? args) (every? #(= :var (first %)) args))
    (doseq [[_ i :as arg] args]
      (ensure! (and (vector? arg) (= 2 (count arg)) (int? i) (<= 0 i) (< i (count ctx)))
               :scope {:index i}))
    (let [used (loop [xs ctx i 0 needed (set (map second args))]
                 (if (seq xs)
                   (recur (rest xs) (inc i)
                          (if (contains? needed i)
                            (reduce (fn [s j] (conj s (+ i 1 j))) needed
                                    (dependencies cache (first xs)))
                            needed))
                   needed))]
      (when (< (count used) (count ctx))
        (let [slots (vec (sort used)) positions (zipmap slots (range (count slots)))
              entry (fn [i]
                      (let [x (nth ctx i)
                            remap #(renumber % (inc i) (inc (get positions i)) positions)]
                        (if (= :binding (first x))
                          [:binding (remap (second x)) (remap (nth x 2))]
                          (remap x))))]
          [(mapv entry slots) (mapv #(renumber % 0 0 positions) args) slots])))))

(defn weaken [t slots] (renumber t 0 0 slots))

(defn node-builder
  "Intern open templates within one declaration. Equal templates can
   occur under different binders. Each use retains its own arguments."
  [nodes decl]
  (let [templates (atom {}) signature (select-keys decl [:params :us])]
    (fn [id arity body]
      (let [[template args] (if (zero? arity) [body []] (capture body))
            key (or (get @templates template)
                    (let [k [(:name decl) id]]
                      (swap! templates assoc template k)
                      (swap! nodes assoc k [(count args) template signature])
                      k))]
        [:shared key args (:us decl)]))))

;; A shared proof node is a closure over its free de Bruijn indices.
;; Materialize one layer only. Nested nodes keep delayed substitutions.
(declare instance)
(defn realize [env id bindings levels]
  (let [[arity body decl] (or (get (:nodes env) id)
                              (when-let [table (:redexes env)] (get @table id)))]
    (ensure! (and body (vector? bindings) (= arity (count bindings)))
             :invalid-shared-node {:id id})
    ;; Specialize the template before inserting arguments from the caller.
    (let [template (instance decl levels body)]
      (if (every? (fn [i] (= [:var i] (nth bindings i))) (range arity))
        template
        (delayed-substitution env template bindings 0 arity true)))))

(defn specialize [us t]
  (rewrite t 0 (level/specializer (or us {})) nil))

(defn leaf-specializer
  "Fast leaf specialization for `logic.lean/term`: skips `:var`, `:nat`, `:string`,
   `:sort :zero`, and empty-universe `:const` in O(1) without allocating a level
   budget atom or entering the `rewrite` stack loop."
  [us]
  (let [levels (or us {})]
    (fn [t]
      (let [op (first t)]
        (case op
          :sort (let [u (second t)]
                  (if (= :zero u) t [:sort (level/substitute levels u)]))
          :const (let [ls (nth t 2)]
                   (if (empty? ls)
                     t
                     (let [spec (level/specializer levels)]
                       [:const (second t) (mapv spec ls)])))
          t)))))

(defn instance [d us t]
  (ensure! (= (count (:params d)) (count us)) :universe-arity {:params (:params d) :us us})
  ;; Admission already validated universes and stripped metadata.
  ;; Reusing an identical parameter assignment preserves term sharing.
  (if (or (empty? us) (= us (:us d))) t
    (specialize (zipmap (:params d) us) t)))

(defn apps [f args] (reduce (fn [t x] [:app t x]) f args))
(defn spine [t]
  (loop [f t args '()]
    (if (= :app (first f)) (recur (second f) (cons (nth f 2) args)) [f (vec args)])))

(declare whnf equal? instantiate)

;; For a singleton proposition with no fields the major proof is irrelevant
;; only after its indices agree with those of the canonical constructor.
(defn- k-reduction [env d us args]
  (when-let [ctor (:singleton-proof d)]
    (let [ty (instance ctor (vec (take-last (count (:params ctor)) us)) (:type ctor))
          result (reduce (fn [t a] (open env (nth t 2) a)) ty (take (:parameters d) args))
          actual (drop (:parameters d) (second (spine result)))
          wanted (take (- (:major d) (:prefix d)) (drop (:prefix d) args))]
      ;; Index conversion may consult local types, even when no local
      ;; definitions exist. A result enclosing this step must stay out
      ;; of the context-independent head cache, including a stuck result.
      (when (and (:index-checks env) (not= actual wanted))
        (swap! (:index-checks env) inc))
      (when (and (= (count actual) (count wanted)) (every? true? (map #(equal? env %1 %2) actual wanted)))
        (get (:rules d) (:name ctor))))))
(defn- iota [env d us args major]
  (let [i (:major d)]
    (when (< i (count args))
      (let [[[op ctor] fields] (spine major)
            [family sole size] (:structure d)
            direct (when (= op :const) (get (:rules d) ctor))
            rule (or direct (get (:rules d) sole) (k-reduction env d us args))]
        (when rule
          (let [[arity body] rule
                xs (concat (take (:prefix d) args)
                           (if direct (drop (:parameters d) fields)
                             (when sole (map (fn [j] [:project family j (nth args i)]) (range size)))))
                extra (drop (inc i) args)]
            ;; A partially applied constructor cannot borrow a parameter
            ;; or field from the eliminator's trailing arguments.
            (when (and (or (not direct) (<= (:parameters d) (count fields)))
                       (= arity (count xs)))
              (apps (instantiate env (instance d us body) (vec xs) 0 arity) extra))))))))

;; Recognize concrete numerals without expanding millions of successors.
(defn- predecessor [s]
  (loop [i (dec (count s)) trailing ""]
    (let [digit (parse-long (subs s i (inc i)))]
      (if (zero? digit) (recur (dec i) (str "9" trailing))
        (str (subs s 0 i) (if (and (zero? i) (= 1 digit) (seq trailing)) "" (str (dec digit))) trailing)))))

;; Promote a suffix before it can overflow a host word. The bounded
;; decimal operations return nil on overflow, leaving ordinary reduction.
(defn- add-offset [x y]
  (if (and (int? x) (int? y))
    (let [n (+ x y)] (if (<= n 999999999999) n (str n)))
    (decimal/calculate "add" x y)))

(defn- subtract-offset [x y]
  (if (and (int? x) (int? y)) (- x y)
    (decimal/calculate "sub" x y)))

(defn- offset-less? [x y]
  (if (and (int? x) (int? y)) (< x y) (decimal/less? x y)))

(defn- literal-value [term]
  (let [s (second term)]
    (if (<= (count s) 12) (parse-long s) s)))

;; Keep a certified addition on a neutral base compact. A concrete
;; suffix represents that many applications of Nat.succ to the base.
(defn- offset [env value]
  (loop [v value acc 0]
    (cond
      (= :nat (first v))
      (when-let [n (add-offset acc (literal-value v))] [nil n])
      (and (= :app (first v)) (= :app (first (second v)))
           (= [:const ["Nat" "add"] []] (second (second v)))
           (contains? (:arithmetic env) ["Nat" "add"])
           (= :nat (first (nth v 2))))
      (when-let [n (add-offset acc (literal-value (nth v 2)))]
        (recur (nth (second v) 2) n))
      :else
      (let [[head args] (spine (whnf env v))]
        (cond
          (= head [:const ["Nat" "zero"] []]) [nil acc]
          (and (= head [:const ["Nat" "succ"] []]) (= 1 (count args)))
          (when-let [n (add-offset acc 1)] (recur (first args) n))
          :else [v acc])))))

(defn- plus [base n]
  (if (or (= n 0) (= n "0")) base (apps [:const ["Nat" "add"] []] [base [:nat (str n)]])))

(defn- bounded-product [a b]
  (if (= a 0) 0 (when (and (not= a 0) (<= b (quot 1000000000000 a))) (* a b))))

(defn- closed [env t]
  (when-let [[base n] (offset env t)] (when-not base n)))

;; A positive divisor decreases the dividend at least once per
;; recursive step. With fuel greater than x the zero-fuel case is
;; unreachable. Leave open, short-fuel and zero-divisor calls alone.
(defn- divide [env name args]
  (when (and (= 3 (count name)) (= 5 (count args)) (contains? (:arithmetic env) name))
    (when-let [y (closed env (first args))]
      (when (or (string? y) (pos? y))
        (when-let [x (closed env (nth args 3))]
          (when-let [fuel (closed env (nth args 2))]
            (let [quotient? (= name ["Nat" "div" "go"])]
              (if (or (string? x) (string? y) (string? fuel))
                (when (decimal/less? x fuel)
                  (when-let [n (decimal/calculate (if quotient? "div" "mod") x y)] [:nat n]))
                (when (< x fuel)
                  [:nat (str (if quotient? (quot x y) (mod x y)))])))))))))

(defn- small-result [op x y]
  (if (case op ("beq" "ble") true false)
    (let [yes (if (= op "ble") (<= x y) (= x y))]
      [:const ["Bool" (if yes "true" "false")] []])
    (when-let [result
               (case op
                 "add" (when (<= (+ x y) 1000000000000) (+ x y))
                 "sub" (max 0 (- x y))
                 "mul" (bounded-product x y)
                 "pow" (when (<= y 64)
                         (reduce (fn [z _] (when z (bounded-product z x))) 1 (range y))))]
      [:nat (str result)])))

;; Only certified closed operations enter the decimal path. The word
;; path stays cheap for small inputs. Overflow or a large literal can
;; use bounded decimal arithmetic without a floating-point conversion.
(defn- closed-result [op x y]
  (or (when (and (int? x) (int? y)) (small-result op x y))
      (if (case op ("beq" "ble") true false)
        (let [yes (if (= op "ble") (not (decimal/less? y x)) (= (str x) (str y)))]
          [:const ["Bool" (if yes "true" "false")] []])
        (when-let [n (decimal/calculate op x y)] [:nat n]))))

;; Avoid expanding thousands of predecessor calls on an unknown value.
;; With a concrete RHS we can strip the entire smaller successor suffix.
;; With a neutral RHS even simultaneous cancellation need not hold by
;; conversion. Preserve both sides and retry ordinary unfolding in equal?.
(defn- compact-difference [base x other y]
  (let [lhs (if other (if base (plus base x) [:nat (str x)]) base)
        rhs (if other (plus other y) [:nat (str (subtract-offset y x))])]
    [:stuck (apps [:const ["Nat" "sub"] []] [lhs rhs])]))

(defn- addition [env lhs rhs]
  ;; Addition recurses on its right operand. Looking through the left
  ;; operand first recursively forces every preceding addition of an
  ;; open multiplication. Preserve it until a consumer needs the tail.
  (when-let [y (closed env rhs)]
    ;; An overloaded numeral on the left can hide a closed sum.
    ;; The head is only a scheduling hint. Reduce the actual instance
    ;; before trusting a value, including for a user-defined OfNat.
    (or (when (or (= :nat (first lhs)) (= lhs [:const ["Nat" "zero"] []]) (string? y)
                  (and (> y 32) (= :app (first lhs))
                       (= [:const ["OfNat" "ofNat"] [:zero]] (first (spine lhs)))))
          (when-let [x (closed env lhs)] (closed-result "add" x y)))
        (if (or (= y 0) (= y "0")) lhs
          [:app [:const ["Nat" "succ"] []] (plus lhs (subtract-offset y 1))]))))

(defn- calculate [env name args]
  (when (and (contains? (:arithmetic env) name) (= 2 (count name) (count args)))
    (let [op (second name) [lhs rhs] args]
      (if (= op "add")
        (addition env lhs rhs)
        (when-let [[base x] (offset env lhs)]
          (when (or (nil? base) (= "sub" op))
            (when-let [[other y] (offset env rhs)]
              (cond
                (and (nil? other) (nil? base)) (closed-result op x y)
                (not (and (= op "sub") (contains? (:arithmetic env) ["Nat" "add"]))) nil
                ;; pred (succ t) cancels one step. Only a concrete
                ;; right operand licenses iterating this equation.
                (and (nil? other) (not (offset-less? x y)))
                (plus base (subtract-offset x y))
                (and (not (:expand-open env)) (offset-less? 32 y))
                (compact-difference base x other y)))))))))

(defn string-term [s]
  (let [char [:const ["Char"] []]
        nil-list [:app [:const ["List" "nil"] [:zero]] char]
        add (fn [xs code]
              (apps [:const ["List" "cons"] [:zero]]
                    [char [:app [:const ["Char" "ofNat"] []] [:nat (str code)]] xs]))]
    [:app [:const ["String" "ofList"] []]
     (reduce add nil-list (reverse (String/to_charlist s)))]))

(defn instantiate
  "Open a telescope body under arguments [start,end) simultaneously.
   All arguments are in the caller context and never rewrite one another.
   With a judgment, oversized substitutions may retain local handles."
  ([body args start end]
   (if (= start end) body (substitute body args start end false)))
  ([env body args start end]
   (delayed-substitution env body args start end false)))

;; A recursor step can duplicate its motive and branches before reducing
;; the recursive call. Keep those arguments in this judgment only. Their
;; levels are already instantiated and only free local variables travel
;; with each use. Imported template IDs always start with a Lean name.
(defn- suspend [table rev arg]
  (if (case (first arg) (:const :nat :sort :string :var) true false) arg
    (do
      (charge 50000 arg 0 nil)
      (let [[body slots] (capture arg)
            entry [(count slots) body {:params [] :us []}]
            ;; O(1) reverse-map dedup when `:redexes-rev` is present, else linear fallback.
            known (if rev
                    (get @rev entry)
                    (some (fn [[id stored]] (when (= entry stored) id)) @table))
            id (or known [:beta (count @table)])]
        (when-not known
          (ensure! (< (second id) 64) :expansion-budget {:phase :beta-storage})
          (swap! table assoc id entry)
          (when rev (swap! rev assoc entry id)))
        [:shared id slots []]))))

;; Opening a shared node can duplicate an argument just like opening
;; a lambda. Preserve the slot order on both attempts. A retry can
;; only replace the caller's arguments by judgment-local handles.
(defn- delayed-substitution [env body args start end forward?]
  (if (= start end) body
    (try (substitute body args start end forward?)
         (catch Exception e
           (let [table (:redexes env)
                 rev (:redexes-rev env)]
             (if (and table (= :expansion-budget (:reason (ex-data e))))
               ;; The failed charge may have stopped before visiting the
               ;; whole body. Bound that scan independently, then suspend
               ;; only referenced slots in their original argument order.
               (let [_ (charge 50000 body 0 nil)
                     used (set (map second (second (capture body))))
                     slots (mapv (fn [i]
                                   (let [v (nth args i)
                                         j (if forward? (- i start) (- (dec end) i))]
                                     (if (contains? used j) (suspend table rev v) v)))
                                 (range start end))]
                 (substitute body slots 0 (count slots) forward?))
               (throw e)))))))

;; The telescope shape is independent of universe arguments. Only
;; specialize the part that survives, before inserting any caller terms.
(defn- apply-body [env head args project? decl us]
  (loop [body head n 0]
    (if (and (< n (count args)) (= :lambda (first body)))
      (recur (nth body 2) (inc n))
      (let [result (instantiate env (if decl (instance decl us body) body) args 0 n)]
        (cond
          (= n (count args)) result
          ;; A projector can leave the selected function's arguments
          ;; untouched while forcing its receiver. On a neutral receiver
          ;; rebuild the instantiated projection, never the original call.
          (and project? (= :project (first result)))
          (let [[_ name index value] result]
            [:force value :project (get (:defs env) name) (subvec args n (count args)) index result])
          :else (apps result (drop n args)))))))

(defn- beta [env head args project?] (apply-body env head args project? nil nil))

(defn- branch-template [rec us args ctor [arity rule]]
  ;; The constructor fields are fresh variables inside the wrapper
  ;; telescope. Lift all references to the original parameters.
  (let [n (- arity (:prefix rec))]
    (ensure! (<= 0 n 8) :dispatch-limit {})
    (let [fields (mapv (fn [i] [:var (- (dec n) i)]) (range n))
          values (into (mapv #(lift % n) (take (:prefix rec) args)) fields)
          body (instantiate (instance rec us rule) values 0 arity)
          [head xs] (spine body)
          reduced (if (and (seq xs) (= :lambda (first head)))
                    (beta {} head xs false) body)]
      (charge 512 reduced 0 nil)
      [ctor [n reduced]])))

;; Only compile already checked transparent wrappers ending exactly
;; at the major argument of a reconstructed multi-constructor recursor.
;; The result contains the wrapper arity, position of its major, number
;; of constructor parameters and a table indexed by constructor name.
;; Any size cutoff here leaves ordinary delta and iota reduction intact.
(defn compile-cases [env body]
  (loop [t body n 0]
    (cond
      (> n 12) nil
      (= :lambda (first t)) (recur (nth t 2) (inc n))
      (and (pos? n) (= :app (first t)))
      (let [[[op name us] args] (spine t)
            rec (when (= :const op) (get (:defs env) name))]
        (when (and (= :rec (:kind rec))
                   (not (:structure rec)) (not (:singleton-proof rec))
                   (= (inc (:major rec)) (count args))
                   (<= 2 (count (:rules rec)) 8) (= :var (first (peek args)))
                   (<= 0 (second (peek args)) (dec n)))
          (try
            (charge 512 t 0 nil)
            (let [rules (into {} (map (fn [[ctor r]] (branch-template rec us args ctor r))
                                      (:rules rec)))]
              [n (- (dec n) (second (peek args))) (:parameters rec) rules])
            (catch Exception e
              (when-not (case (:reason (ex-data e)) (:dispatch-limit :expansion-budget :universe-budget) true false) (throw e))
              nil))))
      :else nil)))

(defn- dispatch [env d us args major]
  (let [[n _ skip rules] (:dispatch d)
        [[op ctor] fields] (spine major)]
    (when (= op :const)
      (when-let [[k body] (get rules ctor)]
        (when (= (+ skip k) (count fields))
          (let [values (into (subvec args 0 n) (drop skip fields))
                result (instantiate env (instance d us body) values 0 (+ n k))]
            (apps result (drop n args))))))))

;; A compiled call with no matching constructor is stuck after delta
;; and beta. Restore that application with the original major. K and
;; structure reduction are excluded when the table is constructed.
(defn- residual [env frame parent]
  (let [[_ _ tag d args us projection] frame]
    (case tag
      :project (if projection (apps projection args) parent)
      :dispatch (beta env (instance d us (:body d)) args false)
      parent)))

(defn- local-value [env i]
  (when-let [ctx (:ctx env)]
    (when (< i (count ctx))
      (let [entry (nth ctx i)]
        (when (= :binding (first entry)) (nth entry 2))))))

;; Compact values and source literals need the same constructors.
(defn natural-literals? [env]
  (let [nat [:const ["Nat"] []]
        z (get (:defs env) ["Nat" "zero"])
        s (get (:defs env) ["Nat" "succ"])]
    (and (= :ctor (:kind z) (:kind s)) (= nat (:type z)) (= [:pi nat nat] (:type s)))))

;; A let-bound natural may feed another division or occur on both
;; sides of an addition. Check the actual uses before forcing the value.
;; An inconclusive bounded scan leaves ordinary substitution in place.
(defn- used-at-least? [body required]
  (loop [todo [body 0 nil] need required left 50000]
    (cond
      (zero? need) true
      (or (nil? todo) (zero? left)) false
      :else
      (let [[[op a b c] depth tail] todo n (dec left)]
        (case op
          :var (recur tail (if (= a depth) (dec need) need) n)
          :app (recur [b depth [a depth tail]] need n)
          :pi (recur [b (inc depth) [a depth tail]] need n)
          :lambda (recur [b (inc depth) [a depth tail]] need n)
          :let (recur [c (inc depth) [b depth [a depth tail]]] need n)
          :project (recur [c depth tail] need n)
          :shared (if (<= (count b) n)
                    (recur (reduce (fn [xs t] [t depth xs]) tail b) need n) false)
          (recur tail need n))))))

(defn- share-value? [env type value body]
  (when (and (= type [:const ["Nat"] []]) (= :app (first value)) (natural-literals? env))
    (let [[op name] (first (spine value))]
      (cond
        (= :lambda op) (used-at-least? body 2)
        (and (= :const op) (= ["HDiv" "hDiv"] name)) (used-at-least? body 1)
        :else false))))

(defn- head-step [env t]
  (when-not (pos? (swap! (:fuel env) dec))
    (throw (ex-info "Reduction budget"
                    {:reason :reduction-budget
                     :cache-entries {:inference (memo/entries (:inferred env))
                                     :equations (memo/entries (:equations env))
                                     :heads (memo/entries (:heads env))}})))
  (when (and (:congruence-stop env) (< @(:fuel env) (:congruence-stop env)))
    (throw (ex-info "Unfold" {:reason :congruence-stop})))
  (let [[[op a b c :as head] args] (spine t)]
    (case op
      :var (when-let [value (local-value env a)] (apps (lift value (inc a)) args))
      :shared (apps (realize env a b c) args)
      :string (string-term a)
      :nat (if (= "0" a) [:const ["Nat" "zero"] []]
             [:app [:const ["Nat" "succ"] []] [:nat (predecessor a)]])
      :lambda (when (seq args) (beta env head args true))
      :let (if (share-value? env a b c)
             [:force b :nat-let c args b]
             (apps (open env c b) args))
      :const (let [d (get (:defs env) a)]
               (case (:kind d)
                 ;; Apply supplied arguments directly to a transparent
                 ;; lambda telescope before rebuilding the residual spine.
                 :def (or (calculate env a args) (divide env a args)
                          (when-let [[n i] (:dispatch d)]
                            (when (<= n (count args)) [:force (nth args i) :dispatch d args b]))
                          (apply-body env (:body d) args true d b))
                 :quot (let [i (get {["Quot" "lift"] 5 ["Quot" "ind"] 4} a)]
                         (when (and i (< i (count args)))
                           [:force (nth args i) :quot i args]))
                 :rec (let [i (:major d)]
                        (when (< i (count args)) [:force (nth args i) :rec d args b]))
                 nil))
      :project [:force c :project (get (:defs env) a) args b]
      nil)))

(defn- resume-head [env [_ _ op info args b] major]
  (case op
    ;; Divisions and lambda applications only select the evaluation order.
    ;; Compact the value only after ordinary reduction proves a numeral.
    :nat-let (apps (open env info (if-let [v (closed env major)] [:nat (str v)] b)) args)
    :dispatch (dispatch env info b args major)
    :rec (iota env info b args major)
    :quot (let [[[k ctor] fields] (spine major)]
            (when (and (= :const k) (= ctor ["Quot" "mk"]))
              (apps (nth args 3) (cons (nth fields 2) (drop (inc info) args)))))
    :project (let [[[k name] fields] (spine major)]
               (when (and (= k :const) (= name (:projection-ctor info)))
                 (beta env (nth fields (+ (:parameters info) b)) args false)))))

;; Neutral applications already have a weak head form. In particular,
;; hashing a large dependent type just to rediscover the same inductive
;; head can cost more than comparing its arguments.
(defn- normal-head? [env term]
  (loop [head term applied false]
    (case (first head)
      :app (recur (second head) true)
      :var (nil? (local-value env (second head)))
      :sort true
      :pi true
      :lambda (not applied)
      :const (not (case (:kind (get (:defs env) (second head))) (:def :quot :rec) true false))
      false)))

(defn in-scope [env ctx]
  (if-let [cache (:inferred env)]
    (assoc env :ctx ctx :scope-id (memo/scope! cache ctx))
    (assoc env :ctx ctx)))

(defn- under [env domain]
  (in-scope env (cons domain (:ctx env))))

;; A term is independent of the caller when every local reference
;; is bound inside it. Only binder bodies gain an index. Template
;; arguments carry all free references, including delayed substitutions.
;; Stop at the scan limit and retain the original scope on uncertainty.
(defn- closed-terms? [terms budget]
  (loop [todo terms depth 0 pending nil remaining budget]
    (cond
      (empty? todo) (if pending
                      (recur (first pending) (second pending) (nth pending 2) remaining)
                      true)
      (zero? remaining) false
      :else
      (let [[op x y z] (peek todo) tail (pop todo) left (dec remaining)]
        (case op
          :app (recur (conj (conj tail x) y) depth pending left)
          :project (recur (conj tail z) depth pending left)
          :shared (if (and (vector? y) (<= (count y) left))
                    (recur (into tail y) depth pending left) false)
          :lambda (recur [y] (inc depth) [(conj tail x) depth pending] left)
          :pi (recur [y] (inc depth) [(conj tail x) depth pending] left)
          :let (recur [z] (inc depth) [(conj (conj tail x) y) depth pending] left)
          :var (if (and (int? x) (<= 0 x) (< x depth))
                 (recur tail depth pending left) false)
          (if (case op (:const :nat :sort :string) true false)
            (recur tail depth pending left) false))))))

(defn whnf [env term]
  ;; Descending into a major premise suspends the eliminator. Resume
  ;; with the same scope, cache key and fuel. A stuck eliminator returns
  ;; the eliminator with its unreduced major and extra arguments.
  ;; Only local definitions can reduce a variable. With assumptions
  ;; alone, the very same indices are neutral regardless of their types.
  ;; Inference and typed conversion still require the full scope.
  ;; Every enclosing reduction sees the same counter. Never publish
  ;; its result if a nested index comparison could have read types.
  (let [cache (:heads env)
        checks (when cache (or (:index-checks env) (atom 0)))
        before (when checks @checks)
        env (if (and checks (not (:index-checks env))) (assoc env :index-checks checks) env)
        scope (when (and cache (some #(= :binding (first %)) (:ctx env)))
                (or (:scope-id env) (:ctx env)))]
    (loop [t term key nil mode :enter pending nil]
      (case mode
        :enter (if (normal-head? env t)
                 (recur t nil :return pending)
                 (let [k (when cache [(if (and scope (not (closed-terms? [t] 96))) scope :neutral) t])]
                   (if-let [hit (when cache (memo/promote! cache k))]
                     (recur hit nil :return pending)
                     (recur t k :step pending))))
        :step (let [result (head-step env t)]
                (cond
                  (nil? result) (recur t key :return pending)
                  (= :stuck (first result)) (recur (second result) key :return pending)
                  (= :force (first result))
                  (recur (second result) nil :enter (cons [t key result] pending))
                  :else (recur result key :step pending)))
        :return (do
                  (when (and key (= before @checks)) (memo/remember! cache key t))
                  (if-let [[parent k frame] (first pending)]
                    (if-let [next-t (resume-head env frame t)]
                      (recur next-t k :step (rest pending))
                      (recur (residual env frame parent) k :return (rest pending)))
                    t))))))

(declare equal?)
(defn- congruent? [env lhs rhs]
  (let [[op a b c] lhs [op2 x y z] rhs]
    (and (= op op2)
         (case op
           :sort (level/equivalent? a x)
           :const (and (= a x) (= (count b) (count y))
                       (every? true? (map level/equivalent? b y)))
           :pi (and (equal? env a x) (equal? (under env a) b y))
           :lambda (and (equal? env a x) (equal? (under env a) b y))
           :project (and (= a x) (= b y) (equal? env c z))
           :app (and (equal? env a x) (equal? env b y))
           false))))

;; A structure with no fields has a unique inhabitant even when
;; neither expression exposes a constructor. Use only the kernel's
;; reconstructed structure metadata and require full application.
(defn- fieldless? [env ty]
  (let [[[op name] args] (spine (whnf env ty))
        d (when (= op :const) (get (:defs env) name))
        ctor (:single d)]
    (and ctor (= (:parameters d) (count args))
         (= 0 (:fields (get (:defs env) ctor))))))

;; Proof irrelevance and fieldless structure eta both require that
;; the inferred types agree, including all their parameters.
(defn- irrelevant? [env a b]
  (when-let [infer (:infer env)]
    (let [ctx (:ctx env) ty (infer env ctx a) sort (whnf env (infer env ctx ty))]
      (and (= :sort (first sort))
           (or (level/equivalent? (second sort) :zero) (fieldless? env ty))
           (equal? env ty (infer env ctx b))))))

;; A fully applied structure constructor can be compared field by field
;; with a neutral value of the same instantiated structure type.
(defn- structure-eta? [env x y]
  (when-let [infer (:infer env)]
    (let [[[op name] args] (spine x)
          ctor (when (= op :const) (get (:defs env) name))
          owner (:owner ctor)
          info (when owner (get (:defs env) owner))]
      (and info (= name (:single info))
           (= (count args) (+ (:parameters info) (:fields ctor)))
           (not= [:const name] (vec (take 2 (first (spine y)))))
           (equal? env (infer env (:ctx env) x) (infer env (:ctx env) y))
           (every? (fn [i] (equal? env (nth args (+ (:parameters info) i))
                                  [:project owner i y])) (range (:fields ctor)))))))

;; Comparing partial applications can expose functions with different
;; domains before their enclosing applications unfold. Eta expansion is
;; valid only when the fresh argument has the other function's domain.
(defn- function-eta? [env lam other]
  (when (and (= :lambda (first lam)) (not= :lambda (first other)))
    (when-let [infer (:infer env)]
      (let [[op domain] (whnf env (infer env (:ctx env) other))]
        (and (= op :pi) (equal? env (second lam) domain)
             (equal? (under env domain)
                     (nth lam 2) [:app (lift other 1) [:var 0]]))))))

(defn- compact-sub? [t]
  (and (= :app (first t)) (= :app (first (second t)))
       (= [:const ["Nat" "sub"] []] (second (second t)))))

(defn- congruence-allowance [remaining levels a b]
  ;; A common argument such as a vector of unknown values may cost
  ;; much more to force than comparing the preceding coefficients.
  ;; Keep the short cutoff on universe-polymorphic calls, where
  ;; discarded functor and instance arguments can dominate the cost.
  (if (and (>= remaining 8192) (empty? levels) (= :app (first (second a)))
           (= :app (first (nth a 2))) (= (nth a 2) (nth b 2)))
    4096 256))

;; For identical heads, compare corresponding arguments directly.
;; Asking for conversion of every partial application can unfold the
;; same function at every prefix. A mismatch still lets the caller
;; reduce both complete terms, including functions that erase inputs.
(defn- congruent-args? [env xs ys]
  (and (= (count xs) (count ys))
       (loop [i 0]
         (cond
           (= (count xs) i) true
           (equal? env (nth xs i) (nth ys i)) (recur (inc i))
           :else false))))

;; Give nested calls a single cutoff. On expiry continue with ordinary
;; weak-head conversion. Every step counts against the original fuel.
(defn- try-congruence? [env a b [op k levels] xs ys]
  (if (and (:fuel env) (not (:congruence-stop env)) (= op :const) (= :def (:kind (get (:defs env) k))))
    (let [remaining @(:fuel env)
          stop (- remaining (congruence-allowance remaining levels a b))]
      (try (congruent-args? (assoc env :congruence-stop stop) xs ys)
           (catch Exception e
             (if (= :congruence-stop (:reason (ex-data e))) false (throw e)))))
    (congruent-args? env xs ys)))

(defn- align [env term target]
  ;; A wrapper can expose the other application in a single delta step.
  ;; Check the template first, before opening its binders. Only the
  ;; instantiated result can witness conversion.
  (let [[[op name] args] (spine term)
        d (when (= :const op) (get (:defs env) name))]
    (when (= :def (:kind d))
      (loop [body (:body d) n (count args)]
        (if (and (pos? n) (= :lambda (first body)))
          (recur (nth body 2) (dec n))
          (when (and (= :app (first body)) (= target (first (spine body))))
            (let [x (head-step env term)]
              (when (and (= :app (first x)) (= target (first (spine x)))) x))))))))

(defn- aligned? [env a b]
  ;; Open at most one shared application. Never follow a chain of
  ;; handles or start a fresh speculative budget inside congruence.
  (when (and (:fuel env) (not (:congruence-stop env))
             (or (and (= :app (first a)) (= :shared (first b)))
                 (and (= :app (first b)) (= :shared (first a)))
                 (and (= :app (first a)) (= :app (first b)))))
    (try
      (let [local (assoc env :congruence-stop (- @(:fuel env) 1024))
            x (if (= :shared (first a)) (head-step local a) a)
            y (if (= :shared (first b)) (head-step local b) b)
            lhs (when (= :app (first x)) (first (spine x)))
            rhs (when (= :app (first y)) (first (spine y)))]
        (when (and (= :const (first lhs)) (= :const (first rhs)))
          (if (= lhs rhs)
            (congruent? local x y)
            (if-let [u (align local x rhs)]
              (congruent? local u y)
              (when-let [v (align local y lhs)]
                (congruent? local x v))))))
      (catch Exception e
        (if (= :congruence-stop (:reason (ex-data e))) false (throw e))))))

(defn- compare-terms [env a b]
  (cond
    (and (= :nat (first a)) (= :nat (first b))) false
    :else
    (let [cache (:equations env)
          constants? (and cache (= :const (first a) (first b))
                          (= :def (:kind (get (:defs env) (second a))))
                          (= :def (:kind (get (:defs env) (second b)))))
          handles? (and cache (= :shared (first a) (first b)))
          key (cond
                ;; Either template may be open. Keep successes under the
                ;; exact context, including local values and their types.
                handles? [:handles (:ctx env) (some? (:infer env)) (:expand-open env) a b]
                (or constants? (and cache (or (= :app (first a)) (= :app (first b))))) [a b])]
      (or (and key (memo/lookup cache key))
          (let [before (when key @(:fuel env))
                apps? (and (= :app (first a)) (= :app (first b)))
                [f xs] (when apps? (spine a))
                [g ys] (when apps? (spine b))
                tried (and apps? (= f g))
                ok (or (and tried (try-congruence? env a b f xs ys))
                       (and (not tried) (aligned? env a b))
                       (let [x (whnf env a) y (whnf env b)]
                         ;; Avoid repeating a failed comparison of unchanged heads.
                         (or (identical? x y) (= x y)
                             (and (not (and tried (= x a) (= y b))) (congruent? env x y))
                             (function-eta? env x y) (function-eta? env y x)
                             (structure-eta? env x y) (structure-eta? env y x)
                             (irrelevant? env x y)
                             (and (not (:expand-open env)) (or (compact-sub? x) (compact-sub? y))
                                  (equal? (assoc env :expand-open true :heads (atom {})) x y)))))]
            (when (and ok key (or handles? constants? (and (> (- before @(:fuel env)) 40) (closed-terms? [a b] 512))))
              (memo/remember! cache key true))
            ok)))))

(defn- request! [calls limit]
  (let [n (swap! calls inc)]
    (when (and limit (> n limit))
      (throw (ex-info "Conversion request budget"
                      {:reason :comparison-budget :phase :conversion :requests n})))
    n))

(defn equal? [env a b]
  ;; Cached heads can hide a large comparison tree from the reduction
  ;; counter. Remember completed comparisons in this judgment only.
  ;; Both verdicts require the exact local context and conversion mode.
  ;; Charge every lookup, including a syntactic match or a cached hit.
  (let [calls (:comparisons env)
        before (when calls (request! calls (:comparison-limit env)))]
    (cond
      (or (identical? a b) (= a b)) true
      (not (and calls (:verdicts env))) (compare-terms env a b)
      :else
      (let [cache (:verdicts env)
            key [(:ctx env) (some? (:infer env)) (:expand-open env) a b]]
        (if-let [result (memo/lookup cache key)]
          (= :equal result)
          (let [ok (compare-terms env a b)]
            (when (> (- @calls before) 4)
              (memo/remember! cache key (if ok :equal :different)))
            ok))))))

;; Certify the defining equations on fresh variables before using the
;; bounded host arithmetic operations for closed numerals.
(defn enable-arithmetic [env name]
  (let [op (second name) z [:const ["Nat" "zero"] []]
        s (fn [x] [:app [:const ["Nat" "succ"] []] x])
        x [:var 0] y [:var 1] f (fn [a b] (apps [:const name []] [a b]))
        nat [:const ["Nat"] []] result (if (case op ("beq" "ble") true false) [:const ["Bool"] []] nat)
        recurrence (fn [base step]
                     (and (equal? env (f x z) base) (equal? env (f x (s y)) step)))]
    ;; A valid prelude can assign these names to unrelated definitions.
    ;; Probe the equations only for the monomorphic constructor language.
    (if (and (= :def (:kind (get (:defs env) name)))
             (empty? (:params (get (:defs env) name)))
             (= [:pi nat [:pi nat result]] (:type (get (:defs env) name)))
             (natural-literals? env)
             (or (= nat result)
                 (every? (fn [k]
                           (let [ctor (get (:defs env) ["Bool" k])]
                             (and (= :ctor (:kind ctor)) (= result (:type ctor)))))
                         ["false" "true"]))
             (case op
               "ble" (and (equal? env (f z y) [:const ["Bool" "true"] []])
                          (equal? env (f (s x) z) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) (s y)) (f x y)))
               "beq" (and (equal? env (f z z) [:const ["Bool" "true"] []])
                          (equal? env (f z (s y)) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) z) [:const ["Bool" "false"] []])
                          (equal? env (f (s x) (s y)) (f x y)))
               "sub" (let [pred (fn [v] [:app [:const ["Nat" "pred"] []] v])]
                       (and (empty? (:params (get (:defs env) ["Nat" "pred"])))
                            (= [:pi nat nat] (:type (get (:defs env) ["Nat" "pred"])))
                            (equal? env (pred z) z)
                            (equal? env (pred (s x)) x)
                            (recurrence x (pred (f x y)))))
               "add" (recurrence x (s (f x y)))
               "mul" (and (contains? (:arithmetic env) ["Nat" "add"])
                          (recurrence z (apps [:const ["Nat" "add"] []] [(f x y) x])))
               "pow" (and (contains? (:arithmetic env) ["Nat" "mul"])
                          (recurrence (s z) (apps [:const ["Nat" "mul"] []] [(f x y) x])))))
      (update env :arithmetic conj name) env)))
