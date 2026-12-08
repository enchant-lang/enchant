(ns ec.gpu-live-dom
  (:require [ec.actor    :as actor]
            [ec.image    :as img]
            [ec.live-dom :as ldom]
            [ec.spirv    :as spirv]))

;; ============================================================================
;; ec.gpu-live-dom — GPU-Resident Incremental DBSP GROUP BY SUM -> Live DOM
;;
;; 100% pure Enchant (0 lines of Rust). Unites:
;;   - `ec.http/serve!` (Linux `io_uring`)
;;   - `ec.spirv/emit-atomic-group-sum-kernel` + `ec.gpu/dispatch-indirect!`
;;     (`OpAtomicIAdd` O(|Delta|) incremental inserts AND retractions!)
;;   - `ec.live-dom` SSR + minimal O(|changed-groups|) HTML `<tr>` patches
;;   - `ec.image/putback` formal invariant enforcement (`422` vs `200`) +
;;     bitemporal `as-of` time-travel!
;; ============================================================================

(defn mount-gpu-live-dom!
  "Mount a GPU-accelerated incremental DBSP GROUP BY SUM live-DOM server.
   `opts`:
     :title       HTML page title
     :groups      vector of group keywords (e.g. [:eu :us :apac :latam])
     :init-groups vector of initial group indices (u32)
     :init-vals   vector of initial signed amounts (i32)
     :lens-init   initial numeric alert threshold (default 5000)
     :lens-valid? predicate for `/putback` invariant (default #(and (>= % 100) (<= % 50000)))"
  [opts]
  (let [title      (or (:title opts) "Enchant GPU Live DOM")
        gnames     (vec (or (:groups opts) [:eu :us :apac :latam]))
        n-groups   (count gnames)
        init-grps  (vec (or (:init-groups opts) []))
        init-vals  (vec (or (:init-vals opts) []))
        n-init     (count init-grps)
        lens-init  (or (:lens-init opts) 5000)
        valid?     (or (:lens-valid? opts) (fn [v] (and (>= v 100) (<= v 50000))))
        sh         (spirv/emit-atomic-group-sum-kernel 64)
        info       (ec.gpu/info)
        gpu?       (:available info)
        init-cpu   (reduce (fn [acc i]
                             (let [g (nth init-grps i)]
                               (assoc acc g (+ (nth acc g) (nth init-vals i)))))
                           (vec (repeat n-groups 0))
                           (range n-init))
        b-tot      (when gpu? (ec.gpu/alloc-i32-ssbo (vec (repeat n-groups 0))))
        b-dg       (when gpu? (ec.gpu/alloc-u32-ssbo (vec (repeat 64 0))))
        b-dv       (when gpu? (ec.gpu/alloc-i32-ssbo (vec (repeat 64 0))))
        _          (when (and gpu? (> n-init 0))
                     (let [groups-x (max 1 (quot (+ n-init 63) 64))
                           padded   (* groups-x 64)
                           g-pad    (loop [v init-grps] (if (< (count v) padded) (recur (conj v 0)) v))
                           v-pad    (loop [v init-vals] (if (< (count v) padded) (recur (conj v 0)) v))
                           b-ig     (ec.gpu/alloc-u32-ssbo g-pad)
                           b-iv     (ec.gpu/alloc-i32-ssbo v-pad)]
                       (try
                         (ec.gpu/dispatch! (:bytes sh) [b-ig b-iv b-tot] groups-x)
                         (finally
                           (ec.gpu/free-ssbo! b-ig)
                           (ec.gpu/free-ssbo! b-iv)))))
        db0        (:image (img/transact (img/new-image) [[:add :cfg/alerts :threshold lens-init]]))
        gpu-actor
        (actor/start-server
          {:image db0 :cpu-totals init-cpu}
          {:call (fn [req st]
                   (let [op (first req)]
                     (cond
                       (= op :delta)
                       (let [pairs   (second req)
                             cnt     (count pairs)
                             groups  (max 1 (quot (+ cnt 63) 64))
                             padded  (* groups 64)
                             g-pad   (loop [v (mapv first pairs)]
                                       (if (< (count v) padded) (recur (conj v 0)) v))
                             v-pad   (loop [v (mapv second pairs)]
                                       (if (< (count v) padded) (recur (conj v 0)) v))
                             disp-us (if gpu?
                                       (if (<= padded 64)
                                         (do
                                           (ec.gpu/patch-u32-ssbo! b-dg 0 g-pad)
                                           (ec.gpu/patch-i32-ssbo! b-dv 0 v-pad)
                                           (ec.gpu/dispatch-indirect! (:bytes sh) [b-dg b-dv b-tot] groups))
                                         (let [tg (ec.gpu/alloc-u32-ssbo g-pad)
                                               tv (ec.gpu/alloc-i32-ssbo v-pad)]
                                           (try
                                             (ec.gpu/dispatch-indirect! (:bytes sh) [tg tv b-tot] groups)
                                             (finally
                                               (ec.gpu/free-ssbo! tg)
                                               (ec.gpu/free-ssbo! tv)))))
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
                                             {:op    :group-sum-patch
                                              :group (nth gnames gidx)
                                              :total (nth totals gidx)})
                                           (vec (keys changed)))
                             html    (ldom/render-patches-html patches)]
                         [{:tx          (:tx-id txr)
                           :dispatch-us disp-us
                           :totals      totals
                           :dom-patch   html}
                          (assoc st :image (:image txr) :cpu-totals new-cpu)])

                       (= op :putback)
                       (let [new-th (second req)
                             cur-tx (- (:next-tx (:image st)) 1)
                             cur-th (get-in (img/as-of (:image st) cur-tx) [:cfg/alerts :threshold])
                             proj   (img/project-editable
                                      {:db/id :cfg/alerts :threshold cur-th}
                                      :threshold identity identity valid?)
                             pb     (img/putback proj new-th)]
                         (if (not (:ok pb))
                           [{:ok false :status 422 :error "invariant-violation"} st]
                           (let [txr (img/transact (:image st) (:tx pb))]
                             [{:ok true :status 200 :tx (:tx-id txr) :value new-th}
                              (assoc st :image (:image txr))])))

                       (= op :as-of)
                       (let [w (img/as-of (:image st) (second req))]
                         [{:threshold (get-in w [:cfg/alerts :threshold])} st])

                       (= op :ssr)
                       (let [totals (if gpu? (ec.gpu/read-i32-ssbo b-tot 0 n-groups) (:cpu-totals st))
                             tmap   (reduce (fn [m i] (assoc m (nth gnames i) (nth totals i)))
                                            {}
                                            (range n-groups))
                             cur-tx (- (:next-tx (:image st)) 1)
                             snap   {:totals tmap :world (img/as-of (:image st) cur-tx)}
                             lenses {:alert-threshold {:entity :cfg/alerts :attr :threshold :default lens-init}}]
                         [(ldom/render-page title lenses snap) st])

                       :else [{:error :unknown} st])))})
        srv
        (ec.http/serve!
          "127.0.0.1" 0
          (fn [conn]
            (let [m (:method conn)
                  p (:path conn)]
              (cond
                (and (= m "GET") (= p "/"))
                {:status 200 :resp-body (actor/call gpu-actor [:ssr] 2000)}

                (and (= m "POST") (= p "/gpu-delta"))
                (let [body  (ec.json/decode (:body conn))
                      pairs (get body "deltas")
                      rep   (actor/call gpu-actor [:delta pairs] 2000)]
                  {:status 200 :resp-body (ec.json/encode rep)})

                (and (= m "POST") (= p "/putback"))
                (let [body (ec.json/decode (:body conn))
                      rep  (actor/call gpu-actor [:putback (get body "value")] 2000)]
                  {:status (:status rep) :resp-body (ec.json/encode rep)})

                (and (= m "GET") (ec.str/starts-with? p "/as-of/"))
                (let [raw (ec.str/subs p 7 (count p))
                      prs (ec.str/parse-int raw)
                      tx  (if (and prs (first prs)) (first prs) 0)
                      rep (actor/call gpu-actor [:as-of tx] 2000)]
                  {:status 200 :resp-body (ec.json/encode rep)})

                :else {:status 404 :resp-body "not found"}))))]
    {:server    srv
     :actor     gpu-actor
     :gpu?      gpu?
     :gpus      (:gpus info)
     :b-tot     b-tot
     :b-dg      b-dg
     :b-dv      b-dv
     :init-cpu  init-cpu
     :reactor   (:reactor srv)
     :url       (str "http://127.0.0.1:" (:port srv))}))

(defn push-gpu-delta!
  "Push signed `[group-idx delta-amount]` pairs over HTTP -> GPU `OpAtomicIAdd`
   indirect dispatch and return `{:status :tx :dispatch-us :totals :dom-patch}`."
  [app deltas]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url app) "/gpu-delta")
                               :body   (ec.json/encode {:deltas deltas})})
        body (ec.json/decode (:body resp))]
    {:status      (:status resp)
     :tx          (get body "tx")
     :dispatch-us (get body "dispatch-us")
     :totals      (get body "totals")
     :dom-patch   (get body "dom-patch")}))

(defn putback-lens!
  "Submit a validated browser putback edit against `/putback`."
  [app new-value]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url app) "/putback")
                               :body   (ec.json/encode {:value new-value})})
        body (ec.json/decode (:body resp))]
    {:status (:status resp) :ok (get body "ok") :tx (get body "tx") :value (get body "value")}))

(defn as-of-tx
  "Query bitemporal historical state at `tx-id` via `GET /as-of/:tx`."
  [app tx-id]
  (let [resp (ec.http/request {:method "GET" :url (str (:url app) "/as-of/" tx-id)})
        body (ec.json/decode (:body resp))]
    {:status (:status resp) :threshold (get body "threshold")}))

(defn stop-gpu-live-dom!
  "Gracefully shut down the GPU live-DOM server, actor, and Vulkan SSBOs."
  [app]
  (ec.http/stop! (:id (:server app)))
  (actor/stop! (:actor app))
  (when (:gpu? app)
    (ec.gpu/free-ssbo! (:b-tot app))
    (ec.gpu/free-ssbo! (:b-dg app))
    (ec.gpu/free-ssbo! (:b-dv app)))
  :stopped)
