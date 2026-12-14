(ns datom.change.dbsp.totals
  "Place signed [entity group amount] query changes on CPU workers or Vulkan.
   Use only with trusted workers. Inputs are already authorized projections."
  (:require [compute.backend.spirv :as spirv]))

(defn- require! [ok]
  (when-not ok (throw (ex-info "Invalid totals input" {:reason :invalid-totals}))))

(defn start [groups]
  (require! (and (vector? groups) (<= 1 (count groups) 65536)
                 (= (count groups) (count (distinct groups)))))
  {:groups groups :totals (vec (repeat (count groups) 0)) :basis nil})

(defn- digest [x]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode x)) :lower))

(defn- prepare [state view workers limit]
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
                                (int? amount) (<= (- limit) amount limit)))
                 [id (get index group) (* sign amount)]))
        edits (into (mapv #(pack -1 %) (:removed view)) (mapv #(pack 1 %) (:added view)))
        parts (if (= workers 1) {0 edits} (group-by #(mod (first %) workers) edits))
        token (digest [(:query view) (:basis state) (:basis view) (:groups state) edits workers])]
    {:basis (:basis view) :origin (vec (take 2 (:view view))) :query (:query view) :token token :state state
     :jobs (mapv (fn [i] {:token token :id i :edits (get parts i [])}) (range workers))}))

(defn split
  "Prepare retryable work. Partition by entity, including both sides of moves."
  [state view workers]
  (prepare state view workers 2147483647))

(defn work [{:keys [token id edits]}]
  {:token token :id id
   :sums (reduce (fn [m [_ group n]] (assoc m group (+ (get m group 0) n))) {} edits)})

(defn- add-sums [totals sums]
  ;; Dense replies otherwise copy the totals vector for each touched group.
  (if (and (> (count sums) 256) (>= (* 4 (count sums)) (count totals)))
    (mapv (fn [i n] (+ n (get sums i 0))) (range (count totals)) totals)
    (reduce (fn [v [i n]] (assoc v i (+ (nth v i) n))) totals sums)))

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
          ids (compute.gpu/alloc-u32-ssbo (mapv second padded))]
      (try
        (let [values (compute.gpu/alloc-i32-ssbo (mapv #(nth % 2) padded))]
          (try
            (let [buffer (compute.gpu/alloc-i32-ssbo totals)]
              (try
                (compute.gpu/dispatch! (:bytes shader) (cond-> [ids values buffer] lookup (conj lookup)) groups)
                (compute.gpu/read-i32-ssbo buffer 0 (count totals))
                (finally (compute.gpu/free-ssbo! buffer))))
            (finally (compute.gpu/free-ssbo! values))))
        (finally (compute.gpu/free-ssbo! ids))))))

(defn- safe-sum? [totals jobs]
  ;; Bound every possible order of signed atomic additions. Stop even
  ;; within a job when its edits exhaust the remaining headroom.
  (let [spend (fn [room row]
                (let [n (nth row 2) left (- room (if (neg? n) (- n) n))]
                  (if (neg? left) (reduced -1) left)))
        job-cost (fn [room job]
                   (let [left (reduce spend room (:edits job))]
                     (if (neg? left) (reduced -1) left)))
        bound (fn [peak n]
                (if (and (int? n) (<= -2147483647 n 2147483647))
                  (max peak (if (neg? n) (- n) n)) (reduced nil)))
        peak (reduce bound 0 totals)]
    (and (some? peak) (<= 0 (reduce job-cost (- 2147483647 peak) jobs)))))

(defn- prefer-device? [jobs n width]
  ;; A wide result with many distinct updates can amortize device setup.
  ;; Bound the sample. It controls placement only, never input validation.
  (and (<= 4096 n width (* 2 n))
       (let [stride (quot (+ n 255) 256)
             sample (fn [{:keys [edits]}]
                      (map #(second (nth edits %)) (range 0 (count edits) stride)))]
         (>= (count (into #{} (comp (mapcat sample) (take 256)) jobs)) 192))))

(defn- on-cpu [plan jobs]
  (let [replies (if (= 1 (count jobs))
                  [(work (first jobs))]
                  (let [tasks (mapv (fn [job] (Task/async (fn [] (work job)))) jobs)]
                    (mapv #(Task/await % 30000) tasks)))]
    (assoc (finish plan replies) :target :cpu)))

(defn wide-cpu
  "Apply signed edits too wide for device buffers on trusted CPU workers.
   Reserve half the signed range for prior totals and half for all changes,
   even if every edit hits the same group in adversarial order."
  [state view workers]
  (let [room 4611686018427387903
        n (+ (count (:added view)) (count (:removed view)))
        limit (quot room (max 1 n))]
    (require! (every? #(and (int? %) (<= (- room) % room)) (:totals state)))
    (let [plan (prepare state view workers limit)]
      (on-cpu plan (:jobs plan)))))

(defn- on-device [plan totals jobs]
  (let [edits (if (= 1 (count jobs)) (:edits (first jobs))
                (reduce into [] (mapv :edits jobs)))]
    (assoc (:state plan) :origin (:origin plan) :target :gpu :query (:query plan) :basis (:basis plan)
           :totals (dispatch totals edits nil))))

(defn execute
  "Explicit :gpu requires Vulkan and safe i32 accumulation. :auto considers
   group width and sampled spread. Automatic dispatch
   retries the same immutable plan on CPU after a device failure."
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
        candidate? (and (or (= target :gpu)
                            (and (= target :auto) (prefer-device? jobs n (count totals))))
                        (safe-sum? totals jobs))]
    (cond
      (= :gpu target)
      (do (require! (and candidate? (:available (compute.gpu/info))))
          (on-device plan totals jobs))
      candidate?
      (or (try
            (when (:available (compute.gpu/info)) (on-device plan totals jobs))
            (catch _ nil))
          (on-cpu plan jobs))
      :else (on-cpu plan jobs))))

(defn values [state] (zipmap (:groups state) (:totals state)))

(defn ordered-counts
  "Replay ordered changes between nonnegative signed-long counts.
   Bound every intermediate sum. Large deltas stay in one CPU lane."
  [state changes target]
  (require! (contains? #{:auto :cpu} target))
  (let [step (fn [counts [_ group amount]]
               (let [prior (get counts group)]
                 (require! (and (int? prior) (<= 0 prior) (int? amount)
                                (<= (- 0 prior) amount (- 9223372036854775807 prior))))
                 (assoc counts group (+ prior amount))))
        next (reduce step (values state) changes)]
    {:groups (:groups state) :totals (mapv next (:groups state)) :target :cpu}))

(defn with-lookup
  "Join a sequence of signed fact batches to one immutable dimension.
   Each [entity key signed-amount] addresses an existing dimension key.
   The supplied callback receives a reducer for use only within this call.
   Rebuild from the full facts when the dimension changes."
  [dimension target f]
  (require! (and (map? dimension) (<= 1 (count dimension) 65536)
                 (contains? #{:gpu :cpu} target)))
  (let [keys-v (vec (keys dimension))
        groups (vec (distinct (vals dimension)))
        codes (zipmap groups (range (count groups)))
        mapping (mapv #(get codes (get dimension %)) keys-v)
        table (when (= target :gpu) (compute.gpu/alloc-u32-ssbo mapping))
        active (atom true)
        owner (ec.system.process/self)]
    (try
      (f (fn [old edits]
           (require! (and @active (= owner (ec.system.process/self))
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
        (when table (compute.gpu/free-ssbo! table))))))
