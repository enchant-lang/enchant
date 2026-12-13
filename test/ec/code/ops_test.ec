;; test/ec/code/ops_test.ec — the structural edit algebra, case by case.
;;
;; Each case names a source, the form selected (by its text and which
;; occurrence), an operation, and the exact source and selection after.
;; Every result must still read without errors: structure is never broken.
(ns ops-test
  (:require [clojure.string :as str]
            [ec.dev.source.syntax :as sx]
            [ec.dev.source.ops :as ops]))

(def pass (atom 0))
(def fail (atom 0))
(defn check! [label ok detail]
  (if ok (swap! pass inc)
      (do (swap! fail inc) (println "  FAIL:" label) (when detail (println "       " detail)))))

(defn sel-of
  "The span of the `k`th (0-based) occurrence of `needle` in `src`."
  ([src needle] (sel-of src needle 0))
  ([src needle k]
   (loop [from 0 k k]
     (let [i (str/index-of src needle from)]
       (if (zero? k) [i (+ i (count needle))] (recur (inc i) (dec k)))))))

(defn run [src sel f]
  (let [t (sx/read-tree src) r (f t sel)]
    (if (:error r) r
      (let [ch (ops/normalize (:change r)) out (ops/apply-change src ch)]
        (assoc r :out out :picked (when (:sel r) (subs out (first (:sel r)) (second (:sel r)))))))))

(defn case! [label src [needle k] f expect-src expect-sel]
  (let [r (run src (sel-of src needle (or k 0)) f)]
    (if (:error r)
      (check! label false (str "error: " (:error r)))
      (do (check! label (= expect-src (:out r)) (pr-str (:out r)))
          (when expect-sel (check! (str label " / selection") (= expect-sel (:picked r)) (pr-str (:picked r))))
          (check! (str label " / balanced") (sx/balanced? (sx/read-tree (:out r))) nil)))))

(defn refuses! [label src [needle k] f]
  (let [r (run src (sel-of src needle (or k 0)) f)]
    (check! label (string? (:error r)) (pr-str r))))

(println "== changes")
(let [src "hello world"
      ch [[0 5 "goodbye"] [6 11 "moon"]]
      out (ops/apply-change src ch)]
  (check! "apply" (= "goodbye moon" out) out)
  (check! "invert" (= src (ops/apply-change out (ops/invert src ch))) nil)
  (check! "map-pos after" (= 8 (ops/map-pos ch 6)) (ops/map-pos ch 6))
  (check! "map-pos insertion bias" (= [0 3] [(ops/map-pos [[0 0 "abc"]] 0 :left) (ops/map-pos [[0 0 "abc"]] 0 :right)]) nil))

(println "== slurp / barf")
(case! "slurp forward" "(a b) c d" ["(a b)"] ops/slurp-forward "(a b c) d" "(a b c)")
(case! "slurp forward from inside" "(f (a b) c)" ["b"] ops/slurp-forward "(f (a b c))" "b")
(case! "slurp into empty" "(f () x)" ["()"] ops/slurp-forward "(f (x))" "(x)")
(refuses! "slurp with nothing after" "(f (a b))" ["(a b)"] ops/slurp-forward)
(case! "barf forward" "(a b c) d" ["(a b c)"] ops/barf-forward "(a b) c d" "(a b)")
(case! "barf the only form" "(f (a))" ["(a)"] ops/barf-forward "(f () a)" "()")
(case! "slurp backward" "x (a b)" ["(a b)"] ops/slurp-backward "(x a b)" "(x a b)")
(case! "barf backward" "(a b c)" ["(a b c)"] ops/barf-backward "a (b c)" "(b c)")
(case! "barf backward one" "(f (a))" ["(a)"] ops/barf-backward "(f a ())" "()")
(case! "slurp a vector" "[1 2] 3" ["[1 2]"] ops/slurp-forward "[1 2 3]" "[1 2 3]")

(println "== raise / wrap / splice")
(case! "raise" "(f (g x) y)" ["(g x)"] ops/raise "(g x)" "(g x)")
(case! "raise an atom" "(when ok (do-it))" ["(do-it)"] ops/raise "(do-it)" "(do-it)")
(refuses! "raise at top" "(f x)" ["(f x)"] ops/raise)
(case! "wrap in parens" "(f x)" ["x"] (fn [t s] (ops/wrap t s "(" ")")) "(f (x))" "(x)")
(case! "wrap in vector" "(f x)" ["x"] (fn [t s] (ops/wrap t s "[" "]")) "(f [x])" "[x]")
(case! "splice a list" "(a (b c) d)" ["(b c)"] ops/splice "(a b c d)" "b c")
(case! "splice from an atom" "(a (b c) d)" ["b"] ops/splice "(a b c d)" "b c")
(case! "remove a quote" "(f 'x)" ["'x"] ops/splice "(f x)" "x")
(case! "change delimiter" "(f (a b))" ["(a b)"] (fn [t s] (ops/change-delimiter t s "[" "]")) "(f [a b])" "[a b]")

(println "== delete")
(case! "delete middle" "(a b c)" ["b"] ops/delete "(a c)" "c")
(case! "delete last" "(a b c)" ["c"] ops/delete "(a b)" "b")
(case! "delete first" "(a b c)" ["a"] ops/delete "(b c)" "b")
(case! "delete only" "(f (a))" ["a"] ops/delete "(f ())" "()")
(case! "delete a line" "(let [x 1]\n  (println x)\n  x)" ["(println x)"] ops/delete "(let [x 1]\n  x)" "x")
(case! "delete top-level" "(def a 1)\n\n(def b 2)\n\n(def c 3)" ["(def b 2)"] ops/delete "(def a 1)\n\n(def c 3)" "(def c 3)")
(case! "delete first top-level" "(def a 1)\n\n(def b 2)" ["(def a 1)"] ops/delete "(def b 2)" "(def b 2)")
(case! "delete keeps comment" "(f a ;; why\n   b)" ["b"] ops/delete "(f a ;; why\n   )" "a")

(println "== drag / duplicate / discard")
(case! "drag later" "(f a b c)" ["a"] (fn [t s] (ops/drag t s 1)) "(f b a c)" "a")
(case! "drag earlier" "(f a b c)" ["c"] (fn [t s] (ops/drag t s -1)) "(f a c b)" "c")
(case! "drag longer forms" "[x (long call)]" ["x"] (fn [t s] (ops/drag t s 1)) "[(long call) x]" "x")
(refuses! "drag past the end" "(f a b)" ["b"] (fn [t s] (ops/drag t s 1)))
(case! "duplicate" "(f a)" ["a"] ops/duplicate "(f a a)" "a")
(case! "duplicate a top-level form" "(def a 1)" ["(def a 1)"] ops/duplicate "(def a 1)\n\n(def a 1)" "(def a 1)")
(case! "discard" "(f a b)" ["a"] ops/toggle-discard "(f #_a b)" "#_a")
(case! "un-discard" "(f #_a b)" ["#_a"] ops/toggle-discard "(f a b)" "a")

(println "== threading")
(case! "thread first" "(f (g (h x) y) z)" ["(f (g (h x) y) z)"] (fn [t s] (ops/thread t s "->"))
       "(-> x h (g y) (f z))" "(-> x h (g y) (f z))")
(case! "thread last" "(reduce + (map inc (filter odd? xs)))" ["(reduce + (map inc (filter odd? xs)))"]
       (fn [t s] (ops/thread t s "->>")) "(->> xs (filter odd?) (map inc) (reduce +))" nil)
(case! "unthread first" "(-> x h (g y) (f z))" ["(-> x h (g y) (f z))"] ops/unthread "(f (g (h x) y) z)" nil)
(case! "unthread last" "(->> xs (filter odd?) (map inc))" ["(->> xs (filter odd?) (map inc))"] ops/unthread
       "(map inc (filter odd? xs))" nil)
(refuses! "thread needs nesting" "(f x)" ["(f x)"] (fn [t s] (ops/thread t s "->")))

(println "== round trips")
(doseq [[label src needle f] [["slurp/barf" "(a b) c" "(a b)" [ops/slurp-forward ops/barf-forward]]
                              ["thread/unthread" "(f (g (h x)))" "(f (g (h x)))" [(fn [t s] (ops/thread t s "->")) ops/unthread]]]]
  (let [r1 (run src (sel-of src needle) (first f))
        r2 (run (:out r1) (:sel r1) (second f))]
    (check! (str label " returns to the start") (= src (:out r2)) (pr-str (:out r2)))))

(println "== layout")
(let [src "(defn f [x]\n(let [y 1]\n(+ x\ny)))"
      t (sx/read-tree src)
      ch (ops/reindent t 1 3)
      out (ops/apply-change src ch)]
  (check! "reindent body forms and aligned args" (= "(defn f [x]\n  (let [y 1]\n    (+ x\n       y)))" out) (pr-str out)))
(let [src "(foo\n bar\n baz)\n(foo a\nb)\n{:a 1\n:b 2}"
      t (sx/read-tree src)
      out (ops/apply-change src (ops/reindent t 1 6))]
  (check! "reindent calls and maps" (= "(foo\n bar\n baz)\n(foo a\n     b)\n{:a 1\n :b 2}" out) (pr-str out)))

(println "== finding")
(let [src "(defn area [r] (* r r))\n(defn ring [r] (- (area r) 1))"
      t (sx/read-tree src)]
  (check! "occurrences of r" (= 5 (count (ops/occurrences t (sel-of src "r" 1)))) (ops/occurrences t (sel-of src "r" 1)))
  (check! "definition of area" (= [0 23] (ops/definition t (sel-of src "area" 1))) (ops/definition t (sel-of src "area" 1)))
  (check! "search" (= 2 (count (ops/search t "are"))) nil))

(println (str "ops: " @pass " passed, " @fail " failed"))
(when (pos? @fail) (ec.sys/exit 1))
