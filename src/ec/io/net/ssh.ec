;; src/ec/io/net/ssh.ec — Pure Enchant SSHv2 Client (RFC 4253 / 4252 / 4254)
;;
;; Algorithms (modern OpenSSH profile):
;;   * KEX:        curve25519-sha256
;;   * Host key:   ssh-ed25519 (with SHA-256 fingerprint pinning)
;;   * Cipher/MAC: chacha20-poly1305@openssh.com (AEAD)
;;   * Auth:       publickey (ssh-ed25519, OpenSSH `openssh-key-v1` private keys)
;;   * Channels:   session (exec + pty-req), direct-tcpip (local port forwarding)
;;
;; Uses only minimal constant-time crypto primitives from `ec.io.crypto/*`
;; (x25519, ed25519, sha256, openssh-aead, rand-bytes) and `ec.io.net/*`.
;; Exposes OTP-compatible `:ssh` / `:ssh_connection` adapters so `ph.pipe` and
;; `ph.link` run unmodified on `enchant-native` (desktop & Android).

(ns ^:native ec.io.net.ssh)

;; ── Wire encoding / decoding helpers ────────────────────────────────────────

(defn- bsize [b] (ec.str/byte-size b))
(defn- bpart [b off len]
  (if (<= len 0)
    (ec.data.bytes/from-iolist (list))
    (ec.data.bytes/part b off len)))
(defn- bat [b off] (ec.data.bytes/at b off))
(defn- cat-bytes [& parts] (ec.data.bytes/from-iolist (apply list parts)))

(defn- u32-be [n]
  (ec.data.bytes/from-iolist
    (list (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right n 24) 255)
          (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right n 16) 255)
          (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right n 8) 255)
          (ec.lang.numbers/bit-and n 255))))

(defn- read-u32 [b off]
  (ec.lang.numbers/bit-or
    (ec.lang.numbers/shift-left (bat b off) 24)
    (ec.lang.numbers/bit-or
      (ec.lang.numbers/shift-left (bat b (+ off 1)) 16)
      (ec.lang.numbers/bit-or
        (ec.lang.numbers/shift-left (bat b (+ off 2)) 8)
        (bat b (+ off 3))))))

(defn- ssh-str [b]
  (let [raw (if (string? b) (cat-bytes b) b)]
    (cat-bytes (u32-be (bsize raw)) raw)))

(defn- read-ssh-str [b off]
  (let [n (read-u32 b off)
        start (+ off 4)]
    [(bpart b start n) (+ start n)]))

(defn- ssh-mpint [raw]
  ;; RFC 4251 §5: strip leading zero bytes; prepend 0x00 if MSB >= 0x80
  (let [n (bsize raw)
        first-nz (loop [i 0]
                   (if (or (>= i n) (not= 0 (bat raw i)))
                     i
                     (recur (+ i 1))))]
    (if (>= first-nz n)
      (u32-be 0)
      (let [trimmed (bpart raw first-nz (- n first-nz))
            b0 (bat trimmed 0)]
        (if (>= b0 128)
          (ssh-str (cat-bytes (list 0) trimmed))
          (ssh-str trimmed))))))

(defn- strip-b64-pad [s]
  (loop [cur s]
    (let [n (count cur)]
      (if (and (> n 0) (= "=" (subs cur (- n 1) n)))
        (recur (subs cur 0 (- n 1)))
        cur))))

(defn to-str [x]
  (cond
    (nil? x) ""
    (or (list? x) (vector? x) (seq? x)) (ec.str/from-unicode x)
    :else (str x)))

(defn host-fingerprint
  "Compute OpenSSH `SHA256:<base64-no-pad>` fingerprint of a host key blob."
  [host-key-blob]
  (str "SHA256:" (strip-b64-pad (ec.io.crypto/b64-encode (ec.io.crypto/sha256 host-key-blob)))))

;; ── OpenSSH `openssh-key-v1` Ed25519 private key parser ─────────────────────

(defn parse-openssh-ed25519
  "Parse an unencrypted OpenSSH Ed25519 private key PEM string into
   {:pub pub32 :seed seed32 :blob pub-blob}."
  [pem-text]
  (let [lines (ec.str/split (ec.str/replace pem-text "\r" "") "\n")
        body-lines (filter (fn [l]
                             (let [t (ec.str/trim l)]
                               (and (not= t "")
                                    (not (ec.str/starts-with? t "-----")))))
                           lines)
        b64 (join "" body-lines)
        raw (ec.io.crypto/b64-decode b64)
        magic-len 15]
    (when (< (bsize raw) 32)
      (throw (ex-info "ssh: truncated openssh private key" {})))
    (let [[cipher off1] (read-ssh-str raw magic-len)
          [_kdf off2] (read-ssh-str raw off1)
          [_kdfopts off3] (read-ssh-str raw off2)
          _nkeys (read-u32 raw off3)
          [pub-blob off4] (read-ssh-str raw (+ off3 4))
          [priv-sec _off5] (read-ssh-str raw off4)]
      (when (not= "none" (to-str cipher))
        (throw (ex-info (str "ssh: encrypted private keys not supported (cipher=" (to-str cipher) ")") {})))
      (let [c1 (read-u32 priv-sec 0)
            c2 (read-u32 priv-sec 4)]
        (when (not= c1 c2)
          (throw (ex-info "ssh: private key checkint mismatch" {})))
        (let [[ktype p1] (read-ssh-str priv-sec 8)
              [pub32 p2] (read-ssh-str priv-sec p1)
              [priv64 _p3] (read-ssh-str priv-sec p2)]
          (when (not= "ssh-ed25519" (to-str ktype))
            (throw (ex-info (str "ssh: unsupported key type: " (to-str ktype)) {})))
          {:pub pub32
           :seed (bpart priv64 0 32)
           :blob pub-blob})))))

(defn- load-user-ed25519 [user-dir]
  (let [dir (ec.io.fs/expand-path (or user-dir "~/.ssh"))
        p (str dir "/id_ed25519")]
    (when-not (ec.io.fs/exists? p)
      (throw (ex-info (str "ssh: key not found: " p) {:path p})))
    (parse-openssh-ed25519 (ec.io.fs/read p))))

;; ── Exact TCP byte reader & banner exchange ─────────────────────────────────

(defn- recv-exact [sock n timeout-ms]
  (if (<= n 0)
    (cat-bytes)
    (loop [acc (list) got 0]
      (let [need (- n got)
            r (ec.io.net/recv sock need timeout-ms)]
        (if (= :ok (elem r 0))
          (let [chunk (elem r 1)
                clen (bsize chunk)
                ngot (+ got clen)
                nacc (conj acc chunk)]
            (if (>= ngot n)
              (ec.data.bytes/from-iolist (reverse nacc))
              (recur nacc ngot)))
          (throw (ex-info (str "ssh: recv failed: " (pr-str (elem r 1))) {:reason (elem r 1)})))))))

(defn- recv-line [sock timeout-ms]
  (loop [bytes (list)]
    (let [b1 (recv-exact sock 1 timeout-ms)
          c (bat b1 0)]
      (if (= c 10)
        (let [line-bytes (ec.data.bytes/from-iolist (reverse bytes))
              n (bsize line-bytes)]
          (if (and (> n 0) (= 13 (bat line-bytes (- n 1))))
            (to-str (bpart line-bytes 0 (- n 1)))
            (to-str line-bytes)))
        (recur (conj bytes c))))))

(defn- exchange-banners [sock timeout-ms]
  (let [v-c "SSH-2.0-EnchantNative_0.1"]
    (ec.io.net/send sock (cat-bytes v-c "\r\n"))
    (loop [tries 0]
      (when (> tries 32)
        (throw (ex-info "ssh: server did not send SSH-2.0 banner" {})))
      (let [line (recv-line sock timeout-ms)]
        (if (ec.str/starts-with? line "SSH-")
          [v-c line]
          (recur (+ tries 1)))))))

;; ── SSH Binary Packet Layer (Cleartext + chacha20-poly1305@openssh.com) ─────

(defn- wrap-seq [n] (ec.lang.numbers/bit-and (+ n 1) 4294967295))

(defn- send-pkt! [sock st-atom payload]
  (let [st @st-atom
        seqno (:send-seq st)
        key (:c2s-key st)
        plen (bsize payload)
        rem-len (if key (rem (+ 1 plen) 8) (rem (+ 5 plen) 8))
        pad0 (- 8 rem-len)
        pad-len (if (< pad0 4) (+ pad0 8) pad0)
        pad (ec.io.crypto/rand-bytes pad-len)
        pkt-len (+ 1 plen pad-len)
        plain-pkt (cat-bytes (u32-be pkt-len) (list pad-len) payload pad)
        wire (if key
               (ec.io.crypto/openssh-aead-encrypt key seqno plain-pkt)
               plain-pkt)
        r (ec.io.net/send sock wire)]
    (when (and (tuple? r) (= :error (elem r 0)))
      (throw (ex-info (str "ssh: send failed: " (pr-str (elem r 1))) {:reason (elem r 1)})))
    (swap! st-atom assoc :send-seq (wrap-seq seqno))
    :ok))

(defn- recv-pkt! [sock st-atom timeout-ms]
  (let [st @st-atom
        seqno (:recv-seq st)
        key (:s2c-key st)]
    (if key
      (let [enc-len (recv-exact sock 4 timeout-ms)
            pkt-len (ec.io.crypto/openssh-aead-decrypt-len key seqno enc-len)]
        (when (or (< pkt-len 4) (> pkt-len 262144))
          (throw (ex-info (str "ssh: invalid encrypted packet length: " pkt-len) {})))
        (let [enc-body (recv-exact sock pkt-len timeout-ms)
              tag (recv-exact sock 16 timeout-ms)
              dec (ec.io.crypto/openssh-aead-decrypt key seqno enc-len enc-body tag)]
          (when (not= :ok (elem dec 0))
            (throw (ex-info (str "ssh: " (elem dec 1)) {})))
          (let [body (elem dec 1)
                pad-len (bat body 0)
                payload (bpart body 1 (- pkt-len 1 pad-len))]
            (swap! st-atom assoc :recv-seq (wrap-seq seqno))
            payload)))
      (let [len-b (recv-exact sock 4 timeout-ms)
            pkt-len (read-u32 len-b 0)]
        (when (or (< pkt-len 4) (> pkt-len 262144))
          (throw (ex-info (str "ssh: invalid packet length: " pkt-len) {})))
        (let [body (recv-exact sock pkt-len timeout-ms)
              pad-len (bat body 0)
              payload (bpart body 1 (- pkt-len 1 pad-len))]
          (swap! st-atom assoc :recv-seq (wrap-seq seqno))
          payload)))))

(defn- recv-non-ignore! [sock st-atom timeout-ms]
  (loop []
    (let [p (recv-pkt! sock st-atom timeout-ms)
          t (bat p 0)]
      (cond
        (or (= t 2) (= t 4) (= t 7)) (recur)
        (= t 1)
        (let [[desc _] (read-ssh-str p 5)]
          (throw (ex-info (str "ssh: server disconnected: " (to-str desc)) {})))
        :else [t p]))))

;; ── RFC 4253 Key Exchange (curve25519-sha256 + ssh-ed25519) ─────────────────

(defn- build-kexinit []
  (cat-bytes
    (list 20)
    (ec.io.crypto/rand-bytes 16)
    (ssh-str "curve25519-sha256,curve25519-sha256@libssh.org")
    (ssh-str "ssh-ed25519")
    (ssh-str "chacha20-poly1305@openssh.com")
    (ssh-str "chacha20-poly1305@openssh.com")
    (ssh-str "hmac-sha2-256")
    (ssh-str "hmac-sha2-256")
    (ssh-str "none")
    (ssh-str "none")
    (ssh-str "")
    (ssh-str "")
    (list 0)
    (u32-be 0)))

(defn- derive-key [k-mpint h letter-byte session-id need-len]
  (let [k1 (ec.io.crypto/sha256 (cat-bytes k-mpint h (list letter-byte) session-id))]
    (if (<= need-len 32)
      (bpart k1 0 need-len)
      (let [k2 (ec.io.crypto/sha256 (cat-bytes k-mpint h k1))]
        (bpart (cat-bytes k1 k2) 0 need-len)))))

(defn- verify-host-key! [host k-s sig-blob h opts]
  (let [[ktype off1] (read-ssh-str k-s 0)
        [host-pub32 _] (read-ssh-str k-s off1)
        [stype soff1] (read-ssh-str sig-blob 0)
        [sig64 _] (read-ssh-str sig-blob soff1)]
    (when (not= "ssh-ed25519" (to-str ktype))
      (throw (ex-info (str "ssh: unexpected host key type: " (to-str ktype)) {})))
    (when (not= "ssh-ed25519" (to-str stype))
      (throw (ex-info (str "ssh: unexpected signature type: " (to-str stype)) {})))
    (when-not (ec.io.crypto/ed25519-verify h sig64 host-pub32)
      (throw (ex-info "ssh: host key signature verification failed" {})))
    (let [fp (host-fingerprint k-s)
          pin (:pin-fp opts)
          accept-fn (:accept-host-fn opts)
          accept-any (:accept-any-host-key opts)]
      (cond
        (some? pin)
        (when (not= pin fp)
          (throw (ex-info (str "ssh: host key fingerprint mismatch (got " fp ", pinned " pin ")")
                          {:expected pin :actual fp})))
        (fn? accept-fn)
        (when-not (accept-fn host fp)
          (throw (ex-info (str "ssh: host key rejected by policy (" fp ")") {:actual fp})))
        (true? accept-any) :ok
        :else
        (throw (ex-info (str "ssh: untrusted host key (" fp "); pass :pin-fp or :accept-any-host-key")
                        {:actual fp}))))))

(defn- do-kex! [sock st-atom host v-c v-s opts timeout-ms]
  (let [i-c (build-kexinit)
        _ (send-pkt! sock st-atom i-c)
        [t-kex i-s] (recv-non-ignore! sock st-atom timeout-ms)]
    (when (not= t-kex 20)
      (throw (ex-info (str "ssh: expected KEXINIT (20), got " t-kex) {})))
    (let [eph (ec.io.crypto/x25519-keypair)
          q-c (elem eph 0)
          eph-sk (elem eph 1)
          _ (send-pkt! sock st-atom (cat-bytes (list 30) (ssh-str q-c)))
          [t-rep rep] (recv-non-ignore! sock st-atom timeout-ms)]
      (when (not= t-rep 31)
        (throw (ex-info (str "ssh: expected KEX_ECDH_REPLY (31), got " t-rep) {})))
      (let [[k-s o1] (read-ssh-str rep 1)
            [q-s o2] (read-ssh-str rep o1)
            [sig-blob _] (read-ssh-str rep o2)
            shared (ec.io.crypto/x25519-shared eph-sk q-s)
            k-mpint (ssh-mpint shared)
            h (ec.io.crypto/sha256
                (cat-bytes (ssh-str v-c) (ssh-str v-s)
                           (ssh-str i-c) (ssh-str i-s)
                           (ssh-str k-s) (ssh-str q-c) (ssh-str q-s)
                           k-mpint))]
        (verify-host-key! host k-s sig-blob h opts)
        (send-pkt! sock st-atom (cat-bytes (list 21)))
        (let [[t-nk _] (recv-non-ignore! sock st-atom timeout-ms)]
          (when (not= t-nk 21)
            (throw (ex-info (str "ssh: expected NEWKEYS (21), got " t-nk) {}))))
        (let [c2s-key (derive-key k-mpint h 67 h 64)
              s2c-key (derive-key k-mpint h 68 h 64)]
          (swap! st-atom assoc :c2s-key c2s-key :s2c-key s2c-key :session-id h)
          h)))))

;; ── RFC 4252 Publickey User Authentication ──────────────────────────────────

(defn- do-userauth! [sock st-atom user key-info session-id timeout-ms]
  (send-pkt! sock st-atom (cat-bytes (list 5) (ssh-str "ssh-userauth")))
  (let [[t-svc _] (recv-non-ignore! sock st-atom timeout-ms)]
    (when (not= t-svc 6)
      (throw (ex-info (str "ssh: expected SERVICE_ACCEPT (6), got " t-svc) {}))))
  (let [pub-blob (:blob key-info)
        seed (:seed key-info)
        sign-data (cat-bytes (ssh-str session-id)
                             (list 50)
                             (ssh-str user)
                             (ssh-str "ssh-connection")
                             (ssh-str "publickey")
                             (list 1)
                             (ssh-str "ssh-ed25519")
                             (ssh-str pub-blob))
        sig64 (ec.io.crypto/ed25519-sign sign-data seed)
        sig-blob (cat-bytes (ssh-str "ssh-ed25519") (ssh-str sig64))
        req (cat-bytes (list 50)
                       (ssh-str user)
                       (ssh-str "ssh-connection")
                       (ssh-str "publickey")
                       (list 1)
                       (ssh-str "ssh-ed25519")
                       (ssh-str pub-blob)
                       (ssh-str sig-blob))]
    (send-pkt! sock st-atom req)
    (loop []
      (let [[t-auth p] (recv-non-ignore! sock st-atom timeout-ms)]
        (cond
          (= t-auth 52) :ok
          (= t-auth 53) (recur)
          (= t-auth 51)
          (let [[methods _] (read-ssh-str p 1)]
            (throw (ex-info (str "ssh: publickey authentication rejected (allowed: " (to-str methods) ")") {})))
          :else
          (throw (ex-info (str "ssh: unexpected auth reply type " t-auth) {})))))))

;; ── RFC 4254 Multiplexed Connection Actor ───────────────────────────────────

(def ^:private init-window 2097152)
(def ^:private max-pkt-size 32768)

(defn- send-channel-data! [sock st-atom remote-id data]
  (let [raw (if (string? data) (cat-bytes data) data)
        total (bsize raw)]
    (loop [off 0]
      (when (< off total)
        (let [chunk-len (min max-pkt-size (- total off))
              chunk (bpart raw off chunk-len)]
          (send-pkt! sock st-atom (cat-bytes (list 94) (u32-be remote-id) (ssh-str chunk)))
          (recur (+ off chunk-len)))))))

(defn- conn-loop [sock st-atom state]
  (let [self-pid (ec.runtime.process/self)
        next-state
        (receive
          [:pkt t p]
          (cond
            (= t 91)
            (let [local-id (read-u32 p 1)
                  remote-id (read-u32 p 5)
                  ch (get-in state [:channels local-id])]
              (if ch
                (do
                  (when-let [[from tag] (:pending-open ch)]
                    (ec.runtime.process/send from (tuple :ssh-reply tag (tuple :ok local-id))))
                  (assoc-in state [:channels local-id]
                            (-> ch (assoc :remote-id remote-id) (dissoc :pending-open))))
                state))

            (= t 92)
            (let [local-id (read-u32 p 1)
                  [desc _] (read-ssh-str p 9)
                  ch (get-in state [:channels local-id])]
              (when-let [[from tag] (:pending-open ch)]
                (ec.runtime.process/send from (tuple :ssh-reply tag (tuple :error (to-str desc)))))
              (update state :channels dissoc local-id))

            (= t 93) state

            (= t 94)
            (let [local-id (read-u32 p 1)
                  [data _] (read-ssh-str p 5)
                  ch (get-in state [:channels local-id])]
              (when ch
                (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :data local-id 0 data))))
              state)

            (= t 95)
            (let [local-id (read-u32 p 1)
                  dtype (read-u32 p 5)
                  [data _] (read-ssh-str p 9)
                  ch (get-in state [:channels local-id])]
              (when ch
                (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :data local-id dtype data))))
              state)

            (= t 96)
            (let [local-id (read-u32 p 1)
                  ch (get-in state [:channels local-id])]
              (when ch
                (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :eof local-id))))
              state)

            (= t 97)
            (let [local-id (read-u32 p 1)
                  ch (get-in state [:channels local-id])]
              (when ch
                (when-not (:sent-close ch)
                  (try (send-pkt! sock st-atom (cat-bytes (list 97) (u32-be (:remote-id ch)))) (catch _ nil)))
                (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :closed local-id))))
              (update state :channels dissoc local-id))

            (= t 98)
            (let [local-id (read-u32 p 1)
                  [req-type o1] (read-ssh-str p 5)
                  ch (get-in state [:channels local-id])]
              (when (and ch (= "exit-status" (to-str req-type)))
                (let [code (read-u32 p (+ o1 1))]
                  (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :exit_status local-id code)))))
              state)

            (or (= t 99) (= t 100))
            (let [local-id (read-u32 p 1)
                  ch (get-in state [:channels local-id])
                  q (:pending-reqs ch)
                  ans (if (= t 99) :success :failure)]
              (if (and ch (seq q))
                (let [[from tag] (first q)]
                  (ec.runtime.process/send from (tuple :ssh-reply tag ans))
                  (assoc-in state [:channels local-id :pending-reqs] (vec (rest q))))
                state))

            (= t 80)
            (let [[_name o1] (read-ssh-str p 1)
                  want-reply (bat p o1)]
              (when (not= 0 want-reply)
                (try (send-pkt! sock st-atom (cat-bytes (list 82))) (catch _ nil)))
              state)

            :else state)

          [:sock-closed _why]
          (do
            (doseq [[local-id ch] (seq (:channels state))]
              (when-let [[from tag] (:pending-open ch)]
                (ec.runtime.process/send from (tuple :ssh-reply tag (tuple :error :closed))))
              (doseq [[from tag] (or (:pending-reqs ch) [])]
                (ec.runtime.process/send from (tuple :ssh-reply tag (tuple :error :closed))))
              (ec.runtime.process/send (:owner ch) (tuple :ssh_cm self-pid (tuple :closed local-id))))
            (try (ec.io.net/close sock) (catch _ nil))
            nil)

          [:open-session owner from tag]
          (let [local-id (:next-ch state)
                payload (cat-bytes (list 90)
                                   (ssh-str "session")
                                   (u32-be local-id)
                                   (u32-be init-window)
                                   (u32-be max-pkt-size))]
            (send-pkt! sock st-atom payload)
            (-> state
                (assoc :next-ch (+ local-id 1))
                (assoc-in [:channels local-id]
                          {:owner owner :pending-open [from tag] :pending-reqs [] :sent-close false})))

          [:open-direct-tcpip owner to-host to-port orig-host orig-port from tag]
          (let [local-id (:next-ch state)
                payload (cat-bytes (list 90)
                                   (ssh-str "direct-tcpip")
                                   (u32-be local-id)
                                   (u32-be init-window)
                                   (u32-be max-pkt-size)
                                   (ssh-str to-host)
                                   (u32-be to-port)
                                   (ssh-str orig-host)
                                   (u32-be orig-port))]
            (send-pkt! sock st-atom payload)
            (-> state
                (assoc :next-ch (+ local-id 1))
                (assoc-in [:channels local-id]
                          {:owner owner :pending-open [from tag] :pending-reqs [] :sent-close false})))

          [:pty-alloc local-id term width height from tag]
          (let [ch (get-in state [:channels local-id])]
            (if (and ch (:remote-id ch))
              (do
                (send-pkt! sock st-atom
                           (cat-bytes (list 98)
                                      (u32-be (:remote-id ch))
                                      (ssh-str "pty-req")
                                      (list 1)
                                      (ssh-str term)
                                      (u32-be width)
                                      (u32-be height)
                                      (u32-be 0)
                                      (u32-be 0)
                                      (ssh-str "")))
                (update-in state [:channels local-id :pending-reqs] conj [from tag]))
              (do
                (ec.runtime.process/send from (tuple :ssh-reply tag :failure))
                state)))

          [:exec local-id command from tag]
          (let [ch (get-in state [:channels local-id])]
            (if (and ch (:remote-id ch))
              (do
                (send-pkt! sock st-atom
                           (cat-bytes (list 98)
                                      (u32-be (:remote-id ch))
                                      (ssh-str "exec")
                                      (list 1)
                                      (ssh-str command)))
                (update-in state [:channels local-id :pending-reqs] conj [from tag]))
              (do
                (ec.runtime.process/send from (tuple :ssh-reply tag :failure))
                state)))

          [:send local-id data]
          (do
            (when-let [ch (get-in state [:channels local-id])]
              (when (:remote-id ch)
                (try (send-channel-data! sock st-atom (:remote-id ch) data) (catch _ nil))))
            state)

          [:adjust-window local-id n]
          (do
            (when-let [ch (get-in state [:channels local-id])]
              (when (and (:remote-id ch) (> n 0))
                (try
                  (send-pkt! sock st-atom (cat-bytes (list 93) (u32-be (:remote-id ch)) (u32-be n)))
                  (catch _ nil))))
            state)

          [:close-ch local-id]
          (if-let [ch (get-in state [:channels local-id])]
            (do
              (when (and (:remote-id ch) (not (:sent-close ch)))
                (try
                  (send-pkt! sock st-atom (cat-bytes (list 96) (u32-be (:remote-id ch))))
                  (send-pkt! sock st-atom (cat-bytes (list 97) (u32-be (:remote-id ch))))
                  (catch _ nil)))
              (assoc-in state [:channels local-id :sent-close] true))
            state)

          [:close-conn]
          (do
            (try (ec.io.net/close sock) (catch _ nil))
            nil)

          _ state)]
    (when next-state
      (recur sock st-atom next-state))))

(defn- start-reader! [sock st-atom conn-pid]
  (spawn
    (fn []
      (try
        (loop []
          (let [[t p] (recv-non-ignore! sock st-atom nil)]
            (ec.runtime.process/send conn-pid (tuple :pkt t p))
            (recur)))
        (catch e
          (ec.runtime.process/send conn-pid (tuple :sock-closed (ex-message e))))))))

;; ── Public Enchant SSH API ──────────────────────────────────────────────────

(defn- call-conn [conn msg timeout-ms]
  (let [tag (ec.runtime.process/make-ref)]
    (ec.runtime.process/send conn (msg (ec.runtime.process/self) tag))
    (receive
      [:ssh-reply t val] (if (= t tag) val (do (ec.runtime.process/send (ec.runtime.process/self) (tuple :ssh-reply t val)) (tuple :error :stale)))
      (after (or timeout-ms 10000) (tuple :error :timeout)))))

(defn connect
  "Open an authenticated SSHv2 connection.
   opts: {:port 22 :user \"...\" :user-dir \"~/.ssh\" :key-pem \"...\"
          :pin-fp \"SHA256:...\" :accept-host-fn (fn [host fp] ...)
          :accept-any-host-key false :timeout 10000}
   Returns `[:ok conn-pid]` or `[:error reason]`."
  [host port opts]
  (try
    (let [host-s (to-str host)
          port-n (or port (:port opts) 22)
          timeout-ms (or (:timeout opts) 10000)
          user (to-str (or (:user opts) (ec.sys/env "USER") "root"))
          key-info (if-let [pem (:key-pem opts)]
                     (parse-openssh-ed25519 pem)
                     (load-user-ed25519 (:user-dir opts)))
          r (ec.io.net/connect-tcp host-s port-n :raw timeout-ms)]
      (when (not= :ok (elem r 0))
        (throw (ex-info (str "tcp connect: " (pr-str (elem r 1))) {})))
      (let [sock (elem r 1)
            st-atom (atom {:send-seq 0 :recv-seq 0 :c2s-key nil :s2c-key nil :session-id nil})]
        (try
          (let [[v-c v-s] (exchange-banners sock timeout-ms)
                sid (do-kex! sock st-atom host-s v-c v-s opts timeout-ms)]
            (do-userauth! sock st-atom user key-info sid timeout-ms)
            (let [conn-pid (spawn (fn [] (conn-loop sock st-atom {:next-ch 0 :channels {}})))]
              (start-reader! sock st-atom conn-pid)
              (tuple :ok conn-pid)))
          (catch e
            (try (ec.io.net/close sock) (catch _ nil))
            (throw e)))))
    (catch e
      (tuple :error (ex-message e)))))

(defn close [conn]
  (when (ec.runtime.process/pid? conn)
    (ec.runtime.process/send conn (tuple :close-conn)))
  :ok)

(defn session-channel [conn timeout-ms]
  (let [owner (ec.runtime.process/self)]
    (call-conn conn (fn [from tag] (tuple :open-session owner from tag)) timeout-ms)))

(defn pty-alloc [conn ch term width height timeout-ms]
  (call-conn conn (fn [from tag] (tuple :pty-alloc ch (to-str term) width height from tag)) timeout-ms))

(defn exec [conn ch command timeout-ms]
  (call-conn conn (fn [from tag] (tuple :exec ch (to-str command) from tag)) timeout-ms))

(defn send-data [conn ch data]
  (ec.runtime.process/send conn (tuple :send ch data))
  :ok)

(defn adjust-window [conn ch n]
  (ec.runtime.process/send conn (tuple :adjust-window ch n))
  :ok)

(defn close-channel [conn ch]
  (ec.runtime.process/send conn (tuple :close-ch ch))
  :ok)

(defn tcpip-tunnel-to-server
  "Forward local `listen-host:listen-port` (port 0 for ephemeral) through `conn`
   to `to-host:to-port` on the remote server. Returns `[:ok bound-port]`."
  [conn listen-host listen-port to-host to-port timeout-ms]
  (let [lh (to-str listen-host)
        th (to-str to-host)
        lr (ec.io.net/listen-tcp lh (or listen-port 0) :raw)]
    (if (not= :ok (elem lr 0))
      lr
      (let [lsock (elem lr 1)
            pr (ec.io.net/port lsock)
            bound-port (if (= :ok (elem pr 0)) (elem pr 1) listen-port)]
        (spawn
          (fn []
            (loop []
              (let [ar (ec.io.net/accept lsock)]
                (when (= :ok (elem ar 0))
                  (let [csock (elem ar 1)]
                    (spawn
                      (fn []
                        (let [owner (ec.runtime.process/self)
                              cr (call-conn conn
                                            (fn [from tag]
                                              (tuple :open-direct-tcpip owner th to-port lh bound-port from tag))
                                            timeout-ms)]
                          (if (not= :ok (elem cr 0))
                            (try (ec.io.net/close csock) (catch _ nil))
                            (let [ch (elem cr 1)]
                              (spawn
                                (fn []
                                  (loop []
                                    (let [rr (ec.io.net/recv csock 0 nil)]
                                      (if (= :ok (elem rr 0))
                                        (do
                                          (send-data conn ch (elem rr 1))
                                          (recur))
                                        (close-channel conn ch))))))
                              (loop []
                                (receive
                                  [:ssh_cm _ [:data h 0 chunk]]
                                  (if (= h ch)
                                    (do
                                      (ec.io.net/send csock chunk)
                                      (adjust-window conn ch (bsize chunk))
                                      (recur))
                                    (recur))
                                  [:ssh_cm _ [:eof h]]
                                  (if (= h ch) (try (ec.io.net/close csock) (catch _ nil)) (recur))
                                  [:ssh_cm _ [:closed h]]
                                  (if (= h ch) (try (ec.io.net/close csock) (catch _ nil)) (recur))))))))))
                  (recur))))))
        (tuple :ok bound-port)))))

;; ── OTP `:ssh` and `:ssh_connection` Compatibility Adapters ─────────────────

(ns ssh)

(defn start [] :ok)

(defn- parse-otp-opts [opts-list]
  (reduce
    (fn [acc o]
      (if (and (tuple? o) (>= (ec.lang.collections.tuple/size o) 2))
        (let [k (elem o 0) v (elem o 1)]
          (cond
            (= k :user) (assoc acc :user (ec.io.net.ssh/to-str v))
            (= k :user_dir) (assoc acc :user-dir (ec.io.net.ssh/to-str v))
            (= k :connect_timeout) (assoc acc :timeout v)
            (= k :silently_accept_hosts)
            (cond
              (true? v) (assoc acc :accept-any-host-key true)
              (and (tuple? v) (= :sha256 (elem v 0)) (fn? (elem v 1)))
              (let [cb (elem v 1)]
                (assoc acc :accept-host-fn (fn [peer fp] (cb peer (ec.data.bytes/to-list fp)))))
              (and (tuple? v) (= :sha256 (elem v 0)))
              (assoc acc :pin-fp (ec.io.net.ssh/to-str (elem v 1)))
              :else acc)
            :else acc))
        acc))
    {}
    (or opts-list (list))))

(defn connect
  ([host port opts] (connect host port opts 10000))
  ([host port opts timeout]
   (ec.io.net.ssh/connect host port (assoc (parse-otp-opts opts) :timeout timeout))))

(defn close [conn] (ec.io.net.ssh/close conn))

(defn tcpip_tunnel_to_server [conn listen-host listen-port to-host to-port timeout]
  (ec.io.net.ssh/tcpip-tunnel-to-server conn listen-host listen-port to-host to-port timeout))

(ns ssh_connection)

(defn session_channel [conn timeout] (ec.io.net.ssh/session-channel conn timeout))

(defn ptty_alloc [conn ch opts timeout]
  (let [m (reduce (fn [a o] (if (tuple? o) (assoc a (elem o 0) (elem o 1)) a)) {} (or opts (list)))]
    (ec.io.net.ssh/pty-alloc conn ch (or (:term m) "xterm-256color") (or (:width m) 120) (or (:height m) 40) timeout)))

(defn exec [conn ch command timeout] (ec.io.net.ssh/exec conn ch command timeout))
(defn send [conn ch data] (ec.io.net.ssh/send-data conn ch data))
(defn adjust_window [conn ch n] (ec.io.net.ssh/adjust-window conn ch n))
(defn close [conn ch] (ec.io.net.ssh/close-channel conn ch))
