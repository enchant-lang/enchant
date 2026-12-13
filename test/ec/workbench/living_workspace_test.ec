(ns test.ec.workbench.living-workspace-test
  (:require [ec.dev.live.workspace :as lw]
            [ec.dev.check.verify.rules :as rules]
            [ec.lang.conditions]))

;; ============================================================================
;; Frontier 6 Production Test (100% Pure Enchant):
;;   `ec.dev.live.workspace`:
;;     1) Shared bitemporal code + state transactions & `as-of` time-travel
;;     2) Parallel hardware-MPK sandboxed speculative agent branch evaluation
;;     3) Live HTTP human-in-the-loop resumable condition (`POST /restart`)
;; ============================================================================

(let [ws (lw/start-workspace!
           {:restart-allow {"clamp-5000" :clamp-5000
                            "reject-422" :reject-422}})]
  (try
    ;; 1. Commit initial buggy code + config state as Tx 1
    (let [tx1 (lw/transact! ws [[:add :code/tax :src "(ns app.tax)\n(defn safe-ratio [a b] (/ a b))\n"]
                                [:add :cfg/tax  :bps 500]])]
      (assert (= (:tx-id tx1) 1)))

    ;; 2. Evaluate 3 speculative candidate repairs inside hardware-MPK realms!
    (let [ev (lw/evaluate-speculative-branches!
               [{:id :bad-syntax  :src "(ns app.tax)\n(defn safe-ratio [a b] (/ a"}
                {:id :still-buggy :src "(ns app.tax)\n(defn safe-ratio [a b] (+ 1 (/ a b)))"}
                {:id :verified    :src "(ns app.tax)\n(defn safe-ratio [a b] (if (> b 0) (/ a b) 0))"}]
               {:rules [(rules/require-pure-prefix "safe-")
                        (rules/require-zero-witnesses)]})]
      (assert (= (count (:results ev)) 3))
      (assert (= (count (:winners ev)) 1))
      (assert (= (:id (first (:winners ev))) :verified))
      ;; Commit verified winner as Tx 2
      (lw/transact! ws [[:add :code/tax :src (:src (first (:winners ev)))]]))

    ;; 3. Spawn autonomous agent fiber that suspends on domain ambiguity for human restart!
    (let [done (atom nil)
          _    (ec.runtime.process/spawn
                 (fn []
                   (let [res (lw/run-with-human-restarts!
                               ws
                               :domain-ambiguity
                               {:clamp-5000 (fn [v] {:action :clamped :bps (min v 5000)})
                                :reject-422 (fn [_] {:action :rejected :status 422})}
                               :reject-422
                               2000
                               (fn []
                                 (ec.lang.conditions/signal-condition {:type :domain-ambiguity
                                                       :id   "card-7"
                                                       :arg  7500})))]
                     (when (= (:action res) :clamped)
                       (lw/transact! ws [[:add :cfg/tax :bps (:bps res)]]))
                     (reset! done res))))]
      ;; Wait for pending card to appear over HTTP
      (loop [i 0]
        (when (and (nil? (get @(:pending ws) "card-7")) (< i 200))
          (ec.runtime.process/sleep 2)
          (recur (+ i 1))))

      (let [lst  (ec.data.codec.json/decode (:body (ec.http/request {:method "GET" :url (str (:url ws) "/restarts")})))
            pick (ec.http/request {:method "POST"
                                   :url    (str (:url ws) "/restart")
                                   :body   (ec.data.codec.json/encode {:id "card-7" :choice "clamp-5000"})})]
        (loop [i 0]
          (when (and (nil? @done) (< i 200))
            (ec.runtime.process/sleep 2)
            (recur (+ i 1))))

        (assert (= (get lst "pending") 1))
        (assert (= (:status pick) 200))
        (assert (= (:bps @done) 5000))
        ;; 4. Time-travel `as-of` across all 3 workspace transactions
        (assert (= (get-in (lw/as-of ws 1) [:cfg/tax :bps]) 500))
        (assert (ec.str/contains? (get-in (lw/as-of ws 2) [:code/tax :src]) "(if (> b 0)"))
        (assert (= (get-in (lw/as-of ws 3) [:cfg/tax :bps]) 5000))
        (println "ALL living_workspace_test checks passed!" {:reactor (:reactor ws)})))
    (finally
      (lw/stop-workspace! ws))))
