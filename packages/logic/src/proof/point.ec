(ns logic.proof.point
 (:require [logic.proof.term :as t] [logic.proof.query :as q] [logic.proof.value :as value]
           [logic.proof.evaluate :as evaluate] [logic.proof.identity :as identity] [logic.proof.data-graph :as graph] [logic.proof.question-graph :as question-graph]))

;; This is a data-evaluator profile. It neither extends the restricted
;; proof.witness Int/Bool metatheory nor borrows that model's Lean receipts.
(def profile :bl/independent-original-point-v1)
(def graph-profile :bl/independent-original-point-v2)
(def evaluator :bl/mathematical-data-replay-v1)
(defn- require! [ok why]
 (when-not ok (throw (ex-info (str "proof.point: " why) {}))))
(defn- assertions [question]
 (vec (concat (:assertions question) (when (:counterexample question) [(:counterexample question)]))))
(defn- assignments [question supplied]
 (let [variables (t/variables (q/roots question)) by-name (into {} (map (fn [v] [(:data v) v]) variables))
       rows (cond
             (map? supplied) (vec supplied)
             (vector? supplied)
              (mapv (fn [row]
                       (require! (and (vector? row) (= 2 (count row))) "each binding needs an original variable and typed value")
                       (let [[variable data] row]
                        (t/validate! [variable])
                        (require! (and (= :var (:op variable)) (= variable (get by-name (:data variable))))
                                  "binding key must be an original free variable") [(:data variable) data])) supplied)
             :else (throw (ex-info "proof.point: explicit name map or term-binding vector required" {})))
       names (mapv first rows)]
  (require! (<= (count variables) 512) "point variable capacity")
  (require! (and (every? string? names) (= (count names) (count (set names)))) "unique string input identities required")
  (require! (= (set names) (set (keys by-name))) "supply exactly every original variable, including displayed inputs")
  (let [values (into {} rows) checking (evaluate/check-bindings (q/roots question) values)]
   (require! (= :valid (:status checking)) "each point coordinate must be concrete and inhabit its declared mathematical sort")
   {:values values :variables (vec (sort-by :data variables))})))
(defn- observations [question values]
 (into {} (mapv (fn [[name descriptor]]
                 [name (if (value/value? descriptor)
                         (value/decode descriptor #(evaluate/observation % values))
                         (evaluate/observation descriptor values))]) (:observe question))))
(defn- prepare-with
 "Construct an original satisfiability point or counterexample from explicit
  typed data, without search, native queries, Source compilation or execution.
  Every original assertion must replay true; unknown mathematics is refused.
  Display observations add no constraints and may remain unavailable."
 [version packet-profile question-reference question supplied]
 (try
  (q/validate! question)
  (let [{:keys [values variables]} (assignments question supplied)
        checked (evaluate/validate (assertions question) values)]
   (cond
    (= :invalid (:status checked))
     {:status :rejected :reason :original-assertion-false :validation checked :compiler-proof-authority false}
    (not= :valid (:status checked))
     {:status :unsupported :reason :original-replay-incomplete :validation checked :compiler-proof-authority false}
    :else
     {:status :ready
      :packet (identity/seal
               {:formal/point version :profile packet-profile :evaluator evaluator
                :question (question-reference question) :mode (:mode question)
                :role (if (= :prove (:mode question)) :original-counterexample :original-satisfiability)
                :bindings (mapv (fn [v] [(:data v) (t/sort-of v) (get values (:data v))]) variables)})
      :validation checked :observations (observations question values)
      :assurance :independently-replayed-data :evaluator-soundness :reviewed-not-mechanically-proved
      :kernel-execution :not-run :native-query-calls 0 :compiler-proof-authority false}))
  (catch error {:status :rejected :reason (ex-message error) :kernel-execution :not-run
                :native-query-calls 0 :compiler-proof-authority false})))
(defn prepare "Construct a version-1 point under the unchanged canonical identity budget." [question supplied]
 (prepare-with 1 profile identity/hash question supplied))
(defn prepare-graph
 "Opt in to a complete graph question reference. Packet seals retain the v1
  small-data format; the v2 point explicitly changes its question reference."
 [question supplied]
 (prepare-with 2 graph-profile graph/of question supplied))
(defn- check-with
 "Reconstruct a sealed point against the complete original question. Report
  data checking separately from compiler, runtime and metatheory authority."
 [version packet-profile prepare-point question packet]
 (try
  (require! (and (map? packet) (= version (:formal/point packet))
                 (= packet-profile (:profile packet)) (= evaluator (:evaluator packet))
                 (vector? (:bindings packet)) (identity/valid? packet)) "closed original-point packet required")
  (let [bindings (mapv (fn [row]
                         (require! (and (vector? row) (= 3 (count row))) "typed binding row required")
                         [(t/variable (nth row 0) (nth row 1)) (nth row 2)]) (:bindings packet))
        reconstructed (prepare-point question bindings)]
   (require! (= :ready (:status reconstructed)) "original point could not be reconstructed")
   (require! (= (identity/bytes packet) (identity/bytes (:packet reconstructed)))
             "point differs from its complete original question or typed bindings")
   {:status :checked-data-connection :profile packet-profile :evaluator evaluator
    :question (:question packet) :packet (:identity packet) :role (:role packet)
    :validation (:validation reconstructed) :observations (:observations reconstructed)
    :assurance :independently-replayed-data :evaluator-soundness :reviewed-not-mechanically-proved
    :kernel-execution :not-run :native-query-calls 0 :compiler-proof-authority false})
  (catch error {:status :rejected :reason (ex-message error) :kernel-execution :not-run
                :native-query-calls 0 :compiler-proof-authority false})))

(defn check "Recheck an existing version-1 point against its complete original question." [question packet]
 (check-with 1 profile prepare question packet))
(defn check-graph [question packet]
 (check-with 2 graph-profile prepare-graph question packet))

(defn prepare-context
 "Construct the same version-2 point from a freshly checked graph context.
  No unrelated provenance materialization or complete raw-tree re-encoding is
  needed. The operational term view is rebuilt from the authoritative graph."
 [context supplied]
 (try
  (let [opened (question-graph/open! context) reference (:reference opened)]
   (prepare-with 2 graph-profile (fn [_] reference) (:view opened) supplied))
  (catch error {:status :rejected :reason (ex-message error) :kernel-execution :not-run
                :native-query-calls 0 :compiler-proof-authority false})))
(defn check-context
 "Recheck a version-2 point from saved graph data, without search or Source
  compilation. Cached views and caller-supplied references are not accepted."
 [context packet]
 (check-with 2 graph-profile prepare-context context packet))
