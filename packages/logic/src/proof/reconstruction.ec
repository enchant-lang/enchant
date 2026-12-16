(ns logic.proof.reconstruction
  (:require [logic.proof.term :as t] [logic.lean :as lean] [logic.proof.certificate :as cert] [logic.kernel :as kernel]))

;; Builders take the current binder depth. A reference remembers the
;; absolute level where it was introduced, including under nested splits.
(defn- local [level]
  (fn [depth] [:var (- depth level 1)]))

(defn- telescope [op domains body]
  (fn [depth]
    (let [end (+ depth (count domains))
          tail ((body (mapv local (range depth end))) end)]
      (reduce (fn [t i] [op ((nth domains i) (+ depth i)) t])
              tail (reverse (range (count domains)))))))

(defn- lambdas [domains body] (telescope :lambda domains body))
(defn- call [f args]
  (fn [depth] (reduce (fn [t x] [:app t (x depth)]) (f depth) args)))
(defn- prop [_] [:sort :zero])
(defn- bottom [_] [:pi [:sort :zero] [:var 0]])
(defn- deny [types] (telescope :pi types (fn [_] bottom)))
(defn- opposite [t] (deny [t]))

;; Encode a conjunction by its eliminator and a disjunction by one
;; continuation per alternative. All continuations conclude False.
(defn- formula [atoms [op x]]
  (case op
    :atom (nth atoms x)
    :const (if x (opposite bottom) bottom)
    :not (opposite (formula atoms x))
    :and (opposite (deny (mapv #(formula atoms %) x)))
    :or (deny (mapv #(opposite (formula atoms %)) x))))

(defn- decisive [terms assignment value]
  (or (first (filter #(= value (cert/truth (nth terms %) assignment))
                     (range (count terms))))
      (throw "No decisive component")))

;; Derive F for a known true subformula, or F -> False for a false one.
;; The environment contains evidence of the assigned polarity only.
(defn- witness [atoms assignment facts term positive]
  (let [[op x] term sub (fn [child polarity] (witness atoms assignment facts child polarity))
        ty #(formula atoms %)]
    (case op
      :atom (get facts x)
      :const (lambdas [bottom] first)
      :not (if positive (sub x false)
             (lambdas [(ty term)] #(call (first %) [(sub x true)])))
      :and (if positive
             (lambdas [(deny (mapv ty x))]
                      #(call (first %) (mapv (fn [a] (sub a true)) x)))
             (let [i (decisive x assignment false)]
               (lambdas [(ty term)]
                 (fn [[pair]]
                   (call pair [(lambdas (mapv ty x)
                                 #(call (sub (nth x i) false) [(nth % i)]))])))))
      :or (if positive
            (let [i (decisive x assignment true)]
              (lambdas (mapv #(opposite (ty %)) x)
                       #(call (nth % i) [(sub (nth x i) true)])))
            (lambdas [(ty term)]
                     #(call (first %) (mapv (fn [a] (sub a false)) x)))))))

(defn- refute [atoms formulas roots proof assignment facts leaf]
  (case (:rule proof)
    :boolean (let [i (decisive formulas assignment false)]
               (call (witness atoms assignment facts (nth formulas i) false) [(nth roots i)]))
    :split (let [id (:atom proof) p (nth atoms id)
                 branch (fn [side polarity domain]
                          (lambdas [domain]
                            (fn [[evidence]]
                              (refute atoms formulas roots (get proof side)
                                      (assoc assignment id polarity) (assoc facts id evidence) leaf))))]
             ;; A refutation under P is exactly the premise required by
             ;; the branch under not-P. No excluded-middle axiom is used.
             (call (branch :no false (opposite p)) [(branch :yes true p)]))
    :linear (leaf (:weights proof) assignment facts)
    (throw "Unsupported proof rule")))

;; A shared normalized subtree can occur many times in the emitted
;; tree. Count occurrences, including repeated roots, before elaboration.
(defn- within-budget? [roots nodes]
  (loop [todo (vec roots) remaining 512]
    (cond
      (empty? todo) true
      (or (zero? remaining) (> (* nodes (- 513 remaining)) 65536)) false
      :else
      (let [[op x] (peek todo) tail (pop todo)]
        (recur (case op
                 :not (conj tail x)
                 :and (into tail x)
                 :or (into tail x)
                 tail)
               (dec remaining))))))

(defn- build [op {:keys [atoms formulas]} proof]
  ((telescope op (vec (repeat (count atoms) prop))
     (fn [variables]
       (telescope op (mapv #(formula variables %) formulas)
         (fn [roots]
           (if (= op :pi) bottom
             (refute variables formulas roots proof {} {} nil)))))) 0))

(defn check
  "Reconstruct a closed kernel refutation of the normalized Boolean
   assertions and negated claim. Return both terms for independent replay.
   The normalization and connection to source are separate obligations."
  [problem certificate]
  (try
    (let [validation (cert/check problem certificate)]
      (if-not (= :checked (:status validation))
        {:status :unverified :reason :certificate}
        (let [prepared (cert/prepare problem (:rules certificate))]
          (cond
            (not (every? #(= :boolean (:kind %)) (:atoms prepared)))
            {:status :unverified :reason :arithmetic}
            (not (within-budget? (:formulas prepared) (:nodes validation)))
            {:status :unverified :reason :reconstruction-budget}
            :else
            (let [goal (build :pi prepared nil)
                  evidence (build :lambda prepared (:proof certificate))]
              (assoc (kernel/check goal evidence)
                     :scope :normalized-boolean-refutation
                     :statement (:statement prepared) :goal goal :evidence evidence
                     :source-connection :not-established))))))
    (catch Exception e {:status :unverified :reason :reconstruction :detail (str e)})))

(defn- model [& path] [:const (into ["Enchant" "Linear"] path) []])
(defn- apply-term [head & args] (reduce (fn [f x] [:app f x]) head args))
(defn- natural [n] [:nat (str n)])
(defn- integer [n]
  (if (neg? n)
    (apply-term [:const ["Int" "negSucc"] []] (natural (- -1 n)))
    (apply-term [:const ["Int" "ofNat"] []] (natural n))))

(defn- encode-row [columns row]
  (when (= :linear (:kind row))
    [(reduce (fn [tail x]
               (apply-term (model "Vec" "cons") (integer (get (:coeff row) x 0)) tail))
             (model "Vec" "nil") (reverse columns))
     (integer (:bound row))]))

(defn- contradiction [point rows weights assignment facts]
  (fn [depth]
    (let [p (point depth)
          step (fn [[tail evidence] [id weight]]
                 (let [[a b] (nth rows id) proof ((get facts id) depth)
                       [x y h] (if (get assignment id) [a b proof]
                                 [(apply-term (model "complement") a)
                                  (apply-term (model "strict") b)
                                  (apply-term (model "other") p a b proof)])
                       w (natural (dec weight))]
                   [(apply-term (model "Rows" "cons") w x y tail)
                    (apply-term (model "extend") p w x y tail h evidence)]))
          [terms evidence] (reduce step [(model "Rows" "nil") (apply-term (model "empty") p)]
                                   (reverse weights))
          refl (apply-term [:const ["Eq" "refl"] [[:succ :zero]]]
                           [:const ["Bool"] []] [:const ["Bool" "true"] []])]
      (apply-term (model "refute") terms refl refl p evidence))))

(defn- mixed [op rows formulas proof]
  (let [positions (keep-indexed (fn [i r] (when-not r i)) rows)
        domains (into [(fn [_] (model "Point"))] (repeat (count positions) prop))]
    ((telescope op domains
       (fn [params]
         (let [point (first params) bools (zipmap positions (rest params))
               atoms (mapv (fn [i]
                             (if-let [[a b] (nth rows i)]
                               (fn [d] (apply-term (model "row") (point d) a b))
                               (get bools i)))
                           (range (count rows)))
               leaf (fn [weights assignment facts]
                      (contradiction point rows weights assignment facts))]
           (telescope op (mapv #(formula atoms %) formulas)
             (fn [roots]
               (if (= op :pi) bottom
                 (refute atoms formulas roots proof {} {} leaf))))))) 0)))

;; Each extension embeds its remaining rows as a type argument.
;; Charge for those repeated suffixes before constructing any terms.
(defn- row-cost [proof]
  (case (:rule proof)
    :split (+ (row-cost (:yes proof)) (row-cost (:no proof)))
    :linear (let [n (count (:weights proof))] (* n (+ 3 n)))
    :boolean 0))

(def ^:private linear-digest "2d2ded09b28192c327f14d87084f93c088511220cb58612463be25374043d15c")

(defn- check-linear-base! [base]
  ;; Bind the meanings of row, Point and refute before generating a theorem.
  (when-not (= linear-digest (ec.io.crypto/hex-encode (ec.io.crypto/sha256 base)))
    (throw "Expected the pinned Enchant.Linear export")))

(defn- build-linear-item [problem certificate]
  (let [validation (cert/check problem certificate)]
    (when-not (= :checked (:status validation)) (throw "Invalid certificate"))
    (let [{:keys [atoms formulas statement]} (cert/prepare problem (:rules certificate))
          columns (vec (sort (distinct (mapcat #(keys (:coeff %)) atoms))))]
      (when-not (and (some #(= :linear (:kind %)) atoms)
                     (every? #(contains? #{:boolean :linear} (:kind %)) atoms)
                     (<= (count columns) 32)
                     (<= (* (inc (count columns)) (row-cost (:proof certificate))) 65536)
                     (within-budget? formulas (* (inc (count columns)) (:nodes validation))))
        (throw "Unsupported reconstruction or expansion limit"))
      (let [rows (mapv #(encode-row columns %) atoms)]
        {:goal (mixed :pi rows formulas nil)
         :evidence (mixed :lambda rows formulas (:proof certificate))
         :columns columns :booleans (mapv :name (filter #(= :boolean (:kind %)) atoms))
         :statement statement}))))

(defn propose-linear
  "Construct a refutation of the normalized formulas over integer
   valuations and Boolean atoms. Pass the raw linear.ndjson text as base.
   The result requires full replay with the propext policy."
  [base name problem certificate]
  (check-linear-base! base)
  (let [{:keys [goal evidence columns booleans statement]} (build-linear-item problem certificate)]
    {:graph (lean/propose (lean/decode base) name [] goal evidence)
     :columns columns :booleans booleans :statement statement
     :scope :normalized-integer-refutation
     :source-connection :not-established :compiler-proof-authority false}))

(defn propose-linear-batch
  "Construct one Lean graph extending the pinned Enchant.Linear export with
   multiple normalized integer refutations. All branches share one replay."
  [base items]
  (check-linear-base! base)
  (when-not (and (vector? items) (seq items) (<= (count items) 32))
    (throw "Expected 1 to 32 linear branch obligations"))
  (let [built (mapv (fn [{:keys [name problem certificate]}]
                      (assoc (build-linear-item problem certificate) :name name))
                    items)
        graph (reduce (fn [g {:keys [name goal evidence]}]
                        (lean/propose g name [] goal evidence))
                      (lean/decode base) built)]
    {:graph graph :branches (count built) :statements (mapv :statement built)
     :scope :normalized-integer-refutation
     :source-connection :not-established :compiler-proof-authority false}))

(defn- replay-proposal [make policy]
  (try
    (let [proposal (make)
          result (kernel/replay (:graph proposal) policy)]
      (merge proposal (select-keys result [:status :checked :axioms :declaration :reason
                                           :message :reduction-limit :peak-reduction])))
    (catch Exception e
      {:status :unverified :reason :reconstruction :detail (str e)
       :source-connection :not-established :compiler-proof-authority false})))

(defn check-linear
  "Reconstruct and locally check a normalized integer refutation.
   Supply the pinned base text, a fresh theorem name, the problem,
   its certificate and an explicit kernel axiom policy. The returned
   graph can be replayed independently. Only the normalized formulas
   fall within this judgment."
  [base name problem certificate policy]
  (replay-proposal #(propose-linear base name problem certificate) policy))

(defn check-linear-batch
  "Reconstruct and locally check a batch of normalized integer refutations
   in one kernel replay over the pinned Enchant.Linear export."
  [base items policy]
  (replay-proposal #(propose-linear-batch base items) policy))

;; Reflect only the affine syntax represented by Enchant.Linear.Expr.
;; Bound expanded occurrences before invoking the arithmetic collector.
(defn- reflect-int [term columns]
  (let [remaining (atom 256)
        times (fn [k x] (apply-term (model "Expr" "mul") (integer k) x))
        plus (fn [x y] (apply-term (model "Expr" "add") x y))]
    (letfn [(emit [t depth]
              (when (or (> depth 48) (neg? (swap! remaining dec)))
                (throw "Affine expression too large"))
              (let [[x y] (:args t) d (inc depth)]
                (case (:op t)
                  :int (apply-term (model "Expr" "lit") (integer (:data t)))
                  :var (apply-term (model "Expr" "col") (natural (get columns (:data t))))
                  :add (plus (emit x d) (emit y d))
                  :neg (times -1 (emit x d))
                  :sub (plus (emit x d) (times -1 (emit y d)))
                  :mul (cond
                         (= :int (:op x)) (times (:data x) (emit y d))
                         (= :int (:op y)) (times (:data y) (emit x d))
                         :else (throw "Expected literal multiplication"))
                  (throw "Unsupported affine operation"))))]
      (emit term 0))))

(defn- row-proof [columns term]
  (let [_ (when-not (and (= :le (:op term)) (<= (count columns) 32)) (throw "Expected an affine inequality"))
        ids (zipmap columns (range (count columns)))
        [left right] (mapv #(reflect-int % ids) (:args term))
        {:keys [row factor remainder]} (cert/normalization-witness term)
        [coeff bound] (encode-row columns row)
        gap (- (dec factor) remainder)
        _ (when-not (<= 0 remainder (dec factor)) (throw "Invalid rounding witness"))
        hz (apply-term [:const ["Eq" "refl"] [[:succ :zero]]]
                       [:const ["Bool"] []] [:const ["Bool" "true"] []])
        hb (apply-term [:const ["Eq" "refl"] [[:succ :zero]]]
                       [:const ["Int"] []] (integer (- (+ (* factor (:bound row)) remainder))))
        goal (apply-term (model "corresponds") left right coeff bound)
        evidence (apply-term (model "normalize") left right coeff bound
                             (natural remainder) (natural gap) hz hb)]
    {:left left :right right :coeff coeff :bound bound :evidence evidence :goal goal
     :row row :factor factor :remainder remainder}))

(defn propose-normalization
  "Propose a theorem relating a nonconstant affine Int inequality to
   its certificate row for all integer valuations. Requires replay."
  [base name term]
  (when-not (= "9a6958d83785a08f86ebd984237cca12ecf2906e2885a500c7f80ddcc71feb5c"
               (ec.io.crypto/hex-encode (ec.io.crypto/sha256 base)))
    (throw "Expected the pinned normalization export"))
  (t/validate! [term])
  (let [columns (vec (sort (distinct (map :data (t/variables [term])))))
        {:keys [goal evidence row factor remainder]} (row-proof columns term)]
    {:graph (lean/propose (lean/decode base) name [] goal evidence)
     :columns columns :row row :factor factor :remainder remainder
     :scope :affine-row-equivalence :source-connection :not-established
     :compiler-proof-authority false}))

(defn check-normalization
  "Check affine row equivalence under an explicit axiom policy. The
   result concerns reflected expressions over mathematical integers."
  [base name term policy]
  (replay-proposal #(propose-normalization base name term) policy))

;; Project each source hypothesis through its checked equivalence. After
;; those applications the remaining refutation consumes the negated row.
;; The conclusion lemma eliminates this double negation for integer order.
(defn- transport [op inputs target rows formulas proof]
  (let [assumptions (vec (keep identity inputs))
        source (fn [p row]
                 (fn [d] (apply-term (model "source") (p d) (:left row) (:right row))))
        transport-row (fn [direction row p]
              (fn [d]
                (apply-term (model direction) (:left row) (:right row) (:coeff row) (:bound row)
                            (:evidence row) (p d))))]
    ((telescope op [(fn [_] (model "Point"))]
       (fn [[p]]
         (telescope op (mapv #(source p %) assumptions)
           (fn [locals]
             (if (= op :pi)
               (source p target)
               (let [refutation (mixed :lambda rows formulas proof)
                     args (loop [pending inputs hs locals out [p]]
                            (if (empty? pending) out
                              (if-let [row (first pending)]
                                (recur (rest pending) (rest hs)
                                       (conj out (call (transport-row "forward" row p) [(first hs)])))
                                (recur (rest pending) hs (conj out (lambdas [bottom] first))))))]
                 (call (transport-row "conclude" target p) [(call (fn [_] refutation) args)]))))))) 0)))

;; The operational tree preserves the source operand order. In particular
;; it cannot silently substitute addition for subtraction or exchange the
;; arguments of multiplication. The library proves their correspondence
;; to the reflected mathematical term through conversion at each use.
(defn- tree [ids term]
  (let [[x y] (:args term)]
    (case (:op term)
      :int (apply-term (model "Tree" "lit") (integer (:data term)))
      :var (apply-term (model "Tree" "col") (natural (get ids (:data term))))
      :add (apply-term (model "Tree" "add") (tree ids x) (tree ids y))
      :sub (apply-term (model "Tree" "sub") (tree ids x) (tree ids y))
      :mul (if (= :int (:op x))
             (apply-term (model "Tree" "left") (integer (:data x)) (tree ids y))
             (apply-term (model "Tree" "right") (tree ids x) (integer (:data y))))
      (throw "Expected a binary integer machine operation"))))

(defn- machine-proof [op columns premises goal implication]
  (let [ids (zipmap columns (range (count columns)))
        encode (fn [term] (mapv #(tree ids %) (:args term)))
        pairs (mapv encode (remove #(= % (t/bool true)) premises))
        target (encode goal)
        node (fn [tag p [a b]] (fn [d] (apply-term (model tag) (p d) a b)))]
    ((telescope op [(fn [_] (model "Inputs"))]
       (fn [[p]]
         (telescope op (mapv #(node "test" p %) pairs)
           (fn [hs]
             (if (= op :pi)
               (node "test" p target)
               (let [convert (fn [pair h] (call (node "incoming" p pair) [h]))
                     point (fn [d] (apply-term (model "widen") (p d)))
                     result (call (fn [_] implication) (into [point] (mapv convert pairs hs)))]
                 (call (node "outgoing" p target) [result]))))))) 0)))

(defn- implication [base name problem certificate machine?]
  (when-not (and (vector? (:assertions problem)) (< (count (:assertions problem)) 32))
    (throw "Expected fewer than 32 affine premises"))
  (let [roots (conj (mapv :term (:assertions problem)) (:claim problem))
        _ (t/validate! roots)
        columns (vec (sort (distinct (map :data (t/variables roots)))))
        _ (when (> (count columns) 32) (throw "Too many affine variables"))
        emit #(when-not (= % (t/bool true)) (row-proof columns %))
        inputs (mapv emit (butlast roots))
        claim (last roots)
        ;; q/prove adds the definedness condition to the requested claim.
        goal (if (and (= :and (:op claim)) (= 2 (count (:args claim)))
                      (= (t/bool true) (first (:args claim))))
               (second (:args claim)) claim)
        target (row-proof columns goal)
        validation (cert/check problem certificate)
        _ (when-not (= :checked (:status validation)) (throw "Invalid affine certificate"))
        {:keys [atoms formulas statement]} (cert/prepare problem (:rules certificate))
        ids (zipmap atoms (range (count atoms)))
        atom-for (fn [p] [:atom (get ids (:row p))])
        expected (conj (mapv #(if % (atom-for %) [:const true]) inputs) [:not (atom-for target)])
        _ (when-not (and (= expected formulas) (every? #(= :linear (:kind %)) atoms)
                         (<= (* (inc (count columns)) (row-cost (:proof certificate))) 65536)
                         (within-budget? formulas (* (inc (count columns)) (:nodes validation))))
            (throw "Certificate does not match the reflected comparisons or exceeds the budget"))
        rows (mapv #(encode-row columns %) atoms)
        build #(transport % inputs target rows formulas (:proof certificate))
        wrap (fn [op] (if machine?
                        (machine-proof op columns (butlast roots) goal (when (= op :lambda) (build op)))
                        (build op)))]
    {:graph (lean/propose (lean/decode base) name [] (wrap :pi) (wrap :lambda))
     :columns columns :statement statement :scope (if machine? :integer-machine-implication :affine-implication)
     :source-connection :not-established :compiler-proof-authority false}))

(defn propose-affine
  "Build the original affine implication over integer points. Only
   true and nonconstant affine inequalities are accepted as premises."
  [base name problem certificate]
  (when-not (= "0ac98906ad89d73d6ff1ec3f4a7fa9a7794331183000c143ee9d6076e00557e2"
               (ec.io.crypto/hex-encode (ec.io.crypto/sha256 base)))
    (throw "Expected the pinned affine transfer export"))
  (implication base name problem certificate false))

(defn check-affine
  "Check an affine implication over reflected mathematical integers.
   Supply the pinned transfer export, name, query, certificate and policy."
  [base name problem certificate policy]
  (replay-proposal #(propose-affine base name problem certificate) policy))

(defn propose-machine
  "Build a proof about the signed 64-bit evaluator with integer fallback.
   The pinned model and generated theorem still require full replay."
  [base name problem certificate]
  (when-not (= "e643ed5df0f95aa8495fc0be74ba890217ed1d5591eeb694342a135a89bced0a"
               (ec.io.crypto/hex-encode (ec.io.crypto/sha256 base)))
    (throw "Expected the pinned integer machine export"))
  (implication base name problem certificate true))

(defn check-machine
  "Check a binary affine implication against the operational model."
  [base name problem certificate policy]
  (replay-proposal #(propose-machine base name problem certificate) policy))
