(ns ^:native ec.concurrent.cluster.sync
  (:require [ec.data.views :as dg]
            [ec.data.history :as img]))

;; ============================================================================
;; ec.concurrent.cluster.sync — Local-First Isomorphic Edge/Browser <-> Native Bitemporal Sync
;;
;; 100% pure Enchant (0 lines of Rust).
;; Runs identical `ec.data.history` + fused `ec.data.views` + `ec.data.history/putback` logic
;; on both offline Edge replicas and Native `io_uring` servers, syncing ONLY
;; O(|Delta|) binary `ec.data.bytes/term-encode` bitemporal datom deltas on reconnect.
;; ============================================================================

(defn make-replica
  ([plan] (make-replica plan 4096))
  ([plan log-cap]
   (when-not (and (int? log-cap) (pos? log-cap)) (throw "invalid sync window"))
   {:id (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 16))
    :log-cap log-cap
    :state (atom {:image (img/new-image) :view (dg/compile-view plan)
                  :confirmed (img/new-image) :confirmed-view (dg/compile-view plan)
                  :pending [] :next-op 1 :accepted {} :synced-tx 0})}))

(defn- advance-view [view world datoms]
  (first
    (reduce (fn [[v w] d]
              (let [[op e a row] d
                    old (get-in w [e a])
                    v1 (if (and (= a :row) old) (first (dg/step-pipeline v old -1)) v)
                    v2 (if (and (= a :row) (= op :add)) (first (dg/step-pipeline v1 row 1)) v1)]
                [v2 (img/apply-datoms w [d])]))
            [view world] datoms)))

(defn- apply-batch [st datoms]
  (if (empty? datoms) st
    (assoc st :view (advance-view (:view st) (img/current-world (:image st)) datoms)
              :image (:image (img/transact-memory (:image st) datoms)))))

(defn- propose [state replica-id datoms]
  (if (empty? datoms) state
    (let [next-state (apply-batch state datoms)]
      (if (:serving state) next-state
        (-> next-state (update :next-op inc)
            (update :pending conj {:op [replica-id (:next-op state)] :datoms (vec datoms)}))))))

(defn apply-local! [rep datoms]
  (let [st (swap! (:state rep) propose (:id rep) datoms)]
    {:tx (img/latest-tx (:image st)) :totals (:group-totals (:view st))}))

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

(defn- cells [entries]
  (set (mapcat (fn [e] (mapv (fn [d] [(nth d 1) (nth d 2)]) (:datoms e))) entries)))

(defn- accept [st req window]
  (let [basis (:basis req)
        proposals (:proposals req)
        image (:image st)
        head (img/latest-tx image)]
    (when-not (and (= 2 (:version req)) (int? basis) (<= 0 basis) (<= basis head)
                   (vector? proposals) (= (count proposals) (count (set (mapv :op proposals)))))
      (throw "invalid sync request"))
    (let [suffix (img/history-frame image basis)
          fresh (filterv (fn [p] (not (contains? (:accepted st) (:op p)))) proposals)
          acknowledged (set (keep (fn [p] (get (:accepted st) (:op p))) proposals))
          changed (cells (filterv (fn [e] (not (contains? acknowledged (:tx e)))) (:entries suffix)))]
      (doseq [p proposals]
        (let [known (get (:accepted st) (:op p))]
          (when-not (and (vector? (:op p)) (= 2 (count (:op p))) (vector? (:datoms p))
                         (seq (:datoms p)) (or (nil? known) (= (:datoms p) (:datoms (nth (:tx-log image) (dec known))))))
            (throw "invalid or reused proposal id"))))
      (cond
        (not= (:parent req) (:parent suffix)) (assoc st :reply {:ok false :error :diverged})
        (and (> (- head basis) window) (seq fresh)) (assoc st :reply {:ok false :error :stale-proposal :head head})
        (some #(contains? changed %) (cells fresh)) (assoc st :reply {:ok false :error :write-conflict :head head})
        :else
        (let [s2 (reduce (fn [s p]
                           (let [n (apply-batch s (:datoms p))]
                             (assoc-in n [:accepted (:op p)] (img/latest-tx (:image n)))))
                         st fresh)]
          (assoc s2 :reply {:ok true :frame (img/history-frame (:image s2) basis)
                            :recv-datoms (count (mapcat :datoms (filterv #(not (contains? acknowledged (:tx %))) (:entries suffix))))}))))))

(defn- accept-wire [st req window]
  (if (contains? req :version) (accept st req window)
    (let [basis (:since-tx req) datoms (:datoms req)]
      (when-not (and (int? basis) (<= 0 basis (img/latest-tx (:image st))) (vector? datoms))
        (throw "invalid legacy projection request"))
      (let [missing (img/deltas-since (:image st) basis)
            next (apply-batch st datoms)]
        (assoc next :reply {:server-tx (img/latest-tx (:image next)) :missing missing})))))


(defn mount-sync-server!
  ([rep] (mount-sync-server! rep {}))
  ([rep opts]
   (let [host (or (:host opts) "127.0.0.1")
         srv (ec.http/serve! host (or (:port opts) 0)
               (fn [conn]
                 (if (and (= "POST" (:method conn)) (= "/sync" (:path conn)))
                   (try
                     (let [req (ec.data.bytes/term-decode (ec.io.crypto/b64-decode (:body conn)))
                           st (swap! (:state rep) accept-wire req (:log-cap rep))
                           reply (:reply st)]
                       {:status (if (= false (:ok reply)) 409 200)
                        :resp-body (ec.io.crypto/b64-encode (ec.data.bytes/term-encode reply))})
                     (catch _ {:status 400 :resp-body "invalid sync request"}))
                   {:status 404 :resp-body "not found"})))]
     (swap! (:state rep) assoc :serving true :pending [])
     {:server srv :port (:port srv) :reactor (:reactor srv) :url (str "http://" host ":" (:port srv))})))

(defn- install-reply [cur req frame]
  (let [base (:confirmed cur)
          next-image (:image (img/apply-history base frame))
          fresh (filterv (fn [e] (> (:tx e) (img/latest-tx base))) (:entries frame))
          view (advance-view (:confirmed-view cur) (img/current-world base) (mapcat :datoms fresh))
          sent (set (mapv :op (:proposals req)))
          pending (filterv #(not (contains? sent (:op %))) (:pending cur))
          confirmed (assoc cur :confirmed next-image :confirmed-view view :view view :image next-image
                               :synced-tx (img/latest-tx next-image) :pending pending)]
      (reduce (fn [s p] (apply-batch s (:datoms p))) confirmed pending)))

(defn- exchange [url req]
  (let [wire (ec.io.crypto/b64-encode (ec.data.bytes/term-encode req))
        resp (ec.http/request {:method "POST" :url (str url "/sync") :body wire})]
    (if (contains? #{200 409} (:status resp))
      (assoc (ec.data.bytes/term-decode (ec.io.crypto/b64-decode (:body resp))) :wire-bytes (count wire))
      {:ok false :status (:status resp)})))

(defn- proposal-request [snap proposals]
  (let [base (:confirmed snap)]
    {:version 2 :basis (img/latest-tx base) :parent (:id (peek (:tx-log base))) :proposals proposals}))

(defn sync-now! [rep url]
  (let [snap @(:state rep)
        req (proposal-request snap (:pending snap))
        reply (exchange url req)]
    (if (:ok reply)
      (let [st (swap! (:state rep) install-reply req (:frame reply))]
        {:ok true :synced-tx (:synced-tx st) :sent-datoms (count (mapcat :datoms (:proposals req)))
         :recv-datoms (:recv-datoms reply) :wire-bytes (:wire-bytes reply)})
      reply)))

(defn review-conflict [rep url]
  (let [snap @(:state rep)
        reply (exchange url (proposal-request snap []))]
    (if (:ok reply)
      (let [server (:image (img/apply-history (:confirmed snap) (:frame reply)))]
        {:ok true :pending (:pending snap) :basis (:synced-tx snap)
         :frame (:frame reply) :world (img/current-world server)})
      reply)))

(defn resolve-conflict!
  "Replace the reviewed pending proposals, including an empty selection to
   accept the server. A newer local edit requires another review."
  [rep review batches]
  (let [state (:state rep) before @state]
    (if (and (:ok review) (= (:pending before) (:pending review)) (= (:synced-tx before) (:basis review)))
      (let [clean (install-reply before {:proposals (:pending review)} (:frame review))
            next (reduce (fn [s ds] (propose s (:id rep) ds)) clean batches)]
        (if (= before (first (swap-vals! state (fn [current] (if (= current before) next current))))) {:ok true :basis (:synced-tx next)}
          {:ok false :error :stale-review}))
      {:ok false :error :stale-review})))

(defn stop-sync-server! [sync-srv]
  (ec.http/stop! (:id (:server sync-srv)))
  :stopped)

(defn serve-history
  "Handle a read-only history POST for the stream selected by the application."
  [im body]
  (try
    (let [coordinate (ec.data.bytes/term-decode (ec.io.crypto/b64-decode body))
          frame (img/history-frame im (:basis coordinate))]
      (if (= (:parent coordinate) (:parent frame))
        {:status 200 :resp-body (ec.io.crypto/b64-encode (ec.data.bytes/term-encode frame))}
        {:status 409 :resp-body "divergent image history"}))
    (catch _ {:status 400 :resp-body "unknown history basis"})))

(defn fetch-history
  "Advance an immutable or durable replica from an application's history endpoint."
  [im url]
  (let [coordinate (select-keys (img/history-frame im (img/latest-tx im)) [:basis :parent])
        resp (ec.http/request {:method "POST" :url url
                               :body (ec.io.crypto/b64-encode (ec.data.bytes/term-encode coordinate))})]
    (if (= 200 (:status resp))
      (img/apply-encoded-deltas im (ec.io.crypto/b64-decode (:body resp)))
      {:error :history-unavailable :status (:status resp) :image im})))
