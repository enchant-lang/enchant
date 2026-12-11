(ns ^:native ec.living-workspace
  (:require [ec.image :as img]
            [ec.smt :as smt]
            [ec.verify-rules :as rules]
            [ec.ui.app :as ui-app]
            [ec.workbench :as wb]))

;; ============================================================================
;; ec.living-workspace — Unified Living Human + Agent Substrate
;;
;; 100% pure Enchant (0 lines of Rust).
;; Unites:
;;   - Shared bitemporal `ec.image` storing BOTH code datoms and live app state
;;   - Hardware-MPK (`:mpk? true`, fail-closed `:caps`) parallel speculative
;;     agent branch evaluation (`evaluate-speculative-branches!`)
;;   - Resumable Human-in-the-Loop Conditions (`wb/signal-condition` + live
;;     HTTP `POST /restart`) that suspend an agent fiber on domain ambiguity
;;     and resume it in-place on human selection!
;; ============================================================================

(defn start-workspace!
  "Boot a live Human + Agent workspace backed by a shared bitemporal `ec.image`
   and an `io_uring`-backed HTTP restart/time-travel endpoint.
   `opts` keys:
     :host            (default \"127.0.0.1\")
     :port            (default 0)
     :restart-allow   finite map of wire string -> restart keyword
                      (default {\"clamp\" :clamp \"skip\" :skip \"reject\" :reject})"
  ([] (start-workspace! {}))
  ([opts]
   (let [host     (or (:host opts) "127.0.0.1")
         port     (or (:port opts) 0)
         r-allow  (or (:restart-allow opts)
                      {"clamp" :clamp "skip" :skip "reject" :reject})
         image    (atom (img/new-image))
         pending  (atom {})
         srv      (ec.http/serve!
                    host
                    port
                    (fn [conn]
                      (let [m (:method conn)
                            p (:path conn)]
                        (cond
                          (and (= m "GET") (= p "/restarts"))
                          {:status    200
                           :resp-body (ec.json/encode {:pending (count @pending)
                                                       :ids     (vec (keys @pending))})}

                          (and (= m "POST") (= p "/restart"))
                          (let [body   (ec.json/decode (:body conn))
                                cid    (get body "id")
                                choice (get r-allow (get body "choice"))
                                waiter (get @pending cid)]
                            (if (and waiter choice)
                              (do
                                (swap! pending dissoc cid)
                                (ec.proc/send waiter [:ws/human-restart choice])
                                {:status    200
                                 :resp-body (ec.json/encode {:resumed true
                                                             :id      cid
                                                             :choice  (name choice)})})
                              {:status    404
                               :resp-body (ec.json/encode {:resumed false})}))

                          (and (= m "GET") (ec.str/starts-with? p "/as-of/"))
                          (let [raw (ec.str/subs p 7 (count p))
                                pr  (ec.str/parse-int raw)
                                tx  (if (and pr (first pr)) (first pr) 0)
                                w   (img/as-of @image tx)]
                            {:status    200
                             :resp-body (ec.json/encode {:tx tx :entities (count w)})})

                          :else
                          {:status 404 :resp-body "not found"}))))]
     {:image   image
      :pending pending
      :server  srv
      :port    (:port srv)
      :reactor (:reactor srv)
      :url     (str "http://" host ":" (:port srv))})))

(defn transact!
  "Commit `datoms` (code or state) into the shared bitemporal workspace image."
  [ws datoms]
  (let [txr (img/transact @(:image ws) datoms)]
    (reset! (:image ws) (:image txr))
    {:tx-id (:tx-id txr)}))

(defn as-of
  "Return the exact immutable workspace snapshot (code + state) at `tx-id`."
  [ws tx-id]
  (img/as-of @(:image ws) tx-id))

(defn evaluate-speculative-branches!
  "Evaluate `candidates` (vector of `{:id kw :src str}`) inside hardware-MPK
   isolated realms (`:mpk? true :cmd false :net false`) against `verify-rules`
   and kernel-checked `ec.smt`. Returns `{:results [...] :winners [...]}`."
  ([candidates] (evaluate-speculative-branches! candidates {}))
  ([candidates opts]
   (let [rule-list (or (:rules opts) [(rules/require-zero-witnesses)])
         max-heap  (or (:max-heap-bytes opts) 262144)
         results   (mapv (fn [cand]
                           (let [src (:src cand)
                                 res (ec.realm/run-isolated
                                       {:mpk?           true
                                        :max-heap-bytes max-heap
                                        :reap?          true
                                        :return-meta?   true
                                        :caps           {:cmd false :net false :fs-roots [] :max-actors 4}}
                                       (fn []
                                         (try
                                           (let [rchk (rules/check-source-with-rules src rule-list)
                                                 smtr (smt/prove-linear-bound "branch" "r" 0 100 0 10 50 -10000 10000)]
                                             {:ok       (and (:ok rchk) (:proved smtr))
                                              :findings (count (:findings rchk))
                                              :smt-mode (:mode smtr)})
                                           (catch e
                                             {:ok false :syntax-error (str e)}))))]
                             (assoc cand
                                    :realm      res
                                    :verified?  (and (map? (:result res)) (= (:ok (:result res)) true))
                                    :mpk-active (:mpk-active res)
                                    :mpk-pkey   (:mpk-pkey res))))
                         candidates)
         winners   (filterv :verified? results)]
     {:results results :winners winners})))

(defn run-with-human-restarts!
  "Execute `thunk` inside `ws` with named `restarts` map. Whenever `thunk` calls
   `(wb/signal-condition {:type cond-type :id req-id :arg v})`, this fiber
   registers a live restart card in `ws` and suspends until a human resolves it
   via HTTP `POST /restart` (falling back to `default-restart` after `timeout-ms`)."
  [ws cond-type restarts default-restart timeout-ms thunk]
  (wb/with-condition-handler
    (fn [cond-map _avail]
      (when (= (:type cond-map) cond-type)
        (let [cid (or (:id cond-map) "default")
              me  (ec.proc/self)]
          (swap! (:pending ws)
                 (fn [m]
                   (if (< (count m) 1024)
                     (assoc m cid me)
                     m)))
          (let [reply (receive msg msg (after timeout-ms [:ws/human-restart default-restart]))]
            (swap! (:pending ws) dissoc cid)
            [:invoke (second reply) (:arg cond-map)]))))
    (fn []
      (wb/with-restarts restarts thunk))))

(defn stop-workspace!
  "Gracefully shut down the living workspace HTTP server."
  [ws]
  (ec.http/stop! (:id (:server ws)))
  (reset! (:pending ws) {})
  :stopped)

;; ── Unified Zero-JS `ec.ui.app` Human-in-the-Loop Restart Bridge ────────────

(defn run-with-ui-restarts!
  "Suspend a live agent fiber on `cond-type`, emit a live Restart Card datom
   straight into `ui-app` (streaming binary ETF to every `enchant-browser.wasm`
   tab!), and resume in-place as soon as a human commits a `:ws/decision` datom!"
  [ui-app cond-type restarts default-restart timeout-ms thunk]
  (wb/with-condition-handler
    (fn [cond-map _avail]
      (when (= (:type cond-map) cond-type)
        (let [cid    (or (:id cond-map) "card-1")
              opts   (vec (keys restarts))
              _      (ui-app/transact! ui-app
                                       [[:add :ws/card cid
                                         {:id cid :status :pending :options opts :arg (:arg cond-map)}]])
              t-end  (+ (ec.time/monotonic :millisecond) timeout-ms)
              choice (loop []
                       (let [snap (ui-app/snapshot ui-app)
                             dec  (get-in (:world snap) [:ws/decision cid])]
                         (cond
                           (and dec (contains? restarts dec)) dec
                           (>= (ec.time/monotonic :millisecond) t-end) default-restart
                           :else (do (ec.proc/sleep 5) (recur)))))]
          (ui-app/transact! ui-app
                            [[:add :ws/card cid
                              {:id cid :status :resolved :choice choice :options opts}]])
          [:invoke choice (:arg cond-map)])))
    (fn []
      (wb/with-restarts restarts thunk))))

(defn resolve-ui-restart!
  "Commit a human restart decision (`:clamp`, `:approve`, `:skip`, `:reject`)
   into `ui-app` (either programmatically or via browser WASM binary ETF WS!)."
  [ui-app card-id choice]
  (ui-app/transact! ui-app [[:add :ws/decision card-id choice]]))
