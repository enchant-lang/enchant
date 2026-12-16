(ns datom.change.dbsp.totals
  "Place signed [entity group amount] query changes on CPU workers or Vulkan.
   Use only with trusted workers. Inputs are already authorized projections."
  (:require [compute.backend.spirv :as spirv]
            [ec.system.concurrent.actor :as actor]))

(defn- require! [ok]
  (when-not ok (throw (ex-info "Invalid totals input" {:reason :invalid-totals}))))

(defn start [groups]
  (require! (and (vector? groups) (<= 1 (count groups) 65536)
                 (= (count groups) (count (distinct groups)))))
  {:groups groups :totals (vec (repeat (count groups) 0)) :basis nil})

(defn- digest [x]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode x)) :lower))

(defn- pack-row [index limit sign row]
  (let [[id group amount] row slot (get index group)]
    (require! (and (= 3 (count row)) (int? id) (some? slot)
                   (int? amount) (<= (- limit) amount limit)))
    [id slot (* sign amount)]))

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
        edits (into (mapv #(pack-row index limit -1 %) (:removed view))
                    (map #(pack-row index limit 1 %)) (:added view))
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
                (let [result (compute.gpu/read-i32-ssbo buffer 0 (count totals))]
                  (require! (and (vector? result) (= (count totals) (count result))))
                  result)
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
                         (every? (fn [i]
                                   (let [job (nth jobs i)]
                                     (and (= i (:id job)) (= (:token plan) (:token job))
                                          (vector? (:edits job)))))
                                 (range (count jobs)))))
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

(defn- lookup-cpu [mapping initial packed]
  (reduce (fn [v [_ code amount]]
            (let [slot (nth mapping code)]
              (assoc v slot (+ (nth v slot) amount))))
          initial packed))

(defn- lookup-worker [owner device release!]
  ;; Only this process touches the table. Retiring a reply address must
  ;; never free a buffer while a driver call still has it in flight.
  (ec.system.process/spawn
    (fn []
      (let [watch (ec.system.process/monitor owner)]
        (try
          (loop []
            (when (receive
                    [:$call address ticket request]
                    (let [[initial packed] request
                          answer (try (device initial packed) (catch _ nil))]
                      (ec.system.process/send address [:$reply ticket answer])
                      (some? answer))
                    [:$stop _] false
                    [:DOWN ref :process _ _] :when (= ref watch) false)
              (recur)))
          (finally (release!)))))))

(defn- lookup-session [dimension target timeout-ms f]
  (require! (and (map? dimension) (<= 1 (count dimension) 65536)
                 (contains? #{:gpu :cpu :auto} target)))
  (let [keys-v (vec (keys dimension))
        index (zipmap keys-v (range (count keys-v)))
        groups (vec (distinct (vals dimension)))
        codes (zipmap groups (range (count groups)))
        mapping (mapv #(get codes (get dimension %)) keys-v)
        table (atom nil)
        disabled (atom (= target :cpu))
        release! (fn []
                   (when-let [handle @table]
                     (reset! table nil)
                     (if (= :gpu target)
                       (compute.gpu/free-ssbo! handle)
                       ;; A cleanup error after device loss must not replay the callback.
                       (try (compute.gpu/free-ssbo! handle) (catch _ nil)))))
        device (fn [initial packed]
                 (when-not @table
                   (require! (:available (compute.gpu/info)))
                   (reset! table (compute.gpu/alloc-u32-ssbo mapping))
                   (require! (some? @table)))
                 (dispatch initial packed @table))
        active (atom true)
        owner (ec.system.process/self)
        worker (atom nil)
        close! (fn []
                 (if timeout-ms
                   (when-let [pid @worker]
                     (reset! worker nil)
                     (actor/stop! pid))
                   (release!)))
        attempt (fn [initial packed]
                  (if timeout-ms
                    (do
                      (when-not @worker
                        (reset! worker (lookup-worker owner device release!)))
                      (actor/call @worker [initial packed] timeout-ms))
                    (device initial packed)))]
    (try
      (f (fn [old edits]
           (require! (and @active (= owner (ec.system.process/self))
                          (<= (count edits) 1048576)
                          (or (nil? old) (and (map? old) (= (count groups) (count old))
                                              (every? #(contains? old %) groups)))))
           ;; Reuse the key index alongside the resident device lookup.
           (let [initial (mapv #(get old % 0) groups)
                 packed (into [] (map #(pack-row index 2147483647 1 %)) edits)]
             (require! (safe-sum? initial [{:edits packed}]))
             (zipmap groups
               (cond
                 (= :gpu target) (device initial packed)
                 (or @disabled (not (prefer-device? [{:edits packed}] (count packed) (count groups))))
                 (lookup-cpu mapping initial packed)
                 :else
                 (or (try (attempt initial packed) (catch _ nil))
                     (do (reset! disabled true)
                         (close!)
                         (lookup-cpu mapping initial packed))))))))
      (finally
        (reset! active false)
        (close!)))))

(defn with-lookup
  "Join signed [entity key amount] batches against one immutable dimension.
   Use the reducer only within the callback. Rebuild from full facts when
   the dimension changes. With :auto, wide batches share a device table.
   A device error moves the current and remaining batches to CPU.

   The optional timeout in milliseconds bounds the wait for each :auto
   device reply. The worker owns its buffers until the driver returns.
   Input preparation and CPU recovery are outside the reply budget."
  ([dimension target f] (lookup-session dimension target nil f))
  ([dimension target timeout-ms f]
   (require! (and (= :auto target) (int? timeout-ms) (<= 1 timeout-ms 60000)))
   (lookup-session dimension target timeout-ms f)))
