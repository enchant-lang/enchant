(ns ^:native datom.replica.raft.net
  "Milestone 20: Live Networked Raft Server & HMAC-Authenticated Framed TCP/Unix Transport.

   Connects the pure + durable `datom.replica.raft` state machine to real sockets:
     - Every wire frame is base64-encoded canonical EDN signed with HMAC-SHA256
       (verified in constant time via `ec.io.crypto/ct-eq`) and decoded strictly
       through `datom.codec.safe-edn/decode` (blocking reader-eval & oversized frames).
     - Each node runs one serialized owner fiber backed by a durable Datom store
       (`raft/save-state!` + `raft/apply-committed!`), plus non-blocking peer
       delivery fibers so a dead or partitioned peer never stalls the owner.
     - Supports live leader election, proposal commit, crash/stop & failover,
       snapshot installation (`:install-snapshot`), and dynamic single-server
       membership changes (`add-member!`, `remove-member!`)."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.replica.raft :as raft]))

(def max-frame-bytes 1048576) ;; 1 MiB per RPC frame

(defn- unwrap-ok [res label]
  (if (and (tuple? res) (= :ok (elem res 0)))
    (elem res 1)
    (throw (ex-info (str label " failed: " (pr-str res))
                    {:kind :net-error :op label :result res}))))

;; ── Authenticated wire framing ──────────────────────────────────────────────

(defn encode-frame
  "Encode an RPC map `msg` into a single newline-terminated HMAC-SHA256
   authenticated wire frame."
  [secret msg]
  (let [edn-s (safe-edn/encode msg {:max-depth 64})
        b64 (ec.io.crypto/b64-encode edn-s)
        mac (ec.io.crypto/hex-encode (ec.io.crypto/hmac-sha256 secret b64) :lower)
        line (str "RAFT1:" mac ":" b64 "\n")]
    (when (> (ec.data.bytes/size line) max-frame-bytes)
      (throw (ex-info "Raft RPC frame exceeds size limit"
                      {:kind :frame-too-large :bytes (ec.data.bytes/size line)})))
    line))

(defn decode-frame
  "Verify HMAC-SHA256 in constant time and safely decode a wire frame via
   `datom.codec.safe-edn/decode`. Fails closed on any forgery or malformed frame."
  [secret raw]
  (let [s (str/trim (if (string? raw) raw (ec.str/from-unicode raw)))]
    (when (> (ec.data.bytes/size s) max-frame-bytes)
      (throw (ex-info "Incoming Raft frame too large" {:kind :frame-too-large})))
    (let [parts (str/split s #":" 3)]
      (when-not (and (= 3 (count parts)) (= "RAFT1" (nth parts 0)))
        (throw (ex-info "Invalid Raft wire frame header" {:kind :invalid-frame})))
      (let [mac (nth parts 1)
            b64 (nth parts 2)
            expected (ec.io.crypto/hex-encode (ec.io.crypto/hmac-sha256 secret b64) :lower)]
        (when-not (ec.io.crypto/ct-eq mac expected)
          (throw (ex-info "Raft wire frame HMAC authentication failed" {:kind :auth-failed})))
        (let [decoded-bytes (ec.io.crypto/b64-decode b64)
              edn-s (if (string? decoded-bytes) decoded-bytes (ec.str/from-unicode decoded-bytes))]
          (safe-edn/decode edn-s {:max-bytes max-frame-bytes :max-depth 64}))))))

;; ── Socket delivery ─────────────────────────────────────────────────────────

(defn- send-rpc-once! [endpoint secret msg timeout-ms]
  (let [sock (cond
               (:unix endpoint)
               (unwrap-ok (ec.io.net/connect-unix (:unix endpoint) :line) :connect-unix)
               (:port endpoint)
               (unwrap-ok (ec.io.net/connect-tcp (or (:host endpoint) "127.0.0.1")
                                                 (:port endpoint) :line timeout-ms)
                          :connect-tcp)
               :else
               (throw (ex-info "Invalid peer endpoint" {:endpoint endpoint})))]
    (try
      (let [frame (encode-frame secret msg)]
        (when (not= :ok (ec.io.net/send sock frame))
          (throw (ex-info "Raft socket send failed" {:kind :send-failed})))
        :sent)
      (finally
        (try (ec.io.net/close sock) (catch _ nil))))))

(defn- dispatch-emits! [peers-atom secret emits timeout-ms]
  (let [peer-map @peers-atom]
    (doseq [{:keys [to msg]} emits]
      (when-let [ep (get peer-map to)]
        (spawn (fn []
                 (try
                   (send-rpc-once! ep secret msg timeout-ms)
                   (catch _ nil))))))))

;; ── Live Raft node fiber ────────────────────────────────────────────────────

(defn start-node!
  "Start a live networked Raft node backed by Datom connection `conn`.
   `cfg` keys:
     :id          node keyword (e.g. :n1)
     :members     initial member keywords vector (e.g. [:n1 :n2 :n3])
     :peers       map `{peer-id {:host \"127.0.0.1\" :port p}}` or `{peer-id {:unix path}}`
     :secret      shared cluster HMAC secret string
     :bind        `{:host \"127.0.0.1\" :port 0}` or `{:unix \"/tmp/n1.sock\"}`
     :apply-fn    `(fn [db entry] tx-data)` called on newly committed entries
     :timeout-ms  peer socket connect/recv timeout (default 1500)"
  [conn cfg]
  (let [id (:id cfg)
        members (:members cfg)
        secret (:secret cfg)
        apply-fn (or (:apply-fn cfg) (fn [_ _] []))
        timeout-ms (or (:timeout-ms cfg) 1500)
        peers-atom (atom (or (:peers cfg) {}))
        stopped (atom false)
        bind (:bind cfg)
        listener (if (:unix bind)
                   (unwrap-ok (ec.io.net/listen-unix (:unix bind) :line) :listen-unix)
                   (unwrap-ok (ec.io.net/listen-tcp (or (:host bind) "127.0.0.1")
                                                    (or (:port bind) 0) :line)
                              :listen-tcp))
        bound-port (when-not (:unix bind)
                     (let [p (ec.io.net/port listener)]
                       (if (tuple? p) (elem p 1) p)))
        endpoint (if (:unix bind)
                   {:unix (:unix bind)}
                   {:host (or (:host bind) "127.0.0.1") :port bound-port})
        st0 (raft/load-state (d/db conn) id members)
        owner-pid
        (spawn
          (fn []
            (letfn [(persist-and-apply! [prev next-st]
                      (let [changed? (or (not= (:term prev) (:term next-st))
                                         (not= (:voted-for prev) (:voted-for next-st))
                                         (not= (:log prev) (:log next-st))
                                         (not= (:commit-index prev) (:commit-index next-st))
                                         (not= (:snapshot-index prev) (:snapshot-index next-st)))
                            applied (if (> (:commit-index next-st) (:last-applied next-st))
                                      (raft/apply-committed! conn next-st apply-fn)
                                      (do (when changed? (raft/save-state! conn next-st))
                                          next-st))]
                        applied))]
              (loop [st st0]
                (receive
                  [:stop reply-to ref]
                  (do
                    (reset! stopped true)
                    (try (ec.io.net/close listener) (catch _ nil))
                    (ec.system.process/send reply-to [:raft-reply ref :stopped]))

                  [:status reply-to ref]
                  (do
                    (ec.system.process/send
                      reply-to
                      [:raft-reply ref {:id (:id st)
                                        :role (:role st)
                                        :term (:term st)
                                        :leader-id (:leader-id st)
                                        :members (:members st)
                                        :commit-index (:commit-index st)
                                        :last-applied (:last-applied st)
                                        :snapshot-index (:snapshot-index st)
                                        :snapshot-data (:snapshot-data st)
                                        :log-len (count (:log st))
                                        :endpoint endpoint}])
                    (recur st))

                  [:set-peers new-peers reply-to ref]
                  (do
                    (swap! peers-atom merge new-peers)
                    (ec.system.process/send reply-to [:raft-reply ref :ok])
                    (recur st))

                  [:elect reply-to ref]
                  (let [r (raft/start-election st)
                        st2 (persist-and-apply! st (:state r))]
                    (dispatch-emits! peers-atom secret (:emit r) timeout-ms)
                    (ec.system.process/send reply-to [:raft-reply ref {:term (:term st2) :role (:role st2)}])
                    (recur st2))

                  [:heartbeat reply-to ref]
                  (let [r (raft/heartbeat st)]
                    (dispatch-emits! peers-atom secret (:emit r) timeout-ms)
                    (ec.system.process/send reply-to [:raft-reply ref :ok])
                    (recur st))

                  [:propose cmd-id entry reply-to ref]
                  (let [r (raft/propose st cmd-id entry)]
                    (if (:refused r)
                      (do
                        (ec.system.process/send reply-to [:raft-reply ref {:ok? false :refused (:refused r) :leader-hint (:leader-hint r)}])
                        (recur st))
                      (let [st2 (persist-and-apply! st (:state r))]
                        (dispatch-emits! peers-atom secret (:emit r) timeout-ms)
                        (ec.system.process/send reply-to [:raft-reply ref {:ok? true :entry (:entry r) :commit-index (:commit-index st2)}])
                        (recur st2))))

                  [:membership op member-id cmd-id reply-to ref]
                  (let [r (raft/propose-membership st op member-id cmd-id)]
                    (if (:refused r)
                      (do
                        (ec.system.process/send reply-to [:raft-reply ref {:ok? false :refused (:refused r) :leader-hint (:leader-hint r)}])
                        (recur st))
                      (let [st2 (persist-and-apply! st (:state r))]
                        (dispatch-emits! peers-atom secret (:emit r) timeout-ms)
                        (ec.system.process/send reply-to [:raft-reply ref {:ok? true :entry (:entry r)}])
                        (recur st2))))

                  [:compact through-index snap-data reply-to ref]
                  (let [st2 (raft/compact-log st through-index snap-data)]
                    (raft/save-state! conn st2)
                    (ec.system.process/send reply-to [:raft-reply ref {:snapshot-index (:snapshot-index st2)
                                                                       :log-len (count (:log st2))}])
                    (recur st2))

                  [:rpc msg]
                  (let [r (raft/step st msg)
                        st2 (persist-and-apply! st (:state r))]
                    (dispatch-emits! peers-atom secret (:emit r) timeout-ms)
                    (recur st2)))))))
        ;; Accept loop fiber: validates HMAC + safe-edn on every incoming socket frame
        _accept-pid
        (spawn
          (fn []
            (loop []
              (when-not @stopped
                (let [acc (try (ec.io.net/accept listener) (catch _ :closed))]
                  (if (and (tuple? acc) (= :ok (elem acc 0)))
                    (let [sock (elem acc 1)]
                      (spawn (fn []
                               (try
                                 (let [raw-res (ec.io.net/recv sock 0 timeout-ms)]
                                   (when (and (tuple? raw-res) (= :ok (elem raw-res 0)))
                                     (let [msg (decode-frame secret (elem raw-res 1))]
                                       (ec.system.process/send owner-pid [:rpc msg]))))
                                 (catch _ nil)
                                 (finally
                                   (try (ec.io.net/close sock) (catch _ nil))))))
                      (recur))
                    nil))))))]
    {:id id
     :conn conn
     :owner owner-pid
     :listener listener
     :endpoint endpoint
     :peers peers-atom
     :secret secret
     :stopped stopped}))

(defn- call-owner [node msg-fn timeout-ms]
  (let [me (ec.system.process/self)
        ref (ec.sys/unique-id)]
    (ec.system.process/send (:owner node) (msg-fn me ref))
    (receive
      [:raft-reply r val] (when (= r ref) val)
      (after timeout-ms
        (throw (ex-info "Raft node owner call timed out"
                        {:kind :raft-timeout :node (:id node)}))))))

(defn status [node]
  (call-owner node (fn [me ref] [:status me ref]) 5000))

(defn set-peers! [node peer-map]
  (call-owner node (fn [me ref] [:set-peers peer-map me ref]) 5000))

(defn elect! [node]
  (call-owner node (fn [me ref] [:elect me ref]) 5000))

(defn heartbeat! [node]
  (call-owner node (fn [me ref] [:heartbeat me ref]) 5000))

(defn propose! [node cmd-id entry]
  (call-owner node (fn [me ref] [:propose cmd-id entry me ref]) 5000))

(defn add-member! [node member-id cmd-id]
  (call-owner node (fn [me ref] [:membership :add-member member-id cmd-id me ref]) 5000))

(defn remove-member! [node member-id cmd-id]
  (call-owner node (fn [me ref] [:membership :remove-member member-id cmd-id me ref]) 5000))

(defn compact! [node through-index snap-data]
  (call-owner node (fn [me ref] [:compact through-index snap-data me ref]) 5000))

(defn stop-node! [node]
  (when-not @(:stopped node)
    (try
      (call-owner node (fn [me ref] [:stop me ref]) 3000)
      (catch _
        (reset! (:stopped node) true)
        (try (ec.io.net/close (:listener node)) (catch _ nil))))))
