(ns ^:native ui.internal.client
  (:require [ec.data.views  :as dbsp]
            [ec.data.history :as img]))

;; ============================================================================
;; ui.internal.client — Native / Android / CLI Binary-ETF Reactive Sync Peer
;;
;; 100% pure Enchant (0 lines of Rust). Connects any native `enchant-native`,
;; CLI tool, or Android (`libenchant_android.so`) process directly to an
;; `ui.render` server over RFC 6455 binary ETF WebSockets (`ec.ws/connect`)!
;; Speaks the EXACT same protocol as `enchant-browser.wasm` (`:sync-delta`,
;; `:client-sync`, `:intent`, `:denied` with deterministic rollback!).
;; ============================================================================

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

(defn- apply-frame [st msg]
  (let [op (:op msg)]
    (cond
      (= op :sync-delta)
      (let [datoms    (or (:datoms msg) [])
            server-tx (or (:tx msg) (:synced-tx st))
            img0      (:image st)
            v0        (:view st)
            [img1 v1] (if (and (not (empty? datoms))
                               (or (:ack? msg) (> server-tx (:synced-tx st))))
                        (let [txr (img/transact img0 datoms)]
                          [(:image txr) (step-view-datoms v0 datoms)])
                        [img0 v0])
            inf       (:in-flight st)
            [img2 v2] (if (and (:ack? msg) (not (empty? inf)))
                        (let [txr (img/transact img1 inf)]
                          [(:image txr) (step-view-datoms v1 inf)])
                        [img1 v1])]
        (assoc st
               :image     img2
               :view      v2
               :synced-tx (max (:synced-tx st) server-tx)
               :in-flight (if (:ack? msg) [] inf)
               :status    {:ok true :tx (max (:synced-tx st) server-tx)}))

      (= op :denied)
      (assoc st
             :in-flight []
             :status    {:ok false :error (:why msg)})

      :else st)))

(defn connect!
  "Connect a native / Android / CLI binary-ETF sync peer to `ui.render`.
   `opts`:
     :host      (default \"127.0.0.1\")
     :port      server TCP port
     :path      (default \"/__ec/ws\")
     :tenant    optional tenant string (appends `?tenant=...`)
     :dbsp-plan optional `ec.data.views` stage plan
     :store-dir optional local `ec.data.store` directory for persistent peer WAL"
  [opts]
  (let [host   (or (:host opts) "127.0.0.1")
        port   (:port opts)
        tenant (:tenant opts)
        path0  (or (:path opts) "/__ec/ws")
        path   (if (and tenant (not= tenant "") (not= tenant :default))
                 (str path0 "?tenant=" (if (keyword? tenant) (name tenant) (str tenant)))
                 path0)
        plan   (or (:dbsp-plan opts) [])
        cid    (ec.ws/connect host port path)
        img0   (if (:store-dir opts) (img/open-store-image (:store-dir opts)) (img/new-image))
        st0    {:cid       cid
                :host      host
                :port      port
                :path      path
                :image     img0
                :view      (dbsp/compile-view plan)
                :synced-tx 0
                :in-flight []
                :status    nil}
        ;; Receive initial `:init? true` binary ETF sync frame
        init-f (ec.ws/client-recv cid 2000)
        st1    (if (and (vector? init-f) (= (first init-f) :binary))
                 (apply-frame st0 (ec.data.bytes/term-decode (second init-f)))
                 st0)]
    (atom st1)))

(defn poll!
  "Receive and apply the next binary ETF delta frame from the server (within `timeout-ms`)."
  ([peer] (poll! peer 1000))
  ([peer timeout-ms]
   (let [cid (:cid @peer)
         frm (ec.ws/client-recv cid timeout-ms)]
     (if (and (vector? frm) (= (first frm) :binary))
       (let [msg (ec.data.bytes/term-decode (second frm))
             st2 (swap! peer apply-frame msg)]
         {:received (:op msg) :synced-tx (:synced-tx st2) :status (:status st2)})
       {:received :timeout}))))

(defn transact!
  "Send `datoms` over binary ETF `:client-sync` and await server ack/denial."
  ([peer datoms] (transact! peer datoms 2000))
  ([peer datoms timeout-ms]
   (let [st0   (swap! peer assoc :in-flight (vec datoms))
         frame (ec.data.bytes/term-encode {:op       :client-sync
                                      :since-tx (:synced-tx st0)
                                      :datoms   (vec datoms)})]
     (ec.ws/client-send! (:cid st0) frame :binary)
     (poll! peer timeout-ms))))

(defn intent!
  "Invoke a closed server `:intent` over binary ETF WS and await resulting broadcast/denial."
  ([peer intent-name payload] (intent! peer intent-name payload 2000))
  ([peer intent-name payload timeout-ms]
   (let [st0   @peer
         frame (ec.data.bytes/term-encode {:op       :intent
                                      :name     (if (keyword? intent-name) (name intent-name) (str intent-name))
                                      :payload  payload
                                      :since-tx (:synced-tx st0)})]
     (ec.ws/client-send! (:cid st0) frame :binary)
     (poll! peer timeout-ms))))

(defn snapshot
  "Read the peer's local materialized world + DBSP totals in O(1)."
  [peer]
  (let [st @peer]
    {:synced-tx (:synced-tx st)
     :latest-tx (img/latest-tx (:image st))
     :world     (img/current-world (:image st))
     :totals    (:group-totals (:view st))
     :status    (:status st)}))

(defn as-of
  "Time-travel query against the peer's local bitemporal `ec.data.history`."
  [peer tx-id]
  (img/as-of (:image @peer) tx-id))

(defn close!
  "Close the peer WebSocket and checkpoint local `ec.data.store` if configured."
  [peer]
  (let [st @peer]
    (ec.ws/client-close! (:cid st))
    (img/close-image! (:image st))
    :closed))
