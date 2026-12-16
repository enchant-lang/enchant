(ns datom.totals-test (:require [datom.change.dbsp.totals :as totals] [dev.verify.model :as model]))
(defn refused [f]
  (try (f) false (catch e (= :invalid-totals (:reason (ex-data e))))))
(let [initial (totals/start [:one])
      tick {:basis 2 :query :test :view [:db-1 nil] :added [[1 :one 2147483647] [2 :one 3]]}
      plan (totals/split initial tick 1)
      v (totals/execute plan :auto)
      reply (totals/work (first (:jobs plan)))]
  (assert (= {:one 2147483650} (totals/values v)))
  (assert (refused #(totals/execute plan :gpu)))
  (assert (refused #(totals/execute (assoc-in plan [:jobs 0 :edits] [[0 1 1]]) :auto)))
  (assert (refused #(totals/finish plan [(assoc reply :sums {-1 1})])))
  (assert (refused #(totals/split v (assoc tick :basis 3 :previous 2 :view [:db-2 nil]) 1)))
  (assert (refused #(totals/split v tick 1)))
  (assert (refused #(totals/split initial (assoc tick :added [[1 :missing 3]]) 2))))

;; A modified job must be refused before GPU probing or CPU work.
(let [state (totals/start [:a :b])
      tick {:basis 1 :added [[0 :a 1] [1 :b 2] [2 :a -1]]}
      plan (totals/split state tick 3)
      wrong (assoc-in plan [:jobs 2 :edits] [[2 2 -1]])]
  (assert (= {:a 0 :b 2} (totals/values (totals/execute plan :cpu))))
  (doseq [target [:cpu :auto :gpu]]
    (assert (refused #(totals/execute (assoc-in plan [:jobs 1 :id] 0) target)))
    (assert (refused #(totals/execute (assoc-in plan [:jobs 1 :token] "stale") target)))
    (assert (refused #(totals/execute wrong target)))
    (assert (refused #(totals/execute (assoc-in plan [:jobs 1 :edits] nil) target)))))
(defn safe? [prior portions]
  (totals/safe-sum? prior (mapv (fn [xs] {:edits xs}) portions)))
(assert (safe? [-7 2] [[[0 1 2147483640]] []]))
(assert (not (safe? [-7 2] [[[0 1 2147483640]] [[1 0 -1]]])))
(assert (not (safe? [0] [[[0 0 -2147483647]] [[0 0 2147483647]]])))
;; Once the first partition exceeds the bound the reducer must stop.
;; The second partition would throw if its magnitude were evaluated.
(assert (not (totals/safe-sum? [1] [{:edits [[0 0 2147483647]]} {:edits [nil]}])))
(totals/with-lookup {0 "a" 1 "b" 2 "a"} :cpu
  (fn [step]
    (let [v (step nil [[1 0 3] [2 1 5] [3 2 4]])]
      (assert (= {"a" 7 "b" 5} v))
      (assert (= {"a" 4 "b" 0} (step v [[1 0 -3] [2 1 -5]])))
      (assert (refused #(step v [[1 3 1]])))
      (assert (refused #(step v [[1 1 2147483647]])))
      (assert (refused #(step {"a" 1 "c" 0} []))))))

;; An allocation failure or lost readback retries only this batch. Even
;; a failing device destructor must not replay the callback or its effects.
(doseq [failure [:allocate :read]]
  (let [calls (atom []) callback (atom 0) published (atom []) escaped (atom nil)
        fail! (fn [] (throw (ex-info "device unavailable" {:reason :lost})))]
    (with-redefs [totals/prefer-device? (fn [& _] true)
                  compute.gpu/info (fn [] {:available true})
                  compute.gpu/alloc-u32-ssbo (fn [_]
                                              (swap! calls conj :allocate)
                                              (if (= failure :allocate) (fail!) :table))
                  totals/dispatch (fn [_ _ table]
                                    (assert (= :table table))
                                    (swap! calls conj :read)
                                    (if (= 2 (count @calls)) [3] (fail!)))
                  compute.gpu/free-ssbo! (fn [_] (swap! calls conj :free) (fail!))]
      (totals/with-lookup {1 :g 2 :g} :auto
        (fn [step]
          (swap! callback inc)
          (reset! escaped step)
          (assert (refused #(step nil [[0 3 1]])))
          (assert (empty? @calls))
          (reduce (fn [old row]
                    (let [v (step old [row])]
                      (when (and (= failure :read) (= 1 (first row)))
                        (assert (= :free (last @calls))))
                      (swap! published conj (:g v)) v))
                  nil [[0 1 3] [1 2 -2] [2 1 4]])))
      (assert (= 1 @callback))
      (assert (= [3 1 5] @published))
      (assert (refused #(@escaped nil [])))
      (assert (= (if (= failure :allocate) [:allocate] [:allocate :read :read :free]) @calls)))))

;; A blocked driver keeps ownership of its buffers. Release its stale
;; answer only after the caller completed a second update on the CPU.
(let [owner (ec.system.process/self) calls (atom 0) frees (atom 0)]
  (assert (refused #(totals/with-lookup {1 :a} :auto 0 identity)))
  (assert (refused #(totals/with-lookup {1 :a} :gpu 5 identity)))
  (with-redefs [totals/prefer-device? (fn [& _] true)
                compute.gpu/info (fn [] {:available true})
                compute.gpu/alloc-u32-ssbo (fn [_] :table)
                totals/dispatch (fn [_ _ _]
                                  (swap! calls inc)
                                  (ec.system.process/send owner [:blocked (ec.system.process/self)])
                                  (receive :resume [999] (after 5000 [998])))
                compute.gpu/free-ssbo! (fn [_]
                                         (swap! frees inc)
                                         (ec.system.process/send owner :released))]
    (totals/with-lookup {1 :a} :auto 75
      (fn [step]
        (let [v (step nil [[1 1 5]])
              worker (receive [:blocked pid] pid (after 2000 nil))]
          (assert (some? worker))
          (assert (= {:a 5} v))
          (assert (= {:a 3} (step v [[1 1 -2]])))
          (assert (zero? @frees))
          (ec.system.process/send worker :resume)
          (assert (receive :released true (after 2000 false)))
          (assert (= 1 @calls @frees))
          (assert (receive [:$reply _ _] false (after 0 true))))))))

;; The conservative device bound must stop on overflow within the job.
(assert (not (safe? [1] [[[0 0 2147483647] nil]])))
(assert (not (safe? [2147483648] [[]])))
(assert (safe? [-2147483647] [[[0 0 0]]]))

;; The spread sample spans partitions and short-circuits. The unsampled
;; suffix still goes through full validation before either backend runs.
(let [rows (mapv (fn [i] [i i (- (mod i 5) 2)]) (range 4096))
      tick {:basis 1 :added rows}
      plan (totals/split (totals/start (vec (range 4096))) tick 1)
      jobs (:jobs plan) repeated [{:edits (vec (repeat 4096 [1 0 1]))}]]
  (assert (totals/prefer-device? jobs 4096 4096))
  (assert (totals/prefer-device? [{:edits (subvec rows 0 64)} {:edits (subvec rows 64)}] 4096 8192))
  (assert (not (totals/prefer-device? repeated 4096 4096)))
  (let [periodic (mapv (fn [i] [i (mod i 128) 1]) (range 6144))]
    (assert (not (totals/prefer-device? [{:edits periodic}] 6144 6144))))
  (assert (not (totals/prefer-device? jobs 32768 32)))
  (assert (not (totals/prefer-device? jobs 4096 65536)))
  (assert (refused #(totals/execute (assoc-in plan [:jobs 0 :edits 4095] [1 4096 1]) :auto)))
  (assert (= (mapv last rows) (:totals (totals/execute plan :cpu))))
  (assert (= (mapv last rows) (:totals (totals/execute plan :auto))))
  (let [calls (atom 0)]
    (with-redefs [compute.gpu/info (fn [] {:available true})
                  totals/dispatch (fn [& _]
                                    (swap! calls inc)
                                    (throw (ex-info "lost device" {:reason :lost})))]
      (let [retried (totals/execute plan :auto)]
        (assert (= :cpu (:target retried)))
        (assert (= (mapv last rows) (:totals retried)))
        (assert (= 1 @calls)))
      (assert (try (totals/execute plan :gpu) false
                   (catch e (= :lost (:reason (ex-data e))))))
      (assert (= 2 @calls)))))

;; Check each partition order against the conservative sum-of-magnitudes
;; bound close to both ends of the device integer range.
(let [limit 2147483647
      cases (vec (for [base [-2147483647 -2147483646 0 2147483646 2147483647]
                       a [-1 0 1] b [-1 0 1]] [base a b]))
      abs-value (fn [n] (if (neg? n) (- n) n))
      law (fn [[base a b]]
            (let [left [[0 0 a]] right [[1 0 b]]]
              (= (<= (+ (abs-value base) (abs-value a) (abs-value b)) limit)
                 (safe? [base] [left right])
                 (safe? [base] [right left])
                 (safe? [base] [(into left right)]))))
      proof (model/forall (model/gen-elements cases) law {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 45 (:tried proof))))

;; A wide signed edit is a single CPU update. Never truncate for upload.
(let [state (totals/start [:a])
      tick {:basis 1 :view [:db :count] :query :count :added [[1 :a 6553600000000]]}
      large (totals/wide-cpu state tick 2)
      undo (assoc tick :basis 2 :previous 1 :added [] :removed (:added tick))
      bound 4611686018427387903]
  (assert (= [0] (:totals (totals/wide-cpu state (assoc tick :added []) 2))))
  (assert (= [6553600000000] (:totals large)))
  (assert (= [0] (:totals (totals/wide-cpu large undo 1))))
  (assert (refused #(totals/split state tick 1)))
  (assert (refused #(totals/wide-cpu large tick 1)))
  (assert (refused #(totals/wide-cpu state (assoc tick :added [[1 :a bound] [2 :a (- bound)]]) 2)))
  (assert (refused #(totals/wide-cpu (assoc state :totals [(inc bound)]) tick 1)))
  (assert (= [9223372036854775806]
             (:totals (totals/wide-cpu (assoc state :totals [bound])
                        (assoc tick :added [[1 :a bound]]) 1)))))
