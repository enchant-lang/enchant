(ns ec.datom.publisher-test
  (:require [datom :as d] [datom.store :as store] [datom.replica.apply :as log]
            [datom.change.dbsp.replica :as r] [datom.store.durable :as disk]))

(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(def stream "desk.1")
(defn batch [n]
  {:lineage stream :position n
   :left (if (= 1 n) {"a" {:id "a" :target "am"}} {})
   :right {"am" {:id "am" :value (str n)}}})
(defn open-store [path] (d/connect-with (disk/open path {:layout :paged-ranges}) log/schema))

(let [root (str (ec.sys/tmp-dir) "/publisher-" (ec.sys/pid) "-" (ec.sys/unique-id))
      path (str root "/source") source (open-store path)
      follower (open-store (str root "/follower"))]
  (try
    ;; Enroll after an existing prefix. A stale handoff cannot skip a write.
    (assert (= 1 (r/commit! source stream (batch 1))))
    (assert (= :position-changed (refusal #(log/handoff! source stream 0 nil "a"))))
    (let [a (log/handoff! source stream 1 nil "a")
          _ (assert (= 2 (r/commit! source stream (batch 2) a)))
          _ (assert (= a (log/handoff! source stream 1 nil "a")))
          _ (assert (= :position-changed (refusal #(log/handoff! source stream 1 a "b"))))
          requests (mapv (fn [i]
                           (Task/async
                             (fn [] (try (log/handoff! source stream 2 a (str "worker-" i))
                                         (catch e (:kind (ex-data e)))))))
                         (range 8))
          answers (mapv #(Task/await % 30000) requests)
          winner (first (filterv map? answers))]
      (assert (= 7 (count (filterv #(= :writer-fenced %) answers))))
      (assert (= 2 (:epoch winner)))
      (disk/checkpoint! (:store source))
      (d/close! source)
      (let [c (open-store path)]
        (try
          (assert (= winner (log/handoff! c stream 2 a (:owner winner))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) a))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3)))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 2) a))))
          (assert (= :writer-fenced (refusal #(log/handoff! c stream 1 nil "a"))))
          (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) (assoc winner :owner "a")))))
          (let [a3 (log/handoff! c stream 2 winner "a")]
            (assert (= 3 (:epoch a3)))
            (assert (= :writer-fenced (refusal #(r/commit! c stream (batch 3) a))))
            (doseq [n (range 3 20)] (assert (= n (r/commit! c stream (batch n) a3)))))
          (assert (= :invalid-projection (refusal #(r/committed-page! c stream 0 65))))
          (assert (= :replica-behind (refusal #(r/committed-page! c stream 20 1))))
          (let [delayed (first (:patches (r/committed-page! c stream 6 1)))]
            (assert (= :out-of-order (refusal #(r/commit! follower stream delayed)))))
          (doseq [after [0 5 5 10 15 19]]
            (let [page (r/committed-page! c stream after 5)]
              (assert (= 19 (:high page)))
              (assert (= (min 19 (+ after 5)) (:through page)))
              (assert (= (- (:through page) after) (count (:patches page))))
              (doseq [patch (:patches page)] (r/commit! follower stream patch))))
          (assert (= (r/recover c stream 19) (r/recover follower stream 19)))
          (finally (d/close! c)))))
    (finally (d/close! source) (d/close! follower) (ec.io.files/rm-rf root))))

;; Reconstruct a bound publisher at the snapshot boundary. A retry of an
;; earlier position needs that position's predecessor, even after a handoff.
(defn tick [n]
  {:partition [{:user "private"} ["accounts"]] :basis n
   :state {:l-map {"a" {:id "a" :target "am"}}
           :r-by-k (:right (batch n))}})
(let [root (str (ec.sys/tmp-dir) "/bound-" (ec.sys/pid) "-" (ec.sys/unique-id))
      path (str root "/source") source (open-store path)
      a (log/handoff! source stream 0 nil "source")]
  (try
    (doseq [n (range 1 17)] (assert (= n (r/publish! source stream n a (tick n)))))
    (disk/checkpoint! (:store source))
    (d/close! source)
    (let [c (open-store path)]
      (try
        (let [b (log/handoff! c stream 16 a "next")]
          (assert (= :writer-fenced (refusal #(r/publish! c stream 17 a (tick 17)))))
          (assert (= :invalid-projection (refusal #(r/publish! c stream 17 b (tick 15)))))
          (assert (= :invalid-projection (refusal #(r/publish! c stream 17 b
                                                     (assoc-in (tick 17) [:state :l-map "a"] nil)))))
          (assert (= 17 (r/publish! c stream 17 b (tick 17))))
          (assert (= 3 (r/publish! c stream 3 b (tick 3))))
          (assert (= :operation-conflict (refusal #(r/publish! c stream 3 b (tick 4)))))
          (assert (= (mapv batch (range 1 18)) (:patches (r/committed-page! c stream 0 64))))
          (assert (= "17" (get-in (r/recover c stream 17) [:state :joined "a" 1 :value]))))
        (finally (d/close! c))))
    (finally (d/close! source) (ec.io.files/rm-rf root))))

;; Local visibility after a failed sync cannot authorize a recovery or export.
(let [root (str (ec.sys/tmp-dir) "/unsynced-" (ec.sys/pid) "-" (ec.sys/unique-id))
      c (open-store (str root "/source"))
      fail (fn [_] (throw (ex-info "sync unavailable" {:kind :sync-unavailable})))]
  (try
    (with-redefs [store/sync! fail]
      (assert (= :sync-unavailable (refusal #(log/handoff! c stream 0 nil "a")))))
    (let [basis (d/basis-t (d/db c)) a (log/handoff! c stream 0 nil "a")]
      (assert (= basis (d/basis-t (d/db c))))
      (with-redefs [store/sync! fail]
        (assert (= :sync-unavailable (refusal #(r/publish! c stream 1 a (tick 1)))))
        (assert (= 1 (log/position (d/db c) stream)))
        (assert (= :sync-unavailable (refusal #(r/recover c stream 1))))
        (assert (= :sync-unavailable (refusal #(r/committed-page! c stream 0 1))))
        (assert (= :sync-unavailable (refusal #(r/publish! c stream 1 a (tick 1))))))
      (let [written (d/basis-t (d/db c))]
        (assert (= 1 (r/publish! c stream 1 a (tick 1))))
        (assert (= 1 (:position (r/recover c stream 1))))
        (assert (= [(batch 1)] (:patches (r/committed-page! c stream 0 1))))
        (assert (= written (d/basis-t (d/db c))))))
    (finally (d/close! c) (ec.io.files/rm-rf root))))

;; Equal positions, latest rows and final patches can hide different histories.
(let [root (str (ec.sys/tmp-dir) "/prefix-" (ec.sys/pid) "-" (ec.sys/unique-id))
      source (open-store (str root "/s")) follower (open-store (str root "/f"))
      fork (open-store (str root "/fork"))
      token (log/handoff! source stream 0 nil "host")]
  (try
    (doseq [reserved [:nil :false :true]]
      (assert (= :invalid-projection
                 (refusal #(r/publish! source stream 1 token
                             (assoc-in (tick 1) [:state :r-by-k "am" :value] reserved)))))
      (assert (= :invalid-projection
                 (refusal #(r/publish! source stream 1 token (assoc (tick 1) :partition [reserved]))))))
    (assert (= 0 (log/position (d/db source) stream)))
    (doseq [n (range 1 20)] (r/publish! source stream n token (tick n)))
    (let [first-page (r/committed-page! source stream 0 16)
          last-page (r/committed-page! source stream 16 8)
          empty-page (r/committed-page! source stream 19 8)]
      (doseq [page [(assoc first-page :stream "other")
                    (assoc first-page :through 17)
                    (assoc first-page :high 15)
                    (assoc first-page :through-prefix nil)
                    (assoc-in first-page [:patches 15 :position] 15)
                    (assoc-in first-page [:patches 15 :right "am" :value] "changed")]]
        (assert (= :invalid-projection (refusal #(r/accept-page! follower stream page)))))
      (assert (= 0 (log/position (d/db follower) stream)))
      (assert (= :replica-behind (refusal #(r/accept-page! follower stream last-page))))
      (doseq [n (range 1 17)]
        (r/commit! fork stream (if (= n 1) (assoc-in (batch n) [:right "am" :value] "fork") (batch n))))
      (assert (= "16" (get-in (r/recover fork stream 16) [:state :joined "a" 1 :value])))
      (assert (= :prefix-conflict (refusal #(r/accept-page! fork stream last-page))))
      (assert (= 16 (log/position (d/db fork) stream)))
      (doseq [n (range 1 4)] (r/commit! follower stream (batch n)))
      (assert (= 16 (r/accept-page! follower stream first-page)))
      (assert (= (:state (r/recover follower stream 16)) (:state (r/recover fork stream 16))))
      (assert (= 19 (r/accept-page! follower stream last-page)))
      (assert (= 19 (r/accept-page! follower stream empty-page)))
      (assert (= 19 (r/accept-page! follower stream first-page)))
      (assert (= (r/recover follower stream 19) (r/recover source stream 19))))
    (finally (doseq [c [source follower fork]] (d/close! c)) (ec.io.files/rm-rf root))))

;; Pin the wire contract across map orders and keep unchained ledgers readable.
(let [root (str (ec.sys/tmp-dir) "/compat-" (ec.sys/pid) "-" (ec.sys/unique-id))
      c (open-store (str root "/source"))
      receiver (open-store (str root "/receiver"))
      one {:lineage "s" :position 1 :left {"b" nil "a" {:id "a" :target "am"}}
           :right {"am" {:id "am" :value :busy}}}]
  (try
    (r/commit! c "s" one)
    (let [p (r/committed-page! c "s" 0 1)]
      (assert (= "589b342e29b6fb68e6a8e217f6bfa880fa19c162e6af31d91b0683442e4a48f4" (:from-prefix p)))
      (assert (= "6f38e5fe82230b27cc774622dad5bb0f5d54493a1b40c708b4df642602824f2e" (:through-prefix p)))
      (assert (= 1 (r/accept-page! receiver "s"
                     (assoc-in p [:patches 0 :left] {"a" {:target "am" :id "a"} "b" nil})))))
    ;; A pre-chain receipt did not store a prefix in its plan result.
    (log/apply! c {:stream stream :id "1" :position 1
                   :command "joined-projection-v1" :input (batch 1)}
                (fn [_ _ _] {:tx [] :result {}}))
    (r/commit! c stream (batch 2))
    (disk/checkpoint! (:store c))
    (assert (= "2" (get-in (r/recover c stream 2) [:state :joined "a" 1 :value])))
    (let [p (r/committed-page! c stream 0 2)]
      (assert (nil? (:through-prefix p)))
      (assert (= :invalid-projection (refusal #(r/accept-page! receiver stream p))))
      (assert (zero? (log/position (d/db receiver) stream))))
    (finally (d/close! c) (d/close! receiver) (ec.io.files/rm-rf root))))
