(ns ec.auth.token-cache-test
  (:require [auth]))

;; Two tokens from one root that differ in a single fact must each verify to
;; their own claims. The prepared-token cache used to key on [root-pub
;; token-with-the-proof-secret-dropped]; ordered tables treated every two maps
;; of one size as one key, so the second token read the first one's facts.
;; The key is now the block signatures, which bind every block's contents.

(def root (auth/keypair))

(defn wire [facts] (auth/encode-base64 (auth/seal (auth/issue root facts))))

(defn session [token-str]
  (select-keys (auth/session-of {:token-str token-str :root-pub (auth/public root)})
               [:principal :firm :role]))

(def people
  [["alice" "f1" "admin"] ["bob" "f1" "admin"] ["alice" "f2" "admin"] ["alice" "f1" "viewer"]])

(def tokens
  (mapv (fn [[u f r]] (wire [["user" u] ["firm" f] ["role" r]])) people))

;; Twice over, so the second pass is served from the cache.
(doseq [_ (range 2) [[u f r] t] (map vector people tokens)]
  (assert (= {:principal u :firm f :role r} (session t))
          (str u "/" f "/" r " verified as " (pr-str (session t)))))

(assert (nil? (auth/session-of {:token-str (first tokens) :root-pub (auth/public (auth/keypair))}))
        "a token verified under another root")

(println (str "token cache: " (count tokens) " near-identical tokens keep their own claims"))
