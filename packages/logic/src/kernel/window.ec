(ns logic.kernel.window (:require [logic.lean :as lean]))

;; Reuse a fixed pool of worker processes across the whole replay so threads
;; and VM caches stay warm. Send only a completion notification and read the
;; judgment from the per-job cell; a missing result aborts the entire audit.
(defn- spawn-worker [owner check worker-init]
  (ec.system.process/spawn
    (fn []
      (let [me (ec.system.process/self)
            local (when worker-init (worker-init))]
        (loop []
          (let [msg (receive
                      [:job ref state item slot] [:job ref state item slot]
                      :stop :stop)]
            (when-not (= :stop msg)
              (let [[_ ref state item slot] msg]
                (try
                  (reset! slot {:ok (if worker-init (check local state item) (check state item))})
                  (ec.system.process/send owner [:window-done ref me])
                  (catch Exception e
                    (reset! slot {:err e})
                    (ec.system.process/send owner [:window-done ref me]))))
              (recur))))))))

(defn- dispatch [pid state item]
  (let [slot (atom nil)
        ref (ec.system.process/make-ref)]
    (ec.system.process/send pid [:job ref state item slot])
    [pid ref slot]))

(defn- wait-ref! [target-ref]
  (receive
    [:window-done r pid] :when (= r target-ref) [r pid]))

(defn- wait-any! [live-refs]
  (receive
    [:window-done r pid] :when (contains? live-refs r) [r pid]))

(defn- unwrap-slot [slot]
  (let [res @slot]
    (when-not res (throw (ex-info "Missing local judgment" {:reason :worker})))
    (if (contains? res :err)
      (throw (:err res))
      (:ok res))))

(defn- stop-pool! [workers live]
  (doseq [[_ pid] live]
    (try (ec.system.process/exit pid :kill) (catch Exception _ nil)))
  (doseq [pid workers]
    (try (ec.system.process/send pid :stop) (catch Exception _ nil))))

;; Speculative pipelined verification with strictly ordered publication.
;; Because Lean theorem proofs are opaque and definition bodies are given
;; up front in the export, `:prepare` can install the decoded signature/body
;; into `work-state` while worker actors verify types and proof terms across
;; all cores without dependency stalls. If any verified declaration fails
;; during ordered publication (`failed?`), all queued speculative work behind
;; it is discarded and replayed cleanly against `pub-state`.
(defn fold
  ([path width initial step check publish eligible?]
   (fold path width initial step check publish eligible? nil))
  ([path width initial step check publish eligible? opts]
   (let [owner (ec.system.process/self)
         cap (* 8 width)
         def-eligible? (:def-eligible? opts)
         prepare (:prepare opts)
         failed? (:failed? opts)
         worker-init (:worker-init opts)
         workers (atom (mapv (fn [_] (spawn-worker owner check worker-init)) (range width)))
         idle (atom @workers)
         live (atom {})
         pub-state (atom initial)
         work-state (atom initial)
         queue (atom [])
         complete-job!
         (fn [ref pid]
           (reset! live (dissoc @live ref))
           (reset! idle (conj @idle pid)))
         rollback!
         (fn [tail]
           (stop-pool! @workers @live)
           (reset! live {})
           (let [fresh (mapv (fn [_] (spawn-worker owner check worker-init)) (range width))]
             (reset! workers fresh)
             (reset! idle fresh))
           (reset! queue [])
           (doseq [[_ _ _ g row] tail]
             (reset! pub-state (step @pub-state g row)))
           (reset! work-state @pub-state))
         drain-one!
         (fn []
           (let [q @queue]
             (when (seq q)
               (let [[_ ref slot _ _] (nth q 0)
                     tail (subvec q 1)]
                 (when (contains? @live ref)
                   (let [[done-ref pid] (wait-ref! ref)]
                     (complete-job! done-ref pid)))
                 (let [res (unwrap-slot slot)
                       next-pub (publish @pub-state res)]
                   (reset! pub-state next-pub)
                   (if (and failed? (failed? res) (seq tail))
                     (rollback! tail)
                     (do
                       (reset! queue tail)
                       (when (empty? tail)
                         (reset! work-state next-pub)))))))))
         drain-ready!
         (fn []
           (loop []
             (let [q @queue]
               (when (and (seq q) (some? @(nth (nth q 0) 2)))
                 (drain-one!)
                 (recur)))))
         drain-all!
         (fn []
           (loop []
             (when (seq @queue)
               (drain-one!)
               (recur))))
         make-room!
         (fn []
           (drain-ready!)
           (loop []
             (let [l @live q @queue]
               (when (or (empty? @idle) (>= (count q) cap))
                 (if (>= (count q) cap)
                   (drain-one!)
                   (let [[done-ref pid] (wait-any! l)]
                     (complete-job! done-ref pid)))
                 (drain-ready!)
                 (recur)))))]
     (try
       (let [[g _]
             (lean/fold-file path
               (fn [_ graph row]
                 (let [[tag data] (first row)
                       parallel? (cond
                                   (= "thm" tag) (eligible? (lean/name-at graph (get data "name")))
                                   (and (= "def" tag) def-eligible?) (def-eligible? (lean/name-at graph (get data "name")))
                                   :else false)]
                   (if-let [next-work (when (and parallel? prepare)
                                        (drain-ready!)
                                        (make-room!)
                                        (prepare @work-state graph tag data))]
                     (let [name (lean/name-at graph (get data "name"))
                           pool @idle
                           pid (peek pool)
                           _ (reset! idle (pop pool))
                           [_ ref slot] (dispatch pid @work-state [graph row name])]
                       (reset! work-state next-work)
                       (reset! live (assoc @live ref pid))
                       (reset! queue (conj @queue [pid ref slot graph row])))
                     (do
                       (drain-all!)
                       (let [next-pub (step @pub-state graph row)]
                         (reset! pub-state next-pub)
                         (reset! work-state next-pub)))))
                 nil)
               nil)]
         (drain-all!)
         [g @pub-state])
       (finally
         (stop-pool! @workers @live))))))
