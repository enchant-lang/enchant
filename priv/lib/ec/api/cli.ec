;; ec/api/cli.ec — `ec api …`: connect services, grant programs, run the broker.
(ns ec.api.cli
  (:require [clojure.string :as str]
            [ec.api.broker :as broker]
            [ec.api.catalog :as catalog]
            [credential.store :as store]
            [credential.flow :as flow]
            [credential.env :as env]))

(def USAGE
  "ec api — every API your programs use, held by one broker, granted per program.

  ec api serve                          run the broker (keep it up: work serve ec-api -- ec api serve)
  ec api services                       known services and which are connected
  ec api connect SERVICE [--account A]  store a token/API key (read from stdin, never echoed)
  ec api login SERVICE --env FILE       OAuth sign-in (google); FILE holds GOOGLE_OAUTH_CLIENT_ID/SECRET
  ec api disconnect SERVICE [--account A]
  ec api grant SERVICE PROGRAM [--ops get,post|*]
                                        PROGRAM: a script or executable path, or script:/exe:/unit: id
  ec api grants                         who may call what
  ec api revoke ID
  ec api pending                        recent refusals, each with the grant that would allow it
  ec api log [N]                        the last N decisions (default 20)
  ec api id PID                         how the broker identifies a running process

From a program:  (require '[ec.api :as api])  (api/get :github \"/user\")")

(defn- flag [args k default]
  (or (second (drop-while #(not= k %) args)) default))

(defn- positional [args]
  (loop [xs args out []]
    (cond (empty? xs) out
          (str/starts-with? (first xs) "--") (recur (drop 2 xs) out)
          :else (recur (rest xs) (conj out (first xs))))))

(defn- die [& xs] (println (apply str xs)) (ec.sys/exit 1))

(defn- read-secret
  "One line from stdin; on a terminal, raw mode so nothing is echoed."
  [prompt]
  (if (ec.tty/isatty?)
    (do (print prompt) (flush)
        (ec.tty/raw-enter)
        (try
          (loop [acc ""]
            (let [ch (ec.tty/read 1024)]
              (cond
                (= ch :eof) acc
                (nil? ch) (do (ec.os/poll [0] 100) (recur acc))
                :else (let [s (str ch)
                            i (or (str/index-of s "\r") (str/index-of s "\n"))]
                        (cond
                          (some? i) (str acc (subs s 0 i))
                          (str/includes? s "\u0003") (do (ec.tty/raw-exit) (println) (ec.sys/exit 130))
                          :else (recur (str acc s)))))))
          (finally (ec.tty/raw-exit) (println))))
    (str (or (ec.io/read-line) ""))))

(defn- program-id
  "A grant's subject from what a person types."
  [x]
  (cond
    (re-matches #"(script|exe|unit):.+" x) x
    (str/ends-with? x ".service") (str "unit:" x)
    :else
    (let [p (ec.fs/expand-path x)]
      (when-not (ec.fs/file? p) (die "ec api: no such file " p))
      (let [head (try (subs (str (ec.fs/read p)) 0 4) (catch e ""))]
        (if (= head "\u007fELF") (str "exe:" p) (str "script:" p))))))

(defn- cmd-services [ks]
  (let [{:keys [services invalid]} (broker/services)
        held (set (map (comp name first) (broker/connected ks)))]
    (doseq [[n spec] (sort-by first services)]
      (println (str (if (held n) "● " "○ ") n
                    (apply str (repeat (max 1 (- 13 (count n))) " "))
                    (:base spec) "  — " (:doc spec ""))))
    (doseq [n invalid] (println (str "✗ " n "  (services.edn entry ignored: needs an https :base and an :auth)")))))

(defn- cmd-connect [ks args]
  (let [[service] (positional args)
        account (flag args "--account" "default")
        spec (get (:services (broker/services)) service)]
    (cond
      (nil? spec) (die "ec api: unknown service " service " (see: ec api services)")
      (= :oauth2 (:auth spec)) (die "ec api: " service " uses OAuth: ec api login " service " --env FILE")
      :else
      (let [secret (str/trim (read-secret (str service " token: ")))]
        (when (= "" secret) (die "ec api: nothing entered; nothing stored"))
        (broker/connect! ks service account secret)
        (println (str "connected " service "/" account " (" (count secret) " chars, sealed in "
                      (broker/home) "/credentials)"))))))

(defn- cmd-login [ks args]
  (let [[service] (positional args)
        env-file (flag args "--env" ".env")
        prefix (str/upper-case service)
        e (env/read-file env-file)
        setting (fn [k] (or (env/lookup e (str prefix "_" k)) (ec.sys/env (str prefix "_" k))))
        cfg {:client-id (setting "OAUTH_CLIENT_ID")
             :client-secret (setting "OAUTH_CLIENT_SECRET")
             :redirect (or (setting "OAUTH_REDIRECT_URI") "http://127.0.0.1:0/callback")
             :scopes (let [s (setting "OAUTH_SCOPES")]
                       (if s (vec (str/split (str/trim s) #"\s+"))
                           ["openid" "email" "https://www.googleapis.com/auth/userinfo.profile"]))
             :state (ec.crypto/hex-encode (crypto/strong_rand_bytes 16) :lower)}]
    (when-not (= :oauth2 (:auth (get (:services (broker/services)) service)))
      (die "ec api: " service " is not an OAuth service; use: ec api connect " service))
    (when-not (and (:client-id cfg) (:client-secret cfg))
      (die "ec api: put " prefix "_OAUTH_CLIENT_ID and " prefix "_OAUTH_CLIENT_SECRET in " env-file))
    (let [begun (flow/begin! cfg)]
      (println "Open this URL to approve (listening on 127.0.0.1:" (:port begun) "):")
      (println (:url begun))
      (try (ec.sys/cmd "xdg-open" [(:url begun)] {}) (catch e nil))
      (let [got (flow/finish! cfg begun)
            grant (:ok got)]
        (if (nil? grant)
          (die "ec api: sign-in did not finish: " (pr-str (dissoc got :request)))
          (let [st (broker/credential-store ks)
                svc (keyword service)
                account (flag args "--account" "default")]
            (store/-put st svc broker/CLIENT-ACCOUNT {:client-id (:client-id cfg) :client-secret (:client-secret cfg)})
            (store/-put st svc account (assoc grant :service svc))
            (println (str "connected " service "/" account " — refresh token sealed, access renews automatically"))))))))

(defn- cmd-grant [ks args]
  (let [[service program] (positional args)
        ops (str/split (flag args "--ops" "get") #",")]
    (when-not (and service program) (die USAGE))
    (when-not (get (:services (broker/services)) service)
      (die "ec api: unknown service " service " (see: ec api services)"))
    (let [id (program-id program)]
      (when (and (str/starts-with? id "exe:") (broker/interpreter-exe? (subs id 4)))
        (println (str "warning: " (subs id 4) " is an interpreter — this grants EVERY program it runs."
                      " Grant the script instead.")))
      (let [g (broker/grant! ks id service ops)]
        (println (str "granted " (:id g) ": " id " → " service " " (str/join "," (:ops g))))))))

(defn- cmd-grants []
  (let [gs (broker/grants)]
    (when (empty? gs) (println "no grants yet — ec api grant SERVICE PROGRAM"))
    (doseq [g gs]
      (println (str (:id g) "  " (:service g) " " (str/join "," (:ops g)) "  " (:program g))))))

(defn- cmd-pending [ks]
  (let [denies (->> (broker/audit-tail 500)
                    (filter #(= :deny (:verdict %)))
                    (map #(select-keys % [:program :service :method]))
                    distinct
                    ;; a refusal a later grant already covers is not pending
                    (remove #(broker/authorize ks [(:program %)] (:service %) (:method %)))
                    (take-last 20))]
    (when (empty? denies) (println "no refusals recorded"))
    (doseq [d denies]
      (println (str "ec api grant " (:service d) " " (:program d)
                    (when-not (= "get" (:method d)) (str " --ops " (:method d))))))))

(defn- cmd-log [args]
  (doseq [e (broker/audit-tail (or (some-> (first (positional args)) parse-long) 20))]
    (println (pr-str e))))

(defn main [argv]
  (let [[cmd & args] argv]
    (case cmd
      "serve" (broker/serve!)
      "services" (cmd-services (broker/keys!))
      "connect" (cmd-connect (broker/keys!) args)
      "login" (cmd-login (broker/keys!) args)
      "disconnect" (let [[service] (positional args)]
                     (broker/disconnect! (broker/keys!) service (flag args "--account" "default"))
                     (println (str "disconnected " service " (local copy removed; revoke at the provider too)")))
      "grant" (cmd-grant (broker/keys!) args)
      "grants" (cmd-grants)
      "revoke" (if (broker/revoke! (first args)) (println "revoked" (first args)) (die "ec api: no grant " (first args)))
      "pending" (cmd-pending (broker/keys!))
      "log" (cmd-log args)
      "id" (println (pr-str (broker/identify (parse-long (str (first args))))))
      (println USAGE))))
