(ns logic.kernel.bundle (:require [logic.lean :as lean] [logic.lean.content :as content]))

;; IDs come from exact structural equality inside this checker. A printed
;; digest, an export, or a prior process cannot supply an accepted ID.
(defn session
  ([] (session nil))
  ([previous]
   {:retained (atom 0) :ids (atom {}) :signatures (atom {}) :proofs (atom {}) :variants (atom 0)
    :previous previous :base (or (:ceiling previous) 0) :restored (atom 0)}))

;; Only retain keys actually visited by the most recent successful run.
;; Fresh numbers are strictly above all those allocated to previous runs.
;; This keeps deletions collectible without aliasing a live child ID.
(defn snapshot [session]
  (let [ids @(:ids session) ceiling (+ (:base session) (count ids))]
    ;; Reset the generation before the next ID could overflow.
    (when (< ceiling 1000000000000)
      {:ids ids :ceiling ceiling :proofs @(:proofs session)
       :signatures (when (> (get session :workers 1) 1) @(:signatures session))})))

(def ^:private capacity 8388608)

(defn- fail-bundle! [msg data] (throw (ex-info msg data)))

(defn- retain! [session n]
  ;; Charge the signature prefix and the additional proof nodes to one
  ;; budget. Index size is bounded independently of the number of groups.
  (let [r (:retained session) next (+ @r n)]
    (reset! r next)
    (when (> next capacity)
      (fail-bundle! "Bundle expression storage full" {:reason :bundle-budget :phase :retained}))))

(defn- intern! [session value rows]
  (let [ids (:ids session) m @ids]
    (or (get m value)
        (let [n (inc (count m))]
          (when (> n 1000000)
            (fail-bundle! "Bundle index full" {:reason :bundle-budget}))
          (retain! session (count rows))
          (let [prev (:previous session)
                id (or (when prev (get (:ids prev) value)) (+ (:base session) n))]
            (reset! ids (assoc m value id))
            id)))))

;; Expression IDs are local to the group. Only the entire ordered
;; table and its roots can identify a declaration. Two child slots
;; occupy 20 bits each. The tag in the next two bits distinguishes
;; the three binary constructors. All other nodes remain vectors.
(def ^:private radix 1048576)

;; A normal binary row lies in [2^40,2^42). Two base-2^20
;; digits fit below that interval. Three digits with a leading
;; digit >= 16 fall above it and below 2^60.
(defn- digit [row]
  (if (int? row)
    (let [b (mod row radix) h (quot row radix) a (mod h radix)]
      (when (and (< a 512) (< b 512))
        (+ (* (+ (* (quot h radix) 512) a) 512) b)))
    (when (and (= :var (first row)) (<= 0 (second row) 262127))
      (+ 16 (second row)))))

(defn compact
  "Group consecutive small binary rows or variable references into
   cells. The input uses the local postorder encoding. Child indices
   and roots still refer to positions before compaction."
  [rows]
  (loop [i 0 value 0 width 0 result (list)]
    (let [row (get rows i)]
      (if-let [d (when row (digit row))]
        (let [n (+ (* value radix) d)]
          (if (= width 2)
            (recur (inc i) 0 0 (conj result n))
            (recur (inc i) n (inc width) result)))
        ;; A single pending row keeps its original representation.
        (let [done (case width
                     0 result
                     1 (conj result (nth rows (dec i)))
                     (conj result value))]
          (if row
            (recur (inc i) 0 0 (conj done row))
            (vec (reverse done))))))))

(defn- packed [node]
  (let [[op a b] node]
    (if-let [tag (case op :app 1 :pi 2 :lambda 3 nil)]
      (+ (* (+ (* tag radix) a) radix) b)
      node)))

(defn- encode! [ids nodes value]
  (let [v (packed value) m @ids]
    (or (get m v)
        (let [k (count m)]
          (when (>= k radix)
            (fail-bundle! "Local expression table full" {:reason :bundle-budget :phase :group}))
          (reset! ids (assoc m v k))
          (reset! nodes (conj @nodes v))
          k))))

(defn identify [session prior graph row]
  ;; Avoid copying an ever larger vector on each new expression.
  (let [ids (atom {}) pending (atom (list))
        [names block] (content/normalize prior graph row #(encode! ids pending %))
        nodes (vec (reverse @pending))
        [kind item] (first block)
        theorem (= "thm" kind)
        ;; normalize visits a theorem's type before its value. Its
        ;; postorder prefix captures exactly the statement. The proof
        ;; can reference both that prefix and newly introduced rows.
        statement (if theorem (subvec nodes 0 (inc (get item "type"))) nodes)
        packed-rows (compact statement)
        key [:group packed-rows (if theorem [[kind (dissoc item "value")]] block)]
        signature (intern! session key packed-rows)
        ;; The signature already identifies the entire prefix. Keep
        ;; absolute child and root indices, even for an empty suffix.
        proof (when theorem [signature (get item "value") (compact (subvec nodes (count statement)))])
        local (when theorem (get @(:proofs session) proof))
        prev (:previous session)
        restored (when (and theorem (not local) prev) (get (:proofs prev) proof))]
    (doseq [name names]
      (when-let [old (get @(:signatures session) name)]
        (when-not (= old signature)
          (fail-bundle! "Incompatible declaration across exports" {:reason :conflict :name name}))))
    {:names names :signature signature :proof proof
     :statement-size (count statement) :suffix-size (- (count nodes) (count statement))
     :reuse (or local restored) :restored (some? restored)}))

(defn record! [session prior identity entry]
  (let [{:keys [names signature proof reuse restored]} identity]
    (when restored (swap! (:restored session) inc))
    (when (and proof (or restored (not reuse)))
      (when (contains? @(:signatures session) (first names))
        (swap! (:variants session) inc))
      (retain! session (count (nth proof 2)))
      (swap! (:proofs session) assoc proof entry))
    (doseq [name names] (swap! (:signatures session) assoc name signature))
    (reduce #(assoc %1 %2 signature) prior names)))

(defn footprint
  "Count the structural keys a fresh bundle would retain. Only for
   sizing a run. No declarations are admitted and no session escapes."
  [paths]
  (when-not (and (vector? paths) (seq paths) (every? string? paths))
    (throw (ex-info "Expected ordered export paths" {:reason :paths})))
  (let [s (session) proofs (atom #{}) slots (atom 0)
        statements (atom 0) bodies (atom 0)
        step (fn [[prior groups hits] graph row]
               (let [{:keys [names signature proof statement-size suffix-size]} (identify s prior graph row)
                     repeat? (and proof (contains? @proofs proof))]
                 (when-not (contains? @(:signatures s) (first names))
                   (swap! statements + statement-size))
                 (when (and proof (not repeat?))
                   (let [n (count (nth proof 2))]
                     (retain! s n)
                     (swap! slots + n)
                     (swap! bodies + suffix-size)
                     (swap! proofs conj proof)))
                 (doseq [name names] (swap! (:signatures s) assoc name signature))
                 [(reduce #(assoc %1 %2 signature) prior names) (inc groups)
                  (if repeat? (inc hits) hits)]))
        files (mapv (fn [path]
                      (let [start @(:retained s)
                            [_ [prior groups hits]] (lean/fold-file path step [{} 0 0])]
                        {:path path :groups groups :names (count prior) :repeated-proofs hits
                         :added (- @(:retained s) start)})) paths)]
    {:scope :structural-keys :files files :distinct-names (count @(:signatures s))
     :proofs (count @proofs) :proof-nodes @bodies :signature-nodes @statements
     :proof-slots @slots :signature-slots (- @(:retained s) @slots)
     :retained @(:retained s) :available (- capacity @(:retained s))
     :compiler-proof-authority false}))
