(ns logic.lean.partition
  (:require [logic.kernel.level :as level] [logic.lean :as lean]))

(defn- model [& path] [:const (into ["Enchant" "Level"] path) []])
(defn- call [f & args] (reduce (fn [acc arg] [:app acc arg]) f args))

(defn- literal [n] [:nat (str n)])

;; First occurrence, left to right on both sides. Keep the inverse
;; vector as well as the forward map for checked path witnesses.
(defn- numbering [u v]
  (loop [todo (list u v) ids {} paths []]
    (if-let [t (first todo)]
      (let [tail (rest todo)]
        (if (= t :zero)
          (recur tail ids paths)
          (let [[op x y] t]
            (case op
              :param (if (contains? ids x)
                       (recur tail ids paths)
                       (recur tail (assoc ids x (literal (count paths))) (conj paths x)))
              :succ (recur (cons x tail) ids paths)
              (recur (cons x (cons y tail)) ids paths)))))
      [ids paths])))

(defn- reflexivity [ty term]
  (call [:const ["Eq" "refl"] [[:succ :zero]]] ty term))

(defn- expression [identify u]
  (if (= u :zero) (model "Expr" "zero")
    (let [[op x y] u]
      (case op
        :param (call (model "Expr" "param") (identify x))
        :succ (call (model "Expr" "next") (expression identify x))
        :max (call (model "Expr" "join") (expression identify x) (expression identify y))
        :imax (call (model "Expr" "imax") (expression identify x) (expression identify y))))))

(defn- tree [identify plan]
  (peek
    (reduce (fn [stack token]
              (if (= :leaf token)
                (conj stack (model "Plan" "leaf"))
                (let [left (peek stack) tail (pop stack)]
                  (conj (pop tail) (call (model "Plan" "split") (identify token) left (peek tail))))))
            [] (reverse plan))))

(defn propose
  "Specialize run_sound to a concrete universe comparison. Return a
   proposal with a shared variable numbering. Replay the complete result
   under the empty policy against the pinned model before using it."
  [graph name u v]
  (when-let [plan (level/partition-plan u v)]
    (let [[ids _] (numbering u v) identify #(get ids %)
          lhs (expression identify u) rhs (expression identify v)
          witness (tree identify plan)
          refl (reflexivity [:const ["Bool"] []] [:const ["Bool" "true"] []])
          proof (call (model "run_sound") lhs rhs witness refl)
          denote #(call (model "denote") [:var 0] %)
          goal [:pi (model "Valuation")
                (call [:const ["LE" "le"] [:zero]] [:const ["Nat"] []] [:const ["instLENat"] []]
                      (denote lhs) (denote rhs))]]
      {:graph (lean/propose graph name [] goal proof) :parameters ids :plan plan})))

(defn- values [ty xs]
  (reduce (fn [tail x] (call [:const ["List" "cons"] [:zero]] ty x tail))
          (call [:const ["List" "nil"] [:zero]] ty) (reverse xs)))

(defn- path-term [parts]
  (reduce (fn [tail x]
            (if (int? x) (call (model "Path" "number") (literal x) tail)
              (call (model "Path" "text")
                    (values [:const ["Nat"] []] (map literal (String/to_charlist x))) tail)))
          (model "Path" "root") (reverse parts)))

;; Keep the named term independent of the lookup table. In particular
;; a parameter carries the original path even when an index is wrong.
(defn- reading [ids key u]
  (let [ty (model "Path")
        named (fn [op & xs] (apply call (model "Named" op) ty xs))
        evidence (fn [op & xs] (apply call (model "Reads" op) ty key xs))]
    (if (= u :zero)
      [(model "Expr" "zero") (named "zero") (evidence "zero")]
      (let [[op x y] u]
        (if (= op :param)
          (let [k (get ids x) path (path-term x)
                eq (reflexivity (call [:const ["Option"] [:zero]] ty)
                                (call [:const ["Option" "some"] [:zero]] ty path))]
            [(call (model "Expr" "param") k) (named "param" path) (evidence "param" k path eq)])
          (let [[a l p] (reading ids key x)]
            (if (= op :succ)
              [(call (model "Expr" "next") a) (named "next" l) (evidence "next" a l p)]
              (let [[b r q] (reading ids key y) f (case op :max "join" :imax "imax")]
                [(call (model "Expr" f) a b) (named f l r) (evidence f a b l r p q)]))))))))

(defn propose-named
  "Build a comparison over paths with evidence for every parameter
   lookup. Replay against the pinned path model under the empty policy."
  [graph name u v]
  (when-let [plan (level/partition-plan u v)]
    (let [[ids paths] (numbering u v)
          ty (model "Path")
          table (values ty (map path-term paths))
          key (call (model "readKey") table)
          [a l p] (reading ids key u)
          [b r q] (reading ids key v)
          witness (tree #(get ids %) plan)
          proof (call (model "path_bound") table a b l r witness p q
                      (reflexivity [:const ["Bool"] []] [:const ["Bool" "true"] []]))
          meaning #(call (model "meaning") ty [:var 0] %)
          goal [:pi [:pi ty [:const ["Nat"] []]]
                (call [:const ["LE" "le"] [:zero]] [:const ["Nat"] []] [:const ["instLENat"] []]
                      (meaning l) (meaning r))]]
      {:graph (lean/propose graph name [] goal proof) :parameters ids :plan plan})))
