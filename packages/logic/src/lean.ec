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
  (when-not (and (int? i) (<= 0 i) (< i (size table)))
    (throw (ex-info "Invalid Lean reference" {:index i})))
  (if (vector? table) (nth table i)
    (nth (get table (bit-shift-right i 6)) (bit-and i 63))))

(defn name-at
  "Resolve a name index in an editable graph or a streamed graph."
  [g i]
  (when-not (and (int? i) (<= 0 i) (< i (size (:names g))))
    (throw (ex-info "Invalid Lean name index" {:reason :name-index :id i})))
  (at (:names g) i))

(defn term-at
  "Read one indexed node without expanding its children."
  [g i] (at (:terms g) i))

(defn- append-node [g key id node]
  (let [table (get g key)]
    (when-not (and (int? id) (= (size table) id))
      (throw (ex-info "Duplicate or nonsequential Lean index" {:table key :index id})))
    ;; Drop g's reference to table (and table's reference to page) before mutating
    ;; so FBIP sees rc == 1 and updates pages and tables in place (zero copy!).
    (let [g0 (assoc g key nil)]
      (assoc g0 key
        (if (vector? table) (conj table node)
          (let [page (bit-shift-right id 6)
                off (bit-and id 63)]
            (if (= off 0)
              (assoc table :size (inc id) page [node])
              (let [p (get table page)
                    t0 (assoc table page nil)]
                (assoc t0 :size (inc id) page (conj p node))))))))))

;; A compact level graph can describe an exponentially large expression.
;; Charge its expanded size before substitution or structural comparison.
;; Both max u u and imax u u are u, including when u is zero. Contract
;; only identical wire references and keep the original rows for export.
(defn- compute-level [g i tag v]
  (let [ls (:levels g) sizes (:level-sizes g)
        [term size depth]
        (case tag
          "param" [[:param (at (:names g) v)] 1 1]
          "succ" (let [[n h] (at sizes v)]
                   [[:succ (at ls v)] (inc n) (inc h)])
          (do
            (when-not (and (or (= tag "max") (= tag "imax")) (vector? v) (= 2 (count v)))
              (throw (ex-info "Malformed Lean universe" {:reason :level-shape :index i})))
            (let [[a b] v [n h] (at sizes a) [m k] (at sizes b)]
              (if (= a b) [(at ls a) n h]
                [[(if (= tag "max") :max :imax) (at ls a) (at ls b)]
                 (+ 1 n m) (inc (max h k))]))))]
    (when-not (and (<= size 50000) (<= depth 256))
      (throw (ex-info "Lean universe expansion limit"
                      {:reason :universe-budget :phase :levels :index i :weight size :depth depth})))
    [term [size depth]]))

(defn- add-level [g i tag v]
  ;; Compute level metadata in a separate frame so `:levels` and `:level-sizes`
  ;; are NOT pinned in local registers when `append-node` mutates them via FBIP!
  (let [[term sd] (compute-level g i tag v)]
    (append-node (append-node g :levels i term) :level-sizes i sd)))

(defn- expression [g tag v]
  (let [names (:names g) levels (:levels g) terms (:terms g)]
    (case tag
      "bvar" (do (when-not (and (int? v) (<= 0 v))
                   (demand false "Bad binder" {:index v}))
                 [:var v])
      "sort" [:sort (at levels v)]
      "const" [:const (at names (get v "name")) (mapv #(at levels %) (get v "us"))]
      "app" (let [f (get v "fn") a (get v "arg")]
              (at terms f) (at terms a)
              [:app f a])
      "lam" (let [t (get v "type") b (get v "body")]
              (at terms t) (at terms b)
              [:lambda t b (at names (get v "name")) (get v "binderInfo")])
      "forallE" (let [t (get v "type") b (get v "body")]
                  (at terms t) (at terms b)
                  [:pi t b (at names (get v "name")) (get v "binderInfo")])
      "letE" (let [t (get v "type") val (get v "value") b (get v "body")]
               (at terms t) (at terms val) (at terms b)
               [:let t val b (at names (get v "name")) (get v "nondep")])
      "proj" (let [s (get v "struct")]
               (at terms s)
               [:project (at names (get v "typeName")) (get v "idx") s])
      "natVal" [:nat v]
      "strVal" [:string v]
      "mdata" (let [e (get v "expr")]
                (at terms e)
                [:metadata e (get v "data")])
      (demand false "Unknown Lean expression" {:tag tag}))))

;; Minimum enclosing binder count for each shared node, in topological order.
(defn- term-depth [depths node]
  (let [[op a b c] node]
    (case op
      :var (inc a)
      :app (max (at depths a) (at depths b))
      :pi (max (at depths a) (dec (at depths b)))
      :lambda (max (at depths a) (dec (at depths b)))
      :let (max (at depths a) (at depths b) (dec (at depths c)))
      :project (at depths c)
      :metadata (at depths a)
      0)))

(defn- add-term [g id node]
  ;; Compute depth in a helper frame so `:depths` is NOT pinned in a local
  ;; register during `append-node` (preserves rc == 1 in-place FBIP!).
  (let [n (term-depth (:depths g) node)]
    (append-node (append-node g :terms id node) :depths id n)))

(defn- closed! [g i]
  (when-not (= 0 (at (:depths g) i))
    (throw (ex-info "Free variable in declaration" {:term i}))))

(def ^:private decl-kinds {"axiom" :axiom "def" :def "thm" :thm "opaque" :opaque "quot" :quot})
(def ^:private ind-kinds {"types" :types "ctors" :ctors "recs" :recs})

(defn- add-declaration [g kind d]
  (let [name (at (:names g) (get d "name")) t (get d "type") body (get d "value")]
    (closed! g t)
    (when (case kind :def true :thm true :opaque true false) (closed! g body))
    (doseq [rule (get d "rules" [])] (closed! g (get rule "rhs")))
    (when (contains? (:declarations g) name)
      (demand false "Duplicate Lean declaration" {:name name}))
    (assoc-in g [:declarations name] {:kind kind :type t :body body :source d})))

(defn- parse-ie-row [g row]
  ;; Direct frequency-ordered lookup avoids `(keys row)` lazy-seq allocation on every term!
  (cond
    (contains? row "app") (expression g "app" (get row "app"))
    (contains? row "const") (expression g "const" (get row "const"))
    (contains? row "bvar") (expression g "bvar" (get row "bvar"))
    (contains? row "lam") (expression g "lam" (get row "lam"))
    (contains? row "forallE") (expression g "forallE" (get row "forallE"))
    (contains? row "sort") (expression g "sort" (get row "sort"))
    (contains? row "letE") (expression g "letE" (get row "letE"))
    (contains? row "proj") (expression g "proj" (get row "proj"))
    (contains? row "natVal") (expression g "natVal" (get row "natVal"))
    (contains? row "strVal") (expression g "strVal" (get row "strVal"))
    (contains? row "mdata") (expression g "mdata" (get row "mdata"))
    :else (let [ks (keys row)
                tag (if (= "ie" (first ks)) (second ks) (first ks))]
            (expression g tag (get row tag)))))

(defn- parse-in-row [g row]
  (cond
    (contains? row "str") (let [v (get row "str")] (conj (at (:names g) (get v "pre")) (get v "str")))
    (contains? row "num") (let [v (get row "num")] (conj (at (:names g) (get v "pre")) (get v "i")))
    :else (demand false "Unknown Lean name" {})))

(defn- ingest [g row]
  (let [ie (get row "ie")]
    (if (some? ie)
      (do
        (when-not (= 2 (count row))
          (demand false "Expected one Lean constructor" {:fields (keys (dissoc row "ie"))}))
        (let [expr (parse-ie-row g row)]
          (add-term g ie expr)))
      (let [in-id (get row "in")]
        (if (some? in-id)
          (do
            (when-not (= 2 (count row))
              (demand false "Expected one Lean constructor" {:fields (keys (dissoc row "in"))}))
            (let [nm (parse-in-row g row)]
              (append-node g :names in-id nm)))
          (let [il (get row "il")]
            (if (some? il)
              (do
                (when-not (= 2 (count row))
                  (demand false "Expected one Lean constructor" {:fields (keys (dissoc row "il"))}))
                (cond
                  (contains? row "succ") (add-level g il "succ" (get row "succ"))
                  (contains? row "max") (add-level g il "max" (get row "max"))
                  (contains? row "imax") (add-level g il "imax" (get row "imax"))
                  (contains? row "param") (add-level g il "param" (get row "param"))
                  :else (let [ks (keys row)
                              tag (if (= "il" (first ks)) (second ks) (first ks))]
                          (add-level g il tag (get row tag)))))
              (do
                (when-not (= 1 (count row))
                  (demand false "Expected one Lean constructor" {:fields (keys row)}))
                (let [tag (first (keys row))
                      v (get row tag)]
                  (if (= tag "inductive")
                    (do
                      (when-not (and (seq (get v "types"))
                                     (vector? (get v "types")) (vector? (get v "ctors")) (vector? (get v "recs")))
                        (demand false "Malformed inductive group" {:reason :invalid-group}))
                      (reduce (fn [acc k] (reduce #(add-declaration %1 (ind-kinds k) %2) acc (get v k)))
                              g ["types" "ctors" "recs"]))
                    (if-let [kind (decl-kinds tag)]
                      (add-declaration g kind v)
                      (demand false "Unknown Lean declaration" {:tag tag}))))))))))))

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
  (let [fd (ec.io.fd/open path :read)]
    (try
      (let [size (ec.io.fd/size fd)]
        (loop [offset 0 carry "" state initial]
          (if (= size offset)
            (if (= "" carry) state (step state (ec.data.json/decode carry)))
            (let [[end text] (block fd offset size)
                  lines (ec.str/split (str carry text) "\n")
                  lim (dec (count lines))
                  next-state (loop [i 0 st state]
                               (if (= i lim) st
                                 (let [line (nth lines i)]
                                   (recur (inc i)
                                          (if (= "" line) st (step st (ec.data.json/decode line)))))))]
              (recur end (nth lines lim) next-state)))))
      (finally (ec.io.fd/close fd)))))

(defn fold-file
  "Read export records in order. Call step with accumulator, index and
   declaration row. Keep shared terms and discard consumed wire records.
   Access the paged tables through name-at and term."
  [path step initial]
  (let [fd (ec.io.fd/open path :read)]
    (try
      (let [size (ec.io.fd/size fd)
            [g acc]
            (loop [offset 0 carry "" g nil acc initial]
              (if (= size offset)
                (if (= "" carry)
                  [g acc]
                  (let [row (ec.data.json/decode carry)]
                    (if-not g
                      [(paged row) acc]
                      (let [prev-decls (count (:declarations g))
                            next-g (ingest g row)]
                        [next-g (if (= prev-decls (count (:declarations next-g)))
                                  acc (step acc next-g row))]))))
                (let [[end text] (block fd offset size)
                      lines (ec.str/split (str carry text) "\n")
                      lim (dec (count lines))
                      [ng nacc]
                      (loop [i 0 cur-g g cur-acc acc]
                        (if (= i lim)
                          [cur-g cur-acc]
                          (let [line (nth lines i)]
                            (if (= "" line)
                              (recur (inc i) cur-g cur-acc)
                              (let [row (ec.data.json/decode line)]
                                (if-not cur-g
                                  (recur (inc i) (paged row) cur-acc)
                                  (let [prev-decls (count (:declarations cur-g))
                                        next-g (ingest cur-g row)
                                        next-acc (if (= prev-decls (count (:declarations next-g)))
                                                   cur-acc (step cur-acc next-g row))]
                                    (recur (inc i) next-g next-acc))))))))]
                  (recur end (nth lines lim) ng nacc))))]
        (demand g "Missing export header" {})
        [g acc])
      (finally (ec.io.fd/close fd)))))

(defn encode [g]
  (str (string/join "\n" (map ec.data.json/encode (:records g))) "\n"))

(defn- check-edge! [i j]
  (when-not (and (int? j) (<= 0 j) (< j i))
    (throw (ex-info "Bad expression edge" {:reason :reference :index i :child j}))))

(defn- build-term-reader [g step shared]
  (let [memo-atom (or shared (atom {}))
        terms (:terms g)]
    (fn [root]
      ;; Each frame stores the continuation explicitly. Graph edges must
      ;; point backwards even when a caller supplies a hand-built graph.
      (loop [stack (cons [root nil] nil) depth 0 memo @memo-atom cnt (count @memo-atom)]
        (if (nil? stack)
          (do (reset! memo-atom memo) (get memo root))
          (let [frame (first stack)
                todo (next stack)
                i (nth frame 0)
                parent (nth frame 1)]
            (cond
              parent
              (let [[op a b c] parent
                    children (case op
                               :app [(get memo a) (get memo b)]
                               :pi [(get memo a) (get memo b)]
                               :lambda [(get memo a) (get memo b)]
                               :let [(get memo a) (get memo b) (get memo c)]
                               :project [(get memo c)]
                               :metadata [(get memo a)]
                               [])
                    v (step i parent children cnt)]
                (recur todo (dec depth) (assoc memo i v) (inc cnt)))
              (contains? memo i) (recur todo depth memo cnt)
              :else
              (let [node (at terms i)
                    [op a b c] node]
                (case op
                  :app (do (when-not (< depth 20000)
                             (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                           (check-edge! i b) (check-edge! i a)
                           (recur (cons [a nil] (cons [b nil] (cons [i node] todo)))
                                  (inc depth) memo cnt))
                  :pi (do (when-not (< depth 20000)
                            (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                          (check-edge! i b) (check-edge! i a)
                          (recur (cons [a nil] (cons [b nil] (cons [i node] todo)))
                                 (inc depth) memo cnt))
                  :lambda (do (when-not (< depth 20000)
                                (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                              (check-edge! i b) (check-edge! i a)
                              (recur (cons [a nil] (cons [b nil] (cons [i node] todo)))
                                     (inc depth) memo cnt))
                  :let (do (when-not (< depth 20000)
                             (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                           (check-edge! i c) (check-edge! i b) (check-edge! i a)
                           (recur (cons [a nil] (cons [b nil] (cons [c nil] (cons [i node] todo))))
                                  (inc depth) memo cnt))
                  :project (do (when-not (< depth 20000)
                                 (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                               (check-edge! i c)
                               (recur (cons [c nil] (cons [i node] todo))
                                      (inc depth) memo cnt))
                  :metadata (do (when-not (< depth 20000)
                                  (demand false "Lean traversal limit" {:reason :depth-budget :index i}))
                                (check-edge! i a)
                                (recur (cons [a nil] (cons [i node] todo))
                                       (inc depth) memo cnt))
                  (let [v (step i node [] cnt)]
                    (recur todo depth (assoc memo i v) (inc cnt))))))))))))

(defn term-reader
  "Build a memoized bottom-up reader for one graph. Step receives the
   index, raw node, ordered child results and number of completed nodes.
   An optional memo belongs to one append-only graph and stable step."
  [g step & [shared]]
  (build-term-reader g step shared))

(defn- check-storage [index cost]
  (when-not (<= cost 640000)
    (demand false "Lean shared storage limit"
            {:reason :expansion-budget :phase :templates :index index :weight cost})))

(defn- term-run [g root leaf share mode shared-memo]
  (let [compact? (= mode :compact)
        threshold (if compact? 32 128)
        terms (:terms g)
        vec-terms? (vector? terms)
        tsize (if vec-terms? (count terms) (:size terms))
        depths (when share (:depths g))
        use-sm? (and shared-memo (= mode :ordinary))
        write-sm? (and use-sm? (nil? share))
        sm-max-w (if share 127 50000)
        sm0 (when use-sm?
              (let [cur @shared-memo]
                (when write-sm? (reset! shared-memo nil))
                (if (or (nil? cur) (> (count cur) 16384)) {} cur)))]
    (loop [stack (list [root nil]) depth 0 memo {} sm sm0 n 0 n-upper 0 retained 0]
      (if (empty? stack)
        (let [res (first (get memo root))]
          (when write-sm?
            (reset! shared-memo sm))
          res)
        (let [frame (first stack)
              todo (next stack)
              i (first frame)
              parent (second frame)]
          (cond
            parent
            (let [op (first parent)
                  [out weight height]
                  (case op
                    :app (let [c0 (get memo (second parent)) c1 (get memo (nth parent 2))]
                           [[:app (first c0) (first c1)]
                            (+ 1 (second c0) (second c1))
                            (inc (max (nth c0 2) (nth c1 2)))])
                    :pi (let [c0 (get memo (second parent)) c1 (get memo (nth parent 2))]
                          [[:pi (first c0) (first c1)]
                           (+ 1 (second c0) (second c1))
                           (inc (max (nth c0 2) (nth c1 2)))])
                    :lambda (let [c0 (get memo (second parent)) c1 (get memo (nth parent 2))]
                              [[:lambda (first c0) (first c1)]
                               (+ 1 (second c0) (second c1))
                               (inc (max (nth c0 2) (nth c1 2)))])
                    :let (let [c0 (get memo (second parent)) c1 (get memo (nth parent 2)) c2 (get memo (nth parent 3))]
                           [[:let (first c0) (first c1) (first c2)]
                            (+ 1 (second c0) (second c1) (second c2))
                            (inc (max (max (nth c0 2) (nth c1 2)) (nth c2 2)))])
                    :project (let [c0 (get memo (nth parent 3))]
                               [[:project (second parent) (nth parent 2) (first c0)]
                                (inc (second c0))
                                (inc (nth c0 2))])
                    :metadata (let [c0 (get memo (second parent))]
                                [(if leaf (first c0) [:metadata (first c0) (nth parent 2)])
                                 (inc (second c0))
                                 (inc (nth c0 2))])
                    [(if leaf (leaf parent) parent) 1 1])]
              (when-not (<= height 256)
                (throw (ex-info "Lean depth limit" {:reason :depth-budget :index i})))
              (when (and (>= n 20000) (not (and compact? (pos? retained))))
                (throw (ex-info "Lean distinct node limit"
                                {:reason :expansion-budget :phase :distinct :index i :weight weight})))
              (when-not (<= weight (max 50000 (* 32 (inc n))))
                (throw (ex-info "Lean expansion limit" {:reason :expansion-budget :index i :weight weight})))
              (when compact?
                (check-storage i (+ (inc n) retained weight)))
              (if-let [shared (when (and share (= op :app) (>= weight threshold))
                                (share i (at depths i) out))]
                (let [size (inc (count (nth shared 2)))
                      next-ret (if compact? (+ retained weight size) retained)]
                  (when compact?
                    (check-storage i (+ (inc n) next-ret)))
                  (recur todo (dec depth) (assoc memo i [shared size 2]) sm (inc n) (inc n-upper) next-ret))
                (let [entry [out weight height]]
                  (recur todo (dec depth) (assoc memo i entry)
                         (if write-sm? (assoc sm i entry) sm)
                         (inc n) (inc n-upper) retained))))

            (contains? memo i)
            (recur todo depth memo sm n n-upper retained)

            :else
            (let [cached (when use-sm?
                           (when-let [c (get sm i)]
                             (when (and (<= (second c) sm-max-w)
                                        (< (+ n-upper (second c)) 20000)
                                        (<= (+ depth (nth c 2)) 20000))
                               c)))]
              (if cached
                (recur todo depth (assoc memo i cached) sm (inc n) (+ n-upper (second cached)) retained)
                (do
                  (when-not (and (int? i) (<= 0 i) (< i tsize))
                    (throw (ex-info "Invalid Lean reference" {:index i})))
                  (let [node (if vec-terms?
                               (nth terms i)
                               (nth (get terms (bit-shift-right i 6)) (bit-and i 63)))
                        op (nth node 0)]
                    (case op
                      (:app :pi :lambda)
                      (let [a (nth node 1) b (nth node 2)]
                        (when-not (< depth 20000)
                          (throw (ex-info "Lean traversal limit" {:reason :depth-budget :index i})))
                        (when-not (and (int? a) (<= 0 a) (< a i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child a})))
                        (when-not (and (int? b) (<= 0 b) (< b i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child b})))
                        (recur (cons [a nil] (cons [b nil] (cons [i node] todo)))
                               (inc depth) memo sm n n-upper retained))

                      :let
                      (let [a (nth node 1) b (nth node 2) c (nth node 3)]
                        (when-not (< depth 20000)
                          (throw (ex-info "Lean traversal limit" {:reason :depth-budget :index i})))
                        (when-not (and (int? a) (<= 0 a) (< a i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child a})))
                        (when-not (and (int? b) (<= 0 b) (< b i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child b})))
                        (when-not (and (int? c) (<= 0 c) (< c i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child c})))
                        (recur (cons [a nil] (cons [b nil] (cons [c nil] (cons [i node] todo))))
                               (inc depth) memo sm n n-upper retained))

                      :project
                      (let [c (nth node 3)]
                        (when-not (< depth 20000)
                          (throw (ex-info "Lean traversal limit" {:reason :depth-budget :index i})))
                        (when-not (and (int? c) (<= 0 c) (< c i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child c})))
                        (recur (cons [c nil] (cons [i node] todo))
                               (inc depth) memo sm n n-upper retained))

                      :metadata
                      (let [a (nth node 1)]
                        (when-not (< depth 20000)
                          (throw (ex-info "Lean traversal limit" {:reason :depth-budget :index i})))
                        (when-not (and (int? a) (<= 0 a) (< a i))
                          (throw (ex-info "Bad expression edge" {:reason :reference :index i :child a})))
                        (recur (cons [a nil] (cons [i node] todo))
                               (inc depth) memo sm n n-upper retained))

                      ;; Leaf node: materialize directly without pushing a parent frame
                      (let [out (if leaf (leaf node) node)
                            entry [out 1 1]]
                        (when (and (>= n 20000) (not (and compact? (pos? retained))))
                          (throw (ex-info "Lean distinct node limit"
                                          {:reason :expansion-budget :phase :distinct :index i :weight 1})))
                        (when compact?
                          (check-storage i (+ (inc n) retained 1)))
                        (recur todo depth (assoc memo i entry)
                               (if write-sm? (assoc sm i entry) sm)
                               (inc n) (inc n-upper) retained)))))))))))))

(defn term
  "Materialize a single root with sharing. A supplied leaf transform runs
   once per referenced leaf and drops metadata for kernel conversion.
   Compact mode cuts smaller templates and charges their aggregate size.
   An optional 6th argument `shared-memo` (atom) reuses bounded monomorphic
   subtrees across declarations in the same append-only graph."
  ([g root] (term g root nil))
  ([g root leaf] (term g root leaf nil))
  ([g root leaf share] (term g root leaf share :ordinary))
  ([g root leaf share mode] (term g root leaf share mode nil))
  ([g root leaf share mode shared-memo]
   (when-not (or (= mode :ordinary) (and (= mode :compact) share))
     (demand false "Compact terms require a template builder" {:reason :term-mode}))
   (if (and shared-memo (= mode :ordinary))
     (try (term-run g root leaf share :ordinary shared-memo)
          (catch Exception e
            (if (= :expansion-budget (:reason (ex-data e)))
              (term-run g root leaf share :ordinary nil)
              (throw e))))
     (term-run g root leaf share mode nil))))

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
                    binder (fn []
                             ;; Sequence side-effecting ID allocations explicitly so exported
                             ;; NDJSON never depends on map-literal hash iteration order.
                             (let [nm (named [(str "x" depth)])
                                   body (inside b)
                                   ty (child a)]
                               {"type" ty "body" body "name" nm "binderInfo" "default"}))]
                (demand (= arity (count node)) "Malformed core node" {:term node})
                (intern-expr
                  (case op
                    :var (do (demand (and (int? a) (<= 0 a) (< a depth))
                                     "Free variable in closed term" {:index a :depth depth})
                             {"bvar" a})
                    :sort {"sort" (universe a)}
                    :const (let [nm (named a) us (mapv universe b)]
                             {"const" {"name" nm "us" us}})
                    :app (let [arg (child b) fn-id (child a)]
                           {"app" {"fn" fn-id "arg" arg}})
                    :pi {"forallE" (binder)}
                    :lambda {"lam" (binder)}
                    :let (let [ty (child a) body (inside c) val (child b)]
                           {"letE" {"type" ty "value" val "body" body "name" 0 "nondep" false}})
                    :project (let [tn (named a) st (child c)]
                               {"proj" {"typeName" tn "idx" b "struct" st}})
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
