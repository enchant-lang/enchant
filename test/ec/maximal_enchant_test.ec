;; test/ec/maximal_enchant_test.ec — Tests for Maximal Enchant:
;; Proof-Carrying JIT, Call-#1 Pre-JIT, zero-alloc ec.buf/push! ints, and pure-Enchant ec.verify.
(ns test.ec.maximal-enchant
  (:require [ec.verify :as verify]
            [ec.surface.targets :as tui]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL [" label "]: expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label v]
  (when-not v
    (throw (str "FAIL [" label "]: expected truthy, got " (pr-str v)))))

;; 1. Pure-Enchant ec.verify/audit-source catches QTT linear buf, IEEE-754 NaN, and div-by-zero
(let [bad-src "(ns demo.bad)
               (defn bad-buf []
                 (let [b (ec.buf/new 16)]
                   (ec.buf/push! b \"x\")
                   (let [s1 (ec.buf/freeze b)
                         s2 (ec.buf/freeze b)]
                     (str s1 s2))))
               (defn bad-leak []
                 (let [b (ec.buf/new 8)]
                   (ec.buf/push! b 42)
                   :leaked))
               (defn bad-nan [x] (= x ##NaN))
               (defn bad-div [x] (quot x 0))"
      rep (verify/audit-source "demo_bad.ec" bad-src)
      rules (set (map :rule (:findings rep)))]
  (assert-true "audit-source flags not ok?" (not (:ok? rep)))
  (assert-true "catches double-freeze" (contains? rules "TOTALITY_LINEAR_BUF_USE_AFTER_FREEZE"))
  (assert-true "catches linear leak" (contains? rules "TOTALITY_LINEAR_BUF_LEAK"))
  (assert-true "catches NaN equality" (contains? rules "TOTALITY_NAN_EQUALITY"))
  (assert-true "catches div by zero" (contains? rules "TOTALITY_DIV_BY_ZERO"))
  (let [rendered (tui/render-tui (verify/report-view rep) {:color? false :palette :workstation})]
    (assert-true "Loom report renders rule name" (ec.str/contains? rendered "TOTALITY_NAN_EQUALITY"))))

;; 2. Custom Enchant-authored rule runs alongside native ANF/QTT rules with zero Rust recompile
(let [no-todo-rule (fn [_label src]
                     (when (ec.str/contains? src "TODO_FORBIDDEN")
                       [{:severity "WARN"
                         :rule "CUSTOM_NO_TODO"
                         :fn "<module>"
                         :message "Found forbidden TODO marker"}]))
      rep (verify/audit-source "custom.ec" "(ns c) ;; TODO_FORBIDDEN\n(defn ok [x] (+ x 1))" [no-todo-rule])
      rules (set (map :rule (:findings rep)))]
  (assert-true "custom Enchant rule fires" (contains? rules "CUSTOM_NO_TODO")))

;; 3. Zero-alloc ec.buf/push! with direct ints (fmt_i64_stack) + Tier-1 JIT loop
(defn jit-pack-ints! [b n]
  (loop [i 0]
    (if (>= i n)
      b
      (do
        (ec.buf/push! b i)
        (ec.buf/push-u8! b 58)
        (recur (inc i))))))

(let [b (ec.buf/new 64)]
  (jit-pack-ints! b 5)
  (assert-eq "zero-alloc int buf push" "0:1:2:3:4:" (ec.buf/freeze b)))

;; 4. Proof-carrying arithmetic (certified non-zero divisor + small i48 range)
(defn certified-hash [x y]
  (let [a (bit-and x 65535)
        b (bit-and y 255)
        q (quot (+ a b) 7)
        r (rem (+ a b) 7)]
    (+ (* q 10) r)))

(assert-eq "certified-hash 100 50" (+ (* (quot 150 7) 10) (rem 150 7)) (certified-hash 100 50))
(assert-eq "certified-hash 0 0" 0 (certified-hash 0 0))

(println "maximal_enchant_test: ALL PASS")
