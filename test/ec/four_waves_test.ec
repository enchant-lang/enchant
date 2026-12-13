;; End-to-end tests for all 4 Waves:
;;   Wave 1: pure-Enchant `ec.dev.live.repl` (form balance, bencode, Loom views) + zero-copy CLI/tasks
;;   Wave 2: inline Tier-0 VM opcodes for `ec.buf/*`
;;   Wave 3: static QTT linearity verifier (verified in Rust `totality_verify_tests` + differential oracle)
;;   Wave 4: `cheshire.core` shim + `examples/coreutils/els.ec` & `ecfind.ec`
(ns four-waves-test
  (:require [clojure.string :as str]
            [ec.dev.live.repl :as repl]
            [cheshire.core :as json]
            [ui.render.engine.surface.targets :as tui]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label cond]
  (when-not cond
    (throw (str "FAIL " label ": expected truthy"))))

;; Wave 1: Pure-Enchant REPL form balance & bencode codec
(assert-eq "balance complete" :complete (repl/check-form-balance "(defn f [x] (+ x 1))"))
(assert-eq "balance incomplete" :incomplete (repl/check-form-balance "(defn f [x]\n  (+ x 1)"))
(assert-eq "balance string" :incomplete (repl/check-form-balance "(println \"hello"))
(assert-eq "balance comment" :complete (repl/check-form-balance "(+ 1 2) ; (unclosed in comment"))
(assert-true "balance mismatch" (map? (repl/check-form-balance "(+ 1 2]")))

(let [payload {"op" "eval" "code" "(+ 1 2)" "n" 42 "tags" ["a" "b"]}
      enc (repl/bencode-encode payload)
      [dec _] (repl/bencode-decode enc)]
  (assert-eq "bencode roundtrip" payload dec))

(let [banner (tui/render-tui (repl/banner-view "0.1.0" "user") {:color? false})
      help   (tui/render-tui (repl/help-view) {:color? false})]
  (assert-true "repl banner" (str/includes? banner "Enchant 0.1.0"))
  (assert-true "repl help" (str/includes? help ":vars")))

;; Wave 2: Inline VM opcodes for ec.buf/* (run 10x to exercise Tier-0 bytecode compilation!)
(defn build-joined [n]
  (let [b (ec.buf/new (* n 4))]
    (loop [i 0]
      (if (>= i n)
        (ec.buf/freeze b)
        (do
          (ec.buf/push! b "ab")
          (ec.buf/push-u8! b 44)
          (recur (inc i)))))))

(dotimes [_ 10]
  (assert-eq "inline ec.buf/* loop" "ab,ab,ab,ab," (build-joined 4)))

;; Wave 4: cheshire.core drop-in shim
(let [s (json/generate-string {:name "enchant" :fast true :tiers [0 1]})
      m1 (json/parse-string s)
      m2 (json/parse-string s true)]
  (assert-eq "cheshire string key" "enchant" (get m1 "name"))
  (assert-eq "cheshire keywordized" "enchant" (:name m2))
  (assert-eq "cheshire nested vec" [0 1] (:tiers m2)))

(println "four_waves_test: all assertions passed")
