(ns logic.lean.inventory (:require [logic.lean :as lean]))

;; Evidence bookkeeping only. No judgment in this namespace is a premise
;; of the kernel. Reconstruct the expected names without using its graph.
(defn- require! [ok reason data]
  (when-not ok (throw (ex-info (str "Inventory mismatch " reason) (assoc data :reason reason)))))

(defn- declare-entry [state kind item]
  (let [name (get (:names state) (get item "name"))]
    (require! (and (seq name) (not (contains? (:seen state) name))) :declaration {:name name})
    (-> state (update :seen conj name) (assoc-in [:entries (count (:entries state))] [name kind]))))

(defn- read-entry [state row]
  (cond
    (nil? state)
    (do (require! (and (= 1 (count row)) (= "3.1.0" (get-in row ["meta" "format" "version"])))
                  :header {})
        {:entries {} :seen #{} :names {0 []}})
    (contains? row "in")
    (let [s (get row "str") v (or s (get row "num"))
          prefix (get (:names state) (get v "pre"))
          segment (if s (get v "str") (get v "i"))]
      (require! (and (= 2 (count row)) prefix (= (get row "in") (count (:names state)))
                     (if s (string? segment) (int? segment))) :name {})
      (assoc-in state [:names (get row "in")] (conj prefix segment)))
    (or (contains? row "ie") (contains? row "il"))
    (do (require! (= 2 (count row)) :record {}) state)
    :else
    (let [[kind item] (first row)]
      (require! (= 1 (count row)) :record {})
      (if (= "inductive" kind)
        (reduce (fn [acc k]
                  (require! (vector? (get item k)) :group {:kind k})
                  (reduce #(declare-entry %1 k %2) acc (get item k)))
                state ["types" "ctors" "recs"])
        (do (require! (contains? #{"def" "thm" "axiom" "opaque" "quot"} kind) :kind {:kind kind})
            (declare-entry state kind item))))))

(defn manifest [path]
  (let [entries (:entries (lean/fold-records path read-entry nil))]
    (require! (seq entries) :empty {})
    (mapv #(get entries %) (range (count entries)))))

(defn- event [entries state row]
  (let [i (:index state) name (get row "name") kind (get row "kind")
        status (get row "status") steps (get row "group-steps")
        spent? (and (= "failed" status) (= "reduction-budget" (get row "reason")))]
    (require! (not (contains? state :summary)) :after-summary {:index i})
    (if (contains? row "summary")
      (do (require! (and (map? (get row "summary")) (= 1 (count row)) (= i (count entries))) :early-summary {:index i})
          (assoc state :summary (get row "summary")))
      (do
        (require! (= [name kind] (get entries i)) :entry {:index i :name name})
        (require! (and (int? steps) (<= 0 steps)) :steps {:index i})
        (case status
          "checked" (require! (not (or (get row "reason") (get row "dependency"))) :verdict {:index i})
          "failed" (require! (string? (get row "reason")) :reason {:index i})
          "dependent" (require! (contains? (:rejected state) (get row "dependency")) :dependency {:index i})
          (require! false :verdict {:index i}))
        ;; The limit arrives in the terminal summary. Every group that
        ;; spends its last step must report a reduction-budget failure.
        (cond-> (-> state (update :index inc) (update-in [:counts status] inc))
          (= "failed" status) (update-in [:failures (get row "reason")] (fn [n] (inc (or n 0))))
          spent? (update :exhausted conj steps)
          (not spent?) (update :peak max steps)
          (not= "checked" status) (update :rejected conj name)
          (= "axiom" kind) (update :declared conj name)
          (and (= "axiom" kind) (= "checked" status)) (update :admitted conj name))))))

(defn- read-events [entries path]
  (require! (seq entries) :empty {})
  (lean/fold-records path #(event entries %1 %2)
    {:index 0 :peak 0 :exhausted #{} :counts {"checked" 0 "failed" 0 "dependent" 0}
     :rejected #{} :declared [] :admitted [] :failures {}}))

(defn- validate-limit! [limit peak exhausted]
  (require! (and (int? limit) (<= 1 limit 1000000) (< peak limit)
                 (or (empty? exhausted) (= #{limit} exhausted))) :limit {}))

(defn- finish [entries {:keys [summary counts peak exhausted admitted declared]}]
  (let [limit (get summary "reduction-limit") axioms (get summary "axioms")
        status (if (= (count entries) (get counts "checked")) "checked" "unverified")]
    (require! summary :missing-summary {})
    (require! (and (= (count entries) (get summary "total"))
                   (= status (get summary "status")) (= "declarations" (get summary "scope"))
                   (= false (get summary "compiler-proof-authority"))
                   (every? (fn [[k n]] (= n (get summary k))) counts)) :summary {})
    (validate-limit! limit peak exhausted)
    (require! (and (vector? axioms) (= (count admitted) (count axioms))
                   (= (set admitted) (set axioms))) :axioms {})
    {:inventory :matched :reported-status status :total (count entries) :counts counts
     :declared-axioms declared :admitted-axioms admitted :reduction-limit limit :peak (if (seq exhausted) limit peak)
     :compiler-proof-authority false}))

(defn reconcile
  "Compare an ordered export manifest with a complete audit log.
   A matching log may still contain failed or dependent declarations."
  [entries path]
  (finish entries (read-events entries path)))

(defn progress
  "Inspect a possibly unfinished declaration audit. The supplied limit
   is provisional until confirmed by the terminal summary. This result
   is diagnostic only, even when every event has arrived."
  [entries path limit]
  (let [{:keys [index counts failures peak exhausted summary] :as state} (read-events entries path)]
    (validate-limit! limit peak exhausted)
    (when summary
      (require! (= limit (:reduction-limit (finish entries state))) :limit {}))
    {:scope :diagnostic :terminal (some? summary) :observed index :total (count entries)
     :pending (- (count entries) index) :next (get entries index)
     :counts counts :failures failures :limit limit :peak (if (seq exhausted) limit peak)
     :compiler-proof-authority false}))

;; Nanoda 0.4.17 prints the admitted axioms and a terminal count.
;; Match only the simple names used by the pinned policies. The caller
;; must also check process success and bind both runs to the same bytes.
(defn compare-reference [entries text]
  (let [lines (vec (remove #(= "" %) (String/split text "\n")))
        fields (map #(String/split % " ") lines)
        summaries (filter #(= "Checked" (first %)) fields)
        printed (mapv #(first (String/split (second %) ".{"))
                      (filter #(= "axiom" (first %)) fields))
        allowed {["propext"] "propext" ["Quot" "sound"] "Quot.sound"
                 ["Classical" "choice"] "Classical.choice"}
        declared (mapv #(get allowed (first %)) (filter #(= "axiom" (second %)) entries))]
    (require! (and (seq entries) (= 1 (count summaries))
                   (= (last lines) (str "Checked " (count entries) " declarations with no errors")))
              :reference-count {})
    (require! (and (every? some? declared) (= (count printed) (count declared))
                   (= (set printed) (set declared))) :reference-axioms {})
    {:reference-count (count entries) :reference-axioms printed}))
