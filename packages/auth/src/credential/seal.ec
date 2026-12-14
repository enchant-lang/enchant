; Storage-independent authenticated bytes. Keys and context belong to the caller.
(ns credential.seal (:require [datom.schema.identity :as identity]))

(defn- refuse []
  (throw (ex-info "credential.seal: authenticated bytes unavailable"
                  {:error :credential.seal/authentication-failed})))

(defn- check-key [key]
  (when-not (and (ec.core.types/binary? key) (= 32 (ec.str/byte-size key)))
    (throw (ex-info "credential.seal: a 32-byte key is required"
                    {:error :credential.seal/invalid-key}))))

(defn seal-bytes
  "AES-256-GCM bytes with explicit associated-data bytes; no storage or encoding.
   A fresh 96-bit nonce and full 128-bit tag on every write."
  [key aad plain]
  (check-key key)
  (when-not (and (ec.core.types/binary? aad) (ec.core.types/binary? plain)) (refuse))
  (let [iv (crypto/strong_rand_bytes 12)
        enc (crypto/crypto_one_time_aead :aes_256_gcm key iv plain aad true)]
    {:iv iv :ct (ec.core.collections.tuple/element-at-1 1 enc) :tag (ec.core.collections.tuple/element-at-1 2 enc)}))

(defn open-bytes
  "Authenticate before returning bytes. Context must come from trusted caller data.
   Failures never contain key, ciphertext, associated data or plaintext."
  [key aad envelope]
  (check-key key)
  (when-not (and (ec.core.types/binary? aad)
                 (ec.core.types/binary? (:iv envelope)) (= 12 (ec.str/byte-size (:iv envelope)))
                 (ec.core.types/binary? (:tag envelope)) (= 16 (ec.str/byte-size (:tag envelope)))
                 (ec.core.types/binary? (:ct envelope))) (refuse))
  (let [plain (try (crypto/crypto_one_time_aead :aes_256_gcm key (:iv envelope)
                           (:ct envelope) aad (:tag envelope) false)
                  (catch _e :error))]
    (if (= plain :error) (refuse) plain)))

(def LEGACY_FORMAT :credential.seal/v1)
(def FORMAT :credential.seal/v2)
(defn- aad [format key-id context]
  (if (= LEGACY_FORMAT format)
    ; Exact legacy encoding, never an unbound or guessed-context fallback.
    (ec.data.bytes/term-encode [LEGACY_FORMAT key-id context])
    (try (str "credential.seal/v2:" (identity/digest [FORMAT key-id context]))
         (catch _e (refuse)))))
(defn seal
  "Versioned envelope bound to a caller-owned key ID and canonical finite context.
   Native representation/metadata changes do not change that context."
  [key key-id context plain]
  (check-key key)
  (assoc (seal-bytes key (aad FORMAT key-id context) plain)
         :format FORMAT :key-id key-id))

(defn open
  "The expected version, key ID and context are supplied independently of storage."
  [key key-id context envelope]
  (when-not (and (map? envelope) (contains? #{LEGACY_FORMAT FORMAT} (:format envelope))
                 (= key-id (:key-id envelope))) (refuse))
  (open-bytes key (aad (:format envelope) key-id context) envelope))
