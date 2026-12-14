(ns credential.connection
  "Access and renew a stored grant for a service connection."
  (:require [credential :as cred] [credential.session :as session]))

(defn access!
  "The grant for `c` with a token good now — renewed and WRITTEN BACK if it had
   expired. → {:ok grant} | {:error reason :disposition …}.

   The write-back is why this returns a grant and not just a token: a long
   backfill renews once an hour, and a renewal held only in the caller's binding
   is a renewal the NEXT caller does not get. Persisting where the grant already
   lives keeps exactly one access token in the world, and it is the current one."
  ([c] (session/refresh-if-current! c (fn [g] (cred/fresh! g (:client c)))))
  ([c post!] (session/refresh-if-current! c (fn [g] (cred/fresh! g (:client c) post!)))))

(defn renew!
  "Force a new access token NOW, write it back → {:ok grant} | {:error …}.
   `access!` renews only on the CLIENT's clock; a token the server revoked or
   expired early (rotated key, clock skew) still looks live to it. This is the
   401 path's tool: same renewal, same write-back, no expiry check."
  [c]
  (session/refresh-if-current! c (fn [g] (cred/refresh! g (:client c)))))
