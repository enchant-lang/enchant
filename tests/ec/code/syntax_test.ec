;; tests/ec/code/syntax_test.ec — the lossless reader.
;;
;; Reading never fails and never loses a byte; reading again after a local
;; edit gives exactly the tree a full read would.
(ns syntax-test
  (:require [clojure.string :as str]
            [dev.source.syntax :as sx]
            [dev.source.ops :as ops]))

(def pass (atom 0))
(def fail (atom 0))
(defn check! [label ok & [detail]]
  (if ok (swap! pass inc)
      (do (swap! fail inc) (println "  FAIL:" label) (when detail (println "       " detail)))))

(defn shape
  "A tree as nested data, ids left out: what two readings must agree on."
  [t id]
  (let [n (sx/node t id)]
    (into [(:kind n) (:start n) (:end n) (:open-end n) (:close-start n) (:error n)]
          (map (fn [c] (shape t c)) (:children n)))))

(defn ms [] (quot (ec.core.time/monotonic :nanosecond) 1000000))

(println "== reading")
(let [src "(ns demo)\n;; note\n(defn f [x] #_(skip) @a 'b ^:m c \"s\\\"q\" \\a #{1} #(inc %))\n"
      t (sx/read-tree src)]
  (check! "no errors in good code" (sx/balanced? t))
  (check! "comments are nodes" (some (fn [i] (= :comment (:kind (sx/node t i)))) (range (:count t))))
  (check! "spans cover the source" (= (:len t) (:end (sx/node t 0))))
  (check! "def-name" (= "f" (sx/def-name t (second (sx/forms t 0)))))
  (check! "ns-name" (= "demo" (sx/ns-name-of t))))
(let [t (sx/read-tree "(a [b) c")]
  (check! "unclosed and stray are errors, not failures" (= #{:unclosed :unmatched} (set (map :error (sx/errors t)))) (sx/errors t)))
(let [s (str "\"" (apply str (repeat 400 "ab\\\"c ")) "\" (after)")
      t (sx/read-tree s)]
  (check! "very long strings read whole" (and (sx/balanced? t) (= 2 (count (sx/forms t 0)))) (sx/errors t)))
(let [src (ec.io.files/read "packages/ui/src/ui/render/terminal.ec") t (sx/read-tree src)]
  (check! "a real file reads balanced" (sx/balanced? t) (take 3 (sx/errors t))))

(println "== reading again after an edit")
(let [src (ec.io.files/read "packages/ui/src/ui/render/terminal.ec")
      t (sx/read-tree src)
      tops (sx/forms t 0)
      ;; edits inside forms: insert a symbol, a list, delete an atom
      edits (for [k (range 3 (count tops) 7)
                  :let [n (sx/node t (nth tops k)) mid (+ (:start n) (quot (- (:end n) (:start n)) 2))]
                  e [[[mid mid " zz "]] [[(inc (:start n)) (inc (:start n)) "(q 1) "]]]]
              e)]
  (doseq [ch edits]
    (let [src2 (ops/apply-change src ch)
          full (sx/read-tree src2)
          inc (sx/reread t src2 ch)]
      (check! (str "reread matches a full read at " (ffirst ch)) (= (shape full 0) (shape inc 0)))
      (check! "errors agree" (= (map :start (sx/errors full)) (map :start (sx/errors inc))))))
  (let [ch [[(dec (:end (sx/node t (nth tops 5)))) (:end (sx/node t (nth tops 5))) ""]]
        src2 (ops/apply-change src ch)]
    (check! "an edit that unbalances falls back to a full read"
            (= (shape (sx/read-tree src2) 0) (shape (sx/reread t src2 ch) 0))))
  (let [k (quot (count tops) 2) n (sx/node t (nth tops k)) p (+ 2 (:start n))
        ch [[p p "x"]] src2 (ops/apply-change src ch)
        t0 (ms) _ (sx/read-tree src2) t1 (ms) _ (sx/reread t src2 ch) t2 (ms)]
    (println (str "   32 KB file: full read " (- t1 t0) " ms, local reread " (- t2 t1) " ms"))))

(println (str "syntax: " @pass " passed, " @fail " failed"))
(when (pos? @fail) (ec.sys/exit 1))
