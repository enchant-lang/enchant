;; Legacy OTP, Plug/Req, Web & Tooling compatibility adapters (loaded lazily on demand)

(ns gen_tcp)

(defn- extract-opt [opts key default]
  (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
    (or (some (fn [item]
                (when (and (or (tuple? item) (vector? item))
                           (>= (count item) 2)
                           (= key (if (tuple? item) (elem item 0) (first item))))
                  (if (tuple? item) (elem item 1) (second item))))
              xs)
        default)))

(defn- to-str-path [x]
  (cond
    (string? x) x
    (or (list? x) (vector? x) (seq? x)) (ec.str/from-unicode x)
    :else (str x)))

(defn- ip-to-str [addr]
  (cond
    (string? addr) addr
    (tuple? addr)
    (let [n (ec.core.collections.tuple/size addr)]
      (cond
        (= n 4) (str (elem addr 0) "." (elem addr 1) "." (elem addr 2) "." (elem addr 3))
        (= n 8) (string/join ":" (map #(ec.str/int-to-str % 16) (ec.core.collections.tuple/to-list addr)))
        :else (str addr)))
    (and (or (list? addr) (vector? addr)) (not (empty? addr)) (integer? (first addr)))
    (ec.str/from-unicode addr)
    :else (str addr)))

(defn listen [port opts]
  (let [packet (extract-opt opts :packet :raw)
        ifaddr (extract-opt opts :ifaddr nil)
        ip (extract-opt opts :ip nil)
        inet6? (some #(= :inet6 %) opts)]
    (if (and (or (tuple? ifaddr) (vector? ifaddr))
             (= :local (if (tuple? ifaddr) (elem ifaddr 0) (first ifaddr))))
      (let [path (to-str-path (if (tuple? ifaddr) (elem ifaddr 1) (second ifaddr)))]
        (ec.io.net/listen-unix path packet))
      (let [host (cond
                   (some? ip) (ip-to-str ip)
                   (some? ifaddr) (ip-to-str ifaddr)
                   inet6? "::1"
                   :else "127.0.0.1")]
        (ec.io.net/listen-tcp host port packet)))))

(defn accept
  ([listener] (ec.io.net/accept listener))
  ([listener _timeout] (ec.io.net/accept listener)))

(defn connect
  ([addr port opts] (connect addr port opts :infinity))
  ([addr port opts timeout]
   (let [packet (extract-opt opts :packet :raw)
         t (if (integer? timeout) timeout nil)]
     (if (and (or (tuple? addr) (vector? addr))
              (= :local (if (tuple? addr) (elem addr 0) (first addr))))
       (let [path (to-str-path (if (tuple? addr) (elem addr 1) (second addr)))]
         (ec.io.net/connect-unix path packet))
       (ec.io.net/connect-tcp (ip-to-str addr) port packet t)))))

(defn send [sock data] (ec.io.net/send sock data))

(defn recv
  ([sock len] (ec.io.net/recv sock len nil))
  ([sock len timeout]
   (ec.io.net/recv sock len (if (= timeout :infinity) nil timeout))))

(defn unrecv [sock data] (ec.io.net/unrecv sock data))

(defn close [sock] (ec.io.net/close sock))

(defn controlling_process [sock pid] (ec.io.net/controlling-process sock pid))

(ns bl.serve)
(defn port
  ([default]
   (if-let [p (or (ec.sys/env "PORT") (ec.sys/env "BL_PORT"))]
     (let [r (ec.str/parse-int p 10)]
       (if (tuple? r) (elem r 0) default))
     default)))

(ns web)

(defn method [conn] (ec.str/downcase (or (:method conn) "get")))
(defn path [conn] (or (:path conn) "/"))
(defn query [conn] (or (:query-string conn) ""))
(defn query-params [conn] (or (:query conn) {}))
(defn req-header [conn k] (get (:headers conn) (ec.str/downcase (str k))))
(defn req-cookie [conn k] (get (:cookies conn) (str k)))
(defn bearer-token [conn]
  (when-let [auth (req-header conn "authorization")]
    (when (ec.str/starts-with? (ec.str/downcase auth) "bearer ")
      (ec.str/subs auth 7))))
(defn read-body [conn] (or (:body conn) ""))
(defn read-body* [conn] [(read-body conn) conn])
(defn read-body-limited* [conn limit _timeout-ms]
  (let [b (read-body conn)]
    (if (> (ec.str/byte-size b) limit)
      {:error :body-too-large :conn conn}
      {:body b :conn conn})))
(defn form-params* [conn]
  (let [[raw c] (read-body* conn)]
    [(if (empty? raw)
       {}
       (reduce (fn [m pair]
                 (let [parts (ec.str/split pair "=")]
                   (assoc m (ec.http/url-decode (first parts))
                            (ec.http/url-decode (or (second parts) "")))))
               {}
               (ec.str/split raw "&")))
     c]))
(defn form-params [conn] (first (form-params* conn)))
(defn multipart-params* [conn]
  (let [ct (or (req-header conn "content-type") "")]
    (if (ec.str/starts-with? (ec.str/downcase ct) "multipart/form-data")
      [(ec.http/parse-multipart ct (read-body conn)) conn]
      (form-params* conn))))
(defn multipart-params [conn] (first (multipart-params* conn)))

(defn status
  ([conn] (or (:status conn) 200))
  ([conn code] (assoc conn :status code)))
(defn resp-header [conn k v]
  (assoc-in conn [:resp-headers (ec.str/downcase (str k))] (str v)))
(defn without-resp-header [conn k]
  (update conn :resp-headers dissoc (ec.str/downcase (str k))))
(defn put-cookie [conn k v & _opts]
  (resp-header conn "set-cookie" (str k "=" v "; Path=/; HttpOnly; SameSite=Lax")))
(defn put-private [conn k v] (assoc-in conn [:private k] v))
(defn private [conn k] (get-in conn [:private k]))

(defn text
  ([conn body] (text conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/plain; charset=utf-8") (assoc :resp-body (str body)))))

(defn html
  ([conn body] (html conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "text/html; charset=utf-8") (assoc :resp-body (str body)))))

(defn js
  ([conn body] (js conn 200 body))
  ([conn code body]
   (-> conn (status code) (resp-header "content-type" "application/javascript; charset=utf-8") (assoc :resp-body (str body)))))

(defn json
  ([conn data] (json conn 200 data))
  ([conn code data]
   (-> conn (status code)
       (resp-header "content-type" "application/json; charset=utf-8")
       (assoc :resp-body (if (string? data) data (ec.data.json/encode data))))))

(defn bytes
  ([conn ct data] (bytes conn 200 ct data))
  ([conn code ct data]
   (-> conn (status code) (resp-header "content-type" ct) (assoc :resp-body data))))

(defn bytes-cached
  ([conn ct data] (bytes-cached conn ct data nil))
  ([conn ct data _pre-gzipped]
   (-> conn
       (resp-header "cache-control" "public, max-age=31536000, immutable")
       (bytes 200 ct data))))

(defn redirect
  ([conn loc] (redirect conn 302 loc))
  ([conn code loc]
   (-> conn (status code) (resp-header "location" loc) (assoc :resp-body ""))))

(defmacro route [conn & clauses]
  (let [c (gensym "conn")
        pairs (partition 2 clauses)
        cond-clauses
        (mapcat
          (fn [pair]
            (let [pat (first pair) expr (second pair)]
              (if (= pat :else)
                (list :else expr)
                (let [m (ec.str/downcase (name (first pat)))
                      p (second pat)]
                  (list (list 'and (list '= (list 'web/method c) m) (list '= (list 'web/path c) p))
                        expr)))))
          pairs)]
    (list 'let [c conn]
      (cons 'cond cond-clauses))))

(defn sse-open [conn] (ec.http/sse-open! conn))
(defn sse-event
  ([conn data] (sse-event conn nil data))
  ([conn ev data]
   (let [chunk (str (when ev (str "event: " ev "\n"))
                    "data: " (if (string? data) data (ec.data.json/encode data)) "\n\n")]
     (ec.http/sse-write! conn chunk))))
(defn sse-comment [conn text]
  (ec.http/sse-write! conn (str ": " text "\n\n")))

(defn upgrade
  ([conn handlers] (ec.ws/upgrade conn handlers))
  ([conn handlers init-state] (ec.ws/upgrade conn handlers init-state)))
(defn send!
  ([target payload] (ec.ws/send! target payload :text))
  ([target opcode payload] (ec.ws/send! target payload opcode)))

(defn url-encode [s] (ec.http/url-encode s))
(defn url-decode [s] (ec.http/url-decode s))

(defn runtime-dir []
  (or (some (fn [lp]
              (when (ec.str/ends-with? lp "/runtime/bootstrap")
                (ec.io.path/dirname lp)))
            (ec.sys/load-paths))
      "runtime"))

(defn asset [rel-path]
  (let [p (ec.io.path/join (runtime-dir) rel-path)]
    (when (ec.io.files/exists? p) (ec.io.files/read p))))

(defn serve
  ([arg]
   (if (map? arg)
     (serve (or (:plug arg) (:handler arg)) arg)
     (serve arg {})))
  ([handler opts]
   (let [host (let [ip (:ip opts)]
                (cond
                  (string? ip) ip
                  (tuple? ip) (str (elem ip 0) "." (elem ip 1) "." (elem ip 2) "." (elem ip 3))
                  :else (or (ec.sys/env "HOST") "127.0.0.1")))
         port (if (contains? opts :port) (:port opts) (bl.serve/port 4000))
         wrapped (if (and (not= "release" (ec.sys/env "BEAM_LISP_IMAGE"))
                          (not= "0" (ec.sys/env "BL_DEV_PIN")))
                   (try
                     (ec.sys/ensure-loaded "live.dev-pin")
                     ((ec.ns/fetch "live.dev-pin" "wrap-plug") handler)
                     (catch _ handler))
                   handler)
         h (ec.http/serve! host port wrapped)]
     (tuple :ok h))))

(defn stop [server]
  (ec.http/stop! (if (tuple? server) (elem server 1) server)))

;; ── Native `live.app` Adapter (Unified Zero-JS WASM `ui.internal.compat`) ──

(ns live.app)
(defmacro defscreen [nm params & body] `(defn ~nm ~params ~@body))

(defn client-js []
  (let [p (ec.io.path/join (web/runtime-dir) "../packages/ui/src/render/wasm_abi.js")]
    (if (ec.io.files/exists? p) (ec.io.files/read p) "")))

(defn render-page [app-spec me route]
  (ec.sys/ensure-loaded "ui.internal.compat")
  ((ec.ns/fetch "ui.internal.compat" "render-page") app-spec me route))

(defn serve
  ([app-spec] (serve app-spec {}))
  ([app-spec opts]
   (ec.sys/ensure-loaded "ui.internal.compat")
   ((ec.ns/fetch "ui.internal.compat" "serve") app-spec opts)))

(defn stop! [srv]
  (ec.sys/ensure-loaded "ui.internal.compat")
  ((ec.ns/fetch "ui.internal.compat" "stop!") srv))

;; ── Legacy `fjall/*` and `BeamLisp.Native.Datom.StoreFjall/*` spellings ────
;; `datom.store.fjall` and the offline tools still call the old NIF names. On
;; the native runtime each one is the Enchant store (`ec.data.store`); values
;; are `datom.codec.value` slots, decoded in Enchant.

(ns fjall)
(defn open [dir] (ec.data.store/open dir))
(defn close [h] (ec.data.store/close h))
(defn get [h k] (ec.data.store/get h k nil))
(defn put [h k v] (ec.data.store/put! h k v false))
(defn delete [h k] (ec.data.store/delete! h k false))
(defn cas [h k expected new-v] (ec.data.store/cas! h k expected new-v))
(defn commit [h ops] (ec.data.store/commit! h ops true))
(defn prefix [h pfx] (ec.data.store/prefix h pfx))
(defn range [h lo hi] (ec.data.store/range h lo hi))
(defn sync [h] (ec.data.store/sync! h))
(defn checkpoint [h] (ec.data.store/checkpoint! h))
(defn stats [h] (ec.data.store/stats h))

(ns data.projection)
(defn start-incremental! [id opts] (atom {:id id :opts opts :value {}}))
(defn reader [proj] (fn [] @proj))

(ns URI)
;; application/x-www-form-urlencoded: space is `+`, as Elixir's URI does.
(defn encode_www_form [s] (ec.str/replace (ec.http/url-encode (str s)) "%20" "+"))
(defn decode_www_form [s] (ec.http/url-decode (str s)))
(defn encode
  ([s] (ec.str/replace (ec.http/url-encode (str s)) "+" "%20"))
  ([s _pred] (ec.str/replace (ec.http/url-encode (str s)) "+" "%20")))
(defn decode [s] (ec.http/url-decode (ec.str/replace (str s) "+" "%2B")))
(defn decode_query
  ([qs] (decode_query qs {}))
  ([qs acc]
   (let [raw (str (or qs ""))]
     (if (empty? raw)
       acc
       (reduce (fn [m pair]
                 (if (empty? pair)
                   m
                   (let [idx (ec.str/index-of pair "=")]
                     (if (some? idx)
                       (assoc m (ec.http/url-decode (ec.str/subs pair 0 idx))
                                (ec.http/url-decode (ec.str/subs pair (inc idx))))
                       (assoc m (ec.http/url-decode pair) "")))))
               acc
               (ec.str/split raw "&"))))))
(defn encode_query [m]
  (ec.str/join "&"
    (map (fn [[k v]] (str (encode_www_form (name k)) "=" (encode_www_form v)))
         (seq m))))

(ns Plug.Conn)
(defn get_peer_data [conn]
  {:address (or (:remote-ip conn) (tuple 127 0 0 1))
   :port (or (:remote-port conn) 0)
   :ssl_cert nil})
(defn get_req_header [conn k]
  (let [lk (ec.str/downcase (str k))
        hdrs (or (:headers conn) (:req_headers conn) {})
        v (if (map? hdrs)
            (get hdrs lk)
            (some (fn [p] (when (= (ec.str/downcase (str (elem p 0))) lk) (elem p 1))) hdrs))]
    (if (nil? v) (list) (if (list? v) v (list (str v))))))
(defn delete_req_header [conn k]
  (update conn :headers dissoc (ec.str/downcase (str k))))
(defn read_body
  ([conn] (read_body conn nil))
  ([conn _opts] (tuple :ok (or (:body conn) "") conn)))
(defn put_resp_header [conn k v]
  (assoc-in conn [:resp-headers (ec.str/downcase (str k))] (str v)))
(defn put_resp_content_type [conn ct]
  (put_resp_header conn "content-type" ct))
(defn send_resp [conn status body]
  (assoc conn :status status :resp-body body :state :sent :halted true))
(defn halt [conn] (assoc conn :halted true))
(defn assign [conn k v] (assoc-in conn [:assigns k] v))
(defn fetch_query_params [conn] conn)

(ns lsp)
(defn analyzed
  ([src] (dev.source/analyze-source "buffer.bl" (str src)))
  ([path src] (dev.source/analyze-source (str path) (str src))))

(ns bl.check)
(defn analyze-source
  ([src] (dev.source/analyze-source "source.bl" (str src)))
  ([path src] (dev.source/analyze-source (str path) (str src))))

(ns codebase)
(defn node-form [n] n)
(defn node-items [n]
  (cond
    (or (list? n) (vector? n) (seq? n)) (vec n)
    :else []))
(defn defn-form [form]
  (when (and (or (list? form) (seq? form))
             (>= (count form) 2)
             (contains? #{"defn" "defn-"} (str (first form))))
    (str (second form))))
(defn name-annotation [_node] nil)
(defn line-of [_form default-line] (or default-line 1))
(defn node-data [n]
  (cond
    (map? n) (reduce (fn [m [k v]] (assoc m (node-data k) (node-data v))) {} (seq n))
    (vector? n) (mapv node-data n)
    (or (list? n) (seq? n)) (apply list (map node-data n))
    (symbol? n) (str n)
    :else n))
(defn index-source
  ([idx ns-name src] (index-source idx ns-name src {}))
  ([idx ns-name src _opts]
   (let [info (dev.source/analyze-source (str ns-name ".bl") (str src))]
     (assoc (or idx {}) (str ns-name) info))))

(ns bl.dev-source)
(defn inspect-source [mode _opts src]
  (let [info (dev.source/analyze-source "playground.bl" (str src))]
    (case mode
      :quick-check {:ok (:ok info) :diagnostics (:diagnostics info) :forms (:forms info)}
      :outline {:ok (:ok info) :ns (:ns info) :outline (:outline info)}
      info)))

(ns counters)
(defn new [size _opts] (atom (vec (repeat size 0))))
(defn get [ref ix] (nth @ref (dec ix) 0))
(defn put [ref ix val] (swap! ref assoc (dec ix) val) :ok)
(defn add [ref ix incr] (swap! ref update (dec ix) + incr) :ok)
(defn sub [ref ix decr] (swap! ref update (dec ix) - decr) :ok)
(defn info [ref] {:size (count @ref) :memory (* 8 (count @ref))})

(ns BeamLisp.CompilerData)
(defn check_closed_etf! [x] x)
(defn check_first_order! ([x] x) ([x _opts] x))
(defn check_persisted_data! [x] x)

(ns Code)
(defn ensure_loaded? [m]
  (let [nm (if (or (keyword? m) (symbol? m)) (name m) (str m))]
    (or (ec.sys/loaded-ns? nm)
        (try (ec.sys/ensure-loaded nm) true (catch _ false)))))

(ns GenServer)
(defn stop [_s & _rest] :ok)

(ns Atom)
(defn to_string [a] (ec.data.codec/atom-to-string a :utf8))

(ns global)
(def ^:private __gnames (ec.table/new :__ec_global_names__))
(defn set_lock [& _] true)
(defn del_lock [& _] true)
(defn whereis_name [k]
  (let [p (ec.table/get __gnames k :undefined)]
    (if (and (not= p :undefined) (ec.system.process/alive? p)) p :undefined)))
(defn register_name [k pid]
  (let [cur (whereis_name k)]
    (if (= cur :undefined)
      (do (ec.table/put __gnames k pid) :yes)
      :no)))
(defn unregister_name [k] (ec.table/delete __gnames k) :ok)

(ns httpc)
(defn- to-str [x]
  (cond
    (nil? x) ""
    (string? x) x
    (or (list? x) (vector? x) (seq? x)) (ec.str/from-unicode x)
    :else (str x)))
(defn- parse-httpc-headers [hs ct]
  (let [base (reduce (fn [m h]
                       (cond
                         (tuple? h) (assoc m (to-str (elem h 0)) (to-str (elem h 1)))
                         (and (vector? h) (>= (count h) 2)) (assoc m (to-str (nth h 0)) (to-str (nth h 1)))
                         :else m))
                     {} (or hs (list)))]
    (if (and ct (not= "" ct) (not (some (fn [[k _]] (= "content-type" (ec.str/downcase k))) (seq base))))
      (assoc base "content-type" ct)
      base)))
(defn- extract-timeout [http-opts]
  (or (some (fn [o]
              (when (and (tuple? o) (or (= :timeout (elem o 0)) (= :connect_timeout (elem o 0))))
                (let [v (elem o 1)] (when (int? v) v))))
            (or http-opts (list)))
      30000))
(defn- opt-val [opts key default]
  (loop [xs (seq (or opts (list)))]
    (if (nil? xs)
      default
      (let [o (first xs)]
        (if (and (or (tuple? o) (vector? o))
                 (= key (if (tuple? o) (elem o 0) (first o))))
          (if (tuple? o) (elem o 1) (second o))
          (recur (next xs)))))))

(defn cancel_request [rid]
  (ec.http/stream-cancel rid))
;; Native streams push every chunk; `stream_next` has no window to open.
(defn stream_next [_handler] :ok)
;; Native HTTPS always verifies the peer chain and hostname.
(defn ssl_verify_host_options [_wildcard?] (list (tuple :verify :verify_peer)))

(defn request
  ([url] (request :get (tuple url (list)) (list) (list)))
  ([method req http-opts opts]
   (try
     (let [url (to-str (elem req 0))
           m-str (ec.str/upcase (name method))
           raw-hdrs (when (>= (ec.core.collections.tuple/size req) 2) (elem req 1))
           ct (when (>= (ec.core.collections.tuple/size req) 3) (to-str (elem req 2)))
           body (when (>= (ec.core.collections.tuple/size req) 4) (elem req 3))
           hdrs (parse-httpc-headers raw-hdrs ct)
           timeout-ms (extract-timeout http-opts)
           sync? (opt-val opts :sync true)
           stream-mode (opt-val opts :stream nil)]
       (if (and (false? sync?) (or (= stream-mode :self)
                                   (and (tuple? stream-mode) (= :self (elem stream-mode 0)))))
         (ec.http/stream-start {:method m-str :url url :body (or body "") :headers hdrs :timeout-ms timeout-ms
                                :max-body-size (opt-val opts :max_body_size nil)
                                :once (and (tuple? stream-mode) (= :once (elem stream-mode 1)))})
         (let [res (ec.http/request {:method m-str :url url :body (or body "") :headers hdrs :timeout-ms timeout-ms})
               st (or (:status res) 200)
               reason (or (:reason res) "OK")
               rb (or (:body res) "")
               rh (apply list (map (fn [[k v]] (tuple (String/to_charlist (str k)) (String/to_charlist (str v))))
                                   (seq (or (:headers res) {}))))]
           (tuple :ok (tuple (tuple (String/to_charlist "HTTP/1.1") st (String/to_charlist reason)) rh rb)))))
     (catch e (tuple :error (ex-message e))))))

(ns BeamLisp.SourceGraph)
(defn header [src]
  (let [info (dev.source/analyze-source "src.bl" (str src))]
    [(:ns info) (vec (or (:requires info) []))]))
(defn header* [src] (header src))
(defn cycles [_ks _m] [])

(ns unicode)
(defn characters_to_list [s & _opts] (String/to_charlist (str s)))
(defn characters_to_binary [x & _opts] (ec.str/from-unicode x))
(defn characters_to_nfd_binary [s] (str s))
(defn characters_to_nfc_binary [s] (str s))

(ns ThousandIsland)
(defn listener_info [srv]
  (let [p (if (map? srv) (:port srv) (ec.http/server-port srv))]
    (tuple :ok (tuple (tuple 127 0 0 1) p))))

(ns Supervisor)
(defn stop [pid & _opts]
  (try (ec.http/stop! (if (tuple? pid) (elem pid 1) pid)) (catch _ nil))
  :ok)

(ns atomics)
(defn new [sz _opts]
  (let [t (ec.table/new-anon)]
    (dotimes [i sz] (ec.table/put t (inc i) 0))
    t))
(defn get [ref ix] (or (ec.table/get ref ix 0) 0))
(defn put [ref ix v] (ec.table/put ref ix v) :ok)
(defn add [ref ix incr] (ec.table/put ref ix (+ (get ref ix) incr)) :ok)
(defn add_get [ref ix incr] (let [nv (+ (get ref ix) incr)] (ec.table/put ref ix nv) nv))
(defn sub [ref ix decr] (add ref ix (- 0 decr)))
(defn sub_get [ref ix decr] (add_get ref ix (- 0 decr)))
(defn exchange [ref ix nv] (let [old (get ref ix)] (ec.table/put ref ix nv) old))
(defn compare_exchange [ref ix exp nv]
  (let [cur (get ref ix)]
    (if (= cur exp) (do (ec.table/put ref ix nv) :ok) cur)))

(ns logger)
(def ^:private __logger_tbl (ec.table/new :ec_logger_state))
(defn get_primary_config []
  (or (ec.table/get __logger_tbl :primary nil) {:level :info :filters (list)}))
(defn set_primary_config
  ([cfg] (ec.table/put __logger_tbl :primary (if (map? cfg) cfg {})) :ok)
  ([k v]
   (let [cur (get_primary_config)]
     (ec.table/put __logger_tbl :primary (assoc cur k v))
     :ok)))
(defn add_handler [id mod cfg]
  (let [m (merge {:id id :module mod :level :all :config {}} (if (map? cfg) cfg {}))]
    (ec.table/put __logger_tbl [:handler id] m)
    (let [ids (or (ec.table/get __logger_tbl :handler_ids nil) #{})]
      (ec.table/put __logger_tbl :handler_ids (conj ids id)))
    :ok))
(defn remove_handler [id]
  (ec.table/delete __logger_tbl [:handler id])
  (let [ids (or (ec.table/get __logger_tbl :handler_ids nil) #{})]
    (ec.table/put __logger_tbl :handler_ids (disj ids id)))
  :ok)
(defn get_handler_config [id]
  (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
    (tuple :ok h)
    (tuple :error :not_found)))
(defn set_handler_config
  ([id cfg]
   (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
     (do (ec.table/put __logger_tbl [:handler id] (merge h (if (map? cfg) cfg {}))) :ok)
     (tuple :error :not_found)))
  ([id k v]
   (if-let [h (ec.table/get __logger_tbl [:handler id] nil)]
     (do (ec.table/put __logger_tbl [:handler id] (assoc h k v)) :ok)
     (tuple :error :not_found))))
(defn get_handler_ids []
  (apply list (or (ec.table/get __logger_tbl :handler_ids nil) #{})))
(defn add_primary_filter [fid f]
  (let [cur (get_primary_config)
        fs (filter (fn [x] (not= fid (ec.core.collections.tuple/element-at-1 1 x))) (or (:filters cur) (list)))]
    (ec.table/put __logger_tbl :primary (assoc cur :filters (cons (tuple fid f) fs)))
    :ok))
(defn remove_primary_filter [fid]
  (let [cur (get_primary_config)
        fs (filter (fn [x] (not= fid (ec.core.collections.tuple/element-at-1 1 x))) (or (:filters cur) (list)))]
    (ec.table/put __logger_tbl :primary (assoc cur :filters (apply list fs)))
    :ok))
(defn log [& _] :ok)

(ns Port)
(defn info
  ([p] (when (ec.core.types/port? p) (list (tuple :name "port"))))
  ([p _item] (when (ec.core.types/port? p) (tuple :name "port"))))
(defn close [p] (ec.system.process/port-close p) true)
(defn command [p data] (ec.system.process/write-port p data))

(ns global)
(defn trans ([_id f] (f)) ([_id f _nodes] (f)) ([_id f _nodes _retries] (f)))

(ns reload.state)
(def ^:private __rs_tbl (ec.table/new :__ec_reload_state__))
(defn get
  ([key] (get key nil))
  ([key default]
   (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
     (if (= v :__rs_missing__) default
       (if (atom? v) @v v)))))
(defn cell! [key initial]
  (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
    (cond
      (atom? v) v
      (not= v :__rs_missing__)
      (throw (ex-info "Runtime cell has a different value" {:kind :invalid-runtime-cell :resource key}))
      :else
      (let [c (atom initial)]
        (ec.table/put __rs_tbl key c)
        c))))
(defn put! [key value]
  (let [v (ec.table/get __rs_tbl key :__rs_missing__)]
    (if (atom? v)
      (reset! v value)
      (do (ec.table/put __rs_tbl key value) value))))
(defn bind! [cells]
  (doseq [[k v] cells]
    (ec.table/put __rs_tbl k v))
  :ok)
(defn get-and-update! [key initial action]
  (let [cell (cell! key initial)]
    (loop []
      (let [before @cell
            outcome (action before)
            res (elem outcome 0)
            after (elem outcome 1)]
        (if (compare-and-set! cell before after) res (recur))))))
(defn- local-key [key] (tuple :reload.state/local key))
(defn local
  ([key] (local key nil))
  ([key default]
   (let [entry (ec.system.process/pdict-get (local-key key))]
     (if (= :undefined entry) default (elem entry 0)))))
(defn with-local [key value action]
  (let [address (local-key key)
        prior (ec.system.process/pdict-put address (tuple value))]
    (try (action)
      (finally
        (if (= :undefined prior) (ec.system.process/clear-local address) (ec.system.process/pdict-put address prior))))))

(ns zlib)
(defn compress [b] (ec.data.bytes/zlib-compress b))
(defn uncompress [b] (ec.data.bytes/zlib-uncompress b))
(defn gzip [b] (ec.data.bytes/gzip b))
(defn gunzip [b] (ec.data.bytes/gunzip b))

(ns Date)
(defn- floor-div [a b]
  (let [q (quot a b) r (rem a b)]
    (if (and (not= r 0) (or (and (< a 0) (> b 0)) (and (> a 0) (< b 0)))) (dec q) q)))
(defn- civil-from-unix-days [z0]
  ;; Howard Hinnant civil_from_days: Unix epoch day 0 = 1970-01-01
  (let [z (+ z0 719468)
        era (floor-div z 146097)
        doe (- z (* era 146097))
        yoe (quot (- doe (quot doe 1460) (- (quot doe 36524)) (quot doe 146096)) 365)
        y (+ yoe (* era 400))
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
        m (if (< mp 10) (+ mp 3) (- mp 9))
        yr (if (<= m 2) (inc y) y)]
    {:__struct__ :Elixir.Date :year yr :month m :day d}))
(defn- unix-days-from-civil [y0 m0 d]
  (let [y (if (<= m0 2) (dec y0) y0)
        era (floor-div y 400)
        yoe (- y (* era 400))
        mp (if (> m0 2) (- m0 3) (+ m0 9))
        doy (+ (quot (+ (* 153 mp) 2) 5) (dec d))
        doe (+ (* yoe 365) (quot yoe 4) (- (quot yoe 100)) doy)]
    (- (+ (* era 146097) doe) 719468)))
(defn new! [y m d] {:__struct__ :Elixir.Date :year y :month m :day d})
(defn from_gregorian_days [gdays] (civil-from-unix-days (- gdays 719528)))
(defn to_gregorian_days [d] (+ (unix-days-from-civil (:year d) (:month d) (:day d)) 719528))
(defn utc_today [] (civil-from-unix-days (floor-div (ec.core.time/system-time :millisecond) 86400000)))
(defn add [d n] (civil-from-unix-days (+ (unix-days-from-civil (:year d) (:month d) (:day d)) n)))
(defn diff [a b] (- (to_gregorian_days a) (to_gregorian_days b)))
(defn- pad2 [n] (if (< n 10) (str "0" n) (str n)))
(defn- pad4 [n] (let [s (str n)] (cond (>= (count s) 4) s (= (count s) 3) (str "0" s) (= (count s) 2) (str "00" s) :else (str "000" s))))
(defn to_iso8601 [d] (str (pad4 (:year d)) "-" (pad2 (:month d)) "-" (pad2 (:day d))))
(defn from_iso8601! [s]
  (let [parts (ec.str/split (str s) "-")]
    (new! (String/to_integer (nth parts 0))
          (String/to_integer (nth parts 1))
          (String/to_integer (nth parts 2)))))
(defn from_iso8601 [s]
  (try
    (let [parts (ec.str/split (str s) "-")]
      (if (= (count parts) 3)
        (let [y (String/to_integer (nth parts 0))
              m (String/to_integer (nth parts 1))
              d (String/to_integer (nth parts 2))]
          (if (and (>= m 1) (<= m 12) (>= d 1) (<= d 31))
            (tuple :ok (new! y m d))
            (tuple :error :invalid_date)))
        (tuple :error :invalid_format)))
    (catch _ (tuple :error :invalid_format))))

(ns BeamLisp.BuildPlan)
(defn as-list [xs] (if (list? xs) xs (apply list (or xs []))))
(defn index-by [f xs]
  (reduce (fn [m x] (let [k (f x)] (if (some? k) (assoc m k x) m))) {} (or xs [])))
(defn ns-form? [form]
  (and (or (list? form) (seq? form)) (= 'ns (first form))))
(defn header-of [form]
  (when (ns-form? form)
    (let [nm (str (second form))]
      [nm []])))
(defn javascript-forms? [forms]
  (boolean (some (fn [f] (and (ns-form? f) (ec.str/contains? (pr-str f) ":javascript"))) (or forms []))))
(defn build-content-parts [content]
  (let [s (str content)
        h (ec.io.crypto/hex-encode (ec.io.crypto/sha256 s) :lower)
        hdr (BeamLisp.SourceGraph/header s)]
    {:hash h :iface h :inames [] :refs [] :headers (if (first hdr) (list hdr) (list)) :javascript? false}))
(defn assemble [label parts]
  (let [hdrs (or (:headers parts) (list))
        h (or (first hdrs) [nil []])]
    {:path label :ns (first h) :reqs (second h)
     :hash (:hash parts) :iface (:iface parts)
     :inames (or (:inames parts) []) :refs (or (:refs parts) [])}))
(defn node-from [path content]
  (assemble path (build-content-parts content)))
(defn plan [nodes]
  {:order (vec (or nodes [])) :cycles []})
(defn node-signature [nodes]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str (sort-by :path (or nodes [])))) :lower))
(defn key_from_nodes [ns nodes]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str ns ":" (node-signature nodes))) :lower))
(defn nodes_for [_ns _resolve seed _node-of] (vec (or seed [])))
(defn nodes_from_resolver [_ns _resolver] [])

(ns vm.manager)
(def MANAGER :ec_vm_manager)
(defn start [& _opts] :ok)
(defn ensure [spec] (ec.realm/create spec))
(defn open [spec] (ec.realm/create spec))
(defn get-vm [id] (ec.realm/get (str id)))
(defn list-vms [] (ec.realm/list))
(defn validate-spec! [spec] spec)
(defn validate-root! [root] root)
(defn observe-sources [& _] {})
(defn drain [id]
  (let [svcs (ec.realm/drain! (str id))]
    (doseq [s svcs]
      (when-let [pid (:pid s)]
        (when (Process/alive? pid)
          (try (ec.system.process/send pid [:stop (ec.system.process/self) (ec.system.process/make-ref)]) (catch _ nil))))))
  :ok)
(defn shutdown []
  (doseq [r (ec.realm/list)]
    (drain (:id r)))
  :ok)

(ns vm.service)
(defn- service-loop [value stop-fn]
  (receive
    [:ready from ref]
    (do (ec.system.process/send from [:ready ref value])
        (service-loop value stop-fn))
    [:apply from ref action]
    (let [res (try {:ok (action value)} (catch e {:error e}))]
      (ec.system.process/send from [:applied ref res])
      (service-loop value stop-fn))
    [:stop from ref]
    (do (try (when (fn? stop-fn) (stop-fn value)) (catch _ nil))
        (ec.system.process/send from [:stopped ref]))
    [:vm-service-stop from ref]
    (do (try (when (fn? stop-fn) (stop-fn value)) (catch _ nil))
        (ec.system.process/send from [:vm-service-stopped ref]))))

(defn value [pid]
  (let [ref (ec.system.process/make-ref)
        mon (ec.system.process/monitor pid)]
    (ec.system.process/send pid [:ready (ec.system.process/self) ref])
    (receive
      [:ready seen v] :when (= seen ref)
      (do (ec.system.process/demonitor mon) {:pid pid :value v})
      [:DOWN seen :process _ reason] :when (= seen mon)
      (throw (ex-info "Service failed before readiness" {:reason reason}))
      (after 30000
        (ec.system.process/demonitor mon)
        (throw (ex-info "Service readiness timed out" {:pid pid}))))))

(defn lookup [realm slot]
  (when-let [entry (ec.realm/get-service (str realm) (name slot))]
    (when (Process/alive? (:pid entry))
      (try (value (:pid entry)) (catch _ nil)))))

(defn apply! [pid action]
  (let [ref (ec.system.process/make-ref)
        mon (ec.system.process/monitor pid)]
    (ec.system.process/send pid [:apply (ec.system.process/self) ref action])
    (receive
      [:applied seen res] :when (= seen ref)
      (do (ec.system.process/demonitor mon)
          (if (contains? res :error) (throw (:error res)) (:ok res)))
      [:DOWN seen :process _ reason] :when (= seen mon)
      (throw (ex-info "Service operation interrupted" {:reason reason})))))

(defn acquire [realm slot identity init-fn stop-fn]
  (let [rid (str realm)
        sname (name slot)
        existing (ec.realm/get-service rid sname)]
    (if (and existing (Process/alive? (:pid existing)) (= (:identity existing) identity))
      (value (:pid existing))
      (let [parent (ec.system.process/self)
            init-ref (ec.system.process/make-ref)
            pid (ec.system.process/spawn
                  (fn []
                    (try
                      (let [val (init-fn)]
                        (ec.system.process/send parent [:ec-svc-up init-ref (ec.system.process/self) val])
                        (service-loop val stop-fn))
                      (catch e
                        (ec.system.process/send parent [:ec-svc-err init-ref e])))))
            mon (ec.system.process/monitor pid)]
        (receive
          [:ec-svc-up seen child val] :when (= seen init-ref)
          (do
            (ec.system.process/demonitor mon)
            (ec.realm/put-service! rid sname {:pid child :identity identity :value val})
            {:pid child :value val})
          [:ec-svc-err seen e] :when (= seen init-ref)
          (do
            (ec.system.process/demonitor mon)
            (throw e))
          [:DOWN seen :process _ reason] :when (= seen mon)
          (throw (ex-info "Service startup exited" {:reason reason}))
          (after 30000
            (ec.system.process/demonitor mon)
            (throw (ex-info "Service startup timed out" {:realm rid :slot sname}))))))))

(defn stop! [pid]
  (if (not (Process/alive? pid))
    :ok
    (let [ref (ec.system.process/make-ref)
          mon (ec.system.process/monitor pid)]
      (ec.system.process/send pid [:stop (ec.system.process/self) ref])
      (receive
        [:stopped seen] :when (= seen ref)
        (do (ec.system.process/demonitor mon) :ok)
        [:DOWN seen :process _ _] :when (= seen mon)
        :ok
        (after 5000
          (ec.system.process/demonitor mon)
          :ok)))))

(ns json)
(defn decode
  ([s] (ec.data.json/decode s))
  ([s _acc _decoders] (tuple (ec.data.json/decode s) nil "")))
(defn encode [x] (ec.data.json/encode x))
(defn encode_value [x _enc] (ec.data.json/encode x))

;; ============================================================================
;; 11. Wave 7b — DynamicSupervisor, Task, Plug.Head, Plug.Conn/send_file,
;;     BeamLisp.Supervisor, BeamLisp.Refs/spawn_owned, ReloadWatcher
;; ============================================================================

(ns Plug.Conn)
(defn send_file
  ([conn status path]
   (assoc conn :status status :resp-body (ec.io.files/read path) :state :sent :halted true))
  ([conn status path _offset _length]
   (send_file conn status path)))

(ns Plug.Head)
(defn init [opts] opts)
(defn call [conn _opts] conn)

(ns BeamLisp.Supervisor)
(defn server
  ([id spec arg] (server id spec arg {}))
  ([id spec arg opts]
   {:id id
    :type :worker
    :start (fn []
             (let [p (proc.server/start-link spec arg)]
               (if (tuple? p) p (tuple :ok p))))
    :opts opts}))

(ns DynamicSupervisor)
(def ^:private __ds_tbl (ec.table/new :__ec_dyn_sups__))
(defn start_link [& _opts]
  (let [children (atom {})
        sup-pid (ec.system.process/spawn (fn []
                                 (loop []
                                   (receive
                                     :stop :ok
                                     _ (recur)))))]
    (ec.table/put __ds_tbl sup-pid children)
    (tuple :ok sup-pid)))
(defn start_child [sup spec]
  (try
    (let [children (ec.table/get __ds_tbl sup nil)
          start-fn (if (map? spec) (:start spec) nil)
          res (cond
                (fn? start-fn) (start-fn)
                (and (tuple? start-fn) (>= (ec.core.collections.tuple/size start-fn) 3))
                  (ec.core.functions/apply (elem start-fn 0) (elem start-fn 1) (elem start-fn 2))
                (fn? spec) (let [p (ec.system.process/spawn spec)] (tuple :ok p))
                :else (tuple :error :invalid-child-spec))]
      (if (and (tuple? res) (= :ok (elem res 0)))
        (let [pid (elem res 1)
              cid (if (map? spec) (or (:id spec) pid) pid)]
          (when children (swap! children assoc pid {:id cid :pid pid :type (or (:type spec) :worker)}))
          res)
        res))
    (catch e (tuple :error (ex-message e)))))
(defn terminate_child [sup pid]
  (let [children (ec.table/get __ds_tbl sup nil)]
    (when children (swap! children dissoc pid))
    (try (ec.system.process/exit pid :shutdown) (catch _ nil))
    :ok))
(defn which_children [sup]
  (let [children (ec.table/get __ds_tbl sup nil)]
    (if children
      (apply list
        (for [[pid info] @children
              :when (ec.system.process/alive? pid)]
          (tuple (:id info) pid (:type info) (list))))
      (list))))

(ns Supervisor)
(defn which_children [sup]
  (DynamicSupervisor/which_children sup))

(ns BeamLisp.ReloadWatcher)
(defn start_link [& _opts]
  (let [pid (ec.system.process/spawn (fn [] (receive :stop :ok)))]
    (tuple :ok pid)))

(ns Task)
(defn async [f]
  (let [owner (ec.system.process/self)
        ref (ec.system.process/make-ref)
        pid (ec.system.process/spawn
              (fn []
                (try
                  (let [v (f)]
                    (ec.system.process/send owner (tuple :__task_res__ ref v)))
                  (catch e
                    (ec.system.process/send owner (tuple :__task_err__ ref e))))))]
    {:owner owner :pid pid :ref ref}))
(defn yield
  ([task] (yield task 5000))
  ([task timeout-ms]
   (let [ref (:ref task)
         ms (if (= timeout-ms :infinity) 86400000 (or timeout-ms 5000))]
     (receive
       [:__task_res__ r v] :when (= r ref) (tuple :ok v)
       [:__task_err__ r e] :when (= r ref) (tuple :exit e)
       (after ms nil)))))
(defn await
  ([task] (await task 5000))
  ([task timeout-ms]
   (let [res (yield task timeout-ms)]
     (cond
       (nil? res) (throw (ex-info "Task/await timeout" {:timeout timeout-ms}))
       (= :ok (elem res 0)) (elem res 1)
       :else (throw (elem res 1))))))
(defn shutdown
  ([task] (shutdown task 5000))
  ([task _timeout]
   (when-let [p (:pid task)]
     (try (ec.system.process/exit p :kill) (catch _ nil)))
   nil))

(ns Bandit)
(defn start_link [opts]
  (let [m (if (map? opts)
            opts
            (reduce (fn [acc item]
                      (if (tuple? item)
                        (assoc acc (elem item 0) (elem item 1))
                        acc))
                    {} (or opts (list))))
        port (or (:port m) 0)
        ip (:ip m)
        host (cond
               (string? ip) ip
               (tuple? ip) (join "." (map str (ec.core.collections.tuple/to-list ip)))
               :else "127.0.0.1")
        plug (:plug m)
        handler (cond
                  (fn? plug)
                  (fn [conn]
                    (try (plug conn nil)
                      (catch e
                        (if (ec.str/contains? (str (ex-message e)) "fn/2")
                          (plug conn)
                          (throw e)))))
                  (tuple? plug)
                  (let [pmod (elem plug 0) popts (elem plug 1)]
                    (fn [conn] (ec.core.functions/apply pmod :call (list conn popts))))
                  :else (fn [conn] conn))
        srv (ec.http/serve! host port handler)]
    (tuple :ok srv)))

;; ============================================================================
;; 12. Wave 7c — Req, Plug.Conn chunked, System/trap_signal, DateTime/shift_zone!,
;;     file/change_mode, String/{duplicate,to_integer}, ec.system/memory
;; ============================================================================

(ns Plug.Conn)
(defn send_chunked [conn status]
  (assoc conn :status status :resp-body "" :state :chunked))
(defn chunk [conn data]
  (let [cur (or (:resp-body conn) "")
        combined (if (and (string? cur) (string? data))
                   (str cur data)
                   (ec.data.bytes/from-iolist (list cur data)))]
    (tuple :ok (assoc conn :resp-body combined))))

(ns Req)
(defn request [opts]
  (try
    (let [m (if (map? opts)
              opts
              (reduce (fn [acc item]
                        (if (tuple? item)
                          (assoc acc (elem item 0) (elem item 1))
                          acc))
                      {} (or opts (list))))
          url (str (:url m))
          meth (ec.str/upcase (name (or (:method m) :get)))
          raw-hdrs (:headers m)
          hdrs (cond
                 (map? raw-hdrs) raw-hdrs
                 :else (reduce (fn [acc item]
                                 (cond
                                   (tuple? item) (assoc acc (str (elem item 0)) (str (elem item 1)))
                                   (and (vector? item) (>= (count item) 2)) (assoc acc (str (nth item 0)) (str (nth item 1)))
                                   :else acc))
                               {} (or raw-hdrs (list))))
          body (or (:body m) "")
          timeout-ms (or (:receive_timeout m) 30000)
          res (ec.http/request {:method meth :url url :headers hdrs :body body :timeout-ms timeout-ms})
          st (or (:status res) 200)
          rb (or (:body res) "")
          rh (or (:headers res) {})
          resp-map {:status st :headers rh :body rb}
          into-fn (:into m)]
      (when (fn? into-fn)
        (into-fn (tuple :data rb) (tuple m resp-map)))
      (tuple :ok resp-map))
    (catch e (tuple :error (ex-message e)))))

(ns BeamLisp.Compiler)
(defn read_data [source] (ec.edn/read-string (str source)))
(defn read-data [source] (read_data source))
(defn read_all_data [source] (apply list (ec.edn/read-string-all (str source))))
(defn read-all-data [source] (read_all_data source))

(ns BeamLisp.Tiers)
(defn priv_root [] (web/runtime-dir))

;; Ensure `(list)` returns empty list `'()` (not `nil` from Clojure variadic `[& xs]`).

(ns inet)
(defn port [sock] (ec.io.net/port sock))
(defn peername [sock] (ec.io.net/peername sock))
(defn sockname [sock] (ec.io.net/sockname sock))
(defn getopts [sock opt-list]
  (let [results (mapv (fn [opt]
                        (if (and (tuple? opt) (= :raw (elem opt 0)))
                          (let [r (ec.io.net/getsockopt-raw sock (elem opt 1) (elem opt 2) (elem opt 3))]
                            (when (= :ok (elem r 0)) (elem r 1)))
                          nil))
                      (or opt-list (list)))]
    (if (every? some? results)
      (tuple :ok (apply list results))
      (tuple :error :einval))))
(defn setopts [sock opts]
  (let [active (some (fn [o]
                       (when (and (or (tuple? o) (vector? o))
                                  (= :active (if (tuple? o) (elem o 0) (first o))))
                         (if (tuple? o) (elem o 1) (second o))))
                     (or opts (list)))]
    (if (= active :once)
      (ec.io.net/setopts-active-once sock false)
      :ok)))

(ns ssl)
(defn- unwrap-ssl [sock]
  (if (and (tuple? sock) (= :sslsocket (elem sock 0)))
    (elem sock 1)
    sock))
(defn- ssl-opt-str [opts key]
  (some (fn [o]
          (when (and (or (tuple? o) (vector? o))
                     (= key (if (tuple? o) (elem o 0) (first o))))
            (let [v (if (tuple? o) (elem o 1) (second o))]
              (cond
                (string? v) v
                (or (list? v) (vector? v) (seq? v)) (ec.str/from-unicode v)
                :else (str v)))))
        (or opts (list))))
(defn handshake
  ([sock opts] (handshake sock opts :infinity))
  ([sock opts timeout]
   (let [cert (or (ssl-opt-str opts :certfile) "")
         key (or (ssl-opt-str opts :keyfile) cert)
         t (if (integer? timeout) timeout nil)]
     (ec.tls/handshake sock cert key t))))
(defn send [sock data] (ec.io.net/send (unwrap-ssl sock) data))
(defn recv
  ([sock len] (ec.io.net/recv (unwrap-ssl sock) len nil))
  ([sock len timeout]
   (ec.io.net/recv (unwrap-ssl sock) len (if (= timeout :infinity) nil timeout))))
(defn close [sock] (ec.io.net/close (unwrap-ssl sock)))
(defn controlling_process [sock pid] (ec.io.net/controlling-process (unwrap-ssl sock) pid))
(defn setopts [sock opts]
  (let [active (some (fn [o]
                       (when (and (or (tuple? o) (vector? o))
                                  (= :active (if (tuple? o) (elem o 0) (first o))))
                         (if (tuple? o) (elem o 1) (second o))))
                     (or opts (list)))]
    (if (= active :once)
      (ec.io.net/setopts-active-once (unwrap-ssl sock) true)
      :ok)))

(ns public_key)
(defn cacerts_get [] (list))
(defn pkix_verify_hostname_match_fun [_proto] (fn [_ _] true))

(ns URI)
(defn parse [s]
  (let [raw (str (or s ""))
        ;; Match scheme://authority/path?query#fragment
        m (ec.re/find #"^(?:([A-Za-z][A-Za-z0-9+.-]*):)?(?://([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?$" raw)
        scheme (when (and m (not= "" (nth m 1))) (ec.str/downcase (nth m 1)))
        auth (when (and m (not= "" (nth m 2))) (nth m 2))
        path (when (and m (not= "" (nth m 3))) (nth m 3))
        query (when (and m (not= "" (nth m 4 nil))) (nth m 4 nil))
        frag (when (and m (not= "" (nth m 5 nil))) (nth m 5 nil))
        [userinfo hostport] (if (and auth (ec.str/contains? auth "@"))
                              (let [idx (ec.str/index-of auth "@")]
                                [(ec.str/subs auth 0 idx) (ec.str/subs auth (inc idx))])
                              [nil auth])
        [host port] (cond
                      (nil? hostport) [nil nil]
                      (ec.str/starts-with? hostport "[")
                      (if-let [bm (ec.re/find #"^\[([^\]]+)\](?::(\d+))?$" hostport)]
                        [(nth bm 1) (when-let [p (nth bm 2 nil)] (parse-long p))]
                        [hostport nil])
                      (ec.str/contains? hostport ":")
                      (let [idx (ec.str/index-of hostport ":")
                            h (ec.str/subs hostport 0 idx)
                            ps (ec.str/subs hostport (inc idx))
                            pr (ec.str/parse-int ps 10)]
                        [h (if (tuple? pr) (elem pr 0) nil)])
                      :else [hostport nil])
        port (or port (cond (= scheme "https") 443 (= scheme "http") 80 :else nil))]
    {:scheme scheme :authority auth :userinfo userinfo :host host :port port
     :path path :query query :fragment frag}))

(ns BeamLisp.Server)
(defn start
  ([spec] (proc.server/start spec nil {}))
  ([spec init-arg] (proc.server/start spec init-arg {}))
  ([spec init-arg opts] (proc.server/start spec init-arg opts)))
(defn start_link
  ([spec] (proc.server/start-link spec nil {}))
  ([spec init-arg] (proc.server/start-link spec init-arg {}))
  ([spec init-arg opts] (proc.server/start-link spec init-arg opts)))
(defn call
  ([pid req] (proc.server/call pid req))
  ([pid req timeout] (proc.server/call pid req timeout)))
(defn cast [pid msg] (proc.server/cast pid msg))
(defn stop
  ([pid] (proc.server/stop pid))
  ([pid reason] (proc.server/stop pid reason)))

(ns rand)
(defn uniform
  ([]
   (let [bs (ec.io.crypto/rand-bytes 4)
         n (ec.data.bytes/decode-unsigned bs :big)]
     (/ (* 1.0 n) 4294967296.0)))
  ([n]
   (let [bs (ec.io.crypto/rand-bytes 8)
         v (ec.data.bytes/decode-unsigned bs :big)
         k (max 1 (int n))]
     (inc (rem (if (< v 0) (- v) v) k)))))

(ns base64)
(defn encode [b] (ec.io.crypto/b64-encode b))
(defn decode [s] (ec.io.crypto/b64-decode s))

(ns public_key)
(defn generate_key [spec]
  (let [kp (ec.io.crypto/ed25519-keypair)
        pub (elem kp 0)
        seed (elem kp 1)]
    ;; Matches OTP {:ECPrivateKey, 1, seed, {:namedCurve, :ed25519}, pub, :asn1_NOVALUE}
    (tuple :ECPrivateKey 1 seed spec pub :asn1_NOVALUE)))
