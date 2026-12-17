(ns test.ec.compiler.live-affine
  (:require [logic.lean :as lean] [dev.verify.affine :as affine] [logic.proof.term :as t]
            [logic.proof.query :as q]))

(defn first-bound [x y] (<= (* 2 x) y))
(defn ceiling [a b] (<= b -5))
(defn goal [m n] (<= (+ m m) -5))
(defn unary [x] (<= x -5))
(defn free [x y] (<= x outside))
(defn nonlinear [x y] (<= (* x y) 0))
(defn division [x y] (<= (/ x 2) y))
(defn shadow [+ y] (<= + y))
(defn different [x y] (< x y))
(defn resolve-current [name]
  (try (affine/resolve-query "test.ec.compiler.live-affine" ["first-bound" "ceiling"] name)
       (catch Exception e (:reason (ex-data e)))))

(let [x (t/variable "arg0" t/Int) y (t/variable "arg1" t/Int)
      expected (q/prove (t/le (t/add x x) (t/int -5))
                        {:assumptions [(t/le (t/mul (t/int 2) x) y) (t/le y (t/int -5))]})]
  (assert (= expected (:query (resolve-current "goal")))))
(doseq [[name reason] [["unary" :arity] ["free" :free-name] ["nonlinear" :nonlinear]
                       ["division" :operation] ["shadow" :shadowed-primitive] ["different" :comparison]]]
  (assert (= reason (resolve-current name))))

(def old-query (:query (resolve-current "goal")))
(defn goal [m n] (<= m -5))
(assert (not= old-query (:query (resolve-current "goal"))))
(let [r (affine/check "test.ec.compiler.live-affine" ["first-bound" "ceiling"] "goal" "{}" {})]
  (assert (= [:unknown :no-certificate false]
             (mapv #(get r %) [:status :reason :compiler-proof-authority]))))

(def captured (let [k 2] (fn captured [x y] (<= (* k x) y))))
(assert (= :captured-definition (resolve-current "captured")))

;; A primitive can be shadowed by nil. Never invoke an inspected clause.
(def + nil)
(assert (= :shadowed-primitive (resolve-current "goal")))

(let [r (affine/check-machine "test.ec.compiler.live-affine" ["first-bound" "ceiling"] "goal" "{}" {})]
  (assert (= [:unknown :shadowed-primitive false]
             (mapv #(get r %) [:status :reason :compiler-proof-authority]))))

;; The dummy body makes this a syntax check only.
(let [column [:app [:const ["Enchant" "Linear" "Tree" "col"] []] [:nat "0"]]
      lit [:app [:const ["Enchant" "Linear" "Tree" "lit"] []]
           [:app [:const ["Int" "negSucc"] []] [:nat "4"]]]
      add [:app [:app [:const ["Enchant" "Linear" "Tree" "add"] []] column] column]
      test (fn [i lhs] [:app [:app [:app [:const ["Enchant" "Linear" "test"] []] [:var i]] lhs] lit])
      graph (fn [i] (lean/propose (lean/empty-graph) ["machineBound"] []
                       [:pi [:const ["Enchant" "Linear" "Inputs"] []]
                        [:pi (test 0 column) (test i add)]] [:nat "0"]))
      bindings [{:params '[x y] :form '(<= x -5)} {:params '[a b] :form '(<= (+ a a) -5)}]
      columns ["arg0" "arg1"]]
  (assert (affine/matches-machine? bindings (graph 1) columns))
  (assert (not (affine/matches-machine? bindings (graph 0) columns)))
  (assert (not (affine/matches-machine? bindings (graph 1) (vec (reverse columns)))))
  (assert (not (affine/matches-machine? (vec (reverse bindings)) (graph 1) columns)))
  (doseq [form '[(<= (- a a) -5) (<= (+ a b) -5) (<= (+ a a) -4) (<= (+ a a) 4)]]
    (assert (not (affine/matches-machine? (assoc-in bindings [1 :form] form) (graph 1) columns)))))

(assert (= :shadowed-primitive (:reason (affine/check-polynomial "test.ec.compiler.live-affine" "goal"))))
