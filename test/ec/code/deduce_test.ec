;; test/ec/code/deduce_test.ec — naming free typing by its structural shape,
;; and pairing what typing left unpaired.
(ns deduce-test
  (:require [clojure.string :as str]
            [ec.dev.source.deduce :as d]
            [ec.dev.source.ops :as ops]
            [ec.dev.source.syntax :as sx]))

(def pass (atom 0))
(def fail (atom 0))
(defn check! [label ok & [detail]]
  (if ok (swap! pass inc)
      (do (swap! fail inc) (println "  FAIL:" label) (when detail (println "       " (pr-str detail))))))

(defn explained [before after] (select-keys (d/explain before after) [:op :label :found?]))

(println "== one operation explains the typing")
(check! "slurp" (= {:op :slurp :label "Pull in next form" :found? true} (explained "(f (+ x 1) y)" "(f (+ x 1 y))")) (explained "(f (+ x 1) y)" "(f (+ x 1 y))"))
(check! "barf" (= :barf (:op (explained "(a (b c) d)" "(a (b) c d)"))))
(check! "raise" (= :raise (:op (explained "(f (g x))" "(g x)"))))
(check! "unwrap" (= :splice (:op (explained "(a (b c) d)" "(a b c d)"))))
(check! "wrap" (= "Wrap in [ ]" (:label (explained "(foo bar baz)" "(foo [bar] baz)"))))
(check! "move" (= :drag (:op (explained "(a b) (c d)" "(c d) (a b)"))))
(check! "nested calls" (= :unthread (:op (explained "(-> x (f) (g))" "(g (f x))"))))
(check! "layout is not an edit" (= :slurp (:op (explained "(f (+ x 1) y)" "(f (+ x\n      1 y))"))))

(println "== two operations")
(let [e (explained "(a [b c] d)" "(a (b) c d)")]
  (check! "found as two steps" (and (:found? e) (str/includes? (:label e) ", then ")) e))
(check! "never invents content from duplicate+raise"
        (not (str/includes? (:label (explained "(f (+ x 1))" "(f (+ x 1) x)")) "Duplicate")))

(println "== described when no operation fits")
(check! "rename a whole token" (= {:op :rename :label "Rename day → d in f" :found? false} (explained "(defn f [day] day)" "(defn f [d] day)")))
(check! "rename by typing onto a token" (= :rename (:op (explained "(defn f [x] (g x))" "(defn f [x] (gg x))"))))
(check! "add" (= "Add ys in (map …)" (:label (explained "(map inc xs)" "(map inc xs ys)"))))
(check! "a removed form is a delete" (= "Delete ys" (:label (explained "(map inc xs ys)" "(map inc xs)"))))
(check! "literal" (= :change-literal (:op (explained "(def r 0.2)" "(def r 0.25)"))))

(println "== pairing delimiters")
(defn best [src] (first (d/fixes src nil)))
(defn fixed [src] (ops/apply-change src (:change (best src))))
(check! "a missing closer goes where the indentation ends"
        (= "(defn f [x]\n  (+ x 1))\n\n(def y 2)" (fixed "(defn f [x]\n  (+ x 1)\n\n(def y 2)")))
(check! "…and is sure" (:sure? (best "(defn f [x]\n  (+ x 1)\n\n(def y 2)")))
(check! "a closer of the wrong kind is changed" (= "(a b)" (fixed "(a b]")))
(check! "a closer that closes too early closes its own form first" (= "(let [x (f a)]\n  x)" (fixed "(let [x (f a]\n  x)")))
(check! "a stray closer is removed, not guessed" (and (= "(a b)" (fixed "(a b))")) (not (:sure? (best "(a b))")))))
(check! "an open string closes before the line's closers" (= "(def s \"abc\")" (fixed "(def s \"abc)")))
(check! "balanced source has no fixes" (nil? (d/fixes "(a [b] {:c 1})" nil)))
(let [r (d/auto-balance "(defn f [x]\n  (let [y (+ x 1]\n    y" nil)]
  (check! "auto-balance pairs everything" (sx/balanced? (sx/read-tree (:src r))) r)
  (check! "auto-balance keeps every form" (= "(defn f [x]\n  (let [y (+ x 1)]\n    y))" (:src r)) (:src r)))

(println (str "deduce: " @pass " passed, " @fail " failed"))
(when (pos? @fail) (ec.sys/exit 1))
