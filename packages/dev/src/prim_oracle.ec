(ns dev.prim-oracle
  "Differential native-vs-pure oracle for first-class `Value::Prim` handles.

   Every upgraded core or package function registers its portable pure-Enchant
   reference implementation in the ephemeral `prim-fallbacks` registry. This
   oracle runs identical edge-case corpora through BOTH the native `Value::Prim`
   and the pure-Enchant closure, reporting any semantic divergence and measuring
   real native speedup ratios.")

(def default-corpora
  "Edge-case argument tuples per canonical primitive name."
  {"mapv"
   [[inc []]
    [inc [1 2 3 4 5]]
    [inc '(10 20 30)]
    [:k [{:k 1} {:k nil} {:other 2} {:k "é"}]]
    [(fn [a b] (+ a b)) [1 2 3] [10 20 30]]]

   "filterv"
   [[even? []]
    [even? [1 2 3 4 5 6]]
    [:ok [{:ok true :id 1} {:ok false :id 2} {:id 3} {:ok 1 :id 4}]]
    [some? [nil 1 nil false 0 ""]]]

   "keep"
   [[(fn [x] (when (even? x) (* x 10))) [1 2 3 4 5]]
    [:v [{:v 1} {} {:v false} {:v nil} {:v 3}]]
    [identity []]]

   "some"
   [[even? []]
    [even? [1 3 5 7]]
    [even? [1 3 4 7]]
    [:v [{} {:v nil} {:v false} {:v 42} {:v 99}]]]

   "every?"
   [[even? []]
    [even? [2 4 6]]
    [even? [2 3 6]]
    [:ok [{:ok 1} {:ok true}]]
    [:ok [{:ok 1} {:ok false}]]]

   "group-by"
   [[even? []]
    [even? [1 2 3 4 5 6]]
    [:t [{:t :a :v 1} {:t :b :v 2} {:t :a :v 3} {:v 4}]]]

   "reduce"
   [[+ [1 2 3 4 5]]
    [+ 100 []]
    [+ 100 [1 2 3]]
    [conj [] '(1 2 3)]
    [(fn [acc x] (if (> x 3) (reduced acc) (+ acc x))) 0 [1 2 3 4 5]]]

   "reverse"
   [[[]]
    [[1]]
    [[1 2 3 4 5]]
    ['(10 20 30)]
    [nil]]

   "into"
   [[[] [1 2 3]]
    [[1 2] '(3 4 5)]
    [#{} [1 2 2 3 1]]
    [{} [[:a 1] [:b 2]]]
    [[1] nil]]

   "vec"
   [[nil]
    [[]]
    [[1 2 3]]
    ['(4 5 6)]
    [#{1}]]

   "second"
   [[nil]
    [[]]
    [[42]]
    [[1 2 3]]
    ['(:a :b :c)]]

   "datom.codec.native/encode-int"
   [[0]
    [1]
    [-1]
    [42]
    [-999999]
    [1000000000]
    [-1000000000]]

   "datom.codec.native/decode-int"
   [[(ec.data.bytes/from-iolist [128 0 0 0 0 0 0 0])]
    [(ec.data.bytes/from-iolist [128 0 0 0 0 0 0 42])]
    [(ec.data.bytes/from-iolist [127 255 255 255 255 255 255 255])]]

   "datom.codec.native/encode-float"
   [[0.0]
    [1.5]
    [-1.5]
    [3.141592653589793]
    [-1024.25]]

   "datom.codec.native/escape-nul"
   [[(ec.data.bytes/from-iolist [65 66 67])]
    [(ec.data.bytes/from-iolist [65 0 66 0 67])]
    [(ec.data.bytes/from-iolist [])]]

   "ec.html/escape"
   [[""]
    ["plain text 123"]
    ["<script>alert(\"x\" & 'y')</script>"]
    ["café & résumé <tag>"]]

   "ec.html/normalize"
   [[:div]
    ["hello"]
    [[:div {:class "a"} "hi" nil ["nested" [:span "ok"]]]]
    [[:ul (list [:li "1"] [:li "2"])]]]

   "ec.html/realize"
   [[[:div {:class "plain"} "hi"]]
    [[:p "text"]]]})

(defn- safe-call [f args]
  (try
    [:ok (apply f args)]
    (catch Exception e
      [:err (str e)])))

(defn- normalize-result [prim-name res]
  (if (= (first res) :ok)
    (let [v (second res)]
      ;; Lazy seq functions compare by realized vector; byte codecs compare by exact raw byte sequence.
      [:ok (cond
             (or (= prim-name "keep") (= prim-name "reverse")) (vec v)
             (= prim-name "datom.codec.native/escape-nul") (vec (ec.data.bytes/to-list v))
             :else v)])
    res))

(defn check-prim
  "Differentially test native `Value::Prim` against its pure-Enchant fallback on `cases`."
  [prim-name cases]
  (let [pure-fn (prim-fallbacks prim-name)
        prim-fn (try (ec.kernel/prim prim-name) (catch _ nil))]
    (cond
      (nil? pure-fn) {:prim prim-name :status :no-fallback}
      (nil? prim-fn) {:prim prim-name :status :no-prim}
      :else
      (let [mismatches
            (reduce
              (fn [acc args]
                (let [r-prim (normalize-result prim-name (safe-call prim-fn args))
                      r-pure (normalize-result prim-name (safe-call pure-fn args))]
                  (if (= r-prim r-pure)
                    acc
                    (conj acc {:args args :prim r-prim :pure r-pure}))))
              []
              cases)]
        {:prim prim-name
         :status (if (empty? mismatches) :match :mismatch)
         :cases (count cases)
         :mismatches mismatches}))))

(defn benchmark-prim
  "Compare throughput of native `Value::Prim` vs pure-Enchant fallback over `iters` iterations."
  [prim-name args iters]
  (let [pure-fn (prim-fallbacks prim-name)
        prim-fn (try (ec.kernel/prim prim-name) (catch _ nil))]
    (when (and pure-fn prim-fn)
      ;; Warmup
      (dotimes [_ 20] (apply prim-fn args) (apply pure-fn args))
      (let [t0 (ec.core.time/mono)
            _ (dotimes [_ iters] (apply prim-fn args))
            t1 (ec.core.time/mono)
            _ (dotimes [_ iters] (apply pure-fn args))
            t2 (ec.core.time/mono)
            prim-ns (max 1 (- t1 t0))
            pure-ns (max 1 (- t2 t1))]
        {:prim prim-name
         :iters iters
         :prim-us (/ prim-ns 1000.0)
         :pure-us (/ pure-ns 1000.0)
         :speedup (/ (* 1.0 pure-ns) prim-ns)}))))

(defn verify-all!
  "Run the differential oracle over every registered fallback that has a corpus."
  ([] (verify-all! default-corpora))
  ([corpora]
   (let [registered (prim-fallbacks)
         results (reduce
                   (fn [acc [k cases]]
                     (if (contains? registered k)
                       (conj acc (check-prim k cases))
                       acc))
                   []
                   corpora)
         mismatches (filterv #(= :mismatch (:status %)) results)
         total-cases (reduce + 0 (map #(or (:cases %) 0) results))]
     {:ok? (empty? mismatches)
      :registered-fallbacks (count registered)
      :checked-prims (count results)
      :total-cases total-cases
      :mismatches mismatches
      :results results})))
