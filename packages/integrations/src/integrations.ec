(ns integrations
  (:require [credential :as cred]
            [credential.connection :as grant]
            [integrations.providers.http :as http]))

(def ^:private URI (ec.data.codec/string-to-atom "Elixir.URI"))

;; ── the provisioned set, process-wide ────────────────────────────────

(def PROVISIONED :connector-provisioned)

(defn- provisioned
  "The process-wide registry of which connections can serve which aspect.
   Registered BY NAME, so two processes racing to create it reach the same one
   — the same pattern the relation registry uses."
  []
  (let [existing (ec.system.process/lookup PROVISIONED)]
    (if (= :undefined existing)
      (let [started (Agent/start (fn [] {})
                                 (to-list [(ec.core.collections.tuple/from-list (to-list [:name PROVISIONED]))]))]
        (if (= :ok (ec.core.collections.tuple/element-at-1 1 started))
          (ec.core.collections.tuple/element-at-1 2 started)
          (ec.core.collections.tuple/element-at-1 2 (ec.core.collections.tuple/element-at-1 2 started))))
      existing)))

;; ── opening ──────────────────────────────────────────────────────────

(defn open
  "A connection. `cfg` names the account, the client, and where the grant lives:

     {:service :google
      :account-id \"1123…\"
      :client {:client-id … :client-secret …}
      :store (store/store-file …)}

   `spec` is what the service IS; this function does not read it, and that is
   the point — opening a connection is the same act for Gmail, Drive, and a
   service that does not exist yet."
  [spec cfg]
  (merge (:options cfg)
         {:spec spec
          :service (get cfg :service (get spec :service))
          :account-id (:account-id cfg)
          :client (:client cfg)
          :store (:store cfg)}))

;; ── the grant, renewed where it lives ────────────────────────────────

(def access! grant/access!)
(def renew! grant/renew!)

;; ── requests ─────────────────────────────────────────────────────────

(defn- enc [s] (ec.core.functions/apply URI :encode_www_form (list (str s))))

(defn with-query
  "`url` with `params` appended as a query string. Params whose value is nil
   are OMITTED, so a caller can pass every parameter a method knows about and
   let absence mean absence — which is what a query string already means."
  [url params]
  (let [pairs (filter (fn [p] (some? (get p 1))) (to-list params))]
    (if (empty? pairs)
      url
      (str url "?"
           (join "&" (map (fn [p] (str (enc (get p 0)) "=" (enc (get p 1)))) pairs))))))

(defn authed!
  "Run `(f bearer-header)` with a good token → f's result. When f answers
   `{:error {:status 401}}` the grant is renewed ONCE (`renew!` — forced,
   because the server's clock, not ours, decided the token was dead) and f runs
   again. A 401 is most often a token that expired between `access!` and the
   wire — a race that costs one request to close and, unclosed, fails a batch
   that was nearly done. ONE implementation: `get!` and any other authenticated
   call (a redirect read, a download) share it."
  [c f]
  (let [a (access! c)]
    (if-not (cred/good? a)
      a
      (let [r (f (cred/bearer (cred/ok a)))]
        (if (and (= :error (first (keys r)))
                 (= 401 (get-in r [:error :status])))
          (let [a2 (renew! c)]
            (if (cred/good? a2) (f (cred/bearer (cred/ok a2))) a2))
          r)))))

(defn get!
  "An authenticated GET through `c` → {:ok decoded} | {:error …}; renews once
   on a server-side 401 (see `authed!`)."
  [c url]
  (authed! c (fn [bearer] (http/get-json url bearer))))

(defn post!
  "An authenticated JSON POST through `c` → {:ok decoded} | {:error …}; renews once
   on a server-side 401 (see `authed!`)."
  [c url payload]
  (authed! c (fn [bearer] (http/post-json url bearer payload))))

(defn walk-via
  "Every page of a cursor walk, folded into one sequence of items.

   `items-key` and `next-key` are the service's own NAMES for the array and the
   next token — which is the only thing the three cursor algebras have to say
   about paging, because they differ in their vocabulary rather than in their
   fold. A walk that needed a different FUNCTION per service would not be a
   fold, and adding a third service would be the place that showed it.

   `:limit` caps the ITEMS, not the pages: a caller asking for 10 wants 10, and
   stopping at a page boundary would hand back whatever the page happened to
   hold."
  [fetch url params items-key next-key opts]
  (loop [token nil items [] seen #{}]
    (let [limit (:limit opts) want (when limit (- limit (count items)))]
      (cond
        (and want (<= want 0)) {:ok items}
        (>= (count seen) (get opts :max-pages 500)) {:error :too-many-pages :got (count items)}
        :else
        (let [u (with-query url (concat params (when token [["pageToken" token]])))
              r (fetch u) page (:ok r)
              got (get page items-key []) more (get page next-key)]
          (cond
            (:error r) {:error (:error r) :got (count items)}
            (or (not (map? page)) (get page "incompleteSearch") (not (sequential? got)))
            {:error :incomplete-page :got (count items)}
            (and (some? more) (or (not (string? more)) (empty? more) (contains? seen more)))
            {:error :invalid-continuation :got (count items)}
            :else
            (let [all (into items (if want (take want got) got))]
              (if (nil? more) {:ok all}
                (recur more all (conj seen more))))))))))

(defn walk [c url params items-key next-key opts]
  (walk-via (fn [u] (get! c u)) url params items-key next-key opts))

;; ── have! · the promise a relation can answer ────────────────────────

(defn have!
  "Make `aspect` answerable from `c`, NOW.

   Registers the connection under the relation ident, which is the only handle
   a provider has. A provider does not know which account it serves — it knows
   which aspect it implements and looks up who can serve it. That is what lets
   ONE relation answer for one account or for five with nothing above it
   changing, and it is why `have!` lives here rather than in a service module."
  [c aspect]
  (Agent/update (provisioned)
                (fn [m] (update m aspect (fnil conj []) c)))
  c)

(defn connections-for
  "Every connection that can serve `aspect` — what a provider reads."
  [aspect]
  (Agent/get (provisioned) (fn [m] (get m aspect []))))

(defn connected?
  "Whether anything can serve `aspect` yet."
  [aspect]
  (pos? (count (connections-for aspect))))
