(ns test.ec.compiler.live-law
  (:require [dev.verify.law :as law] [logic :refer [forall list-of]] [datom :as d]))

(defn restore [xs] (reverse (reverse xs)))
(def restored (forall [xs (list-of int?)] (= (restore xs) xs)))
(def library (File/read! "tests/fixtures/lean/reverse.ndjson"))
(def path (str (ec.sys/env "TMPDIR" "/tmp") "/law-" (ec.sys/pid) "-" (ec.sys/unique-id)))

(defn replay []
  (let [conn (law/open path)]
    (try
      (let [prove (law/prover conn "test.ec.compiler.live-law" library)]
        (assert (= :unknown (:status (prove (forall [xs int?] (= (restore xs) xs))))))
        (prove restored))
      (finally (d/close! conn)))))

(try
  (let [a (replay) b (replay)]
    (assert (= [:conditional :discovered :checked 42]
               [(:status a) (:search a) (get-in a [:model :status]) (get-in a [:model :checked])]))
    (assert (= :replayed (:search b)))
    (assert (= (:key a) (:key b)))
    (assert (false? (:compiler-proof-authority b))))
  (finally (ec.io.files/rm-rf path)))

(defn restore [xs] (reverse xs))
(let [conn (law/open nil)]
  (try
    (let [prove (law/prover conn "test.ec.compiler.live-law" library)
          result (prove restored)]
      (assert (= :refuted (:status result)))
      (assert (= '(2 1) (:observed result))))
    (finally (d/close! conn))))

(def native-model (File/read! "tests/fixtures/lean/native-list.ndjson"))
(defn four [xs] (reverse (reverse (reverse (reverse xs)))))
(defn untouched [xs] xs)
(defn triple [xs] (reverse (reverse (reverse xs))))
(let [conn (law/open nil)]
  (try
    (let [prove (law/prover conn "test.ec.compiler.live-law" native-model)
          four-calls (forall [xs (list-of int?)] (= (four xs) xs))
          checked (prove four-calls)
          other (prove (forall [xs (list-of int?)] (= (untouched xs) xs)))]
      (assert (= [:conditional :proper-list-buffer 4 :checked 88 [] false]
                 [(:status checked) (:semantics checked) (:reverse-calls checked)
                  (get-in checked [:model :status]) (get-in checked [:model :checked])
                  (get-in checked [:model :axioms]) (:compiler-proof-authority checked)]))
      (assert (= :runtime-implements-buffer-model (first (:assumptions checked))))
      (assert (= [:conditional 0] [(:status other) (:reverse-calls other)]))
      (assert (not= (:key other) (:key checked)))
      (assert (= :replayed (:search (prove four-calls))))
      (assert (= :refuted (:status (prove (forall [xs (list-of int?)] (= (triple xs) xs))))))
      (assert (= :unreviewed-library
                 (:reason (law/check! conn "test.ec.compiler.live-law" "four" (str native-model "\n"))))))
    (finally (d/close! conn))))

(def program-model (File/read! "tests/fixtures/lean/program.ndjson"))
(let [conn (law/open nil)]
  (try
    (let [prove (law/prover conn "test.ec.compiler.live-law" program-model)
          goal (forall [xs (list-of int?)] (= (four xs) xs))
          checked (prove goal)
          observed (prove (forall [xs (list-of int?)] (= (untouched xs) xs)))]
      (when-not (= :conditional (:status checked)) (throw (ex-info "Live program rejected" checked)))
      (assert (= [:conditional :resolved-list-program 106 [] false]
                 [(:status checked) (:semantics checked) (get-in checked [:model :checked])
                  (get-in checked [:model :axioms]) (:compiler-proof-authority checked)]))
      (assert (= [:reverse [:reverse [:reverse [:reverse [:argument]]]]] (:form checked)))
      (assert (= [:argument] (:form observed)))
      (assert (not= (:key observed) (:key checked)))
      (assert (= :replayed (:search (prove goal))))
      (assert (= :unreviewed-library
                 (:reason (law/check! conn "test.ec.compiler.live-law" "four" (str program-model "\n"))))))
    (finally (d/close! conn))))

(defn inspect-current []
  (let [conn (law/open nil)]
    (try ((law/prover conn "test.ec.compiler.live-law" library) restored)
         (finally (d/close! conn)))))

(defn once [xs] (reverse xs))
(def model-text (File/read! "tests/fixtures/lean/program.ndjson"))
(defn sample [name input] (law/observe "test.ec.compiler.live-law" name model-text input))
(doseq [[name input expected] [["once" '(-4 -4 8) '(8 -4 -4)]
                               ["once" '(0 1 -1) '(-1 1 0)]
                               ["untouched" '() '()]
                               ["four" '(2 1) '(2 1)]]]
  (let [r (sample name input)]
    (assert (= [:matched :single-execution expected :checked 106 [] false]
               [(:status r) (:scope r) (:observed r) (get-in r [:model :status])
                (get-in r [:model :checked]) (get-in r [:model :axioms]) (:compiler-proof-authority r)]))))
(doseq [xs [[] nil '(1.5 2) '(nil) '("a")]]
  (assert (= :domain (:reason (sample "once" xs)))))
(assert (= :unreviewed-library
           (:reason (law/observe "test.ec.compiler.live-law" "once" library '(1 2)))))

;; Reprinting these definitions hides the outer reverse. It passes
;; the old sample and disagrees on every other list. Never execute a
;; rejected closure, even to take a sample.
(def calls (atom 0))
(defn impostor [xs]
  (swap! calls inc)
  (when (= xs '(1 2)) xs))
(def restore (let [reverse impostor] (fn restore [xs] (reverse (reverse xs)))))
(assert (= :captured-definition (:reason (inspect-current))))
(assert (= :captured-definition (:reason (sample "restore" '(1 2)))))
(assert (= 0 @calls))
(let [reverse impostor]
  (defn restore [xs] (reverse (reverse xs))))
(assert (= :captured-definition (:reason (inspect-current))))
(assert (= 0 @calls))

;; The source printer omits guards. The live clause must reject this
;; one before using a successful test on the old sample.
(defn restore [xs] :when (= xs '(1 2)) (reverse (reverse xs)))
(assert (= :source-shape (:reason (inspect-current))))
(defn restore [reverse] reverse)
(assert (= :source-shape (:reason (inspect-current))))

;; A local nil still shadows the primitive. Rebinding it to a callable
;; must not change the decision.
(defn restore [xs] (reverse (reverse xs)))
(def reverse nil)
(assert (= :shadowed-primitive (:reason (inspect-current))))
(def reverse impostor)
(assert (= :shadowed-primitive (:reason (inspect-current))))
(assert (= :shadowed-primitive (:reason (sample "once" '(1 2)))))
(assert (= 0 @calls))
(assert (= :pair-count
           (try (law/program-proposal {} [:argument] 999999999)
                (catch Exception e (:reason (ex-data e))))))
