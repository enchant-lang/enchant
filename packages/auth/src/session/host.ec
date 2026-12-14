;; Stable signer and verifier for the host's HTTP session realms.
;; Host bootstrap supplies the same private seed on every replica.
(ns auth.session.host
 (:require [auth] [auth.identity :as identity] [auth.factor.password :as password]))

(defn- signing-root [owner seed-supplier]
 (let [name (tuple :auth.host-session owner)]
  (or (persistent_term/get name nil)
      (global/trans (tuple name (ec.system.process/self))
       (fn []
        (or (persistent_term/get name nil)
            (let [seed (seed-supplier)
                  pair (if (nil? seed) (auth/keypair) {:private seed :public (auth/public seed)})]
             (persistent_term/put name pair)
             pair)))))))

(defn configure!
 "Install a host-owned 32-byte Ed25519 seed before serving any session requests."
 [owner seed]
 (BeamLisp.Env/assert_native_framework_execution!)
 (when-not (and (keyword? owner) (ec.core.types/binary? seed) (= 32 (ec.str/byte-size seed)))
  (throw (ex-info "Invalid host session signing configuration" {:kind :auth/session-key})))
 (persistent_term/put (tuple :auth.host-session owner) {:private seed :public (auth/public seed)})
 nil)

(defn public-key [owner seed-supplier] (:public (signing-root owner seed-supplier)))

(defn mint [owner seed-supplier claims]
 (identity/issue (signing-root owner seed-supplier) claims))

(defn verify [owner seed-supplier token audience revocation]
 (identity/verify-token (public-key owner seed-supplier) token audience revocation))

(defn absent-verifier
 "Run the normal password KDF for missing accounts. The caller still checks
  that a live account and its own verifier were present before authenticating."
 []
 (or (persistent_term/get :auth.host-session/absent-verifier nil)
     (global/trans (tuple :auth.host-session/absent-verifier (ec.system.process/self))
      (fn []
       (or (persistent_term/get :auth.host-session/absent-verifier nil)
           (let [value (password/hash-password (Base/encode64 (crypto/strong_rand_bytes 32)))]
            (persistent_term/put :auth.host-session/absent-verifier value)
            value))))))
