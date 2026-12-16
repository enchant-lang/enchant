(ns logic.lean.family (:require [logic.lean :as lean] [logic.kernel :as kernel] [logic.kernel.conversion :as conv]))

(defn- model [& path] [:const (into ["Enchant" "Typing"] path) []])
(defn- call [f & args] (reduce (fn [a b] [:app a b]) f args))
(defn- nat [n] [:nat (str n)])
(defn- symbol-term [n] (call (model "T" "const") (nat n)))
(defn- singleton [ty x]
  (call [:const ["List" "cons"] [:zero]] ty x (call [:const ["List" "nil"] [:zero]] ty)))

(defn- level [levels l]
  (cond (= :zero l) (nat 0)
        (contains? levels l) (get levels l)
        (and (vector? l) (= :succ (first l)))
        (let [previous (level levels (second l))]
          (if (and (empty? levels) (= :nat (first previous)))
            (nat (inc (parse-long (second previous))))
            (call [:const ["Nat" "succ"] []] previous)))
        :else (throw "Unsupported universe expression")))

(defn- reflect [{:keys [name us levels] :as ctx} [op a b] depth]
  (when (> depth 96) (throw "Family signature too deep"))
  (case op
    :sort (call (model "T" "sort") (level levels a))
    :var (call (model "T" "var") (nat a))
    :const (if (and (= a name) (= us b)) (symbol-term 0)
             (throw "Expected a closed family signature"))
    :app (call (model "T" "app") (reflect ctx a (inc depth)) (reflect ctx b (inc depth)))
    :pi (call (model "T" "pi") (reflect ctx a (inc depth)) (reflect ctx b (inc depth)))
    (throw "Unsupported family domain")))

(defn- signature [g name]
  (let [blocks (filter #(some (fn [d] (= name (lean/name-at g (get d "name"))))
                              (get % "types"))
                       (keep #(get % "inductive") (:records g)))
        block (first blocks)
        [types ctors recs] (mapv #(get block %) ["types" "ctors" "recs"])
        f (first types) k (first ctors) rec (first recs)
        n (get f "numParams")
        params (fn [d] (mapv #(lean/name-at g %) (get d "levelParams")))
        ps (params f)
        us (mapv #(vector :param %) ps)]
    (when-not (and (= 1 (count blocks) (count types) (count ctors) (count recs))
                   (= (get f "name") (get k "induct"))
                   (= (inc (count ps)) (count (params rec)))
                   (= ps (params k) (vec (rest (params rec))))
                   (<= (count ps) 32)
                   (int? n) (<= 0 n 32))
      (throw "Expected an isolated family with one constructor"))
    {:constructor (lean/name-at g (get k "name")) :parameters n :name name :us us
     :family-type (lean/term g (get f "type"))
     :constructor-type (lean/term g (get k "type"))}))

(defn- parallel [ctx self arity ty res]
  (if (zero? arity)
    (call (model "Parallel" "result") self (level (:levels ctx) (second ty)))
    (let [[_ domain tail] ty end (nth res 2)]
      (call (model "Parallel" "binder") (nat (dec arity)) self
            (reflect ctx tail 0) (reflect ctx end 0) (reflect ctx domain 0)
            (parallel ctx (call (model "fresh") self) (dec arity) tail end)))))

;; The isolated block is consulted at family index 0 only. Constructor
;; index 1 and every parameter occurrence are part of the theorem.
(defn- statement [{:keys [parameters family-type constructor-type us] :as info}]
  (let [n [:const ["Nat"] []] t (model "T")
        ctx (assoc info :levels (zipmap us (mapv #(vector :var (+ parameters %)) (reverse (range (count us))))))
        ty (reflect ctx family-type 0)
        res (reflect ctx constructor-type 0)
        pair (call [:const ["Prod"] [:zero :zero]] n t)
        entry #(call [:const ["Prod" "mk"] [:zero :zero]] n t %1 %2)
        ctors (singleton pair (entry (nat 1) res))
        block (call (model "Block" "mk") (nat parameters) [:const ["Bool" "false"] []] ty ctors)
        row (singleton (model "Block") block)
        blocks [:lambda n (conv/lift row 1)]
        apply-args (fn [id]
                     (reduce #(call (model "T" "app") %1 [:var %2]) (symbol-term id)
                             (reverse (range parameters))))
        f (apply-args 0) k (apply-args 1)
        wrap (fn [op body]
               (reduce (fn [z _] [op n z])
                       (reduce (fn [z _] [op t z]) body (range parameters)) us))
        proof (if (seq us)
                ;; A symbolic universe cannot reduce its own equality
                ;; test by reflexivity. Supply the telescope derivation.
                (let [row-type (call [:const ["List"] [:zero]] (model "Block"))
                      h (call [:const ["Eq" "refl"] [[:succ :zero]]] row-type row)
                      head (call (model "Declared" "head") blocks (nat 0) (nat parameters) ty (nat 1) res h
                                 (parallel ctx (symbol-term 0) parameters family-type constructor-type))
                      proof (loop [i parameters a (symbol-term 0) b (symbol-term 1) p head]
                              (if (zero? i) p
                                (let [x [:var (dec i)]]
                                  (recur (dec i) (call (model "T" "app") a x) (call (model "T" "app") b x)
                                         (call (model "Declared" "arg") blocks (nat (dec i)) a b x p)))))]
                  proof)
                (let [option (call [:const ["Option"] [:zero]] pair)
                      some-k (call [:const ["Option" "some"] [:zero]] pair (entry (nat 0) k))
                      h (call [:const ["Eq" "refl"] [[:succ :zero]]] option some-k)]
                  (call (model "recovered") blocks f k h)))]
    [(wrap :pi (call (model "Declared") blocks (nat 0) f k))
     (wrap :lambda proof)]))

(defn- digest [text] (ec.io.crypto/hex-encode (ec.io.crypto/sha256 text)))

(defn propose
  "Replay the source under the given policy and propose a theorem about
   an isolated single-constructor family. The proposal still needs replay.
   The two local symbol numbers refer to the returned name vector."
  [source policy family library theorem]
  (when-not (= "b15eb2e289192f4391ad6c616b3cf6f3729ea6684a84680aeacbfb2af979530f" (digest library))
    (throw (ex-info "Expected the pinned telescope model" {:reason :model})))
  (let [g (lean/decode source)
        check (kernel/replay g policy)]
    (when-not (= :checked (:status check))
      (throw (ex-info "Source declaration replay failed"
                      {:reason :source :result (select-keys check [:reason :declaration :checked])})))
    (let [info (signature g family)
          [goal proof] (statement info)]
      {:status :proposed :scope :fieldless-telescope :compiler-proof-authority false
       :source-sha256 (digest source) :source-checked (:checked check) :source-axioms (:axioms check)
       :symbols [family (:constructor info)] :universes (mapv second (:us info)) :parameters (:parameters info)
       :graph (lean/propose (lean/decode library) theorem [] goal proof)})))
