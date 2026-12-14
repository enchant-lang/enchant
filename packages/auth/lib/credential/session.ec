; Opt-in versioned grant coordination. Existing connector/Google callers retain
; their API; new strategies keep provider renewal policy out of credential core.
(ns credential.session (:require [credential.store :as store] [ec.core.time.clock :as clock]))
(defn open [opts] opts)
(def ^:private local-locks (mapv (fn [_] (ec.system.process/lock)) (range 32)))

(defn coordinate!
  "Separate renewal and mutation locks. File-backed callers share a kernel
   lock with other processes. A process death releases the descriptor."
  [session phase f]
  (let [dir (:dir (:store session))
        digest (ec.io.crypto/sha256 (ec.data.bytes/term-encode [(:service session) (:account-id session)]))
        slot (+ (if (= phase :renew) 16 0) (mod (ec.data.bytes/at digest 0) 16))]
    (if (string? dir)
      (let [root (str dir "/.locks")
            _ (ec.io.files/mkdir-p root)
            fd (ec.io.fd/open (str root "/" (ec.io.crypto/hex-encode digest :lower) "-" (name phase)) :rw)
            until (+ (ec.core.time/monotonic-time :millisecond) 35000)]
        (try
          (loop []
            (cond
              (ec.io.fd/try-lock fd) (f)
              (>= (ec.core.time/monotonic-time :millisecond) until)
              (throw (ex-info "Credential store busy" {:error :busy}))
              :else (do (ec.system.process/sleep 10) (recur))))
          (finally (ec.io.fd/close fd))))
      (ec.system.process/with-lock (nth local-locks slot) f))))

(defn- locked [session f] (coordinate! session :update f))
(defn read [session] (store/-get (:store session) (:service session) (:account-id session)))
(defn version [session] (get (read session) :credential/version 0))
(defn replace! [session expected grant]
  (locked session (fn []
    (let [current (read session) v (get current :credential/version 0)]
      (if (not= expected v) {:error :stale-grant :version v}
        (let [next (assoc grant :credential/version (inc v))]
          (store/-put (:store session) (:service session) (:account-id session) next)
          {:ok next :version (inc v)}))))))

(defn refresh-if-current!
  "Read after entering the renewal lane. Only replace the exact grant seen
   before I/O. A concurrent disconnect or replacement always wins."
  [session refresh]
  (coordinate! session :renew
    (fn []
      (let [g (read session)]
        (cond
          (nil? g) {:error :not-connected}
          (and (contains? session :expected-id) (not= (:expected-id session) (:connection-id g)))
          {:error :stale-grant}
          :else
          (let [r (refresh g)]
            (if-not (:ok r) r
              (locked session
                (fn []
                  (if (not= g (read session)) {:error :stale-grant}
                    (do
                      (when (not= g (:ok r))
                        (store/-put (:store session) (:service session) (:account-id session) (:ok r)))
                      r)))))))))))

(defn access! [session]
  (refresh-if-current! session
    (fn [grant]
      (let [expires (:expires-at-ms grant)
            now (clock/now (get session :clock (clock/system)))
            renew! (get-in session [:strategy :renew!])]
        (cond
          (= :revoked (:state grant)) {:error :reconnect-required}
          (or (nil? expires) (< now (- expires (get session :expiry-margin-ms 30000)))) {:ok grant}
          (nil? renew!) {:error :reconnect-required}
          :else
          (let [r (renew! grant)]
            (if-let [g (:ok r)]
              {:ok (assoc g :credential/version (inc (get grant :credential/version 0)))}
              r)))))))
