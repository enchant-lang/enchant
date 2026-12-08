(ns ec.ui.browser
  (:require [ec.dbsp    :as dbsp]
            [ec.image   :as img]
            [ec.lens    :as lens]
            [ec.ui.diff :as diff]
            [ec.ui.dom  :as dom]))

;; ============================================================================
;; ec.ui.browser — Pure-Enchant Isomorphic Browser WASM Reactive Engine
;;
;; Runs INSIDE `enchant-browser.wasm` (zero JS application logic!):
;;   - Local bitemporal `ec.image` (persisted via `ec.storage/*` for offline!)
;;   - Local `O(|delta|)` fused `ec.dbsp` materialized views
;;   - Local `0 ms` bidirectional `ec.lens/putback` validation & optimistic commits
;;   - Local 60 fps `as-of` bitemporal time-travel scrubbing (0 server hits!)
;;   - Binary ETF `term-encode` delta sync over WebSocket (`ec.ws/send-bin!`)
;; ============================================================================

(def STATE (atom nil))

(defn- step-view-datoms [view datoms]
  (reduce (fn [v d]
            (let [op   (first d)
                  attr (nth d 2)
                  val  (if (> (count d) 3) (nth d 3) nil)]
              (if (= attr :row)
                (first (dbsp/step-pipeline v val (if (= op :add) 1 -1)))
                v)))
          view
          datoms))

(defn- rebuild-view-as-of [plan image max-tx]
  (let [v0 (dbsp/compile-view plan)]
    (reduce (fn [v entry]
              (if (<= (:tx entry) max-tx)
                (step-view-datoms v (:datoms entry))
                v))
            v0
            (:tx-log image))))

(defn- render-and-patch! []
  (let [st       @STATE
        as-of-tx (get-in st [:locals :as-of])
        image    (:image st)
        max-tx   (img/latest-tx image)
        eff-tx   (if (and (some? as-of-tx) (< as-of-tx max-tx)) as-of-tx max-tx)
        world    (img/as-of image eff-tx)
        view     (if (and (some? as-of-tx) (< as-of-tx max-tx))
                   (rebuild-view-as-of (:dbsp-plan st) image eff-tx)
                   (:view st))
        ctx      {:world      world
                  :totals     (:group-totals view)
                  :counts     (:group-counts view)
                  :tx         eff-tx
                  :latest-tx  max-tx
                  :as-of      as-of-tx
                  :locals     (:locals st)
                  :connected? (:connected? st)
                  :pending    (+ (count (:pending st)) (count (or (:in-flight st) [])))
                  :status     (:status st)}
        next-tree ((:view-fn st) ctx)
        old-tree  (:tree st)]
    (if (nil? old-tree)
      (do
        (dom/mount! next-tree)
        (swap! STATE assoc :tree next-tree :last-ops 1))
      (let [ops (diff/diff old-tree next-tree)]
        (when (not (empty? ops))
          (dom/apply-patches! ops))
        (swap! STATE assoc :tree next-tree :last-ops (count ops))))))

(defn- flush-pending! []
  (let [st @STATE]
    (when (and st (:connected? st)
               (empty? (or (:in-flight st) []))
               (or (not (empty? (:pending st))) (= (:synced-tx st) 0)))
      (let [to-send (:pending st)
            since   (:synced-tx st)]
        (when (not (empty? to-send))
          (swap! STATE (fn [cur]
                         (let [cap (or (:max-pending cur) 1024)
                               inf (if (> (count to-send) cap) (subvec to-send (- (count to-send) cap)) to-send)]
                           (assoc cur :pending [] :in-flight inf)))))
        (ec.ws/send-bin! (ec.bytes/term-encode
                           {:op       :client-sync
                            :since-tx since
                            :datoms   to-send}))))))

(defn boot!
  "Boot an isomorphic pure-Enchant reactive app inside `enchant-browser.wasm`.
   `spec`:
     :storage-key  localStorage key for offline WAL (default \"ec-app-wal\")
     :dbsp-plan    vector of `ec.dbsp` stage specs
     :lenses       map of wire-name string -> `ec.lens` spec
     :view         `(fn [ctx] hiccup)`
     :on-event     optional `(fn [kind term val state-map] {:datoms [...] :locals {...} :status ...})`
     :style        optional CSS string"
  [spec]
  (let [skey   (or (:storage-key spec) "ec-app-wal")
        plan   (or (:dbsp-plan spec) [])
        image  (img/open-wasm-image skey)
        view0  (rebuild-view-as-of plan image (img/latest-tx image))]
    (when (:style spec)
      (dom/set-style! (:style spec)))
    (reset! STATE
            {:storage-key skey
             :dbsp-plan   plan
             :lenses      (or (:lenses spec) {})
             :view-fn     (:view spec)
             :on-event    (:on-event spec)
             :image       image
             :view        view0
             :tree        nil
             :locals      {}
             :synced-tx   0
             :pending     []
             :connected?  false
             :status      nil
             :last-ops    0})
    (render-and-patch!)
    :booted))

(defn commit-local!
  "Commit `datoms` locally at 0 ms latency (updating bitemporal `ec.image`,
   local `ec.dbsp`, offline WAL, and DOM), then stream binary ETF if online."
  [datoms]
  (when (and @STATE (not (empty? datoms)))
    (swap! STATE
           (fn [st]
             (let [txr (img/transact (:image st) datoms)
                   v2  (step-view-datoms (:view st) datoms)]
               (let [pend (into (:pending st) datoms)
                     cap  (or (:max-pending st) 1024)
                     p2   (if (> (count pend) cap)
                            (subvec pend (- (count pend) cap))
                            pend)]
                 (assoc st
                        :image   (:image txr)
                        :view    v2
                        :pending p2
                        :status  {:ok true :tx (:tx-id txr)})))))
    (render-and-patch!)
    (flush-pending!)
    {:ok true :tx (img/latest-tx (:image @STATE))}))

(defn set-as-of!
  "Scrub bitemporal UI state locally in WASM (nil = live head, integer = tx)."
  [tx-or-nil]
  (when @STATE
    (swap! STATE assoc-in [:locals :as-of] tx-or-nil)
    (render-and-patch!)
    {:as-of tx-or-nil}))

(defn on-dom-event!
  "WASM entrypoint invoked by `wasm_abi.js` on browser DOM interactions."
  [kind term raw-val]
  (when @STATE
    (let [st @STATE]
      (cond
        ;; Built-in bidirectional `ec.lens` putback!
        (= kind :putback)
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
                  (render-and-patch!)
                  res)))))

        ;; Built-in local 60fps bitemporal `as-of` scrubber!
        (= term "as-of")
        (let [p  (ec.str/parse-int raw-val)
              tx (when p (first p))
              lt (img/latest-tx (:image st))]
          (set-as-of! (if (or (nil? tx) (>= tx lt)) nil tx)))

        ;; App-specific pure-Enchant event handler
        (:on-event st)
        (let [eff ((:on-event st) kind term raw-val st)]
          (when (:locals eff)
            (swap! STATE update :locals merge (:locals eff)))
          (when (contains? eff :status)
            (swap! STATE assoc :status (:status eff)))
          (if (and (:datoms eff) (not (empty? (:datoms eff))))
            (commit-local! (:datoms eff))
            (render-and-patch!))
          eff)

        :else :ignored))))

(defn on-ws-bin!
  "WASM entrypoint invoked by `wasm_abi.js` on incoming binary ETF WebSocket frames."
  [etf-bytes]
  (when @STATE
    (let [msg (ec.bytes/term-decode etf-bytes)
          op  (:op msg)]
      (cond
        (= op :sync-delta)
        (let [datoms    (or (:datoms msg) [])
              server-tx (or (:tx msg) (:synced-tx @STATE))
              cur-sync  (:synced-tx @STATE)
              init-dup? (and (:init? msg) (> cur-sync 0))
              fresh?    (and (not init-dup?) (or (:ack? msg) (> server-tx cur-sync)))]
          (when fresh?
            (swap! STATE
                   (fn [st]
                     (let [apply? (and (not (empty? datoms))
                                       (> server-tx (:synced-tx st)))
                           st1    (if (not apply?)
                                    st
                                    (let [txr (img/transact (:image st) datoms)
                                          v2  (step-view-datoms (:view st) datoms)]
                                      (assoc st :image (:image txr) :view v2)))
                           p0     (:pending st1)
                           inf0   (if (:ack? msg) [] (or (:in-flight st1) []))
                           cap    (or (:max-pending st1) 1024)
                           p2     (if (> (count p0) cap) (subvec p0 (- (count p0) cap)) p0)]
                       (assoc st1
                              :synced-tx (max (:synced-tx st1) server-tx)
                              :in-flight inf0
                              :pending   p2))))
            (render-and-patch!))
          (when (and (:ack? msg) (not (empty? (:pending @STATE))))
            (flush-pending!))
          {:synced-tx server-tx :applied (if fresh? (count datoms) 0)})

        (= op :denied)
        (do
          (swap! STATE assoc :in-flight [] :status {:ok false :error (:why msg)})
          (render-and-patch!)
          (when (not (empty? (:pending @STATE)))
            (flush-pending!))
          msg)

        :else :ignored))))

(defn on-ws-state!
  "WASM entrypoint invoked by `wasm_abi.js` on WebSocket open/close."
  [connected?]
  (when @STATE
    (swap! STATE (fn [st]
                   (if connected?
                     (assoc st :connected? true)
                     ;; On disconnect, move any unacked :in-flight datoms back into :pending!
                     (let [requeued (into (vec (or (:in-flight st) [])) (:pending st))
                           cap      (or (:max-pending st) 1024)
                           p2       (if (> (count requeued) cap) (subvec requeued (- (count requeued) cap)) requeued)]
                       (assoc st :connected? false :in-flight [] :pending p2)))))
    (render-and-patch!)
    (when connected?
      (flush-pending!))
    {:connected? connected?}))

(defn inspect-state
  "Return a compact pure-Enchant summary of the browser WASM node state."
  []
  (when-let [st @STATE]
    (let [as-of-tx (get-in st [:locals :as-of])
          lt       (img/latest-tx (:image st))
          eff-tx   (if (and (some? as-of-tx) (< as-of-tx lt)) as-of-tx lt)
          eff-view (if (and (some? as-of-tx) (< as-of-tx lt))
                     (rebuild-view-as-of (:dbsp-plan st) (:image st) eff-tx)
                     (:view st))]
      {:latest-tx  lt
       :synced-tx  (:synced-tx st)
       :pending    (+ (count (:pending st)) (count (or (:in-flight st) [])))
       :connected? (:connected? st)
       :totals     (:group-totals eff-view)
       :as-of      as-of-tx
       :status     (:status st)
       :last-ops   (:last-ops st)
       :world      (img/as-of (:image st) eff-tx)})))
