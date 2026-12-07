(ns research.prototypes-wave2.proto06-living-workspace
  (:require [ec.actor :as actor]
            [ec.image :as img]
            [ec.live-dom :as dom]
            [ec.realm-policy :as rpol]
            [ec.smt :as smt]
            [ec.verify-rules :as rules]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 6 Prototype (100% Pure Enchant):
;;   Unified Living Human + Agent Substrate
;;     1) Parallel MPK-sandboxed speculative agent branches (pkey=1, :cmd false)
;;     2) Resumable Human-in-the-Loop Condition across suspended stackless fiber
;;        + live `ec.live-dom` HTTP restart endpoint
;;     3) Shared bitemporal `ec.image` time-travel over BOTH code & UI state
;; ============================================================================

(let [t0 (ec.time/monotonic :nanosecond)
      ;; Shared bitemporal workspace image storing BOTH source code AND live app state
      ws-image (atom (img/new-image))
      pending-restarts (atom {})
      buggy-src "(ns app.tax)\n(defn safe-tax [amt rate] (/ (* amt rate) 10000))\n(defn safe-ratio [a b] (/ a b))\n"
      ;; Tx 1: record initial source code as a bitemporal datom!
      tx1 (img/transact @ws-image [[:add :code/tax :src buggy-src]
                                   [:add :cfg/tax :bps 500]])
      _   (reset! ws-image (:image tx1))

      ;; ── Part 1: Parallel MPK-Sandboxed Speculative Agent Branches ────────────
      candidates
      [{:id :branch-a :src "(ns app.tax)\n(defn safe-ratio [a b] (/ a"}
       {:id :branch-b :src "(ns app.tax)\n(defn safe-ratio [a b] (+ 1 (/ a b)))"}
       {:id :branch-c :src "(ns app.tax)\n(defn safe-ratio [a b] (if (> b 0) (/ a b) 0))"}]

      t-mpk0 (ec.time/monotonic :nanosecond)
      branch-results
      (mapv (fn [cand]
              (let [src (:src cand)
                    ;; Run each speculative branch inside a hardware-MPK isolated realm!
                    r (ec.realm/run-isolated
                        {:name           (str "agent-" (name (:id cand)))
                         :mpk?           true
                         :max-heap-bytes 262144
                         :reap?          true
                         :return-meta?   true
                         :caps           {:cmd false :net false :fs-roots [] :max-actors 4}}
                        (fn []
                          (try
                            (let [rchk (rules/check-source-with-rules
                                         src
                                         [(rules/require-pure-prefix "safe-")
                                          (rules/require-zero-witnesses)])
                                  smt-r (smt/prove-linear-bound "safe-ratio" "res" 0 100 0 10 50 -10000 10000)]
                              {:ok (and (:ok rchk) (:proved smt-r))
                               :findings (count (:findings rchk))
                               :smt-mode (:mode smt-r)})
                            (catch e
                              {:ok false :syntax-error (str e)}))))]
                (assoc cand :realm-res r)))
            candidates)
      mpk-ms (/ (- (ec.time/monotonic :nanosecond) t-mpk0) 1000000.0)
      winners (filterv (fn [b] (:ok (:result (:realm-res b))))
                       branch-results)]

  (wb/assert-eq! "3 MPK branches evaluated" (count branch-results) 3)
  (wb/assert-eq! "hardware MPK enabled on branches" (:mpk-active (:realm-res (first branch-results))) true)
  (wb/assert-eq! "only 1 formally verified winner surfaced" (count winners) 1)
  (wb/assert-eq! "branch-c won inside MPK sandbox" (:id (first winners)) :branch-c)

  ;; Commit winning verified code to bitemporal workspace (Tx 2)
  (let [tx2 (img/transact @ws-image [[:add :code/tax :src (:src (first winners))]])
        _   (reset! ws-image (:image tx2))

        ;; ── Part 2: Resumable Human-in-the-Loop Condition Over Live HTTP ────
        ;; Start a live workspace HTTP server exposing interactive restart cards
        srv (ec.http/serve!
              "127.0.0.1" 0
              (fn [conn]
                (cond
                  (and (= (:method conn) "GET") (= (:path conn) "/restarts"))
                  {:status 200
                   :resp-body (ec.json/encode {:pending (count @pending-restarts)})}

                  (and (= (:method conn) "POST") (= (:path conn) "/restart"))
                  (let [body   (ec.json/decode (:body conn))
                        cid    (get body "id")
                        choice (get {"clamp-5000" :clamp-5000 "reject-422" :reject-422}
                                    (get body "choice"))
                        waiter (get @pending-restarts cid)]
                    (if (and waiter choice)
                      (do
                        (swap! pending-restarts dissoc cid)
                        (ec.proc/send waiter [:human-restart choice])
                        {:status 200 :resp-body (ec.json/encode {:resumed true :choice (name choice)})})
                      {:status 404 :resp-body (ec.json/encode {:resumed false})}))

                  :else
                  {:status 404 :resp-body "not found"})))
        base (str "http://127.0.0.1:" (:port srv))
        done-ch (atom nil)
        ;; Spawn autonomous agent fiber that hits a domain ambiguity and suspends for human restart!
        agent-pid
        (ec.proc/spawn
          (fn []
            (let [outcome
                  (wb/with-condition-handler
                    (fn [cond-map _restarts]
                      (when (= (:type cond-map) :domain-ambiguity)
                        ;; Publish restart card to live workspace and SUSPEND fiber waiting for human!
                        (swap! pending-restarts assoc "req-42" (ec.proc/self))
                        (let [reply (receive msg msg (after 2000 [:human-restart :reject-422]))]
                          [:invoke (second reply) (:proposed cond-map)])))
                    (fn []
                      (wb/with-restarts
                        {:clamp-5000 (fn [v] {:action :clamped :final-bps (min v 5000)})
                         :reject-422 (fn [_] {:action :rejected :status 422})}
                        (fn []
                          (let [proposed 7500]
                            (if (> proposed 5000)
                              (wb/signal-condition {:type :domain-ambiguity
                                                    :proposed proposed
                                                    :options [:clamp-5000 :reject-422]})
                              {:action :direct :final-bps proposed}))))))]
              ;; Resume in place and commit human-approved decision to shared bitemporal image (Tx 3)!
              (when (= (:action outcome) :clamped)
                (let [tx3 (img/transact @ws-image [[:add :cfg/tax :bps (:final-bps outcome)]])]
                  (reset! ws-image (:image tx3))))
              (reset! done-ch outcome))))]

    ;; Wait until agent fiber publishes its pending restart card
    (loop [i 0]
      (when (and (nil? (get @pending-restarts "req-42")) (< i 200))
        (ec.proc/sleep 2)
        (recur (+ i 1))))

    (let [r-list (ec.json/decode (:body (ec.http/request {:method "GET" :url (str base "/restarts")})))
          ;; Human clicks `:clamp-5000` in the live workspace UI!
          r-pick (ec.http/request {:method "POST"
                                   :url    (str base "/restart")
                                   :body   (ec.json/encode {:id "req-42" :choice "clamp-5000"})})]
      (loop [i 0]
        (when (and (nil? @done-ch) (< i 200))
          (ec.proc/sleep 2)
          (recur (+ i 1))))

      ;; ── Part 3: Bitemporal Time-Travel Across Code + State ────────────────
      (let [w-tx1 (img/as-of @ws-image 1)
            w-tx2 (img/as-of @ws-image 2)
            w-tx3 (img/as-of @ws-image 3)
            dt-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]
        (wb/assert-eq! "pending restart visible over HTTP" (get r-list "pending") 1)
        (wb/assert-eq! "human restart accepted 200" (:status r-pick) 200)
        (wb/assert-eq! "agent fiber resumed in place with clamped value" (:final-bps @done-ch) 5000)
        (wb/assert-eq! "tx1 had buggy code & bps=500" (get-in w-tx1 [:cfg/tax :bps]) 500)
        (wb/assert-eq! "tx2 repaired code before human restart"
                       (ec.str/contains? (get-in w-tx2 [:code/tax :src]) "(if (> b 0)") true)
        (wb/assert-eq! "tx3 committed clamped bps=5000" (get-in w-tx3 [:cfg/tax :bps]) 5000)
        (println (str "[proto06_living_workspace] PASS | 3 MPK-isolated speculative branches (" mpk-ms
                      " ms, pkey=" (:mpk-pkey (:realm-res (first winners)))
                      ") + live HTTP human-in-the-loop fiber restart + 3-tx bitemporal code+state time-travel in "
                      dt-ms " ms!"))))
    (ec.http/stop! (:id srv))))
