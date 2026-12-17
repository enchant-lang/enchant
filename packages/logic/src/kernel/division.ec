(ns logic.kernel.division (:require [logic.kernel.conversion :as c]))

(def ^:private quotient-name ["Nat" "div" "go"])
(def helpers #{quotient-name ["Nat" "modCore" "go"]})

;; Compare the two partially applied recursive calls. Both must be
;; projections from the same recursion on the smaller fuel. The remaining
;; argument can be any proof. Check this with a fresh variable that occurs
;; only as the last argument of the reference call.
(defn- recursive? [env actual expected fresh]
  (let [[a xs] (c/spine actual)
        [b ys] (c/spine (c/whnf env expected))]
    (and (= 2 (count xs) (count ys)) (= fresh (second ys))
         (= [:project ["PProd"] 0] (vec (take 3 a)) (vec (take 3 b)))
         (= (c/whnf env (nth a 3)) (c/whnf env (nth b 3)))
         (= (c/whnf env (first xs)) (c/whnf env (first ys))))))

;; Unfold on fresh y, hy, fuel, x, hx. Only the major premise of the
;; stuck Boolean recursor changes when examining each branch. Do not
;; assume a particular body for the decision procedure or recursive call.
(defn- equations? [env name]
  (let [y [:var 4] hy [:var 3] fuel [:var 2] x [:var 1] hx [:var 0]
        go (fn [k a p] (c/apps [:const name []] [y hy k a p]))
        div? (= name quotient-name)
        step (go [:app [:const ["Nat" "succ"] []] fuel] x hx)
        [head args] (c/spine (c/whnf env step))]
    (and (= head [:const ["Bool" "rec"] [[:succ :zero]]])
         (= 5 (count args))
         (= (c/whnf env (nth args 3))
            (c/whnf env (c/apps [:const ["Nat" "ble"] []] [y x])))
         (let [branch (fn [k] (c/whnf env (c/apps head (assoc args 3 [:const ["Bool" k] []]))))
               no (branch "false") yes (branch "true") fresh [:var 5]]
           (and (= no (if div? [:const ["Nat" "zero"] []] x))
                (or (not div?) (and (= :app (first yes))
                                    (= [:const ["Nat" "succ"] []] (second yes))))
                (recursive? env (if div? (c/whnf env (nth yes 2)) yes)
                            (go fuel (c/apps [:const ["Nat" "sub"] []] [x y]) fresh)
                            fresh))))))

(defn enable [env name]
  (let [d (get-in env [:defs name]) nat [:const ["Nat"] []]]
    (if (and (contains? helpers name) (= :def (:kind d)) (empty? (:params d))
             (contains? (:arithmetic env) ["Nat" "ble"])
             (contains? (:arithmetic env) ["Nat" "sub"])
             (= :rec (get-in env [:defs ["Bool" "rec"] :kind]))
             (= 3 (get-in env [:defs ["Bool" "rec"] :major]))
             (let [bs (set (keys (get-in env [:defs ["Bool" "rec"] :rules])))]
               (and (= 2 (count bs)) (contains? bs ["Bool" "false"]) (contains? bs ["Bool" "true"])))
             (loop [t (:type d) i 0]
               (if (= i 5) (= nat t)
                 (and (= :pi (first t))
                      (or (= i 1) (= i 4) (= nat (second t)))
                      (recur (nth t 2) (inc i)))))
             (equations? (assoc env :arithmetic #{}) name))
      (update env :arithmetic conj name) env)))
