(ns datom.quorum-counts-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.dbsp.publication :as pub] [datom.change.dbsp.counts :as c]
            [datom.change.dbsp.movable :as m]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [dev.verify.model :as model]))

(def root (store/fresh-path ".quorum-counts"))
(defn open [n schema] (d/connect-with (disk/open (str root "/" n) {:layout :paged-ranges}) schema))
(defn refusal [f] (try (f) (catch e (:kind (ex-data e)))))
(defn drop-accept [peer]
  (assoc peer :call (fn [msg]
                      (let [answer ((:call peer) msg)]
                        (when-not (= :accept (:op msg)) answer)))))
(defn next-batch [view i]
  (let [{:keys [stream position receipt]} (:pin view)]
    [stream (inc position) receipt [[1 i 1]] (if (zero? position) [[1 3 2]] [])]))

(let [names ["a" "b" "c"] group (b/group "totals" names)
      voters (mapv #(open % b/schema) names)
      [a b-peer w] (mapv b/local voters names)
      east (b/directory group [a w]) west (b/directory group [b-peer w])
      plan (c/plan "visits" [1])
      left (open "left" c/schema) right (open "right" c/schema) lag (open "lag" c/schema)
      l (log/handoff! left "visits" 0 nil "first")
      r (log/handoff! right "visits" 0 nil "second")
      z (log/handoff! lag "visits" 0 nil "late")
      worker #(pub/count-worker %1 plan %2 %3 2 :cpu)]
  (try
    (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
    (let [one (worker east left l) two (worker west right r)
          start ((:follow! one)) first-batch (next-batch start 1)
          publish (:publish! one) follow (:follow! two)]
      (assert (= :no-quorum (refusal #((:publish! (worker (b/directory group [a]) left l)) first-batch))))
      (assert (= :support (refusal #(publish (assoc first-batch 3 [[1 4 -1]])))))
      (assert (= :output-too-large (refusal #(publish (assoc first-batch 3 (vec (repeat 2048 [1 4 1])))))))
      (assert (= start (follow)))
      ;; Lose the reply from a voter that persisted the batch. The cache stays empty.
      (let [silent (drop-accept w)
            lost (worker (b/directory group [a silent]) left l)]
        (assert (= :no-quorum (refusal #((:publish! lost) first-batch))))
        (assert (= 0 (log/position (d/db left) "visits"))))
      (assert (= :not-caught-up (refusal #((:publish! two) (next-batch start 9)))))
      (let [chosen (follow)]
        (assert (= [2] (:totals chosen)))
        (assert (= chosen ((:publish! two) first-batch)))
        (assert (= chosen ((:follow! one))))
        (let [advance m/advance-counts calls (atom 0)
              end (with-redefs [m/advance-counts (fn [v batch t] (swap! calls inc) (advance v batch t))]
                    (reduce (fn [before i] ((:publish! two) (next-batch before i))) chosen (range 2 11)))
              catch-up (:follow! (worker east lag z))]
          (assert (= 9 @calls))
          (assert (= [20] (:totals end)))
          (assert (= :not-caught-up (refusal #(publish (next-batch chosen 99)))))
          (assert (= 2 (:pending (catch-up))))
          (assert (= end (catch-up)))
          (assert (= 1 (:pending ((:follow! one)))))
          (assert (= end ((:follow! one))))
          ;; Lose the local cache reply after the quorum and disk have both committed.
          (let [append log/apply! edit (next-batch end 11)]
            (with-redefs [log/apply! (fn [db entry f token]
                                       (append db entry f token)
                                       (throw (ex-info "lost" {:kind :lost})))]
              (assert (= :lost (refusal #(publish edit)))))
            (assert (= [22] (:totals ((:follow! one)))))
            (assert (= (publish edit) (follow))))
          ;; Both workers build on eleven. West wins after East validates
          ;; its update but before it can get the first promise.
          (let [prior (follow) advance b/advance! race (atom true)
                winning (next-batch prior 12) losing (next-batch prior 99)]
            (with-redefs [b/advance!
                          (fn [dir stream build]
                            (advance dir stream
                              (fn [head]
                                (let [proposal (build head)]
                                  (when @race
                                    (reset! race false)
                                    (assert (= [24] (:totals ((:publish! two) winning)))))
                                  proposal))))]
              (assert (= :route-changed (refusal #(publish losing)))))
            (assert (= 11 (log/position (d/db left) "visits")))
            (assert (= ((:follow! one)) (follow)))
            (assert (= :gap (refusal #(publish losing))))))))
    ;; Each case gets its own ballot stream and empty local caches.
    ;; Drop an acceptance reply, then replace the worker and the voter pair.
    (let [pairs [[a b-peer] [a w] [b-peer w]]
          cases (vec (for [i (range 3) j (range 3)] [i j]))
          check! (fn [[i j]]
                   (let [stream (str "failover-" i "-" j)
                         spec (c/plan stream [1])
                         [p q] (nth pairs i)
                         old (b/directory group [p (drop-accept q)])
                         new (b/directory group (nth pairs j))
                         first-token (log/handoff! left stream 0 nil "old")
                         next-token (log/handoff! right stream 0 nil "new")
                         _ (c/seed! right next-token [1] nil nil 2)
                         from (pub/count-worker old spec left first-token 1 :cpu)
                         to (pub/count-worker new spec right next-token 3 :cpu)
                         origin ((:follow! from))
                         edit (next-batch origin 1)]
                     (assert (= :no-quorum (refusal #((:publish! from) edit))))
                     (assert (zero? (log/position (d/db left) stream)))
                     (assert (= :not-caught-up (refusal #((:publish! to) (next-batch origin 2)))))
                     (let [chosen ((:follow! to))
                           retract [stream 2 (get-in chosen [:pin :receipt]) [] [[1 3 -1]]]
                           end ((:publish! to) retract)]
                       (assert (= [2] (:totals chosen)))
                       (assert (= [1] (:totals end)))
                       (assert (= :window-full (refusal #((:publish! to) (next-batch end 3)))))
                       ;; A changed pair leaves one old voter behind.
                       ;; Repair needs both replies on the original pair.
                       (let [reconnected (pub/count-worker (b/directory group [p q]) spec left first-token 1 :cpu)]
                         (when (not= i j)
                           (assert (= :no-quorum (refusal (:follow! from)))))
                         (and (= 2 (:revision (b/latest! new stream nil)))
                              (= end ((:follow! reconnected))))))))
          proof (model/forall (model/gen-elements cases) check! {})]
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 9 (:tried proof))))
    (finally
      (doseq [db (into voters [left right lag])] (d/close! db))
      (ec.io.files/rm-rf root))))
