(ns datom.dbsp.totals
  "Place signed [entity group amount] query changes on CPU workers or Vulkan.
   Use only with trusted workers. Inputs are already authorized projections."
  (:require [ec.compute.backend.spirv :as spirv]))

(defn- require! [ok]
  (when-not ok (throw (ex-info "Invalid totals input" {:reason :invalid-totals}))))

(defn start [groups]
  (require! (and (vector? groups) (<= 1 (count groups) 65536)
                 (= (count groups) (count (distinct groups)))))
  {:groups groups :totals (vec (repeat (count groups) 0)) :basis nil})

(defn- digest [x]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode x)) :lower))

(defn split
  "Prepare retryable work. Partition by entity, including both sides of moves."
  [state view workers]
  (require! (and (int? workers) (<= 1 workers 32) (int? (:basis view))
                 (= (:basis state) (:previous view))
                 (= (count (:totals state)) (count (:groups state)))
                 (<= 1 (count (:totals state)) 65536)
                 (<= (+ (count (:added view)) (count (:removed view))) 1048576)
                 (or (nil? (:basis state))
                     (and (= (:query view) (:query state))
                          (= (:origin state) (vec (take 2 (:view view))))
                          (< (:basis state) (:basis view))))))
  (let [index (zipmap (:groups state) (range (count (:groups state))))
        pack (fn [sign row]
               (let [[id group amount] row]
                 (require! (and (= 3 (count row)) (int? id) (contains? index group)
                                (int? amount) (<= -2147483647 amount 2147483647)))
                 [id (get index group) (* sign amount)]))
        edits (into (mapv #(pack -1 %) (:removed view)) (mapv #(pack 1 %) (:added view)))
        parts (if (= workers 1) {0 edits} (group-by #(mod (first %) workers) edits))
        token (digest [(:query view) (:basis state) (:basis view) (:groups state) edits workers])]
    {:basis (:basis view) :origin (vec (take 2 (:view view))) :query (:query view) :token token :state state
     :jobs (mapv (fn [i] {:token token :id i :edits (get parts i [])}) (range workers))}))

(defn work [{:keys [token id edits]}]
  {:token token :id id
   :sums (reduce (fn [m [_ group n]] (assoc m group (+ (get m group 0) n))) {} edits)})

(defn- add-sums [totals sums]
  (reduce (fn [v [i n]] (assoc v i (+ (nth v i) n))) totals sums))

(defn finish
  "Accept each partition exactly once, in any arrival order. Reject gaps,
   conflicting duplicates and results from a different request."
  [plan replies]
  (let [n (count (:jobs plan))
        size (count (get-in plan [:state :totals]))
        seen (reduce (fn [m {:keys [id sums token]}]
                       (require! (and (= (:token plan) token) (int? id) (<= 0 id) (< id n)
                                      (map? sums)
                                      (every? (fn [[slot amount]]
                                                (and (int? slot) (<= 0 slot) (< slot size)
                                                     (int? amount))) sums)
                                      (or (not (contains? m id)) (= sums (get m id)))))
                       (assoc m id sums)) {} replies)]
    (require! (= n (count seen)))
    (assoc (:state plan) :origin (:origin plan) :query (:query plan) :basis (:basis plan)
           :totals (reduce add-sums (get-in plan [:state :totals]) (vals seen)))))

(defn- dispatch [totals edits lookup]
  (if (empty? edits) totals
    (let [groups (quot (+ 63 (count edits)) 64)
          padded (into edits (repeat (- (* groups 64) (count edits)) [0 0 0]))
          shader (spirv/emit-atomic-group-sum-kernel 64 (some? lookup))
          ids (ec.compute.gpu/alloc-u32-ssbo (mapv second padded))]
      (try
        (let [values (ec.compute.gpu/alloc-i32-ssbo (mapv #(nth % 2) padded))]
          (try
            (let [buffer (ec.compute.gpu/alloc-i32-ssbo totals)]
              (try
                (ec.compute.gpu/dispatch! (:bytes shader) (cond-> [ids values buffer] lookup (conj lookup)) groups)
                (ec.compute.gpu/read-i32-ssbo buffer 0 (count totals))
                (finally (ec.compute.gpu/free-ssbo! buffer))))
            (finally (ec.compute.gpu/free-ssbo! values))))
        (finally (ec.compute.gpu/free-ssbo! ids))))))

(defn- safe-sum? [totals jobs]
  ;; Stop between partitions once the worst interleaving can overflow.
  ;; No device buffer or flattened edit vector is needed to decide.
  (let [magnitude (fn [n] (if (neg? n) (- n) n))
        cost (fn [job] (reduce + 0 (map #(magnitude (nth % 2)) (:edits job))))
        spend (fn [room n] (if (> n room) (reduced -1) (- room n)))]
    (and (every? #(and (int? %) (<= -2147483647 % 2147483647)) totals)
         (<= 0 (transduce (map cost) (completing spend)
                          (- 2147483647 (reduce max 0 (map magnitude totals))) jobs)))))

(defn execute
  "Explicit :gpu requires Vulkan and safe i32 accumulation. :auto is
   CPU through 16384 edits on the measured path. A dispatch failure leaves state unchanged."
  [plan target]
  (require! (contains? #{:cpu :gpu :auto} target))
  (let [jobs (:jobs plan) totals (get-in plan [:state :totals])
        ;; Count before flattening. CPU workers consume their original
        ;; partitions directly. Only device dispatch needs a flat vector.
        _ (require! (and (vector? jobs) (<= 1 (count jobs) 32)
                         (vector? totals) (<= 1 (count totals) 65536)
                         (every? #(vector? (:edits %)) jobs)))
        n (transduce (map #(count (:edits %))) + 0 jobs)
        valid? (fn [[_ slot amount]]
                 (and (int? slot) (<= 0 slot) (< slot (count totals))
                      (int? amount) (<= -2147483647 amount 2147483647)))
        _ (require! (and (<= n 1048576) (every? #(every? valid? (:edits %)) jobs)))
        gpu? (and (or (= target :gpu) (and (= target :auto) (> n 16384)))
                  (safe-sum? totals jobs)
                  (:available (ec.compute.gpu/info)))]
    (require! (or (not= target :gpu) gpu?))
    (if gpu?
      (let [edits (if (= 1 (count jobs)) (:edits (first jobs))
                    (reduce into [] (mapv :edits jobs)))]
        (assoc (:state plan) :origin (:origin plan) :target :gpu :query (:query plan) :basis (:basis plan)
               :totals (dispatch totals edits nil)))
      (let [replies (if (= 1 (count jobs))
                      [(work (first jobs))]
                      (let [tasks (mapv (fn [job] (Task/async (fn [] (work job)))) jobs)]
                        (mapv #(Task/await % 30000) tasks)))]
        (assoc (finish plan replies) :target :cpu)))))

(defn values [state] (zipmap (:groups state) (:totals state)))

(defn with-lookup
  "Join a sequence of signed fact batches to one immutable dimension.
   Each [entity key signed-amount] addresses an existing dimension key.
   The supplied callback receives a reducer for use only within this call.
   Rebuild from the full facts when the dimension changes."
  [dimension target f]
  (require! (and (map? dimension) (<= 1 (count dimension) 65536)
                 (contains? #{:gpu :cpu} target)))
  (let [keys-v (vec (keys dimension))
        groups (into [] (distinct) (vals dimension))
        codes (zipmap groups (range (count groups)))
        mapping (mapv #(get codes (get dimension %)) keys-v)
        table (when (= target :gpu) (ec.compute.gpu/alloc-u32-ssbo mapping))
        active (atom true)
        owner (ec.runtime.process/self)]
    (try
      (f (fn [old edits]
           (require! (and @active (= owner (ec.runtime.process/self))
                          (or (nil? old) (= (set groups) (set (keys old))))))
           (let [initial (mapv #(get old % 0) groups)
                 plan (split (start keys-v) {:basis 0 :added edits} 1)
                 packed (get-in plan [:jobs 0 :edits])]
             (require! (safe-sum? initial (:jobs plan)))
             (zipmap groups
               (if table
                 (dispatch initial packed table)
                 (reduce (fn [v [_ code amount]]
                           (let [slot (nth mapping code)]
                             (assoc v slot (+ (nth v slot) amount))))
                         initial packed))))))
      (finally
        (reset! active false)
        (when table (ec.compute.gpu/free-ssbo! table))))))
