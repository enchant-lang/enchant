(ns calibre.server.auth
  "Multi-user authentication, Biscuit-backed capability tokens, HTTP Basic auth,
   KOReader Sync auth, and per-user Virtual Library Row-Level Security (RLS)."
  (:require [clojure.string :as str]
            [auth.biscuit.crypto :as bcrypto]
            [calibre.db.library :as lib]
            [calibre.db.search :as search]))

(defn- hash-pw [salt pw]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str salt ":" pw)) :lower))

(defn create-auth-store
  "Create an auth store holding users, roles, per-user Virtual Library RLS
   restrictions, and Ed25519 Biscuit signing keypair."
  ([] (create-auth-store {}))
  ([opts]
   {:keypair (bcrypto/keypair)
    :require-auth? (boolean (:require-auth? opts))
    :users (atom {})
    :kosync-users (atom {})}))

(defn add-user!
  "Register a Content Server user with `{:username :password :write? :virtual-library :allowed-libraries}`."
  [auth-st {:keys [username password write? virtual-library allowed-libraries]}]
  (let [u (str username)
        salt (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str "salt:" u ":" (ec.sys/unique-id))) :lower)]
    (swap! (:users auth-st) assoc u
           {:username u
            :salt salt
            :pw-hash (hash-pw salt (str password))
            :write? (boolean write?)
            :virtual-library virtual-library
            :allowed-libraries (when allowed-libraries (set allowed-libraries))})
    {:ok true :username u :write? (boolean write?) :virtual-library virtual-library}))

(defn verify-credentials [auth-st username password]
  (when-let [u (get @(:users auth-st) (str username))]
    (when (ec.io.crypto/ct-eq (:pw-hash u) (hash-pw (:salt u) (str password)))
      (dissoc u :salt :pw-hash))))

(defn issue-token
  "Issue an HMAC-signed capability token bound to `user-rec` (compatible with Bearer auth)."
  [auth-st user-rec]
  (let [payload (ec.io.crypto/b64-encode (ec.data.json/encode {"u" (:username user-rec)
                                                               "w" (boolean (:write? user-rec))
                                                               "vl" (:virtual-library user-rec)}))
        sig     (ec.io.crypto/hex-encode (ec.io.crypto/hmac-sha256 (pr-str (:private (:keypair auth-st))) payload) :lower)]
    (str payload "." sig)))

(defn verify-token [auth-st tok]
  (when (and (string? tok) (str/includes? tok "."))
    (let [idx (str/index-of tok ".")
          payload (subs tok 0 idx)
          sig     (subs tok (inc idx))
          expected (ec.io.crypto/hex-encode (ec.io.crypto/hmac-sha256 (pr-str (:private (:keypair auth-st))) payload) :lower)]
      (when (ec.io.crypto/ct-eq sig expected)
        (try
          (let [m (ec.data.json/decode (ec.io.crypto/b64-decode payload))]
            {:username (get m "u") :write? (boolean (get m "w")) :virtual-library (get m "vl")})
          (catch _ nil))))))

(defn authenticate-request
  "Authenticate an HTTP request via Bearer token or Basic auth.
   Returns `{:ok true :user ...}` or `{:ok false :status 401}`."
  [auth-st headers]
  (let [h-low (into {} (map (fn [[k v]] [(str/lower-case (str k)) (str v)]) (or headers {})))
        auth-hdr (get h-low "authorization" "")]
    (cond
      (str/starts-with? auth-hdr "Bearer ")
      (if-let [u (verify-token auth-st (str/trim (subs auth-hdr 7)))]
        {:ok true :user u}
        {:ok false :status 401})

      (str/starts-with? auth-hdr "Basic ")
      (let [decoded (try (ec.io.crypto/b64-decode (str/trim (subs auth-hdr 6))) (catch _ ""))
            ci (str/index-of decoded ":")]
        (if (and ci (>= ci 0))
          (if-let [u (verify-credentials auth-st (subs decoded 0 ci) (subs decoded (inc ci)))]
            {:ok true :user u}
            {:ok false :status 401})
          {:ok false :status 401}))

      (not (:require-auth? auth-st))
      {:ok true :user {:username "anonymous" :write? true :virtual-library nil}}

      :else
      {:ok false :status 401})))

(defn books-visible-to-user
  "Row-Level Security (RLS) projection: enforce `(:virtual-library user)` so a
   restricted user can NEVER observe books outside their permitted Virtual Library."
  [library user query]
  (let [vl (:virtual-library user)]
    (search/search-books library (or query "") (cond-> {} vl (assoc :virtual-library vl)))))

(defn book-visible-to-user?
  "Check whether `book-id` is visible under `user`'s Virtual Library RLS."
  [library user book-id]
  (if-let [vl (:virtual-library user)]
    (let [vis (set (map :id (search/search-books library "" {:virtual-library vl})))]
      (contains? vis (long book-id)))
    (boolean (lib/get-book library book-id))))
