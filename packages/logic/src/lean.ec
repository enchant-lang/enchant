(ns logic.lean)

;; A declaration graph is inert. Names are vectors of string/numeric segments.
;; Terms share children by index. Keep the wire rows for complete re-emission,
;; including exporter-specific binder hints, recursor rules and metadata.
(defn- demand [ok message data]
  (when-not ok (throw (ex-info message data))))

;; A streamed graph retains older versions of its tables while appending.
;; Keep the immutable vector format for editing, but copy at most one
;; short page per append during file replay.
(def ^:private page-bits 6)
(def ^:private offset-mask (dec (bit-shift-left 1 page-bits)))

(defn- size [table]
  (if (vector? table) (count table) (:size table)))

(defn- at [table i]
  (demand (and (int? i) (<= 0 i) (< i (size table))) "Invalid Lean reference" {:index i})
  (if (vector? table) (nth table i)
    (nth (get table (bit-shift-right i page-bits)) (bit-and i offset-mask))))

(defn name-at
  "Resolve a name index in an editable graph or a streamed graph."
  [g i]
  (demand (and (int? i) (<= 0 i) (< i (size (:names g)))) "Invalid Lean name index"
          {:reason :name-index :id i})
  (at (:names g) i))

(defn term-at
  "Read one indexed node without expanding its children."
  [g i] (at (:terms g) i))

(defn- append-node [g key id node]
  (let [table (get g key)]
    (demand (and (int? id) (= (size table) id)) "Duplicate or nonsequential Lean index" {:table key :index id})
    (assoc g key
      (if (vector? table) (conj table node)
        (let [page (bit-shift-right id page-bits)]
          (assoc table :size (inc id) page (conj (get table page []) node)))))))

;; A compact level graph can describe an exponentially large expression.
;; Charge its expanded size before substitution or structural comparison.
;; Both max u u and imax u u are u, including when u is zero. Contract
;; only identical wire references and keep the original rows for export.
(defn- add-level [g i tag v]
  (let [ls (:levels g) sizes (:level-sizes g)
        [term size depth]
        (case tag
          "param" [[:param (at (:names g) v)] 1 1]
          "succ" (let [[n h] (at sizes v)]
                   [[:succ (at ls v)] (inc n) (inc h)])
          (do
            (demand (and (contains? #{"max" "imax"} tag) (vector? v) (= 2 (count v)))
                    "Malformed Lean universe" {:reason :level-shape :index i})
            (let [[a b] v [n h] (at sizes a) [m k] (at sizes b)]
              (if (= a b) [(at ls a) n h]
                [[(if (= tag "max") :max :imax) (at ls a) (at ls b)]
                 (+ 1 n m) (inc (max h k))]))))]
    (demand (and (<= size 50000) (<= depth 256))
            "Lean universe expansion limit"
            {:reason :universe-budget :phase :levels :index i :weight size :depth depth})
    (append-node (append-node g :levels i term) :level-sizes i [size depth])))

(defn- expression [g tag v]
  (let [names (:names g) levels (:levels g)
        ref (fn [i] (at (:terms g) i) i)
        field (fn [k] (ref (get v k)))]
    (case tag
      "bvar" (do (demand (and (int? v) (<= 0 v)) "Bad binder" {:index v}) [:var v])
      "sort" [:sort (at levels v)]
      "const" [:const (at names (get v "name")) (mapv #(at levels %) (get v "us"))]
      "app" [:app (field "fn") (field "arg")]
      "lam" [:lambda (field "type") (field "body") (at names (get v "name")) (get v "binderInfo")]
      "forallE" [:pi (field "type") (field "body") (at names (get v "name")) (get v "binderInfo")]
      "letE" [:let (field "type") (field "value") (field "body") (at names (get v "name")) (get v "nondep")]
      "proj" [:project (at names (get v "typeName")) (get v "idx") (field "struct")]
      "natVal" [:nat v]
      "strVal" [:string v]
      "mdata" [:metadata (field "expr") (get v "data")]
      (throw (ex-info "Unknown Lean expression" {:tag tag})))))

;; Minimum enclosing binder count for each shared node, in topological order.
(defn- add-term [g id node]
  (let [[op a b c] node
        need (fn [i] (at (:depths g) i))
        n (case op
            :var (inc a)
            :app (max (need a) (need b))
            :pi (max (need a) (dec (need b)))
            :lambda (max (need a) (dec (need b)))
            :let (max (need a) (need b) (dec (need c)))
            :project (need c)
            :metadata (need a)
            0)]
    (append-node (append-node g :terms id node) :depths id n)))

(defn- closed! [g i]
  (demand (zero? (at (:depths g) i)) "Free variable in declaration" {:term i}))

(defn- add-declaration [g kind d]
  (let [name (at (:names g) (get d "name")) t (get d "type") body (get d "value")]
    (closed! g t)
    (when (contains? #{:def :thm :opaque} kind) (closed! g body))
    (doseq [rule (get d "rules" [])] (closed! g (get rule "rhs")))
    (demand (not (contains? (:declarations g) name)) "Duplicate Lean declaration" {:name name})
    (assoc-in g [:declarations name] {:kind kind :type t :body body :source d})))

(defn- ingest [g row]
  (let [index (first (filter #(contains? row %) ["in" "il" "ie"]))
        fields (if index (dissoc row index) row)
        tag (first (keys fields)) v (get fields tag) i (get row index)]
    (demand (= 1 (count fields)) "Expected one Lean constructor" {:fields (keys fields)})
    (cond
      (= index "in")
      (append-node g :names i
        (conj (at (:names g) (get v "pre"))
          (case tag "str" (get v "str") "num" (get v "i") (throw "Unknown Lean name"))))
      (= index "il") (add-level g i tag v)
      (= index "ie") (add-term g i (expression g tag v))
      (= tag "inductive")
      (do
        (demand (and (seq (get v "types"))
                     (every? #(vector? (get v %)) ["types" "ctors" "recs"]))
                "Malformed inductive group" {:reason :invalid-group})
        (reduce (fn [acc k] (reduce #(add-declaration %1 (get {"types" :types "ctors" :ctors "recs" :recs} k) %2) acc (get v k)))
                g ["types" "ctors" "recs"]))
      (contains? #{"axiom" "def" "thm" "opaque" "quot"} tag)
      (add-declaration g (get {"axiom" :axiom "def" :def "thm" :thm "opaque" :opaque "quot" :quot} tag) v)
      :else (throw (ex-info "Unknown Lean declaration" {:tag tag})))))

(defn- start [row]
  (demand (= "3.1.0" (get-in row ["meta" "format" "version"]))
          "Expected lean4export 3.1.0" {})
  {:names [[]] :levels [:zero] :level-sizes [[1 1]] :terms [] :depths [] :declarations {}})

(defn- paged [row]
  (assoc (start row) :names {:size 1 0 [[]]} :levels {:size 1 0 [:zero]}
                     :level-sizes {:size 1 0 [[1 1]]}
                     :terms {:size 0} :depths {:size 0}))

(defn- editable [table]
  (vec (mapcat #(get table %) (range (bit-shift-right (+ (:size table) offset-mask) page-bits)))))

(defn decode [text]
  ;; Build through the same short pages as file replay. Flatten once
  ;; for clients that inspect and edit the indexed vectors directly.
  (let [lines (remove #(= "" %) (String/split text "\n"))
        rows (mapv ec.data.json/decode lines)
        g (reduce ingest (paged (first rows)) (rest rows))]
    (assoc (reduce #(update %1 %2 editable) g [:names :levels :level-sizes :terms :depths])
           :records rows :status :indexed)))

;; UTF-8 can straddle a block boundary. Re-read only the incomplete
;; suffix. An invalid byte inside a block or at EOF fails closed.
(defn- block [fd offset size]
  (let [bytes (ec.io.fd/pread fd offset (min 65536 (- size offset)))
        total (ec.data.bytes/size bytes)]
    (loop [n total]
      (demand (and (pos? n) (<= (- total n) 3)) "Invalid export encoding" {:offset offset})
      (if-let [text (ec.data.bytes/utf8 (ec.data.bytes/part bytes 0 n))]
        [(+ offset n) text]
        (recur (dec n))))))

(defn fold-records
  "Stream newline-delimited JSON, preserving UTF-8 across block boundaries."
  [path step initial]
  (let [consume (fn [state line]
                  (if (= "" line) state (step state (ec.data.json/decode line))))
        fd (ec.io.fd/open path :read)]
    (try
      (let [size (ec.io.fd/size fd)]
        (loop [offset 0 carry "" state initial]
          (if (= size offset)
            (consume state carry)
            (let [[end text] (block fd offset size)
                  lines (String/split (str carry text) "\n")]
              (recur end (last lines) (reduce consume state (butlast lines)))))))
      (finally (ec.io.fd/close fd)))))

(defn fold-file
  "Read export records in order. Call step with accumulator, index and
   declaration row. Keep shared terms and discard consumed wire records.
   Access the paged tables through name-at and term."
  [path step initial]
  (let [consume (fn [[g acc] row]
                  (if-not g
                    [(paged row) acc]
                    (let [next-g (ingest g row)]
                      [next-g (if (= (count (:declarations g)) (count (:declarations next-g)))
                                acc (step acc next-g row))])))
        [g acc] (fold-records path consume [nil initial])]
    (demand g "Missing export header" {})
    [g acc]))

(defn encode [g]
  (str (string/join "\n" (map ec.data.json/encode (:records g))) "\n"))

(defn- child-ids [node]
  (let [[op a b c] node]
    (case op
      :let [a b c] :project [c] :metadata [a]
      :pi [a b] :lambda [a b] :app [a b] [])))

(defn term-reader
  "Build a memoized bottom-up reader for one graph. Step receives the
   index, raw node, ordered child results and number of completed nodes.
   An optional memo belongs to one append-only graph and stable step."
  [g step & [shared]]
  (let [memo (or shared (atom {}))]
    (fn [root]
      ;; Each frame stores the continuation explicitly. Graph edges must
      ;; point backwards even when a caller supplies a hand-built graph.
      (loop [stack (list [root]) depth 0]
        (if (empty? stack)
          (get @memo root)
          (let [[i parent edges] (first stack)
                todo (next stack)]
            (cond
              parent
              (do (swap! memo assoc i (step i parent (mapv #(get @memo %) edges) (count @memo)))
                  (recur todo (dec depth)))
              (contains? @memo i) (recur todo depth)
              :else
              (let [node (term-at g i) ids (child-ids node)]
                (if (seq ids)
                  (do (demand (< depth 20000) "Lean traversal limit" {:reason :depth-budget :index i})
                      (recur (reduce (fn [pending j]
                                       (demand (and (int? j) (<= 0 j) (< j i)) "Bad expression edge"
                                               {:reason :reference :index i :child j})
                                       (cons [j] pending))
                                     (cons [i node ids] todo) (reverse ids))
                             (inc depth)))
                  (do (swap! memo assoc i (step i node [] (count @memo)))
                      (recur todo depth)))))))))))

(defn- check-storage [index cost]
  (demand (<= cost 640000) "Lean shared storage limit"
          {:reason :expansion-budget :phase :templates :index index :weight cost}))

(defn term
  "Materialize a single root with sharing. A supplied leaf transform runs
   once per referenced leaf and drops metadata for kernel conversion.
   Compact mode cuts smaller templates and charges their aggregate size."
  ([g root] (term g root nil))
  ([g root leaf] (term g root leaf nil))
  ([g root leaf share] (term g root leaf share :ordinary))
  ([g root leaf share mode]
   (demand (or (= mode :ordinary) (and (= mode :compact) share))
           "Compact terms require a template builder" {:reason :term-mode})
   (let [retained (when (= mode :compact) (atom 0))
         threshold (if retained 32 128)
         build
         (fn [i node children n]
           ;; Count repeated edges even when a child was already visited.
           (let [[op a b] node
                 weight (reduce #(+ %1 (second %2)) 1 children)
                 height (inc (reduce #(max %1 (nth %2 2)) 0 children))
                 child (fn [j] (first (nth children j)))
                 out (case op
                       :let [:let (child 0) (child 1) (child 2)]
                       :project [:project a b (child 0)]
                       :metadata (if leaf (child 0) [:metadata (child 0) b])
                       :pi [:pi (child 0) (child 1)]
                       :lambda [:lambda (child 0) (child 1)]
                       :app [:app (child 0) (child 1)]
                       (if leaf (leaf node) node))]
             (demand (<= height 256) "Lean depth limit" {:reason :depth-budget :index i})
             (when (and (>= n 20000) (not (and retained (pos? @retained))))
               (demand false "Lean distinct node limit"
                       {:reason :expansion-budget :phase :distinct :index i :weight weight}))
             (demand (<= weight (max 50000 (* 32 (inc n))))
                     "Lean expansion limit" {:reason :expansion-budget :index i :weight weight})
             ;; The compact reader charges each wire entry once and every
             ;; retained template by its expanded size up to nested handles.
             (when retained
               (check-storage i (+ (inc n) @retained weight)))
             ;; Templates are bounded above. Only the free variable slots
             ;; are traversed by an enclosing substitution.
             (if-let [shared (when (and share (= op :app) (>= weight threshold))
                               (share i (at (:depths g) i) out))]
               (let [size (inc (count (nth shared 2)))]
                 (when retained
                   (check-storage i (+ (inc n) (swap! retained + (+ weight size)))))
                 [shared size 2])
               [out weight height])))]
     (first ((term-reader g build) root)))))

(defn candidates [g goal]
  (vec (keep (fn [[name d]]
               (when (and (= :thm (:kind d)) (= goal (term g (:type d))))
                 name))
             (:declarations g))))

;; Author explicitly typed terms with lexical names. Resolve globals with
;; their exact segmented names and universe arguments, never by display name.
(defn lower [globals form]
  (letfn [(bind [env op bs body]
            (demand (and (vector? bs) (even? (count bs))) "Expected binder pairs" {:bindings bs})
            (if (empty? bs) (walk env body)
              (let [[x t] bs]
                (demand (symbol? x) "Expected binder name" {:binder x})
                [op (walk env t) (bind (cons x env) op (vec (drop 2 bs)) body)])))
          (walk [env x]
            (cond
              (symbol? x)
              (if-let [i (first (keep-indexed (fn [n y] (when (= y x) n)) env))]
                [:var i]
                (or (get globals x) (throw (ex-info "Unresolved constant" {:symbol x}))))
              (vector? x) x
              (and (seq? x) (contains? #{'forall 'fn 'fn-type} (first x)))
              (do (demand (= 3 (count x)) "Expected binders and one body" {:form x})
                  (bind env (if (= 'fn (first x)) :lambda :pi) (second x) (nth x 2)))
              (and (seq? x) (seq x))
              (reduce (fn [f arg] [:app f (walk env arg)]) (walk env (first x)) (rest x))
              :else (throw (ex-info "Use an explicit core literal" {:form x}))))]
    (walk [] form)))

(defn- positions [values]
  ;; Exporters can repeat a name or a level. Preserve the first wire ID.
  (atom (reduce-kv (fn [index i value]
                     (if (contains? index value) index (assoc index value i)))
                   {} values)))

(defn extend-graph [g rows]
  (assoc (reduce ingest g rows) :records (into (:records g) rows) :status :indexed))

;; Allocate fresh IDs after their dependencies. This builds a proposal.
;; Only an independent checker can accept it against an axiom policy.
(defn propose [g name params goal proof]
  ;; Index each wire expression once. A proposal can reuse a large
  ;; checked library. Preserve the first ID even when an exporter emits
  ;; multiple identical records. Compare the complete row without its ID.
  (let [state (atom g)
        names (positions (:names g)) levels (positions (:levels g))
        initial (reduce (fn [idx record]
                          (if-let [i (get record "ie")]
                            (let [key (dissoc record "ie")]
                              (if (contains? idx key) idx (assoc idx key i)))
                            idx))
                        {} (:records g))
        expressions (atom initial)]
    (letfn [(push [table index row]
              (let [id (count (get @state table))]
                (swap! state extend-graph [(assoc row index id)])
                (when-let [slots (case table :names names :levels levels nil)]
                  (let [value (nth (get @state table) id)]
                    (when-not (contains? @slots value) (swap! slots assoc value id))))
                id))
            (named [path]
              (demand (vector? path) "Expected a segmented name" {:name path})
              (or (get @names path)
                  (let [segment (last path)
                        pre (named (vec (butlast path)))]
                    (demand (or (string? segment) (int? segment)) "Invalid name" {:segment segment})
                    (push :names "in" (if (int? segment)
                      {"num" {"pre" pre "i" segment}} {"str" {"pre" pre "str" segment}})))))
            (universe [u]
              (or (get @levels u)
                  (let [[op a b] u]
                    (push :levels "il"
                      (case op
                        :param {"param" (named a)}
                        :succ {"succ" (universe a)}
                        :max {"max" [(universe a) (universe b)]}
                        :imax {"imax" [(universe a) (universe b)]}
                        (throw "Unsupported universe"))))))
            (intern-expr [row]
              (or (get @expressions row)
                  (let [i (push :terms "ie" row)]
                    (swap! expressions assoc row i)
                    i)))
            (emit [node depth]
              (let [[op a b c] node
                    arity (get {:var 2 :sort 2 :const 3 :app 3 :lambda 3 :pi 3
                                :let 4 :project 4 :nat 2 :string 2 :metadata 3} op)
                    child (fn [t] (emit t depth))
                    inside (fn [t] (emit t (inc depth)))
                    binder (fn [] {"type" (child a) "body" (inside b)
                                    "name" (named [(str "x" depth)]) "binderInfo" "default"})]
                (demand (= arity (count node)) "Malformed core node" {:term node})
                (intern-expr
                  (case op
                    :var (do (demand (and (int? a) (<= 0 a) (< a depth))
                                     "Free variable in closed term" {:index a :depth depth})
                             {"bvar" a})
                    :sort {"sort" (universe a)}
                    :const {"const" {"name" (named a) "us" (mapv universe b)}}
                    :app {"app" {"fn" (child a) "arg" (child b)}}
                    :pi {"forallE" (binder)}
                    :lambda {"lam" (binder)}
                    :let {"letE" {"type" (child a) "value" (child b) "body" (inside c)
                                  "name" 0 "nondep" false}}
                    :project {"proj" {"typeName" (named a) "idx" b "struct" (child c)}}
                    :nat {"natVal" a}
                    :string {"strVal" a}
                    :metadata {"mdata" {"expr" (child a) "data" b}}
                    (throw (ex-info "Unknown core term" {:term node}))))))]
      (let [id (named name) us (mapv named params)
            t (emit goal 0) v (emit proof 0)]
        (extend-graph @state [{"thm" {"name" id "levelParams" us "type" t "value" v "all" [id]}}])))))

(defn empty-graph []
  (decode (ec.data.json/encode
            {"meta" {"exporter" {"name" "Enchant" "version" "1"}
                     "lean" {"version" "4.36.0-rc1" "githash" "c9afcddf514a6772bd4d649f7cfc04eff0b9f15e"}
                     "format" {"version" "3.1.0"}}})))
