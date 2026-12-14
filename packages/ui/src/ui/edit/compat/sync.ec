; A portable optimistic replica and revision-checked authority, over one reducer.
(ns ui.edit.compat.sync (:require [ui.edit.model :as m] [ui.edit.internal.registry :as r]))
(def journal-limit 256)
(defn- tail [xs n] (if (> (count xs) n) (subvec xs (- (count xs) n)) xs))
(defn digest [registry]
  (str "live.edit/1:"
    (pr-str (mapv (fn [[id spec]]
      [id (:version spec) (:kind spec) (:scope spec)
       (mapv (fn [[k p]] [(r/key-name k) (:type p) (:default p) (:values p) (:min p) (:max p)])
             (sort-by (fn [[k _]] (r/key-name k)) (:params spec)))]) (sort-by first registry)))))
(defn authority [registry doc]
  {:document (m/validate doc) :revision 0 :digest (digest registry) :journal []})
(defn snapshot [state] (select-keys state [:document :revision :digest :journal]))

(defn- overlap? [a b c d] (and (< a d) (< c b)))
(defn- rebase-one [op change]
  (let [kind (:op op) target (:block op) affected (= target (:block change))
        replace? (= "replace" (:kind change))
        text? (contains? #{"text/replace" "text/transform"} kind)
        ranged? (or text? (= "text/apply" kind))
        from (if (= kind "block/split") (:at op) (:from op))
        to (if (= kind "block/split") (:at op) (:to op))]
    (when (= "batch" kind) (r/fail "batch-rebase-conflict"))
    (when (or (= "range/replace" kind) (= "range" (:kind change))) (r/fail "range-rebase-conflict"))
    (when (and affected replace? (or text? (= kind "block/split"))
      (or (and (= from to) (< (:from change) from (:to change)))
          (and (< from to) (overlap? from to (:from change) (:to change)))
          (and (< from to) (= (:from change) (:to change)) (< from (:from change) to))))
      (r/fail "concurrent-text-conflict"))
    (if (or ranged? (= kind "block/split"))
      (let [a (m/map-point {:block target :offset from :affinity "right"} [change])
            b (m/map-point {:block target :offset to :affinity (if (= from to) "right" "left")} [change])]
        (when-not (= (:block a) (:block b)) (r/fail "range-crosses-split"))
        (if (= kind "block/split") (assoc op :block (:block a) :at (:offset a))
          (assoc op :block (:block a) :from (:offset a) :to (:offset b)))) op)))
(defn rebase [op mapping]
  (try {:ok true :op (reduce rebase-one op mapping)}
       (catch e {:ok false :reason (get (ex-data e) :edit/error "rebase-failed")})))

(defn- entries-after [state basis]
  (let [entries (filterv #(> (:revision %) basis) (:journal state))]
    (when-not (and (int? basis) (<= 0 basis (:revision state))
                   (= (- (:revision state) basis) (count entries)))
      (r/fail "revision-history-unavailable")) entries))
(defn proposal? [p]
  (and (map? p) (= #{:id :basis :digest :op} (set (keys p))) (m/identifier? (:id p))
       (int? (:basis p)) (<= 0 (:basis p)) (string? (:digest p)) (map? (:op p))))
(defn decide [registry state proposal]
  (try
    (when-not (proposal? proposal) (r/fail "invalid-proposal"))
    (when-not (= (digest registry) (:digest state) (:digest proposal)) (r/fail "client-outdated"))
    (if-let [seen (first (filter #(= (:id proposal) (:id %)) (:journal state)))]
      (do (when-not (= proposal (:proposal seen)) (r/fail "operation-id-reused"))
          {:state state :reply {:ok true :id (:id proposal) :duplicate true :snapshot (snapshot state)}})
      (let [entries (entries-after state (:basis proposal))
            moved (rebase (:op proposal) (vec (mapcat :mapping entries)))]
        (when-not (:ok moved) (r/fail (:reason moved)))
        (let [edit (m/apply-op registry (:document state) (:op moved))
              revision (inc (:revision state))
              entry {:id (:id proposal) :revision revision :op (:op moved) :mapping (:mapping edit) :proposal proposal}
              next (assoc state :document (:document edit) :revision revision
                                :journal (tail (conj (:journal state) entry) journal-limit))]
          {:state next :reply {:ok true :id (:id proposal) :snapshot (snapshot next)}})))
    (catch e {:state state :reply {:ok false :id (:id proposal)
                                 :reason (get (ex-data e) :edit/error "invalid-edit") :snapshot (snapshot state)}})))

(defn replica [snapshot]
  {:confirmed (m/validate (:document snapshot)) :visible (:document snapshot)
   :revision (:revision snapshot) :digest (:digest snapshot) :pending []
   :past [] :future [] :conflicts [] :draft nil})
(defn enqueue
  ([registry state id op] (enqueue registry state id op "edit"))
  ([registry state id op action]
   (when (seq (:conflicts state)) (r/fail "resolve-conflict-first"))
   (when-not (and (m/identifier? id) (< (count (:pending state)) 256)
                  (not (some #(= id (:id %)) (:pending state)))) (r/fail "invalid-operation-id"))
   (let [edit (m/apply-op registry (:visible state) op)]
     (assoc state :visible (:document edit)
                  :selection (m/map-selection (:selection state) (:mapping edit))
                  :pending (conj (:pending state) {:id id :op op :action action})))))
(defn outbound [state]
  (when (and (empty? (:conflicts state)) (seq (:pending state)))
    {:id (:id (first (:pending state))) :basis (:revision state) :digest (:digest state)
     :op (:op (first (:pending state)))}))

(defn- text-change [before after id]
  (let [a (m/points before) b (m/points after) an (count a) bn (count b)
        start (loop [i 0] (if (and (< i an) (< i bn) (= (nth a i) (nth b i))) (recur (inc i)) i))
        suffix (loop [n 0]
                 (if (and (< n (- an start)) (< n (- bn start))
                          (= (nth a (- an n 1)) (nth b (- bn n 1)))) (recur (inc n)) n))]
    {:kind "replace" :block id :from start :to (- an suffix) :inserted (- bn start suffix)}))
(defn difference
  "A correction between two replicas, expressed in the same source coordinates."
  [before after]
  (let [a (:blocks before) b (:blocks after) ai (mapv :id a) bi (mapv :id b)]
    (if (= ai bi)
      (vec (keep (fn [[x y]] (when (not= (:text x) (:text y)) (text-change (:text x) (:text y) (:id x))))
                 (map (fn [x y] [x y]) a b)))
      (let [removed (filterv (fn [block] (not (some (fn [id] (= id (:id block))) bi))) a)
            added (filterv (fn [block] (not (some (fn [id] (= id (:id block))) ai))) b)]
        (cond
          (and (= 1 (count added)) (empty? removed))
          (let [new (first added) i (m/block-index after (:id new)) left (when (pos? i) (nth b (dec i)))
                original (when left (m/find-block before (:id left)))]
            (when-not (and original (= (:text original) (str (:text left) (:text new)))) (r/fail "structural-rebase-conflict"))
            [{:kind "split" :block (:id left) :new (:id new) :at (m/length (:text left))}])
          (and (= 1 (count removed)) (empty? added))
          (let [right (first removed) i (m/block-index before (:id right)) left (when (pos? i) (nth a (dec i)))
                joined (when left (m/find-block after (:id left)))]
            (when-not (and joined (= (:text joined) (str (:text left) (:text right)))) (r/fail "structural-rebase-conflict"))
            [{:kind "join" :left (:id left) :right (:id right) :at (m/length (:text left))}])
          :else (r/fail "structural-rebase-conflict"))))))

(defn- conflict [state reason]
  (assoc state :draft (or (:draft state) (:visible state))
               :conflicts (conj (:conflicts state) {:reason reason :pending (:pending state)}) :pending []))
(defn- move-pending [registry state old-base new-base]
  (try
    (loop [rows (:pending state) old old-base next new-base kept []]
      (if (empty? rows) (assoc state :pending kept :visible next)
        (let [row (first rows) mapping (difference old next) moved (rebase (:op row) mapping)]
          (when-not (:ok moved) (r/fail (:reason moved)))
          (let [old-result (m/apply-op registry old (:op row)) new-result (m/apply-op registry next (:op moved))]
            (recur (rest rows) (:document old-result) (:document new-result)
                   (conj kept (assoc row :op (:op moved))))))))
    (catch e (conflict state (get (ex-data e) :edit/error "rebase-failed")))))
(defn- remember [state row inverse]
  (cond
    (= "undo" (:action row)) (assoc state :past (pop (:past state)) :future (conj (:future state) inverse))
    (= "redo" (:action row)) (assoc state :future (pop (:future state)) :past (conj (:past state) inverse))
    :else (assoc state :past (tail (conj (:past state) inverse) 100) :future [])))
(defn- adopt-entry [registry state entry]
  (let [old (:confirmed state) edit (m/apply-op registry old (:op entry)) next (:document edit)
        head (first (:pending state))
        base (assoc state :confirmed next :revision (:revision entry))]
    (if (= (:id head) (:id entry))
      (let [predicted (m/apply-op registry old (:op head))
            remaining (remember (assoc base :pending (vec (rest (:pending state)))) head (:inverse edit))]
        (move-pending registry remaining (:document predicted) next))
      (move-pending registry base old next))))
(defn adopt [registry state incoming]
  (if (<= (:revision incoming) (:revision state)) state
    (try
      (when-not (= (:digest state) (:digest incoming) (digest registry)) (r/fail "client-outdated"))
      (m/validate (:document incoming))
      (let [entries (entries-after incoming (:revision state))
            next (reduce (fn [s entry] (adopt-entry registry s entry)) state entries)]
        (when-not (= (:confirmed next) (:document incoming)) (r/fail "snapshot-mismatch"))
        (assoc next :visible (if (:draft next) (:draft next) (:visible next))
                    :selection (m/map-selection (:selection state) (difference (:visible state) (:visible next)))))
      (catch e (assoc (conflict state (get (ex-data e) :edit/error "snapshot-failed"))
                     :confirmed (:document incoming) :revision (:revision incoming))))))
(defn receive-reply [registry state reply]
  (let [next (if (:snapshot reply) (adopt registry state (:snapshot reply)) state)]
    (if (or (:ok reply) (not (some #(= (:id reply) (:id %)) (:pending next)))) next
      (conflict next (:reason reply)))))
(defn use-confirmed [state]
  (assoc state :visible (:confirmed state) :pending [] :conflicts [] :draft nil :past [] :future []))
(defn undo [registry state id]
  (when (or (seq (:pending state)) (empty? (:past state))) (r/fail "undo-unavailable"))
  (enqueue registry state id (last (:past state)) "undo"))
(defn redo [registry state id]
  (when (or (seq (:pending state)) (empty? (:future state))) (r/fail "redo-unavailable"))
  (enqueue registry state id (last (:future state)) "redo"))
