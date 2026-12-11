(ns ^:native ec.ui.browser
  (:require [ec.dbsp      :as dbsp]
            [ec.image     :as img]
            [ec.lens      :as lens]
            [ec.ui.diff   :as diff]
            [ec.ui.dom    :as dom]
            [ec.ui.router :as router]))

;; ============================================================================
;; ec.ui.browser — Pure-Enchant Isomorphic Browser WASM Reactive Engine
;;
;; Runs INSIDE `enchant-browser.wasm` (zero JS application logic!):
;;   - Local bitemporal `ec.image` (O(|Delta|) incremental `ec.storage/*` WAL!)
;;   - Deterministic optimistic rebase & exact server-rejection (`:denied`) rollback
;;   - Local `O(|delta|)` fused `ec.dbsp` views (`:row` OR general `[e a v]` entities)
;;   - Local `0 ms` bidirectional `ec.lens/putback` validation & optimistic commits
;;   - Local 60 fps `as-of` bitemporal time-travel scrubbing (0 server hits!)
;;   - Isomorphic multi-route SPA navigation (`ec.ui.router` + History API)
;;   - Closed `:intents` over binary ETF WebSockets (`ec.ws/send-bin!`)
;;   - Hybrid `:server-diff` mode applying server-computed `ec.ui.diff` binary ETF
;;     patches for legacy `live.app` / Loom views with ZERO `client.js`!
;; ============================================================================

(def STATE (atom nil))

(defn- strip-colon [x]
  (let [s (str x)]
    (if (and (> (count s) 0) (= (ec.str/subs s 0 1) ":"))
      (ec.str/subs s 1 (count s))
      s)))

(defn- entity-matches-prefix? [e prefix]
  (cond
    (nil? prefix) false
    (= prefix :*) true
    :else (ec.str/starts-with? (strip-colon e) (strip-colon prefix))))

(defn- distinct-vec [xs]
  (first
    (reduce (fn [[acc seen] x]
              (if (contains? seen x)
                [acc seen]
                [(conj acc x) (assoc seen x true)]))
            [[] {}]
            xs)))

(defn step-dbsp-datoms
  "Step a compiled `ec.dbsp` view incrementally for `datoms` against `prev-world`.
   Supports both attribute-level row datoms (`:dbsp-attr`, default `:row`) and
   general entity-attribute schemas (`:dbsp-entity-prefix`, e.g. `\"order/\"` or `:*`)."
  [view prev-world datoms dbsp-attr dbsp-entity-prefix]
  (if (nil? dbsp-entity-prefix)
    (let [target-attr (or dbsp-attr :row)]
      (reduce (fn [v d]
                (let [op   (first d)
                      attr (nth d 2)
                      val  (if (> (count d) 3) (nth d 3) nil)]
                  (if (= attr target-attr)
                    (first (dbsp/step-pipeline v val (if (= op :add) 1 -1)))
                    v)))
              view
              datoms))
    (let [touched (distinct-vec
                    (reduce (fn [acc d]
                              (let [e (nth d 1)]
                                (if (entity-matches-prefix? e dbsp-entity-prefix)
                                  (conj acc e)
                                  acc)))
                            []
                            datoms))]
      (if (empty? touched)
        view
        (let [next-world (img/apply-datoms prev-world datoms)]
          (reduce (fn [v e]
                    (let [old-ent (get prev-world e)
                          new-ent (get next-world e)
                          v1      (if (some? old-ent)
                                    (first (dbsp/step-pipeline v (assoc old-ent :db/id e) -1))
                                    v)]
                      (if (some? new-ent)
                        (first (dbsp/step-pipeline v1 (assoc new-ent :db/id e) 1))
                        v1)))
                  view
                  touched))))))

(defn- rebuild-view-as-of [plan image max-tx dbsp-attr dbsp-entity-prefix]
  (let [v0 (dbsp/compile-view plan)]
    (first
      (reduce (fn [[v w] entry]
                (if (<= (:tx entry) max-tx)
                  (let [ds (:datoms entry)
                        v2 (step-dbsp-datoms v w ds dbsp-attr dbsp-entity-prefix)
                        w2 (img/apply-datoms w ds)]
                    [v2 w2])
                  [v w]))
              [v0 {}]
              (:tx-log image)))))

(defn- rebase-image [server-img in-flight pending]
  (let [img1 (if (empty? in-flight) server-img (:image (img/transact-memory server-img in-flight)))
        img2 (if (empty? pending)   img1       (:image (img/transact-memory img1 pending)))]
    img2))

(defn- save-pending! [skey pending]
  (when skey
    (ec.storage/put! (str skey ":pending") (ec.bytes/term-encode (vec pending)))))

(defn- save-synced-tx! [skey tx]
  (when skey
    (ec.storage/put! (str skey ":sync") (ec.bytes/term-encode {:synced-tx tx}))))

(defn- load-pending [skey]
  (let [raw (when skey (ec.storage/get (str skey ":pending")))]
    (if (nil? raw) [] (vec (or (ec.bytes/term-decode raw) [])))))

(defn- load-synced-tx [skey]
  (let [raw (when skey (ec.storage/get (str skey ":sync")))]
    (if (nil? raw) 0 (or (:synced-tx (ec.bytes/term-decode raw)) 0))))

(defn- resolve-route-view [st]
  (let [routes (:routes st)
        raw    (or (:path st) (:home st) "/")]
    (if (and (vector? routes) (> (count routes) 0))
      (router/match-route routes raw (:view-fn st))
      (let [parsed (router/parse-url raw)]
        {:pattern (:path parsed)
         :view    (:view-fn st)
         :params  (or (:params st) {})
         :path    (:path parsed)
         :query   (:query parsed)}))))

(defn- render-and-patch! []
  (let [st @STATE]
    (when (and st (not= (:mode st) :server-diff))
      (let [as-of-tx (get-in st [:locals :as-of])
            image    (:image st)
            max-tx   (img/latest-tx image)
            eff-tx   (if (and (some? as-of-tx) (< as-of-tx max-tx)) as-of-tx max-tx)
            world    (img/as-of image eff-tx)
            view     (if (and (some? as-of-tx) (< as-of-tx max-tx))
                       (rebuild-view-as-of (:dbsp-plan st) image eff-tx (:dbsp-attr st) (:dbsp-entity-prefix st))
                       (:view st))
            rm       (resolve-route-view st)
            vfn      (:view rm)
            ctx      {:world      world
                      :totals     (:group-totals view)
                      :counts     (:group-counts view)
                      :tx         eff-tx
                      :latest-tx  max-tx
                      :as-of      as-of-tx
                      :path       (:path rm)
                      :params     (:params rm)
                      :query      (:query rm)
                      :locals     (:locals st)
                      :connected? (:connected? st)
                      :pending    (+ (count (:pending st)) (count (or (:in-flight st) [])))
                      :status     (:status st)}
            next-tree (vfn ctx)
            old-tree  (:tree st)]
        (if (nil? old-tree)
          (do
            (dom/mount! next-tree)
            (swap! STATE assoc :tree next-tree :last-ops 1)
            (dom/dispatch-event! "live:mount" (str eff-tx)))
          (let [ops (diff/diff old-tree next-tree)]
            (when (not (empty? ops))
              (dom/apply-patches! (diff/wire-ops ops ec.html/render))
              (dom/dispatch-event! "live:patch" (str (count ops))))
            (swap! STATE assoc :tree next-tree :last-ops (count ops))))))))

(defn- flush-pending!
  ([] (flush-pending! false))
  ([allow-catchup?]
   (let [st @STATE]
     (when (and st
                (= (:mode st) :isomorphic)
                (:connected? st)
                (empty? (or (:in-flight st) []))
                (or (not (empty? (:pending st)))
                    (and allow-catchup? (> (:synced-tx st) 0))))
       (let [to-send (:pending st)
             since   (:synced-tx st)]
         (when (not (empty? to-send))
           (swap! STATE (fn [cur]
                          (let [cap (or (:max-pending cur) 1024)
                                inf (if (> (count to-send) cap)
                                      (subvec to-send (- (count to-send) cap))
                                      to-send)]
                            (assoc cur :pending [] :in-flight inf)))))
         (ec.ws/send-bin! (ec.bytes/term-encode
                            {:op       :client-sync
                             :since-tx since
                             :datoms   to-send})))))))

(defn boot!
  "Boot an isomorphic pure-Enchant reactive app inside `enchant-browser.wasm`.
   `spec`:
     :mode               `:isomorphic` (default) or `:server-diff` (for legacy `live.app`)
     :storage-key        localStorage WAL prefix (default \"ec-app-wal\")
     :dbsp-plan          vector of `ec.dbsp` stage specs
     :dbsp-attr          datom attribute fed to DBSP (default `:row`)
     :dbsp-entity-prefix optional entity prefix string (or `:*`) for general `[e a v]` DBSP
     :lenses             map of wire-name string -> `ec.lens` spec
     :view               `(fn [ctx] hiccup)`
     :routes             optional vector `[[pattern view-fn] ...]`
     :home               default route path (default \"/\")
     :on-event           optional `(fn [kind term val state-map] {:datoms [...] :locals {...} :intent ... :navigate ... :status ...})`
     :style              optional CSS string"
  [spec]
  (let [mode     (or (:mode spec) :isomorphic)
        skey     (or (:storage-key spec) "ec-app-wal")
        plan     (or (:dbsp-plan spec) [])
        dattr    (or (:dbsp-attr spec) :row)
        depfx    (:dbsp-entity-prefix spec)
        home     (or (:home spec) "/")
        srv-img  (if (= mode :server-diff) (img/new-image) (img/open-wasm-image skey))
        pend0    (if (= mode :server-diff) [] (load-pending skey))
        sync0    (if (= mode :server-diff) 0  (load-synced-tx skey))
        live-img (rebase-image srv-img [] pend0)
        view0    (if (= mode :server-diff)
                   (dbsp/compile-view [])
                   (rebuild-view-as-of plan live-img (img/latest-tx live-img) dattr depfx))]
    (when (:style spec)
      (dom/set-style! (:style spec)))
    (reset! STATE
            {:mode               mode
             :storage-key        skey
             :dbsp-plan          plan
             :dbsp-attr          dattr
             :dbsp-entity-prefix depfx
             :lenses             (or (:lenses spec) {})
             :view-fn            (:view spec)
             :routes             (or (:routes spec) [])
             :home               home
             :path               home
             :params             {}
             :query              {}
             :on-event           (:on-event spec)
             :server-image       srv-img
             :image              live-img
             :view               view0
             :tree               nil
             :locals             {}
             :synced-tx          sync0
             :in-flight          []
             :pending            pend0
             :connected?         false
             :status             nil
             :last-ops           0})
    (when (= mode :isomorphic)
      (render-and-patch!))
    :booted))

(defn commit-local!
  "Commit `datoms` optimistically at 0 ms latency (updating live `ec.image`,
   local `ec.dbsp`, offline pending WAL, and DOM), then stream binary ETF if online."
  [datoms]
  (when (and @STATE (= (:mode @STATE) :isomorphic) (not (empty? datoms)))
    (let [skey (:storage-key @STATE)]
      (swap! STATE
             (fn [st]
               (let [prev-w (img/current-world (:image st))
                     txr    (img/transact-memory (:image st) datoms)
                     v2     (step-dbsp-datoms (:view st) prev-w datoms (:dbsp-attr st) (:dbsp-entity-prefix st))
                     pend   (into (:pending st) datoms)
                     cap    (or (:max-pending st) 1024)
                     p2     (if (> (count pend) cap)
                              (subvec pend (- (count pend) cap))
                              pend)]
                 (assoc st
                        :image   (:image txr)
                        :view    v2
                        :pending p2
                        :status  {:ok true :tx (:tx-id txr)}))))
      (save-pending! skey (into (vec (or (:in-flight @STATE) [])) (:pending @STATE)))
      (render-and-patch!)
      (flush-pending!)
      {:ok true :tx (img/latest-tx (:image @STATE))})))

(defn send-intent!
  "Dispatch a closed named intent `{:op :intent :name name :payload payload}` over binary ETF WS."
  [intent-name payload]
  (when @STATE
    (let [st @STATE]
      (if (:connected? st)
        (do
          (ec.ws/send-bin! (ec.bytes/term-encode
                             {:op       :intent
                              :name     (str intent-name)
                              :payload  payload
                              :since-tx (:synced-tx st)}))
          {:ok true :sent intent-name})
        (do
          (swap! STATE assoc :status {:ok false :error "offline-intent-blocked" :intent intent-name})
          (render-and-patch!)
          {:ok false :error :offline})))))

(defn navigate!
  "Navigate locally to `url` at 0 ms, pushing History state and re-rendering the matched route."
  [url push?]
  (when @STATE
    (let [target (if (and (string? url) (> (count url) 0)) url (:home @STATE))]
      (swap! STATE assoc :path target)
      (when push?
        (dom/push-url! target))
      (render-and-patch!)
      {:path target})))

(defn set-as-of!
  "Scrub bitemporal UI state locally in WASM (nil = live head, integer = tx)."
  [tx-or-nil]
  (when @STATE
    (swap! STATE assoc-in [:locals :as-of] tx-or-nil)
    (render-and-patch!)
    {:as-of tx-or-nil}))

(defn- handle-putback! [st term raw-val]
  (let [spec (get (:lenses st) term)]
    (if (nil? spec)
      (do
        (swap! STATE assoc :status {:ok false :error "unknown-lens" :lens term})
        (render-and-patch!)
        {:ok false :error :unknown-lens})
      (let [parsed (let [p (ec.str/parse-float raw-val)]
                     (if p (first p) raw-val))
            val    (if (:int? spec) (int parsed) parsed)
            res    (lens/apply-lens-spec spec (img/current-world (:image st)) val)]
        (if (:ok res)
          (commit-local! (:tx res))
          (do
            (swap! STATE assoc :status {:ok false :error "invariant-violation" :value val})
            (dom/dispatch-event! "live:denied" "invariant-violation")
            (render-and-patch!)
            res))))))

(defn- handle-custom-event! [st kind term raw-val]
  (let [eff ((:on-event st) kind term raw-val st)]
    (when (or (:locals eff) (contains? eff :status))
      (swap! STATE (fn [cur]
                     (let [l0 (or (:locals cur) {})
                           l1 (if (:locals eff)
                                (let [m (merge l0 (:locals eff))]
                                  (if (> (count m) 256) (:locals eff) m))
                                l0)
                           c1 (assoc cur :locals l1)]
                       (if (contains? eff :status) (assoc c1 :status (:status eff)) c1)))))
    (when (:navigate eff)
      (navigate! (:navigate eff) true))
    (when (:intent eff)
      (send-intent! (:intent eff) (:payload eff)))
    (if (and (:datoms eff) (not (empty? (:datoms eff))))
      (commit-local! (:datoms eff))
      (when (not (:navigate eff))
        (render-and-patch!)))
    eff))

(defn on-dom-event!
  "WASM entrypoint invoked by `wasm_abi.js` on browser DOM interactions."
  [kind term raw-val]
  (when @STATE
    (let [st @STATE]
      (cond
        ;; Hybrid `:server-diff` mode (`live.app` / Loom): forward binary ETF events directly!
        (= (:mode st) :server-diff)
        (if (= kind :init-path)
          (do (swap! STATE assoc :path term) :ok)
          (do
            (when (= kind :navigate)
              (dom/push-url! term))
            (ec.ws/send-bin! (ec.bytes/term-encode
                               {:op    :live-event
                                :kind  kind
                                :term  term
                                :value raw-val}))
            {:forwarded kind :term term}))

        (= kind :init-path) (navigate! term false)
        (= kind :navigate)  (navigate! term true)
        (= kind :popstate)  (navigate! term false)
        (= kind :intent)    (send-intent! term raw-val)
        (= kind :putback)   (handle-putback! st term raw-val)

        (= term "as-of")
        (let [p  (ec.str/parse-int raw-val)
              tx (when p (first p))
              lt (img/latest-tx (:image st))]
          (set-as-of! (if (or (nil? tx) (>= tx lt)) nil tx)))

        (:on-event st)
        (handle-custom-event! st kind term raw-val)

        :else :ignored))))

(defn- apply-dom-mount! [msg]
  (when (:style msg) (dom/set-style! (:style msg)))
  (dom/mount-html! (or (:html msg) ""))
  (swap! STATE assoc :last-ops 1)
  (dom/dispatch-event! "live:mount" "server")
  {:mounted true})

(defn- apply-dom-patch! [msg]
  (let [ops (or (:ops msg) [])]
    (when (and (:style msg) (not= (:style msg) ""))
      (dom/set-style! (:style msg)))
    (when (not (empty? ops))
      (dom/apply-patches! ops))
    (swap! STATE assoc :last-ops (count ops))
    (dom/dispatch-event! "live:patch" (str (count ops)))
    {:patched (count ops)}))

(defn- apply-nav-push! [msg]
  (when (:path msg)
    (swap! STATE assoc :path (:path msg))
    (dom/push-url! (:path msg)))
  {:path (:path msg)})

(defn- apply-sync-delta! [msg]
  (let [datoms    (or (:datoms msg) [])
        server-tx (or (:tx msg) (:synced-tx @STATE))
        cur-sync  (:synced-tx @STATE)
        init-dup? (and (:init? msg) (> cur-sync 0))
        fresh?    (and (not init-dup?) (or (:ack? msg) (> server-tx cur-sync)))]
    (when fresh?
      (swap! STATE
             (fn [st]
               (let [srv0  (:server-image st)
                     srv1  (if (and (not (empty? datoms))
                                    (or (:ack? msg) (> server-tx (:synced-tx st))))
                             (:image (img/transact srv0 datoms))
                             srv0)
                     inf0  (or (:in-flight st) [])
                     srv2  (if (and (:ack? msg) (not (empty? inf0)))
                             (:image (img/transact srv1 inf0))
                             srv1)
                     inf2  (if (:ack? msg) [] inf0)
                     p0    (:pending st)
                     cap   (or (:max-pending st) 1024)
                     p2    (if (> (count p0) cap) (subvec p0 (- (count p0) cap)) p0)
                     live2 (rebase-image srv2 inf2 p2)
                     view2 (rebuild-view-as-of (:dbsp-plan st) live2 (img/latest-tx live2)
                                               (:dbsp-attr st) (:dbsp-entity-prefix st))
                     ntx   (max (:synced-tx st) server-tx)]
                 (assoc st
                        :server-image srv2
                        :image        live2
                        :view         view2
                        :synced-tx    ntx
                        :in-flight    inf2
                        :pending      p2))))
      (let [cur @STATE]
        (save-synced-tx! (:storage-key cur) (:synced-tx cur))
        (save-pending!   (:storage-key cur) (into (vec (:in-flight cur)) (:pending cur))))
      (render-and-patch!))
    (when (and (:ack? msg) (not (empty? (:pending @STATE))))
      (flush-pending!))
    {:synced-tx server-tx :applied (if fresh? (count datoms) 0)}))

(defn- apply-denied! [msg]
  (swap! STATE
         (fn [st]
           (let [p0    (:pending st)
                 cap   (or (:max-pending st) 1024)
                 p2    (if (> (count p0) cap) (subvec p0 (- (count p0) cap)) p0)
                 live2 (rebase-image (:server-image st) [] p2)
                 view2 (rebuild-view-as-of (:dbsp-plan st) live2 (img/latest-tx live2)
                                           (:dbsp-attr st) (:dbsp-entity-prefix st))]
             (assoc st
                    :image     live2
                    :view      view2
                    :in-flight []
                    :status    {:ok false :error (:why msg)}))))
  (let [cur @STATE]
    (save-pending! (:storage-key cur) (:pending cur)))
  (dom/dispatch-event! "live:denied" (str (:why msg)))
  (render-and-patch!)
  (when (not (empty? (:pending @STATE)))
    (flush-pending!))
  msg)

(defn on-ws-bin!
  "WASM entrypoint invoked by `wasm_abi.js` on incoming binary ETF WebSocket frames."
  [etf-bytes]
  (when @STATE
    (let [msg (ec.bytes/term-decode etf-bytes)
          op  (:op msg)]
      (cond
        (= op :dom-mount)  (apply-dom-mount! msg)
        (= op :dom-patch)  (apply-dom-patch! msg)
        (= op :dom-style)  (do (dom/set-style! (or (:style msg) "")) {:styled true})
        (= op :nav-push)   (apply-nav-push! msg)
        (= op :sync-delta) (apply-sync-delta! msg)
        (= op :denied)     (apply-denied! msg)
        :else              :ignored))))

(defn on-ws-state!
  "WASM entrypoint invoked by `wasm_abi.js` on WebSocket open/close."
  [connected?]
  (when @STATE
    (swap! STATE (fn [st]
                   (if connected?
                     (assoc st :connected? true)
                     (let [requeued (into (vec (or (:in-flight st) [])) (:pending st))
                           cap      (or (:max-pending st) 1024)
                           p2       (if (> (count requeued) cap)
                                      (subvec requeued (- (count requeued) cap))
                                      requeued)]
                       (assoc st :connected? false :in-flight [] :pending p2)))))
    (let [cur @STATE]
      (when (= (:mode cur) :isomorphic)
        (save-pending! (:storage-key cur) (into (vec (:in-flight cur)) (:pending cur)))))
    (dom/dispatch-event! "live:state" (if connected? "1" "0"))
    (render-and-patch!)
    (when connected?
      (flush-pending! true))
    {:connected? connected?}))

(defn inspect-state
  "Return a compact pure-Enchant summary of the browser WASM node state."
  []
  (when-let [st @STATE]
    (let [as-of-tx (get-in st [:locals :as-of])
          lt       (img/latest-tx (:image st))
          eff-tx   (if (and (some? as-of-tx) (< as-of-tx lt)) as-of-tx lt)
          eff-view (if (and (some? as-of-tx) (< as-of-tx lt))
                     (rebuild-view-as-of (:dbsp-plan st) (:image st) eff-tx
                                         (:dbsp-attr st) (:dbsp-entity-prefix st))
                     (:view st))]
      {:mode       (:mode st)
       :path       (:path st)
       :latest-tx  lt
       :synced-tx  (:synced-tx st)
       :pending    (+ (count (:pending st)) (count (or (:in-flight st) [])))
       :connected? (:connected? st)
       :totals     (:group-totals eff-view)
       :as-of      as-of-tx
       :status     (:status st)
       :last-ops   (:last-ops st)
       :world      (img/as-of (:image st) eff-tx)})))
