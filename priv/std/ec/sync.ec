(ns ^:native ec.sync
  (:require [ec.dbsp-graph :as dg]
            [ec.image :as img]))

;; ============================================================================
;; ec.sync — Local-First Isomorphic Edge/Browser <-> Native Bitemporal Sync
;;
;; 100% pure Enchant (0 lines of Rust).
;; Runs identical `ec.image` + fused `ec.dbsp-graph` + `ec.image/putback` logic
;; on both offline Edge replicas and Native `io_uring` servers, syncing ONLY
;; O(|Delta|) binary `ec.bytes/term-encode` bitemporal datom deltas on reconnect.
;; ============================================================================

(defn make-replica
  "Create a local-first replica holding a bitemporal `ec.image`, fused
   `ec.dbsp-graph` view, bounded delta log, and last-synced server cursor."
  ([plan-stages] (make-replica plan-stages 4096))
  ([plan-stages log-cap]
   {:state   (atom {:image     (img/new-image)
                    :view      (dg/compile-view plan-stages)
                    :log       []
                    :synced-tx 0})
    :log-cap log-cap}))

(defn- apply-datoms-pure [st datoms log-cap]
  (if (empty? datoms)
    st
    (let [txr (img/transact (:image st) datoms)
          v2  (reduce (fn [v d]
                        (let [op   (first d)
                              attr (nth d 2)
                              val  (nth d 3)]
                          (if (= attr :row)
                            (first (dg/step-delta v val (if (= op :add) 1 -1)))
                            v)))
                      (:view st)
                      datoms)
          lg  (:log st)
          ent {:tx (:tx-id txr) :datoms datoms}
          lg2 (if (< (count lg) log-cap)
                (conj lg ent)
                (conj (subvec lg 1) ent))]
      (assoc st :image (:image txr) :view v2 :log lg2))))

(defn apply-local!
  "Apply `datoms` locally at 0 ms latency in a single linearizable CAS `swap!`."
  [rep datoms]
  (let [cap (:log-cap rep)
        st2 (swap! (:state rep) apply-datoms-pure datoms cap)]
    {:tx     (- (:next-tx (:image st2)) 1)
     :totals (:group-totals (:view st2))}))

(defn apply-putback-local!
  "Validate and apply a local editable lens putback at 0 ms offline latency."
  [rep projected new-val]
  (let [pb (img/putback projected new-val)]
    (if (not (:ok pb))
      {:ok false :error :invariant-violation}
      (let [r (apply-local! rep (:tx pb))]
        {:ok true :tx (:tx r) :datoms (:tx pb)}))))

(defn snapshot
  "Return the current bitemporal world, DBSP materialized totals, and tx cursor."
  [rep]
  (let [st @(:state rep)]
    {:tx        (- (:next-tx (:image st)) 1)
     :synced-tx (:synced-tx st)
     :totals    (:group-totals (:view st))
     :world     (img/as-of (:image st) (:next-tx (:image st)))}))

(defn mount-sync-server!
  "Mount an `io_uring`-backed HTTP `/sync` server over `server-rep` accepting
   binary `term-encode` bitemporal datom deltas."
  ([server-rep] (mount-sync-server! server-rep {}))
  ([server-rep opts]
   (let [host (or (:host opts) "127.0.0.1")
         port (or (:port opts) 0)
         cap  (:log-cap server-rep)
         srv  (ec.http/serve!
                host
                port
                (fn [conn]
                  (if (and (= (:method conn) "POST") (= (:path conn) "/sync"))
                    (let [req          (ec.bytes/term-decode (ec.crypto/b64-decode (:body conn)))
                          client-since (:since-tx req)
                          client-ops   (:datoms req)
                          ;; Capture missing server datoms + merge client datoms in 1 atomic CAS swap!
                          st-after     (swap! (:state server-rep)
                                              (fn [st]
                                                (let [missing (vec (mapcat :datoms
                                                                           (filter (fn [e] (> (:tx e) client-since))
                                                                                   (:log st))))
                                                      st2     (apply-datoms-pure st client-ops cap)
                                                      ntx     (- (:next-tx (:image st2)) 1)]
                                                  (assoc st2 :last-reply {:server-tx ntx :missing missing}))))
                          resp-bin     (ec.crypto/b64-encode (ec.bytes/term-encode (:last-reply st-after)))]
                      {:status 200 :resp-body resp-bin})
                    {:status 404 :resp-body "not found"})))]
     {:server  srv
      :port    (:port srv)
      :reactor (:reactor srv)
      :url     (str "http://" host ":" (:port srv))})))

(defn sync-now!
  "Stream ONLY unsynced local datoms (`tx > :synced-tx`) from `edge-rep` to
   `server-url/sync` over binary `term-encode`, merge server's missing datoms,
   and advance `:synced-tx` atomically."
  [edge-rep server-url]
  (let [st        @(:state edge-rep)
        since     (:synced-tx st)
        pending   (vec (mapcat :datoms
                               (filter (fn [e] (> (:tx e) since))
                                       (:log st))))
        wire-req  (ec.crypto/b64-encode
                    (ec.bytes/term-encode {:since-tx since :datoms pending}))
        resp      (ec.http/request {:method "POST"
                                    :url    (str server-url "/sync")
                                    :body   wire-req})
        decoded   (ec.bytes/term-decode (ec.crypto/b64-decode (:body resp)))
        missing   (:missing decoded)
        srv-tx    (:server-tx decoded)
        cap       (:log-cap edge-rep)]
    (swap! (:state edge-rep)
           (fn [cur]
             (let [c2  (apply-datoms-pure cur missing cap)
                   lg  (:log c2)
                   lg2 (if (> (count lg) cap) (subvec lg 1) lg)]
               (assoc c2 :log lg2 :synced-tx srv-tx))))
    {:ok            (= (:status resp) 200)
     :sent-datoms   (count pending)
     :recv-datoms   (count missing)
     :wire-bytes    (count wire-req)
     :synced-tx     srv-tx}))

(defn stop-sync-server! [sync-srv]
  (ec.http/stop! (:id (:server sync-srv)))
  :stopped)
