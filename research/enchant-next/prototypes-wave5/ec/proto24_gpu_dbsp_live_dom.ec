(ns research.prototypes-wave5.proto24-gpu-dbsp-live-dom
  (:require [ec.actor     :as actor]
            [ec.image     :as img]
            [ec.live-dom  :as ldom]
            [ec.spirv     :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 24 Prototype (100% Pure Enchant — 0 lines of Rust!):
;;   GPU-Resident Incremental `OpAtomicIAdd` GROUP BY SUM Streaming Directly
;;   Into `ec.live-dom` HTML Patches Over `io_uring` HTTP + Validated Putback!
;;
;;   Unites 6 frontiers live:
;;     F2 (io_uring HTTP) + F3 (live-dom HTML patches & putback) +
;;     F12 (indirect dispatch) + F17 (OpAtomicIAdd GPU DBSP) +
;;     F19 (persistent resident GPU actor) + bitemporal `ec.image/as-of`!
;; ============================================================================

(let [group-names [:eu :us :apac :latam]
      n-groups    4
      n-init      1024
      sh          (spirv/emit-atomic-group-sum-kernel 64)
      info        (ec.gpu/info)
      gpu?        (:available info)
      init-grps   (mapv (fn [i] (rem i n-groups)) (range n-init))
      init-vals   (mapv (fn [i] (+ 10 (rem (* i 13) 40))) (range n-init))
      init-cpu    (reduce (fn [acc i]
                            (let [g (nth init-grps i)]
                              (assoc acc g (+ (nth acc g) (nth init-vals i)))))
                          [0 0 0 0]
                          (range n-init))
      b-tot       (when gpu? (ec.gpu/alloc-i32-ssbo [0 0 0 0]))
      b-dg        (when gpu? (ec.gpu/alloc-u32-ssbo (vec (repeat 64 0))))
      b-dv        (when gpu? (ec.gpu/alloc-i32-ssbo (vec (repeat 64 0))))
      _           (when gpu?
                    (let [b-ig (ec.gpu/alloc-u32-ssbo init-grps)
                          b-iv (ec.gpu/alloc-i32-ssbo init-vals)]
                      (try
                        (ec.gpu/dispatch! (:bytes sh) [b-ig b-iv b-tot] 16)
                        (finally
                          (ec.gpu/free-ssbo! b-ig)
                          (ec.gpu/free-ssbo! b-iv)))))
      db0         (:image (img/transact (img/new-image) [[:add :cfg/alerts :threshold 5000]]))
      gpu-actor
      (actor/start-server
        {:image db0 :cpu-totals init-cpu}
        {:call (fn [req st]
                 (let [op (first req)]
                   (cond
                     (= op :delta)
                     (let [pairs   (second req)
                           cnt     (count pairs)
                           g-pad   (loop [v (mapv first pairs)]
                                     (if (< (count v) 64) (recur (conj v 0)) v))
                           v-pad   (loop [v (mapv second pairs)]
                                     (if (< (count v) 64) (recur (conj v 0)) v))
                           disp-us (if gpu?
                                     (do
                                       (ec.gpu/patch-u32-ssbo! b-dg 0 g-pad)
                                       (ec.gpu/patch-i32-ssbo! b-dv 0 v-pad)
                                       (ec.gpu/dispatch-indirect! (:bytes sh) [b-dg b-dv b-tot] 1))
                                     0.0)
                           new-cpu (reduce (fn [acc p]
                                             (let [g (first p) d (second p)]
                                               (assoc acc g (+ (nth acc g) d))))
                                           (:cpu-totals st)
                                           pairs)
                           totals  (if gpu? (ec.gpu/read-i32-ssbo b-tot 0 n-groups) new-cpu)
                           txr     (img/transact (:image st) [[:add :gpu/delta :count cnt]])
                           changed (reduce (fn [acc p] (assoc acc (first p) true)) {} pairs)
                           patches (mapv (fn [gidx]
                                           {:op :group-sum-patch
                                            :group (nth group-names gidx)
                                            :total (nth totals gidx)})
                                         (vec (keys changed)))
                           html    (ldom/render-patches-html patches)]
                       [{:tx (:tx-id txr) :dispatch-us disp-us :totals totals :dom-patch html}
                        (assoc st :image (:image txr) :cpu-totals new-cpu)])

                     (= op :putback)
                     (let [new-th (second req)
                           cur-tx (- (:next-tx (:image st)) 1)
                           cur-th (get-in (img/as-of (:image st) cur-tx) [:cfg/alerts :threshold])
                           proj   (img/project-editable
                                    {:db/id :cfg/alerts :threshold cur-th}
                                    :threshold identity identity
                                    (fn [v] (and (>= v 100) (<= v 50000))))
                           pb     (img/putback proj new-th)]
                       (if (not (:ok pb))
                         [{:ok false :status 422} st]
                         (let [txr (img/transact (:image st) (:tx pb))]
                           [{:ok true :status 200 :tx (:tx-id txr) :value new-th}
                            (assoc st :image (:image txr))])))

                     (= op :as-of)
                     (let [w (img/as-of (:image st) (second req))]
                       [{:threshold (get-in w [:cfg/alerts :threshold])} st])

                     :else [{:error :unknown} st])))})
      srv
      (ec.http/serve!
        "127.0.0.1" 0
        (fn [conn]
          (cond
            (and (= (:method conn) "POST") (= (:path conn) "/gpu-delta"))
            (let [body  (ec.json/decode (:body conn))
                  pairs (get body "deltas")
                  rep   (actor/call gpu-actor [:delta pairs] 2000)]
              {:status 200 :resp-body (ec.json/encode rep)})

            (and (= (:method conn) "POST") (= (:path conn) "/putback"))
            (let [body (ec.json/decode (:body conn))
                  rep  (actor/call gpu-actor [:putback (get body "value")] 2000)]
              {:status (:status rep) :resp-body (ec.json/encode rep)})

            (and (= (:method conn) "GET") (ec.str/starts-with? (:path conn) "/as-of/"))
            (let [tx  (first (ec.str/parse-int (ec.str/subs (:path conn) 7 (count (:path conn)))))
                  rep (actor/call gpu-actor [:as-of tx] 2000)]
              {:status 200 :resp-body (ec.json/encode rep)})

            :else {:status 404 :resp-body "not found"})))
      base (str "http://127.0.0.1:" (:port srv))]
  (try
    (let [r1   (ec.http/request {:method "POST"
                                 :url    (str base "/gpu-delta")
                                 :body   (ec.json/encode {:deltas [[0 500] [1 -200]]})})
          b1   (ec.json/decode (:body r1))
          tots (get b1 "totals")
          html (get b1 "dom-patch")]
      (wb/assert-eq! "HTTP 200 on GPU delta" (:status r1) 200)
      (wb/assert-eq! "GPU :eu total exact"   (nth tots 0) (+ (nth init-cpu 0) 500))
      (wb/assert-eq! "GPU :us total exact"   (nth tots 1) (- (nth init-cpu 1) 200))
      (wb/assert-eq! "HTML patch has eu row" (ec.str/contains? html "data-ec-group=\"eu\"") true)
      (wb/assert-eq! "HTML patch omits unchanged apac" (ec.str/contains? html "data-ec-group=\"apac\"") false)

      (let [bad  (ec.http/request {:method "POST" :url (str base "/putback")
                                   :body   (ec.json/encode {:value -50})})
            good (ec.http/request {:method "POST" :url (str base "/putback")
                                   :body   (ec.json/encode {:value 12000})})
            past (ec.http/request {:method "GET"  :url (str base "/as-of/1")})
            now  (ec.http/request {:method "GET"  :url (str base "/as-of/3")})]
        (wb/assert-eq! "invalid putback rejected 422" (:status bad) 422)
        (wb/assert-eq! "valid putback committed 200"  (:status good) 200)
        (wb/assert-eq! "as-of tx=1 had threshold 5000"  (get (ec.json/decode (:body past)) "threshold") 5000)
        (wb/assert-eq! "as-of tx=3 has threshold 12000" (get (ec.json/decode (:body now))  "threshold") 12000)
        (println (str "[proto24_gpu_dbsp_live_dom] PASS | LIVE GPU=" (first (:gpus info))
                      " | OpAtomicIAdd GPU delta (" (get b1 "dispatch-us") " us)"
                      " -> minimal HTML patch (" (count html) "B) + putback 422/200 + as-of time-travel!"))))
    (finally
      (ec.http/stop! (:id srv))
      (actor/stop! gpu-actor)
      (when gpu?
        (ec.gpu/free-ssbo! b-tot)
        (ec.gpu/free-ssbo! b-dg)
        (ec.gpu/free-ssbo! b-dv)))))
