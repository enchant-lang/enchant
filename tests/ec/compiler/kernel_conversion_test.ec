(ns test.ec.compiler.kernel-conversion
  (:require [logic.kernel :as kernel] [logic.lean :as lean]
            [logic.kernel.conversion :as conversion] [logic.kernel.memo :as memo]
            [logic.kernel.decimal :as decimal]
            [logic.kernel.typing :as typing] [logic.kernel.level :as level]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(defn fixture [name]
  (lean/decode (File/read! (str "tests/fixtures/lean/" name ".ndjson"))))

(defn checked [g policy n axioms]
  (let [result (kernel/replay g policy)]
    (check "checked declarations" [:checked n axioms]
           [(:status result) (:checked result) (set (:axioms result))])))

(defn change-node [proof id field value]
  (let [row (first (keep-indexed #(when (= id (get %2 "ie")) %1) (:records proof)))]
    (assoc-in proof (into [:records row] field) value)))

(def prop [:sort :zero])

;; Keep enough information to investigate a failed inventory without
;; emitting an unbounded term or changing the status of dependents.
(let [events (atom [])
      report (kernel/audit-file "tests/fixtures/lean/reverse.ndjson" kernel/propext 1
                                #(swap! events conj %))
      event (first (filter #(= ["List" "below"] (:name %)) @events))]
  (check "resource failure is unverified" :unverified (:status report))
  (check "budget diagnostic" [:failed :reduction-budget 1]
         (mapv #(get event %) [:status :reason :group-steps]))
  (check "working set recorded" true (pos? (get-in event [:cache-entries :inference])))
  (check "closed comparison count reported" 0 (get-in event [:cache-entries :equations]))
  (check "omit failing term" nil (:term event)))

;; Traversal visits shared nodes once in left-to-right postorder.
;; Compute a height without ever building the expanded expression.
(let [g {:terms (reduce (fn [xs i] (conj xs [:app i i])) [prop] (range 512))}
      visits (atom 0)
      height (lean/term-reader g (fn [_ _ children _]
                                   (swap! visits inc)
                                   (inc (reduce max 0 children))))
      reject (fn [graph id] (try (lean/term graph id) nil
                                 (catch Exception e (:reason (ex-data e)))))]
  (check "deep indexed DAG" 513 (height 512))
  (check "reuse root in same graph" 257 (height 256))
  (check "one visit per expression" 513 @visits)
  (check "cyclic hand-built graph" :reference (reject {:terms [[:app 0 0]]} 0))
  (check "forward edge" :reference (reject {:terms [[:app 1 1] prop]} 0))
  (check "raw depth still bounded" :depth-budget
         (reject {:terms (reduce (fn [xs i] (conj xs [:lambda 0 i])) [prop] (range 256))} 256)))

(let [bind (fn [op body] (reduce (fn [x _] [op prop x]) body (range 150)))
      goal (bind :pi prop)]
  (check "long binder prefix" :checked (:status (kernel/check goal (bind :lambda [:var 149]))))
  (check "scope at end of long prefix" :scope (:reason (kernel/check goal (bind :lambda [:var 150]))))
  (check "malformed inner lambda" :term-shape (:reason (kernel/check goal (bind :lambda [:lambda prop]))))
  (check "malformed inner product" :term-shape
         (:reason (kernel/check (bind :pi [:pi prop]) (bind :lambda [:var 0])))))

;; Charge 24,999 nodes twice plus the application and projection. Both
;; copies are the same object. The last unit of fuel must remain usable.
(let [pair (fn [x y] [:app x y])
      tree (fn [n] (nth (iterate #(pair % %) [:var 0]) n))
      ;; 12,500 leaves decomposed into complete binary subtrees.
      arg (reduce pair (map tree [13 12 7 6 4 2]))
      body [:project ["P"] 0 (pair [:var 0] [:var 0])]
      bigger [:project ["P"] 0 body]]
  (check "substitution at 50000" [:project ["P"] 0 (pair arg arg)] (conversion/open body arg))
  (check "substitution at 50001" :expansion-budget
         (try (conversion/open bigger arg) :accepted
              (catch Exception e (:reason (ex-data e))))))

;; Force nested projections without spending the host call stack. A
;; neutral major must restore each original projection unchanged.
(let [box ["Box"] ctor [:const ["Box" "mk"] []] inner [:var 0]
      many (fn [f t] (reduce (fn [x _] (f x)) t (range 500)))
      project (fn [t] (many #(vector :project box 0 %) t))
      closed (project (many #(vector :app ctor %) inner))
      stuck (project inner)
      env {:defs {box {:projection-ctor ["Box" "mk"] :parameters 0}} :fuel (atom 1001)}]
  (check "deep projection" inner (conversion/whnf env closed))
  (check "charge descent and resumed heads" 1 @(:fuel env))
  (check "stuck projection" stuck (conversion/whnf (assoc env :fuel (atom 501)) stuck))
  (check "projection cannot spend the last step" :reduction-budget
         (try (conversion/whnf (assoc env :fuel (atom 1000)) closed) :accepted
              (catch Exception e (:reason (ex-data e))))))

;; The traversal stack must cover both the term and the caller's argument.
;; Check every binder domain on the way back to the innermost application.
(let [n 600
      wrap (fn [t] (reduce (fn [body i]
                             (let [domain [:var (- n i 1)]]
                               (case (mod i 3)
                                 0 [:lambda domain body]
                                 1 [:pi domain body]
                                 2 [:let domain domain body])))
                           t (range n)))
      term (wrap [:shared 9 [[:var n] [:var (dec n)] [:var (inc n)]] [:zero]])
      value [:app [:var 1] [:var 0]]
      opened (conversion/open term value)
      result (reduce (fn [t i]
                       (let [x [:app [:var (inc i)] [:var i]]]
                         (check "substitute domain at parent depth" x (second t))
                         (when (= :let (first t))
                           (check "substitute value at parent depth" x (nth t 2)))
                         (last t)))
                     opened (range n))]
  (check "deep shared bindings"
         [:shared 9 [[:app [:var (inc n)] [:var n]] [:var (dec n)] [:var n]] [:zero]]
         result)
  (check "deep argument preserves free indices" [[:var 0] [:var 1]]
         (second (conversion/capture (conversion/open [:var 0] term))))
  (check "empty shared template stays closed" [:shared 5 [] []]
         (conversion/open [:shared 5 [] []] term)))

;; Both subterms fit the ordinary reader. Opening the second domain
;; under the first argument would duplicate it past 50,000 occurrences.
(let [rows (:records (fixture "holder"))
      change (fn [id value]
               (kernel/replay {:records (mapv #(if (= id (get % "ie"))
                                                 (assoc-in % ["app" "arg"] value) %) rows)}))]
  (checked {:records rows} {} 5 #{})
  (check "bad domain after delayed substitution" :argument-type (:reason (change 50 0)))
  (check "statement handles never excuse a wrong conclusion" :conclusion
         (:reason (kernel/replay {:records (assoc-in rows [(dec (count rows)) "thm" "value"] 1)}))))

;; Append a theorem whose statement expands beyond 50,000 nodes. The
;; primitives fixture supplies Eq Nat (376), Nat.sub (377), rfl Nat
;; (395) and a literal (389). Each subtraction uses both previous edges.
(let [source (:records (fixture "primitives"))
      app (fn [i f a] {"ie" i "app" {"fn" f "arg" a}})
      name-row (fn [id label] {"in" id "str" {"pre" 0 "str" label}})
      theorem (fn [id v] {"thm" {"all" [id] "levelParams" [] "name" id "type" 569 "value" v}})
      tree (reduce (fn [rows i]
                     (let [prior (if (= i 538) 389 (dec i))]
                       (conj rows (app i 377 prior) (app (inc i) i prior))))
                   source (range 538 568 2))
      prefix (conj tree (name-row 183 "largeStatement")
                   (app 568 376 567) (app 569 568 567) (app 570 395 567))
      rows (conj prefix (theorem 183 570))
      use (conj rows (name-row 184 "consumer")
                {"ie" 571 "const" {"name" 183 "us" []}} (theorem 184 571))
      path (str (ec.sys/tmp-dir) "/large-statement-" (ec.sys/pid) "-" (ec.sys/unique-id))
      second-path (str path "-use")]
  (try
    (ec.io.files/write path (lean/encode {:records rows}))
    (ec.io.files/write second-path (lean/encode {:records use}))
    (check "raw statement remains bounded" :expansion-budget
           (try (lean/term (lean/decode (File/read! path)) 569) :accepted
                (catch Exception e (:reason (ex-data e)))))
    (check "shared theorem and consumer" :checked (:status (kernel/replay-file second-path)))
    (let [events (atom [])
          result (kernel/replay-bundle [path second-path] {} 30000 #(swap! events conj %))]
      (check "later file uses shared theorem" :checked (:status result))
      (check "reused statement precedes checked consumer" [:reused :checked]
             (mapv :status (take-last 2 @events))))
    (check "wrong proof of large statement" :conclusion
           (:reason (kernel/replay {:records (conj prefix (theorem 183 537))})))
    (finally
      (ec.io.files/rm-rf path)
      (ec.io.files/rm-rf second-path))))

;; An unshared wire tree of 10,001 binary Nat.sub calls crosses the
;; 20,000 distinct-node limit in both the statement and its proof.
(let [path (str (ec.sys/tmp-dir) "/distinct-statement-" (ec.sys/pid) "-" (ec.sys/unique-id))
      source (:records (fixture "primitives"))
      app (fn [i f a] {"ie" i "app" {"fn" f "arg" a}})
      n 10001
      child (fn [i] (if (< i n) (+ 539 (* 2 (- (dec n) i))) 389))
      rows (vec (concat source
                        (mapcat (fn [j]
                                  (let [i (- (dec n) j) id (+ 538 (* 2 j))]
                                    [(app id 377 (child (inc (* 2 i))))
                                     (app (inc id) id (child (+ 2 (* 2 i))))]))
                                (range n))))
      root (child 0)
      goal (+ root 2)
      prefix (conj rows {"in" 183 "str" {"pre" 0 "str" "distinctStatement"}}
                   (app (inc root) 376 root) (app goal (inc root) root) (app (inc goal) 395 root))
      decl (fn [v] {"thm" {"name" 183 "all" [183] "levelParams" [] "type" goal "value" v}})
      run (fn [v]
            (ec.io.files/write path (lean/encode {:records (conj prefix (decl v))}))
            (kernel/replay-file path))]
  (try
    (check "compact statement with reflexive proof" :checked (:status (run (inc goal))))
    (check "statement cannot prove itself" :conclusion (:reason (run goal)))
    (finally (ec.io.files/rm-rf path))))

;; A binary tree with distinct wire nodes but small shared subtrees.
;; The ordinary decoder remains capped at 20,000 distinct entries.
(let [terms (vec (concat (repeat 16384 [:sort :zero])
                         (map (fn [i] [:app (* i 2) (inc (* i 2))]) (range 16383))))
      g {:terms terms :depths (vec (repeat 32767 0))}
      share (fn [id _ _] [:shared id [] []])]
  (check "ordinary distinct limit" :expansion-budget
         (try (lean/term g 32766) :accepted (catch Exception e (:reason (ex-data e)))))
  ;; Four remaining application layers sit above the last cut.
  (let [t (lean/term g 32766 nil share :compact)]
    (check "small shared subtrees" :shared (first (nth (iterate second t) 4)))))

;; Reuse a 32,767-node product in successively captured applications.
;; No single template exceeds the limit, but the retained total does.
(let [products (reduce (fn [xs i] (conj xs [:pi i i])) [[:sort :zero]] (range 14))
      terms (reduce (fn [xs i] (conj xs [:app (if (= i 14) 0 i) 14])) products (range 14 35))
      g {:terms terms :depths (vec (repeat (count terms) 0))}
      share (fn [id _ _] [:shared id [] []])]
  (check "cumulative template limit" :templates
         (try (lean/term g 35 nil share :compact) :accepted (catch Exception e (:phase (ex-data e))))))

;; Admit shortcuts only after checking the open recursion equations.
;; These eight equalities cover zero divisors, the stopping branch,
;; exact quotients and nonzero remainders under the empty axiom policy.
(let [graph (fixture "division") result (kernel/replay graph)
      helpers #{["Nat" "div" "go"] ["Nat" "modCore" "go"]}]
  (check "division closure" [:checked 192 []]
         [(:status result) (:checked result) (:axioms result)])
  (check "both recurrences certified" true
         (every? #(contains? (:arithmetic result) %) helpers))
  ;; Replace the added one in the quotient step with zero. Its type
  ;; and outer decision procedure still agree with the original.
  (let [bad (kernel/replay (change-node graph 4351 ["app" "arg"] 990))]
    (check "altered quotient step" [:unverified :conclusion ["divideExact"]]
           [(:status bad) (:reason bad) (:declaration bad)]))
  (let [bad (kernel/replay (change-node graph 4550 ["lam" "body"] 2))]
    (check "remainder ignores divisor" [:unverified :conclusion ["remainExact"]]
           [(:status bad) (:reason bad) (:declaration bad)])))

(let [add ["Nat" "add"] sub ["Nat" "sub"] x [:var 0]
      apply-op (fn [name a b] (conversion/apps [:const name []] [a [:nat (str b)]]))
      ;; Stand-ins return the first argument when the fast path is disabled.
      op {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 1]]]}
      reduce-op (fn [enabled t]
                  (conversion/whnf {:defs {add op sub op} :arithmetic enabled :fuel (atom 20)} t))
      both #{add sub}
      term (fn [n m] (apply-op sub (apply-op add x n) m))]
  (let [env {:defs {add op sub op} :arithmetic both :fuel (atom 50) :heads (atom {})}
        t (apply-op sub x 4096)]
    (check "compact head in cache" t (conversion/whnf env t))
    (check "retry by ordinary unfolding" true (conversion/equal? env t x)))
  (check "open offset cancels" x (reduce-op both (term 4096 4096)))
  (check "open offset retains successor" [:app [:const ["Nat" "succ"] []] x]
         (reduce-op both (term 4096 4095)))
  (check "uncertified addition" x (reduce-op #{sub} (term 4096 4095)))
  (check "uncertified subtraction" [:app [:const ["Nat" "succ"] []] (apply-op add x 4095)]
         (reduce-op #{add} (term 4096 4095)))
  (check "open offset keeps residual subtraction" (apply-op sub x 17)
         (reduce-op both (term 4096 4113)))
  (let [n "18446744073709551616"
        open (conversion/apps [:const sub []] [(apply-op add x n) (apply-op add [:var 1] n)])]
    (check "wide offsets on open operands stay intact" open (reduce-op both open)))
  (let [t (conversion/apps [:const sub []] [(apply-op add x 1) (apply-op add [:var 1] 4096)])]
    (check "open right operand prevents cancellation" t (reduce-op both t))))

;; Exists can project a proof, including into a dependent proof field.
;; It cannot expose a data witness directly or through a field's type.
(let [g (fixture "project")]
  (checked g {} 10 #{})
  (doseq [[id body n] [[81 59 8] [88 69 9]]]
    (let [i (first (keep-indexed #(when (= id (get %2 "ie")) %1) (:records g)))
          result (kernel/replay (assoc-in g [:records i "lam" "body"] body))]
      (check "proof projection cannot expose data" [:unverified :projection-data n]
             [(:status result) (:reason result) (:checked result)]))))

(let [dropper ["ignore"] ident ["id"] x [:var 0] y [:var 1]
      apply1 (fn [name v] [:app [:const name []] v])
      deep (reduce (fn [v _] (apply1 ident v)) x (range 400))
      env {:defs {dropper {:kind :def :params [] :body [:lambda prop prop]}
                  ident {:kind :def :params [] :body [:lambda prop [:var 0]]}}
           :fuel (atom 320)}
      compare! (fn [e lhs rhs]
                 (try (conversion/equal? e (apply1 dropper lhs) (apply1 dropper rhs))
                      (catch Exception err (:reason (ex-data err)))))]
  (check "unfold before spending the whole budget on a discarded argument" true (compare! env deep y))
  (check "argument comparison spends the original fuel" true (< 0 @(:fuel env) 80))
  (check "never swallow a real reduction failure" :reduction-budget
         (compare! (assoc env :fuel (atom 30)) deep y))
  (check "never swallow malformed nodes" :invalid-shared-node
         (compare! (assoc env :fuel (atom 90)) [:shared [:missing 0] [] []] y)))

;; Polymorphic terms can exceed the host call stack. Specialize under
;; binders and through metadata, including both parts of a shared node.
(let [u [:param ["u"]] v [:succ :zero]
      wrap (fn [term level]
             (reduce (fn [body _] [:lambda [:sort level] body]) term (range 500)))
      make (fn [level]
             [:let [:sort level] [:const ["C"] [level]]
              [:project ["Box"] 0 [:shared 7 [[:var 0] [:sort level]] [level]]]])
      input (wrap [:metadata (make u) 0] u)]
  (check "stack-safe universe specialization" (wrap (make v) v) (conversion/specialize {["u"] v} input)))

;; Check natural operations beyond machine range with actual definitions
;; and an independent small-input oracle for every decimal operation.
(checked (fixture "wide") {} 197 #{})
(doseq [x [0 1 9 10 99 101 10000 10000001] y [1 3 9 10 100 7777]]
  (doseq [[op expected] [["add" (+ x y)] ["sub" (max 0 (- x y))]
                         ["mul" (* x y)] ["div" (quot x y)] ["mod" (mod x y)]]]
    (check (str "decimal " op " " x " " y) (str expected) (decimal/calculate op x y))))
(check "zero exponent" "1" (decimal/calculate "pow" 0 0))
(check "full word" "18446744073709551616" (decimal/calculate "pow" 2 64))
(check "decimal division by zero falls back" nil (decimal/calculate "div" 7 0))
(check "noncanonical divisor" nil (decimal/calculate "mod" 7 "00"))
(check "beyond decimal bound" nil (decimal/calculate "pow" 10 256))
(check "no loss at the limit" (str "1" (apply str (repeat 255 "0")))
       (decimal/calculate "pow" 10 255))

;; Deeply nested arguments must be checked even when the enclosing
;; function ignores them. Cache entries are scoped to the current binder.
(let [type0 [:sort [:succ :zero]]
      id [:lambda type0 [:var 0]]
      ignore [:lambda type0 prop]
      nest (fn [x] (reduce (fn [t _] [:app id t]) x (range 500)))
      env {:defs {} :fuel (atom 10000) :inferred (atom {})}
      infer! (fn [ctx t] (try (typing/infer env ctx t)
                           (catch Exception e (:reason (ex-data e)))))
      local (nest [:var 0])]
  (check "nested valid argument" type0 (infer! [] (nest prop)))
  (check "nested malformed application" :term-shape (infer! [] (nest [:app id prop :extra])))
  (check "discarded argument is still checked" :argument-type (infer! [] [:app ignore (nest type0)]))
  (check "nested argument under binder" type0 (infer! [type0] local))
  (check "nested argument under different binder" :argument-type (infer! [prop] local)))

;; A constructor zero does not match the compact literal shortcut.
;; Each step can return its left argument without demanding its head.
(let [add ["Nat" "add"] x [:var 0]
      op {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 1]]]}
      env {:defs {add op} :arithmetic #{add} :fuel (atom 1200)}
      chain (reduce (fn [v _] (conversion/apps [:const add []] [v [:const ["Nat" "zero"] []]])) x (range 500))]
  (check "nested addition returns the left input" x (conversion/whnf env chain)))
;; The overloaded numeral spells 16 but this instance returns 17.
;; Evaluating the instance must precede folding a closed sum.
(let [add ["Nat" "add"] numeral ["OfNat" "ofNat"]
      nat [:const ["Nat"] []]
      number (conversion/apps [:const numeral [:zero]] [nat [:nat "16"] [:nat "17"]])
      expr (conversion/apps [:const add []] [number [:nat "262128"]])
      env {:defs {add {:kind :def :params []}
                  numeral {:kind :def :params [["u"]]
                           :body [:lambda [:sort [:succ :zero]] [:lambda nat [:lambda nat [:var 0]]]]}}
           :arithmetic #{add} :fuel (atom 32)}]
  (check "overloaded numeral uses instance" true (conversion/equal? env expr [:nat "262145"]))
  (check "printed value alone cannot certify a sum" false (conversion/equal? env expr [:nat "262144"])))


;; Compare the coefficient vectors before forcing both open dot products.
;; The unaligned path exhausts even 150,000 reductions on sparseEval.
(let [graph (fixture "sparse")
      i (first (keep-indexed #(when (= 1658 (get %2 "ie")) %1) (:records graph)))
      changed (assoc-in graph [:records i "app" "fn"] 1637)
      good (kernel/replay graph {} 1500)
      bad (kernel/replay changed {} 1500)]
  (check "sparse coefficient conversion" [:checked 144 #{}]
         [(:status good) (:checked good) (set (:axioms good))])
  (check "changed sign fails at the coefficient theorem" [:unverified :conclusion ["sparseCoeffs"]]
         [(:status bad) (:reason bad) (:declaration bad)]))

;; A matching head after unfolding is insufficient. Check actual arguments
;; after substitution and preserve the global budget on the shortcut.
(let [head [:const ["F"] []] alias [:const ["wrap"] []]
      body [:lambda prop [:app head [:var 0]]]
      env {:defs {["wrap"] {:kind :def :params [] :body body}}}
      compare! (fn [limit i]
                 (try (boolean (conversion/equal? (assoc env :fuel (atom limit))
                                                [:app alias [:var 0]] [:app head [:var i]]))
                      (catch Exception e (:reason (ex-data e)))))]
  (check "aligned identical argument" true (compare! 10 0))
  (check "aligned different argument" false (compare! 10 1))
  (check "alignment cannot reset fuel" :reduction-budget (compare! 1 0)))

;; The imported handle hides a wrapper. Expose its argument vector
;; without evaluating the long identity chain common to both sides.
(let [id [:const ["id"] []] wrap [:const ["wrap"] []]
      slow [:const ["slow"] []]
      chain (reduce (fn [t _] [:app id t]) [:var 0] (range 40))
      fun (fn [body] {:kind :def :params [] :body [:lambda prop body]})
      env {:defs {["id"] (fun [:var 0]) ["slow"] (fun chain)
                  ["wrap"] (fun [:app slow [:var 0]])}
           :nodes {7 [1 [:app wrap [:var 0]] {:params [] :us []}]}}
      hidden [:shared 7 [[:var 0]] []]
      visible [:app slow [:var 0]]
      compare! (fn [a b n]
                 (try (boolean (conversion/equal? (assoc env :fuel (atom n)) a b))
                      (catch Exception e (:reason (ex-data e)))))]
  (check "align a shared wrapper on the left" true (compare! hidden visible 4))
  (check "align a shared wrapper on the right" true (compare! visible hidden 4))
  (check "shared arguments stay distinct" false (compare! visible [:shared 7 [[:var 1]] []] 120))
  (check "each shared step is charged" :reduction-budget (compare! hidden visible 2))
  (check "reject a missing wrapper" :invalid-shared-node (compare! visible [:shared 8 [] []] 4)))

;; A shared argument can be expensive to evaluate. Compare the other
;; input first, but still fall back when it is actually discarded.
(let [id [:const ["id"] []] fn-head [:const ["ignore-first"] []]
      nest (fn [x n] (reduce (fn [v _] [:app id v]) x (range n)))
      shared (nest [:var 1] 500)
      call (fn [x] (conversion/apps fn-head [x shared]))
      env {:defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}
                  ["ignore-first"] {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 0]]]}}}
      measure (fn [n fuel]
                (let [left (atom fuel)
                      ok (conversion/equal? (assoc env :fuel left) (call (nest [:var 0] n)) (call [:var 0]))]
                  [ok (- fuel @left)]))
      [ok cost] (measure 300 20000)]
  (check "avoid forcing the shared argument" [true true] [ok (< cost 400)])
  (check "fall back with limited fuel" true (first (measure 800 1600))))

;; Guarded maxima over sixteen binders need only two zero decisions.
(let [graph (fixture "universes")
      i (first (keep-indexed #(when (= 49 (get %2 "il")) %1) (:records graph)))
      bad (assoc-in graph [:records i "imax"] [46 2])]
  (checked graph {} 2 #{})
  (check "losing one positive guard changes the sort" [:unverified 1 :conclusion ["guardedSort"]]
         ((juxt :status :checked :reason :declaration) (kernel/replay bad))))

;; Evaluate a small calculus independently. In these expressions the
;; largest successor offset is two. Distinguish zero, one and a value
;; greater than every offset added to one.
(defn level-value-at [t assignment]
  (if (= t :zero) 0
    (let [[op x y] t]
      (case op
        :param (get assignment x)
        :succ (inc (level-value-at x assignment))
        :max (max (level-value-at x assignment) (level-value-at y assignment))
        :imax (let [v (level-value-at y assignment)] (if (zero? v) 0 (max v (level-value-at x assignment))))))))
(let [x [:param ["a"]] y [:param ["b"]]
      terms [:zero [:succ :zero] x y [:succ x] [:succ y] [:max x y] [:imax [:succ x] y]
             [:imax [:succ y] x] [:imax [:succ :zero] [:max x y]]
             [:succ [:imax x y]] [:imax [:succ x] [:imax x y]]
             [:max [:imax x y] [:imax y x]] [:imax [:succ [:succ x]] [:max y :zero]]]
      assignments (for [a [0 1 4] b [0 1 4]] {["a"] a ["b"] b})]
  (doseq [l terms r terms]
    (let [ok (every? (fn [s] (<= (level-value-at l s) (level-value-at r s))) assignments)]
      (when (not= ok (level/leq? l r))
        (throw (ex-info "Universe oracle disagreement" {:lhs l :rhs r :expected ok}))))))

(let [vars (mapv (fn [i] [:param [i]]) (range 16))
      maximum (fn [xs] (reduce (fn [a b] [:max a b]) xs))
      guarded (maximum (mapv (fn [x] [:imax [:succ :zero] x]) vars))]
  (check "imax one leaves every guarded input unchanged" true
         (level/equivalent? guarded (maximum (reverse vars))))
  (check "an omitted zero-offset variable is still unbounded" false
         (level/leq? guarded (maximum (rest vars))))
  (check "the maximum of unrestricted variables can be zero" false
         (level/leq? [:succ :zero] guarded)))

;; Eleven independent, nontrivial guards exceed the partition allowance.
;; A partial search is neither a proof nor a counterexample.
(let [guards (mapv (fn [i] [:imax [:succ [:succ :zero]] [:param [i]]]) (range 11))
      expr (reduce (fn [a b] [:max a b]) guards)]
  (check "unresolved guards report exhaustion" :universe-budget
         (try (level/leq? expr [:succ expr]) (catch Exception e (:reason (ex-data e))))))

;; Repeated references should remain small in memory even when the
;; wire graph represents 2^300 occurrences. Preserve every original row.
(let [head {"meta" {"format" {"version" "3.1.0"}}}
      alias (fn [i] {"il" (inc i) (if (even? i) "max" "imax") [i i]})
      rows (into [head] (mapv alias (range 300)))
      parse (fn [records] (lean/decode (lean/encode {:records records})))
      graph (parse rows)
      reject (fn [records]
               (try (parse records) :accepted
                    (catch Exception e (:reason (ex-data e)))))
      chain (fn [i] {"il" (inc i) "succ" i})
      fan (fn [i] {"il" (inc i) "max" [i (dec i)]})]
  (check "raw universe records survive contraction" rows (:records graph))
  (check "max and imax share identical children" :zero (last (:levels graph)))
  (check "reject malformed universe arity" :level-shape (reject [head {"il" 1 "imax" [0 0 0]}]))
  (check "bound level depth" :universe-budget (reject (into [head] (mapv chain (range 256)))))
  (check "bound repeated level expansion" :universe-budget
         (reject (into [head (chain 0)] (mapv fan (range 1 27))))))

;; A closed equality remains valid under weakening. A judgment that
;; reads even one local binding must be checked again in the new scope.
(let [id [:const ["id"] []] x [:const ["X"] []] y [:const ["Y"] []]
      chain (fn [term] (reduce (fn [t _] [:app id t]) term (range 50)))
      cache (atom {}) fuel (atom 5000)
      env {:defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}}
           :nodes {8 [1 [:var 0] {:params [] :us []}]}
           :equations cache :fuel fuel}
      compare! (fn [value term]
                 (boolean (conversion/equal? (conversion/in-scope env [[:binding prop value]]) term x)))]
  (check "no cached failure" false (compare! x (chain y)))
  (check "rejection retained no judgment" 0 (memo/entries cache))
  (check "closed identity chain" true (compare! x (chain x)))
  (let [before @fuel]
    (check "closed comparison in different scope" true (compare! y (chain x)))
    (check "hit skips all reductions" before @fuel))
  (doseq [body [[:var 0] [:shared 8 [[:var 0]] []]]]
    (check "depends on the original local" true (compare! x (chain body)))
    (check "a different binding invalidates the result" false (compare! y (chain body))))
  (check "only the closed result survived" 1 (memo/entries cache)))

(let [g (fixture "diamond")
      i (first (keep-indexed #(when (= 45 (get-in %2 ["def" "name"])) %1) (:records g)))]
  (checked g {} 48 #{})
  (check "opposite leaf" :conclusion
         (:reason (kernel/replay (assoc-in g [:records i "def" "value"] 49)))))

(let [n 12
      ref (fn [side i] [:const [side i] []])
      fork (fn [t] (conversion/apps [:const ["Pair"] []] [t t]))
      defs (into {} (for [i (range (inc n)) side ["L" "R"]]
                      [[side i] {:kind :def :params []
                                 :body (if (zero? i) [:const ["leaf"] []]
                                         (fork (ref side (dec i))))}]))
      calls (atom 0)
      env {:defs defs :heads (atom {}) :equations (atom {}) :fuel (atom 30000)
           :comparisons calls :verdicts (atom {})}]
  (check "two equivalent trees" true (conversion/equal? env (ref "L" n) (ref "R" n)))
  (check "linear visits on repeated children" true (<= @calls (inc (* 3 n)))))

;; Both templates expose two copies of their predecessor. The caller
;; supplies the leaf through an open slot in the second trial.
(doseq [open? [false true]]
  (let [n 12
        ref (fn [side i] [:shared [side i] (if open? [[:var 0]] []) []])
        fork (fn [t] (conversion/apps [:const ["Pair"] []] [t t]))
        nodes (into {} (for [i (range (inc n)) side ["L" "R"]]
                         [[side i] [(if open? 1 0)
                                    (if (zero? i) (if open? [:var 0] [:const ["leaf"] []])
                                      (fork (ref side (dec i))))
                                    {:params [] :us []}]]))
        calls (atom 0)
        env {:defs {} :nodes nodes :ctx (if open? [[:sort :zero]] [])
             :heads (atom {}) :equations (atom {}) :fuel (atom 30000)
             :comparisons calls :verdicts (atom {})}]
    (check "equivalent templates" true (conversion/equal? env (ref "L" n) (ref "R" n)))
    (check "linear visits through shared templates" true (<= @calls (inc (* 3 n))))))

(let [n [:const ["N"] []] arg [:var 0]
      a [:shared ["a"] [arg] []] b [:shared ["b"] [] []]
      env {:nodes {["a"] [1 arg {:params [] :us []}]
                   ["b"] [0 n {:params [] :us []}]}
           :defs {} :fuel (atom 1000) :heads (atom {}) :equations (atom {})}
      bound (assoc env :ctx [[:binding n n]])
      neutral (assoc env :ctx [n])
      different (assoc env :ctx [[:binding n [:const ["M"] []]]])]
  (check "equal after unfolding the local definition" true (conversion/equal? bound a b))
  (check "retained handle equation" 1 (memo/entries (:equations env)))
  (check "same indices, neutral binder" false (boolean (conversion/equal? neutral a b)))
  (check "same indices and type, different local value" false (boolean (conversion/equal? different a b)))
  (check "never retain an incomplete comparison" :reduction-budget
         (try (conversion/equal? (assoc bound :heads (atom {}) :fuel (atom 1)) b a)
              (catch Exception e (:reason (ex-data e)))))
  (check "exhaustion leaves the success table unchanged" 1 (memo/entries (:equations env))))

;; Once both heads are cached, a repeated comparison can visit a
;; binary tree without spending a single additional reduction.
(let [tree (fn [leaf] (nth (iterate (fn [t] [:app [:app [:const ["Fork"] []] t] t]) leaf) 9))
      ty [:const ["T"] []] x [:const ["A"] []] y [:const ["B"] []]
      a (tree [:var 0]) b (tree x) calls (atom 0) fuel (atom 10000)
      env {:defs {} :ctx [[:binding ty x]] :comparisons calls :fuel fuel
           :heads (atom {}) :verdicts (atom {}) :equations (atom {})}]
  (check "open repeated success" true (conversion/equal? env a b))
  (check "linear comparison visits" true (<= @calls 40))
  (let [start @calls remaining @fuel]
    (check "revisit cached success" true (conversion/equal? env a b))
    (check "one paid comparison" [(inc start) remaining] [@calls @fuel])
    (check "no free success after request exhaustion" :comparison-budget
           (try (conversion/equal? (assoc env :comparison-limit @calls) a b)
                (catch Exception e (:reason (ex-data e))))))
  (doseq [context [[ty] [[:binding ty y]]]]
    (check "success cannot cross local scopes" false
           (boolean (conversion/equal? (assoc env :ctx context) a b))))
  (doseq [mode [{:expand-open true} {:infer typing/infer}]]
    (let [start @calls]
      (check "modes agree on this tree" true (conversion/equal? (merge env mode) a b))
      (check "recheck changed mode" true (> (- @calls start) 1)))))

;; Repeated lookups can finish without a single reduction step.
(let [a [:const ["a"] []] b [:const ["b"] []]
      verdicts (atom {[[] false nil a b] :different}) fuel (atom 8)
      env {:ctx [] :fuel fuel :comparisons (atom 0) :comparison-limit 2 :verdicts verdicts}]
  (check "cached failure counts" false (conversion/equal? env a b))
  (check "syntactic equality counts" true (conversion/equal? env a a))
  (check "cached hit cannot bypass comparison budget" :comparison-budget
         (try (conversion/equal? env a a) (catch Exception e (:reason (ex-data e)))))
  (check "comparison budget independent of reductions" 8 @fuel))

;; Comparing neutral spines repeatedly can spend almost no reduction
;; fuel after their heads are cached. Keep the failure in its scope.
(let [n [:const ["N"] []] v [:var 0]
      many (fn [x] (conversion/apps [:const ["F"] []] (conj (vec (repeat 12 n)) x)))
      a (many v) b (many n)
      verdicts (atom {}) calls (atom 0)
      base {:defs {} :fuel (atom 4000) :verdicts verdicts :comparisons calls}
      neutral (assoc base :ctx [n]) bound (assoc base :ctx [[:binding n n]])]
  (check "neutral result" false (boolean (conversion/equal? neutral a b)))
  (check "failure retained" true (pos? (memo/entries verdicts)))
  (let [before @calls]
    (check "repeat failure" false (boolean (conversion/equal? neutral a b)))
    (check "single lookup" 1 (- @calls before)))
  (check "local definition changes comparison" true (conversion/equal? bound a b))
  (let [before @calls]
    (conversion/equal? (assoc neutral :expand-open true) a b)
    (check "expanded arithmetic has its own key" true (> (- @calls before) 1)))
  (let [before (memo/entries verdicts)]
    (check "exhaustion is not a mismatch" :reduction-budget
           (try (conversion/equal? (assoc neutral :fuel (atom 1)) (many [:nat "0"]) b)
                (catch Exception e (:reason (ex-data e)))))
    (check "no failed result after exception" before (memo/entries verdicts))))

;; Bound the output of a specialization across all leaves. A caller's
;; argument is already instantiated, even if it names another parameter.
(let [x [:param ["x"]] y [:param ["y"]]
      chain (fn [u n] (reduce (fn [a _] [:succ a]) u (range n)))
      mapping {["x"] (chain :zero 249)}
      vector-term [:const ["many"] (vec (repeat 200 x))]
      reject (fn [run] (try (run) :accepted (catch Exception e (:reason (ex-data e)))))]
  (check "simultaneous universe substitution" [:succ y]
         (level/substitute {["x"] y ["y"] :zero} [:succ x]))
  (check "50000 specialized level occurrences" 200
         (count (nth (conversion/specialize mapping vector-term) 2)))
  (check "aggregate across constants and shared levels" :universe-budget
         (reject #(conversion/specialize mapping [:app vector-term [:shared 1 [] [:zero]]])))
  (check "replacement depth includes enclosing expression" :universe-budget
         (reject #(level/substitute mapping (chain x 7))))
  (check "generated successor depth" :universe-budget
         (reject #(typing/infer {} [] [:sort (chain :zero 255)])))
  (check "generated product depth" :universe-budget
         (reject #(typing/infer {} [] [:pi [:sort :zero] [:sort (chain :zero 254)]]))))

(let [run (fn [n]
            (let [u (reduce (fn [a _] [:succ a]) :zero (range n))
                  rows (into [{"meta" {"format" {"version" "3.1.0"}}}
                              {"in" 1 "str" {"pre" 0 "str" "Boundary"}}]
                             (mapv (fn [i] {"il" (inc i) "succ" i}) (range n)))
                  graph {:records (conj rows {"ie" 0 "sort" n}
                                        {"axiom" {"isUnsafe" false "levelParams" [] "name" 1 "type" 0}})}]
              (kernel/replay graph {["Boundary"] [[] [:sort u]]})))]
  (check "admit sort when its inferred universe fits" :checked (:status (run 254)))
  (check "explicit policy cannot waive universe exhaustion"
         [:unverified :universe-budget :generated-level 0]
         ((juxt :status :reason :phase :checked) (run 255))))

;; The compiled equation opens its prefix and fields together. Neither
;; parameters from the major premise nor trailing arguments fill slots.
(let [rec [:const ["R"] []] ctor [:const ["C"] []]
      branch [:var 1] value [:var 0] after [:var 2] param [:sort :zero]
      major (conversion/apps ctor [param value])
      call (fn [m] (conversion/apps rec [param branch m after]))
      rule [3 [:app [:var 1] [:var 0]]]
      env {:fuel (atom 3)
           :defs {["R"] {:kind :rec :params [] :rules {["C"] rule}
                         :prefix 2 :major 2 :parameters 1}}}
      run (fn [m fuel] (conversion/whnf (assoc env :fuel (atom fuel)) (call m)))]
  (check "one eliminator step then a neutral head"
         (conversion/apps branch [value after]) (run major 3))
  (check "direct iota still charges the judgment" :reduction-budget
         (try (run major 1) :accepted (catch Exception e (:reason (ex-data e)))))
  (check "an extra argument cannot replace a missing field"
         (call [:app ctor param]) (run [:app ctor param] 3))
  (check "nullary constructor still needs its parameter" (call ctor)
         (conversion/whnf (assoc-in env [:defs ["R"] :rules ["C"]] [2 [:var 0]]) (call ctor)))
  (check "unrelated constructor stays stuck"
         (call [:const ["D"] []]) (run [:const ["D"] []] 3)))

;; Cache closed heads for this judgment only. An open term
;; can depend on a definition even when the variable is inside a slot.
(let [id [:const ["id"] []] x [:const ["X"] []] y [:const ["Y"] []]
      fuel (atom 500) heads (atom {})
      env {:fuel fuel :heads heads :inferred (atom {})
           :defs {["id"] {:kind :def :params [] :body [:lambda prop [:var 0]]}
                  ["Box"] {:parameters 0 :projection-ctor ["wrap"]}}
           :nodes {7 [0 x {:params [] :us []}] 8 [1 [:var 0] {:params [] :us []}]}}
      run (fn [binding term]
            (conversion/whnf (conversion/in-scope env [[:binding prop binding]]) [:app id term]))]
  (doseq [term [[:lambda prop [:var 0]]
                [:pi prop [:pi [:var 0] [:var 1]]]
                [:lambda prop [:shared 8 [[:var 0]] []]]
                [:let prop x [:lambda prop [:var 1]]]]]
    (let [expected (run x term) before @fuel]
      (check "closed binders in a new scope" expected (run y term))
      (check "closed binder reuses its result" before @fuel)))
  (doseq [term [[:lambda prop [:var 1]]
                [:lambda [:var 0] [:var 0]]
                [:pi prop [:pi [:var 1] [:var 0]]]
                [:let prop [:var 0] [:var 0]]
                [:let [:var 0] x [:var 0]]
                [:let prop x [:var 1]]
                [:lambda prop [:shared 8 [[:var 1]] []]]
                [:app [:lambda prop [:var 0]] [:var 0]]]]
    (run x term)
    (let [before @fuel]
      (run y term)
      (check "free local prevents binder sharing" true (< @fuel before))))
  (doseq [term [x [:shared 7 [] []]]]
    (check "closed head" x (run x term))
    (let [before @fuel]
      (check "closed head in a new scope" x (run y term))
      (check "no repeated work for a closed head" before @fuel)))
  (doseq [term [[:var 0] [:shared 8 [[:var 0]] []]
                [:project ["Box"] 0 [:app [:const ["wrap"] []] [:var 0]]]]]
    (check "head depends on first definition" x (run x term))
    (check "head respects changed definition" y (run y term)))
  (let [long (reduce (fn [a _] [:app id a]) x (range 48))]
    (check "over scan limit remains reducible" x (run x long))
    (let [before @fuel]
      (check "long head in a new scope" x (run y long))
      (check "over scan limit uses scoped key" true (< @fuel before)))))

;; Reconstruct open arithmetic judgments on an independently exported
;; Nat.add, Nat.sub and Eq.refl. The policy is empty for every replay.
(let [base (fixture "offsetbase") nat [:const ["Nat"] []] x [:var 0]
      op (fn [k a b] (conversion/apps [:const ["Nat" k] []] [a [:nat b]]))
      succ (fn [v] [:app [:const ["Nat" "succ"] []] v])
      u [[:succ :zero]]
      try-proof (fn [a b]
                  (let [goal [:pi nat (conversion/apps [:const ["Eq"] u] [nat a b])]
                        proof [:lambda nat (conversion/apps [:const ["Eq" "refl"] u] [nat b])]
                        result (kernel/replay (lean/propose base ["offset"] [] goal proof) {} 1200)]
                    [(:status result) (:checked result) (:reason result)]))
      checked [:checked 33 nil]
      n "18446744073709551616" prior "18446744073709551615"
      plus (op "add" x n)
      residual (op "sub" plus prior)]
  (check "wide closed nonliteral base" checked
         (try-proof (op "add" [:const ["Nat" "zero"] []] n) [:nat n]))
  (check "wide open successor" checked (try-proof residual (succ x)))
  (check "wide exact cancellation" checked (try-proof (op "sub" plus n) x))
  (check "do not erase the remaining successor" [:unverified 32 :conclusion]
         (try-proof residual x))
  (check "retain excess predecessors" checked
         (try-proof (op "sub" plus "18446744073709551633") (op "sub" x "17")))
  (check "accumulate across machine width" checked
         (try-proof (op "sub" (op "add" (op "add" x prior) "2") n) (succ x)))
  (check "expose a wide successor without iterating" checked
         (try-proof plus (succ (op "add" x prior)))))

;; Certificates use the same split order as the ordinary comparison.
;; Drop the entire plan if a later branch fails.
(let [x [:param ["a"]] y [:param ["b"]] two [:succ [:succ :zero]]
      u [:imax two x] v [:max two x]]
  (check "split on a" [["a"] :leaf :leaf] (level/partition-plan u v))
  (check "right-only split" [["a"] :leaf :leaf] (level/partition-plan x u))
  (check "failed positive branch" nil (level/partition-plan u x))
  (check "failed zero branch" nil (level/partition-plan v u))
  (check "nested partition order" [["a"] ["b"] :leaf :leaf ["b"] :leaf :leaf]
         (level/partition-plan [:max [:imax two y] u] [:max [:max two y] v]))
  (check "one complete leaf" [:leaf] (level/partition-plan x [:max x y]))
  (check "validate even reflexive input" true
         (try (level/partition-plan [:param []] [:param []]) false (catch Exception e true))))

;; Repeated slots are measured separately even when the two variables
;; have the same index relative to different binder depths.
(let [many (fn [term depth] (nth (iterate #(vector :app % %) term) depth))
      small [:project ["Box"] 0 [:var 0]]
      large (many [:var 0] 8)
      body [:app [:var 0] [:lambda [:var 1] (many [:var 1] 6)]]
      fit (conversion/instantiate body [prop small large] 1 3)
      oversized (fn [args]
                  (try (conversion/instantiate [:app body body] args 1 3) :ok
                       (catch Exception e (:reason (ex-data e)))))]
  (check "size cache preserves lifting under binders"
         [:app large [:lambda small (many [:var 1] 14)]] fit)
  (check "charge both uses in caller order" :expansion-budget (oversized [prop small large]))
  (check "slot weights follow this substitution only" :ok (oversized [prop large small])))

(let [p [:sort :zero] x [:var 0] y [:var 1]
      choose [:lambda p [:project ["Box"] 1 x]]
      ctor [:const ["wrap"] []] named [:const ["choose"] []]
      env {:defs {["Box"] {:projection-ctor ["wrap"] :parameters 1}
                  ["choose"] {:kind :def :params [] :body choose}}
           :heads (atom {}) :fuel (atom 500)}
      field [:lambda p [:lambda p y]]
      box (conversion/apps ctor [p p field])]
  (doseq [op [choose named]]
    (check "selected function keeps caller scope" y
           (conversion/whnf env (conversion/apps op [box y x])))
    (check "selected function keeps its unsupplied binder" [:lambda p [:var 2]]
           (conversion/whnf env (conversion/apps op [box y])))
    (doseq [receiver [x [:const ["different"] []] [:app [:lambda p x] y]]]
      (let [call (conversion/apps op [receiver y x])
            expected (conversion/apps [:project ["Box"] 1 receiver] [y x])]
        (check "stuck projection retains receiver and suffix" expected (conversion/whnf env call))
        (check "cached stuck projection" expected (conversion/whnf env call)))))
  (check "receiver consumes shared fuel" :reduction-budget
         (try (conversion/whnf (assoc env :heads nil :fuel (atom 2))
                               (conversion/apps named [[:app [:lambda p x] box] y x]))
              (catch Exception e (:reason (ex-data e))))))

;; The size traversal also proves which caller arguments need no
;; lifting. Lambda domains, let values and shared slots stay in scope.
(let [x [:var 0] y [:var 1] z [:var 2] p [:sort :zero]
      place (fn [arg] (conversion/open [:lambda p [:var 1]] arg))
      closed [:lambda p [:let p x [:shared 7 [x y] []]]]]
  (check "reuse the closed argument" true (identical? closed (nth (place closed) 2)))
  (doseq [[term expected]
          [[[:lambda x x] [:lambda y x]]
           [[:lambda p y] [:lambda p z]]
           [[:pi p [:project ["Box"] 0 y]] [:pi p [:project ["Box"] 0 z]]]
           [[:let p x x] [:let p y x]]
           [[:let p p y] [:let p p z]]
           [[:lambda p [:shared 7 [x y] []]] [:lambda p [:shared 7 [x z] []]]]]]
    (check "lift only free variables" [:lambda p expected] (place term))))

;; A parameterized family with two constructors. The second branch
;; accepts one field. The wrapper reorders its arguments and eta
;; expands that branch. The recursor itself supplies the equations.
(let [p [:sort :zero] x [:var 0] y [:var 1] z [:var 2]
      left [:const ["A"] []] right [:const ["B"] []]
      r [:const ["Cases"] []] h [:const ["W"] []]
      decision (conversion/apps r [y [:lambda p [:app y x]] z])
      wrap (fn [t] (nth (iterate #(vector :lambda p %) t) 3))
      body (wrap decision)
      env {:defs {["Cases"] {:kind :rec :rules {["A"] [2 y] ["B"] [3 [:app y x]]}
                             :params [] :major 2 :prefix 2 :parameters 1}
                  ["W"] {:kind :def :params [] :body body}}}
      compile (fn [scope t] (conversion/compile-cases scope (wrap t)))
      table (compile env decision)
      fast (assoc-in env [:defs ["W"] :dispatch] table)
      run (fn [scope t]
            (let [fuel (atom 100)]
              [(conversion/whnf (assoc scope :fuel fuel) t) (- 100 @fuel)]))
      subjects [x [:app left p] (conversion/apps right [p y])
                [:app [:lambda p x] (conversion/apps right [p z])]
                left right [:app right p]]]
  (check "derive each field count and lift the caller"
         [3 0 1 {["A"] [0 y] ["B"] [1 [:app y x]]}] table)
  (check "computed major stays ordinary" nil (compile env (conversion/apps r [y x [:app x z]])))
  (check "recursor with trailing arguments" nil (compile env [:app decision x]))
  (check "no compiled open index" nil (compile env (conversion/apps r [y x [:var 3]])))
  (check "single constructor stays ordinary" nil
         (compile (assoc-in env [:defs ["Cases"] :rules] {["A"] [2 y]}) decision))
  (check "large templates stay ordinary" nil
         (compile env (conversion/apps r [(nth (iterate #(vector :app % %) y) 9) x z])))
  (doseq [s subjects a [x [:lambda p x]] b [y [:lambda p [:lambda p y]]] suffix [[] [x z]]]
    (let [t (conversion/apps h (concat [s a b] suffix))]
      (check "same residual, including neutral and partial constructors"
             (first (run env t)) (first (run fast t)))))
  (let [t (conversion/apps h [(conversion/apps right [p y]) p [:lambda p x]])]
    (check "fused application cost" [[y 5] [y 3]] [(run env t) (run fast t)])))

;; A recursive comparison used to exhaust the VM stack after a budget
;; guard was added in the recursive frame. Require the precise verdict.
(let [source (File/read! "tests/fixtures/lean/openprod.ndjson")
      changed (string/replace source "\"natVal\":\"511\"" "\"natVal\":\"510\"")]
  (checked (lean/decode source) {} 30 #{})
  (check "open product has the wrong predecessor" [:unverified 29 :conclusion ["openProduct"]]
         ((juxt :status :checked :reason :declaration) (kernel/replay (lean/decode changed) {}))))

;; The size scan must distinguish bound occurrences from caller slots
;; and from indices beyond the last slot. Include delayed arguments.
(let [p [:sort :zero]
      body (fn [i] [:lambda p [:let p [:var 0] [:shared [["k"] 0] [[:var i]] []]]])
      huge (nth (iterate #(vector :app % %) p) 15)]
  (check "bound under lambda and let" (body 1) (conversion/open (body 1) huge))
  (check "caller variable shifted through two binders" (body 5) (conversion/open (body 2) [:var 3]))
  (check "escape beyond the argument still shifts" (body 2) (conversion/open (body 3) p))
  (check "closed bodies still pay the size limit" :expansion-budget
         (try (conversion/open huge p) :accepted
              (catch Exception e (:reason (ex-data e))))))

;; Open offset cancellation on certified Nat.ble / Nat.beq and closed non-literal
;; left operands on Nat.add avoid iterating large BitVec / Char offsets.
(let [add ["Nat" "add"] sub ["Nat" "sub"] ble ["Nat" "ble"] beq ["Nat" "beq"]
      x [:var 0] y [:var 1]
      call (fn [op a b] (conversion/apps [:const op []] [a b]))
      plus (fn [a n] (call add a [:nat (str n)]))
      ;; Stand-ins return their first argument when the fast path is disabled.
      stub {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 1]]]}
      defs {add stub sub stub ble stub beq stub}
      certified #{add sub ble beq}
      run (fn [arith t] (conversion/whnf {:defs defs :arithmetic arith :fuel (atom 40)} t))]
  (check "ble cancels common open offset" [:var 0]
         (run certified (call ble (plus x 32768) (plus y 32768))))
  (check "ble closed left <= open right" [:const ["Bool" "true"] []]
         (run certified (call ble [:nat "32768"] (plus x 32768))))
  (check "ble open left > closed right" [:const ["Bool" "false"] []]
         (run certified (call ble (plus x 32769) [:nat "32768"])))
  (check "ble closed left > open right cancels to residual"
         [:app [:const ["Nat" "succ"] []] [:nat "32767"]]
         (run certified (call ble [:nat "65536"] (plus x 32768))))
  (check "beq closed left < open right" [:const ["Bool" "false"] []]
         (run certified (call beq [:nat "32767"] (plus x 32768))))
  (check "beq open left > closed right" [:const ["Bool" "false"] []]
         (run certified (call beq (plus x 32768) [:nat "32767"])))
  (check "beq cancels common open offset" [:var 0]
         (run certified (call beq (plus x 4096) (plus y 4096))))
  ;; Without certified Nat.add, open-compare declines and whnf unfolds the stubs (ble -> add -> x) instead of Bool.false.
  (check "uncertified addition blocks open ble shortcut" x
         (run #{ble} (call ble (plus x 32769) [:nat "32768"])))
  (check "closed non-literal lhs folds large sum"
         [:app [:const ["Nat" "succ"] []] [:nat "6442450942"]]
         (run certified (call add (call sub [:nat "4294967296"] [:nat "1"]) [:nat "2147483648"])))
  (check "open lhs stays lazy on large sum"
         [:app [:const ["Nat" "succ"] []] (call add (call sub x [:nat "1"]) [:nat "2147483647"])]
         (run certified (call add (call sub x [:nat "1"]) [:nat "2147483648"])))
  ;; Open Nat.succ / Nat.add suffix cancellation in equal? avoids peeling large offsets one by one.
  (let [nat-defs (assoc defs
                        ["Nat"] {:sort [:succ :zero] :constructors [["Nat" "zero"] ["Nat" "succ"]]}
                        ["Nat" "zero"] {:kind :ctor :type [:const ["Nat"] []]}
                        ["Nat" "succ"] {:kind :ctor :type [:pi [:const ["Nat"] []] [:const ["Nat"] []]]})
        snd-defs (assoc nat-defs add {:kind :def :params [] :body [:lambda prop [:lambda prop [:var 0]]]})
        succ (fn [t] [:app [:const ["Nat" "succ"] []] t])
        eq-run (fn [d arith a b] (conversion/equal? {:defs d :arithmetic arith :fuel (atom 40)} a b))]
    (check "equal? cancels large equal open Nat.add suffix" true
           (eq-run nat-defs certified (plus x 55296) (plus x 55296)))
    (check "equal? cancels nested open Nat.add suffix" true
           (eq-run nat-defs certified (plus (plus x 1) 55295) (plus x 55296)))
    (check "equal? rejects distinct bases after cancelling large suffix" false
           (eq-run nat-defs certified (plus x 55296) (plus y 55296)))
    (check "equal? rejects open offset strictly greater than closed literal" false
           (eq-run nat-defs certified (plus x 55296) [:nat "55295"]))
    (check "equal? refuses suffix cancellation when Nat.add is uncertified" false
           (eq-run snd-defs #{} (succ (plus x 2)) (succ (plus (plus x 1) 1)))))
  ;; Suspended :beta templates abstract concrete :nat literals so loops over
  ;; distinct numerals share one template entry while preserving exact values.
  (let [tree (fn [n v] (nth (iterate (fn [t] [:app t t]) v) n))
        body [:lambda prop [:app [:var 2] (tree 7 [:var 0])]]
        table (atom {})
        env {:fuel (atom 100) :redexes table}
        mk-arg (fn [n] (tree 8 [:lambda prop [:app [:var 0] [:nat (str n)]]]))
        r1 (conversion/whnf env [:app body (mk-arg 10)])
        r2 (conversion/whnf env [:app body (mk-arg 42)])
        h1 [:shared [:beta 0] [[:nat "10"]] []]
        h2 [:shared [:beta 0] [[:nat "42"]] []]]
    (check "first literal suspended under :beta 0" [:app [:var 1] (tree 7 h1)] r1)
    (check "second literal reuses :beta 0 template" [:app [:var 1] (tree 7 h2)] r2)
    (check "distinct numerals share one :beta entry" 1 (count @table))
    (check "realize recovers first numeral under binder" (mk-arg 10)
           (conversion/realize env [:beta 0] [[:nat "10"]] []))
    (check "realize recovers second numeral under binder" (mk-arg 42)
           (conversion/realize env [:beta 0] [[:nat "42"]] []))))

;; Long string literals (up to 65,536 chars, e.g. embedded widget sources)
;; infer in O(1) when Char.ofNat, List.cons and String.ofList have their exact
;; non-dependent Lean signatures, and fall back to the 1,024-char limit otherwise.
(let [type0 [:sort [:succ :zero]]
      u [:param ["u"]]
      nat [:const ["Nat"] []]
      ch [:const ["Char"] []]
      lst [:const ["List"] [u]]
      str-ty [:const ["String"] []]
      std-defs {["Nat"] {:kind :ind :params [] :type type0 :sort [:succ :zero]
                         :constructors [["Nat" "zero"] ["Nat" "succ"]]}
                ["Nat" "zero"] {:kind :ctor :params [] :type nat}
                ["Nat" "succ"] {:kind :ctor :params [] :type [:pi nat nat]}
                ["Char"] {:kind :ind :params [] :type type0}
                ["Char" "ofNat"] {:kind :def :params [] :type [:pi nat ch]}
                ["List"] {:kind :ind :params [["u"]] :type [:pi [:sort [:succ u]] [:sort [:succ u]]]}
                ["List" "nil"] {:kind :ctor :params [["u"]] :type [:pi [:sort [:succ u]] [:app lst [:var 0]]]}
                ["List" "cons"] {:kind :ctor :params [["u"]]
                                 :type [:pi [:sort [:succ u]]
                                        [:pi [:var 0]
                                         [:pi [:app lst [:var 1]] [:app lst [:var 2]]]]]}
                ["String"] {:kind :ind :params [] :type type0}
                ["String" "ofList"] {:kind :def :params []
                                     :type [:pi [:app [:const ["List"] [:zero]] ch] str-ty]}}
      env {:defs std-defs :fuel (atom 100)}
      bad-env (assoc-in env [:defs ["Char" "ofNat"] :type] [:pi nat [:app [:const ["F"] []] [:var 0]]])
      s256 (apply str (repeat 256 "a"))
      s2048 (apply str (repeat 8 s256))
      s1025 (str (apply str (repeat 4 s256)) "a")
      s65537 (str (apply str (repeat 256 s256)) "a")
      infer-reason (fn [e s]
                     (try (typing/infer e [] [:string s])
                          (catch Exception ex (:reason (ex-data ex)))))]
  (check "standard 2048-char string infers String in O(1)" str-ty (infer-reason env s2048))
  (check "non-standard Char.ofNat enforces 1024-char string limit" :string-limit (infer-reason bad-env s1025))
  (check "strings above 65536 chars still hit string limit" :string-limit (infer-reason env s65537)))
