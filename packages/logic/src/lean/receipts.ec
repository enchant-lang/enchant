(ns logic.lean.receipts
  (:require [logic.lean :as lean] [logic.lean.inventory :as inventory]
            [logic.lean.content :as content]))

;; Reconstruct the expected trace independently of the kernel's interner.
;; Never expose this evidence as a premise for checking a program.
(defn- require! [ok reason data]
  (when-not ok (throw (ex-info "Bundle receipt mismatch" (assoc data :reason reason)))))

(defn- expected [state path]
  (let [entries (inventory/manifest path)
        {:keys [prior proofs]} (content/fingerprints path)]
    (require! (= (count entries) (count prior)) :size {:path path})
    (reduce
      (fn [s [name kind]]
        (let [old (get (:signatures s) name)
              key (get prior name)
              proof (get proofs name)
              seen (contains? (:seen s) [name proof])
              status (if seen "reused" "checked")
              row [path name kind status]]
          (require! (and key (or (nil? old) (= key old))) :conflict {:name name})
          (cond-> (-> s (assoc-in [:signatures name] key)
                      (assoc-in [:events (count (:events s))] row))
            proof (update :seen conj [name proof])
            seen (update :reused inc)
            (and old proof (not seen)) (update :variants inc)
            (= kind "axiom") (update :axioms conj name))))
      state entries)))

(defn- summary! [plan row paths total limit axioms]
  (let [admitted (get row "axioms")]
    (require! (and (map? row) (= 11 (count row)) (= "bundle" (get row "scope")) (= "checked" (get row "status"))
                   (= false (get row "compiler-proof-authority"))
                   (= limit (get row "reduction-limit"))
                   (= (count paths) (get row "files"))
                   (= total (get row "total"))
                   (= (:reused plan) (get row "reused"))
                   (= (- total (:reused plan)) (get row "checked"))
                   (= (count (:signatures plan)) (get row "distinct-names"))
                   (= (:variants plan) (get row "proof-variants"))
                   (vector? admitted) (= (count admitted) (count (set admitted)) (count axioms))
                   (= (set admitted) (:axioms plan) (set axioms))) :summary {})))

;; Keep only one file's expected events. Signatures and proof digests
;; must outlive the file to detect conflicts and justify every reuse.
(defn- next-file [state]
  (let [paths (:remaining state)]
    (if (and (seq paths) (= (:offset state) (count (:events state))))
      (let [path (first paths)
            plan (expected (assoc state :remaining (rest paths) :offset 0 :events {} :peak 0) path)
            total (count (:events plan))
            reused (- (:reused plan) (:reused state))]
        (assoc plan :current {:path path :total total :checked (- total reused) :reused reused
                              :proof-variants (- (:variants plan) (:variants state))}))
      state)))

(defn- validated
  "Compare a successful bundle receipt with the complete input sequence
   and explicit expected limit and axiom set. Requires the final summary."
  [paths log limit axioms]
  (require! (and (seq paths) (int? limit) (<= 1 limit 1000000)) :inputs {})
  (let [initial {:events {} :signatures {} :seen #{} :reused 0 :variants 0 :axioms #{}
                 :exports [] :remaining paths :offset 0 :total 0}
        step (fn [state row]
               (let [i (:total state)]
                 (require! (not (:done state)) :extra {:index i})
                 (let [plan (next-file state) offset (:offset plan)]
                   (if-let [event (get (:events plan) offset)]
                     (let [status (get row "status") steps (get row "group-steps")]
                       (require! (and (map? row) (= 5 (count row))
                                      (= event (mapv #(get row %) ["path" "name" "kind" "status"])))
                                 :event {:index i})
                       (require! (and (int? steps) (<= 0 steps) (< steps limit)
                                      (or (= "checked" status) (zero? steps))) :steps {:index i})
                       (let [peak (max steps (:peak plan))
                             after (assoc plan :offset (inc offset) :total (inc i) :peak peak)]
                         (if (= (inc offset) (count (:events plan)))
                           (update after :exports conj (assoc (:current plan) :peak peak))
                           after)))
                     (do (require! (empty? (:remaining plan)) :truncated {})
                         (summary! plan row paths i limit axioms)
                         (assoc plan :done true))))))
        plan (lean/fold-records log step initial)]
    (require! (:done plan) :truncated {})
    plan))

(defn reconcile
  "Compare a successful bundle receipt with every export in order.
   Require the exact reduction limit, admitted axioms and final summary."
  [paths log limit axioms]
  (let [plan (validated paths log limit axioms)]
    {:inventory :matched :exports (:exports plan) :total (:total plan) :reused (:reused plan)
     :proof-variants (:variants plan) :compiler-proof-authority false}))

(defn reconcile-series
  "Reconcile independent batches against one ordered list of exports.
   Each [file-count log admitted-axioms] triple consumes the next files.
   Retain digests across runs for conflict reporting only."
  [paths batches limit axioms]
  (require! (and (vector? paths) (seq paths) (vector? batches) (seq batches)
                 (vector? axioms) (= (count axioms) (count (set axioms)))
                 (every? vector? axioms)) :inputs {})
  (let [step
        (fn [s batch]
          (require! (and (vector? batch) (= 3 (count batch))) :batch {})
          (let [[n log admitted] batch
                i (:offset s)]
            (require! (and (int? n) (<= 1 n (- (count paths) i)) (string? log)
                           (not (contains? (:logs s) log))
                           (vector? admitted) (= (count admitted) (count (set admitted)))
                           (every? #(contains? (set axioms) %) admitted)) :batch {:offset i})
            (let [plan (validated (subvec paths i (+ i n)) log limit admitted)
                  signatures (content/combine (:signatures s) (:signatures plan))
                  repeated (count (filter #(contains? (:proofs s) %) (:seen plan)))]
              (-> s (update :offset + n) (update :logs conj log)
                  (assoc :signatures signatures)
                  (update :proofs into (:seen plan))
                  (update :axioms into admitted)
                  (update :exports into (:exports plan))
                  (update :total + (:total plan))
                  (update :reused + (:reused plan))
                  (update :rechecked + repeated)))))
        result (reduce step {:offset 0 :logs #{} :signatures {} :proofs #{} :axioms #{}
                             :exports [] :total 0 :reused 0 :rechecked 0} batches)
        proofs (:proofs result)]
    (require! (= (count paths) (:offset result)) :truncated {})
    (require! (= (set axioms) (:axioms result)) :axioms {})
    (assoc (select-keys result [:exports :total :reused :rechecked])
           :inventory :matched :batches (count batches)
           :distinct-names (count (:signatures result))
           :proof-variants (- (count proofs) (count (set (map first proofs))))
           :compiler-proof-authority false)))
