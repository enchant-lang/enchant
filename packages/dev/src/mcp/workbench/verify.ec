;; dev.mcp.workbench.verify — Lazy-Loaded Certified Proofs, Exact Optimizer & uKanren.
;;
;; Required on first `verify` tool call so cold Workbench startup never pays
;; the load cost of `logic` and `logic.proof.*`.

(ns ^:native dev.mcp.workbench.verify
  "Certified proofs, exact integer/Ratio partitioning, uKanren search, and sealed sandbox."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [dev.mcp.workbench.memory :as wb-mem]
            [logic]
            [logic.proof :as proof]
            [logic.proof.query :as pquery]
            [logic.proof.term :as pterm]
            [logic.proof.value :as pval]))

(defn- compile-proof-expr [env expr]
  (cond
    (boolean? expr) (pterm/bool expr)
    (int? expr)     (pterm/int expr)
    (symbol? expr)  (pterm/variable (name expr) (get env (name expr) pterm/Int))
    (sequential? expr)
    (let [op (first expr)
          args (mapv #(compile-proof-expr env %) (rest expr))]
      (case op
        +       (reduce (fn [a b] (pterm/app :add pterm/Int [a b] nil)) args)
        -       (if (= 1 (count args))
                  (pterm/app :neg pterm/Int args nil)
                  (reduce (fn [a b] (pterm/app :sub pterm/Int [a b] nil)) args))
        *       (reduce (fn [a b] (pterm/app :mul pterm/Int [a b] nil)) args)
        >=      (pterm/app :ge pterm/Bool args nil)
        <=      (pterm/app :le pterm/Bool args nil)
        >       (pterm/app :gt pterm/Bool args nil)
        <       (pterm/app :lt pterm/Bool args nil)
        =       (pterm/app :eq pterm/Bool args nil)
        not     (pterm/app :not pterm/Bool args nil)
        and     (pterm/app :and pterm/Bool args nil)
        or      (pterm/app :or pterm/Bool args nil)
        =>      (pterm/app :implies pterm/Bool args nil)
        implies (pterm/app :implies pterm/Bool args nil)
        (throw (ex-info (str "unsupported proof operator: " op) {:op op}))))
    :else (throw (ex-info (str "unsupported proof expression: " (pr-str expr)) {:expr expr}))))

(defn- compile-proof-statement [stmt]
  (if (:formal/query stmt)
    stmt
    (let [env (reduce-kv (fn [m k v]
                           (assoc m (if (keyword? k) (name k) (str k))
                                  (case v :bool pterm/Bool :int pterm/Int pterm/Int)))
                         {} (or (:vars stmt) {}))]
      (pquery/prove (pval/lift (compile-proof-expr env (:goal stmt)))
                    {:id (or (:id stmt) :wb-theorem)
                     :assumptions (mapv #(compile-proof-expr env %) (or (:assumptions stmt) []))}))))

(defn- lpt-pack [sorted k]
  (reduce (fn [bins item]
            (let [best-idx (loop [i 1 best 0 best-w (:total (nth bins 0))]
                             (if (>= i k)
                               best
                               (let [w (:total (nth bins i))]
                                 (if (< w best-w) (recur (inc i) i w) (recur (inc i) best best-w)))))
                  b (nth bins best-idx)]
              (assoc bins best-idx {:total (+ (:total b) (:weight item))
                                    :items (conj (:items b) item)})))
          (vec (repeat k {:total 0 :items []}))
          sorted))

(defn- exact-branch-and-bound [sorted k upper-bins]
  (let [n (count sorted)
        best-ms (atom (reduce max 0 (map :total upper-bins)))
        best-bins (atom upper-bins)
        total-w (reduce + 0 (map :weight sorted))
        lower-bound (max (:weight (first sorted)) (quot (+ total-w (dec k)) k))]
    (letfn [(dfs [idx loads assign]
              (when (< lower-bound @best-ms)
                (if (= idx n)
                  (let [ms (reduce max 0 loads)]
                    (when (< ms @best-ms)
                      (reset! best-ms ms)
                      (reset! best-bins
                              (reduce (fn [bs i]
                                        (let [bi (nth assign i)
                                              it (nth sorted i)]
                                          (update bs bi (fn [b] {:total (+ (:total b) (:weight it))
                                                                 :items (conj (:items b) it)}))))
                                      (vec (repeat k {:total 0 :items []}))
                                      (range n)))))
                  (let [w (:weight (nth sorted idx))]
                    (loop [bi 0 seen #{}]
                      (when (< bi k)
                        (let [cur (nth loads bi)
                              next-load (+ cur w)]
                          (when (and (not (contains? seen cur))
                                     (< next-load @best-ms))
                            (dfs (inc idx) (assoc loads bi next-load) (conj assign bi)))
                          (recur (inc bi) (conj seen cur)))))))))]
      (dfs 0 (vec (repeat k 0)) [])
      @best-bins)))

(defn- solve-partition [args t0]
  (let [k (let [kr (get args "bins")] (if (and (int? kr) (> kr 0)) kr 2))
        raw-items (cond
                    (vector? (get args "items"))
                    (map-indexed
                     (fn [i it]
                       (if (map? it)
                         {:name (str (or (get it "name") (get it "id") (str "item-" i)))
                          :weight (or (get it "weight") (get it "ms") (get it "cost") 0)}
                         {:name (str "item-" i) :weight it}))
                     (get args "items"))
                    (vector? (get args "weights"))
                    (map-indexed (fn [i w] {:name (str "item-" i) :weight w}) (get args "weights"))
                    :else nil)]
    (if (empty? raw-items)
      {:ok false :mode "optimize" :error "provide 'items' or 'weights'" :ms (- (wb-mem/now-ms) t0)}
      (let [all-int? (every? #(int? (:weight %)) raw-items)
            sorted (vec (sort-by #(- (:weight %)) raw-items))
            lpt (lpt-pack sorted k)
            exact? (and all-int? (<= (count sorted) 14) (<= k 6))
            packed (if exact? (exact-branch-and-bound sorted k lpt) lpt)
            totals (mapv :total packed)
            total-sum (reduce + 0 totals)
            makespan (reduce max 0 totals)
            ideal (if (> k 0) (/ total-sum k) 0)]
        {:ok true :mode "optimize"
         :algorithm (if exact? "branch-and-bound" "lpt")
         :optimality (if exact? "exact" "heuristic")
         :bins_count k :items_count (count sorted)
         :total_weight total-sum :ideal_per_bin (pr-str ideal)
         :makespan makespan :totals totals
         :bins (mapv (fn [idx b]
                       {"bin" idx "total" (:total b)
                        "items" (mapv #(hash-map "name" (:name %) "weight" (:weight %)) (:items b))})
                     (range k) packed)
         :ms (- (wb-mem/now-ms) t0)}))))

(defn handle-verify! [args fork-fn]
  (let [mode (str (or (get args "mode") "prove"))
        t0 (wb-mem/now-ms)]
    (case mode
      ("optimize" "partition") (solve-partition args t0)
      "prove"
      (try
        (let [stmt-raw (get args "statement")
              stmt (if (string? stmt-raw) (edn/read-string stmt-raw) stmt-raw)
              q (compile-proof-statement stmt)
              opts (cond-> {}
                     (int? (get args "nodes")) (assoc :nodes (get args "nodes"))
                     (int? (get args "rows"))  (assoc :rows (get args "rows")))
              res (proof/produce q opts)]
          {:ok (= :checked (:status res)) :mode "prove"
           :status (name (:status res)) :reason (when (:reason res) (name (:reason res)))
           :nodes (get-in res [:search :nodes]) :result (pr-str res) :ms (- (wb-mem/now-ms) t0)})
        (catch e
          {:ok false :mode "prove" :error (str e) :ms (- (wb-mem/now-ms) t0)}))
      "search"
      (let [code (str (or (get args "code") ""))]
        (if (str/blank? code)
          {:ok false :mode "search" :error "provide 'code' with (run n q ...)" :ms (- (wb-mem/now-ms) t0)}
          (let [wrapped (str "(do (require '[logic :refer [run fresh conde === numbero symbolo booleo stringo]]) "
                             "(let [== logic/===] " code "))")
                r (ec.eval/eval-captured "user" wrapped)]
            (if (:ok r)
              (let [sols (:value r)]
                {:ok true :mode "search"
                 :count (if (sequential? sols) (count sols) 1)
                 :solutions (pr-str sols) :out (:out r) :ms (- (wb-mem/now-ms) t0)})
              {:ok false :mode "search" :error (:error r)
               :hint "Use `(run n q goal...)` with symbol `q` (not `[q]`)." :ms (- (wb-mem/now-ms) t0)}))))
      "sandbox"
      (if fork-fn
        (fork-fn (str (or (get args "code") "nil")))
        {:ok false :mode "sandbox" :error "sandbox fork unavailable"})
      {:ok false :mode mode :error (str "unknown verify mode: " mode)})))
