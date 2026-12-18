;; ec/api/cli.ec — `ec api …`: connect services, grant programs, run the broker.
(ns ^:native gateway.cli
  (:require [clojure.string :as str]
            [gateway :as broker]
            [gateway.identity :as identity]
            [gateway.catalog :as catalog]
            [credential.flow :as flow]
            [gateway.enrollment.google :as google]
            [gateway.enrollment.chatgpt :as chatgpt]
            [gateway.station :as station]
            [credential.env :as env]))

(def USAGE
  "ec api — every API your programs use, held by one broker, granted per program.

  ec api settings [--station]          manage connections on this device or Workstation
  ec api register google FILE          import a Google desktop client JSON into the vault
  ec api register chatgpt ID|FILE      register a Sign in with ChatGPT OAuth client ID
  ec api login chatgpt                 connect your ChatGPT plan in your browser
  ec api login google                  connect Calendar availability in your browser
  ec api login google-drive            connect Drive metadata
  ec api login gmail                   connect mail metadata
  ec api settings --demo [--managed]   try the offline permission flow with fictional accounts
  ec api serve --station                use personal Station connections and program grants
  ec api serve [--policy FILE]          run the broker; FILE (system mode) is a service-gateway policy.edn
  ec api services                       routes and whether a connection serves them
  ec api connect NAME [--header H] [--prefix P]
                                        store a token/API key for connection NAME (stdin, never echoed)
  ec api login NAME --env FILE          OAuth sign-in; FILE holds NAME_OAUTH_CLIENT_ID/SECRET
  ec api disconnect NAME
  ec api grant ROUTE PROGRAM [--ops get,post|*]
                                        PROGRAM: a script or executable path, a unit, or an id
                                        (script:/exe:/unit:/realm:)
  ec api grants | revoke ID | pending | log [N]
  ec api id PID                         how the broker identifies a running process

Every command takes --policy FILE (or $ENCHANT_API_POLICY) to act on a system broker's routes.

From a program:  (require '[gateway.client :as api])  (api/get :github \"/user\")
From any SDK:    base URL  http://127.0.0.1:PORT/<route>  or the Unix socket, any placeholder key")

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
    (re-matches #"(uid\d+:)?(script|exe|unit|realm):.+" x) x
    (str/ends-with? x ".service") (str "unit:" x)
    :else
    (let [p (ec.io.files/expand-path x)]
      (when-not (ec.io.files/file? p) (die "ec api: no such file " p))
      (let [head (try (subs (str (ec.io.files/read p)) 0 4) (catch e ""))]
        (if (= head "\u007fELF") (str "exe:" p) (str "script:" p))))))

(defn- pool-names [services]
  (set (mapcat (fn [[n r]] (cons n (:pool r))) services)))

(defn- cmd-services [ks]
  (let [{:keys [services invalid]} (broker/services)
        held (set (broker/connected ks))]
    (doseq [[n spec] (sort-by first services)]
      (println (str (if (some held (:pool spec)) "● " "○ ") n
                    (apply str (repeat (max 1 (- 13 (count n))) " "))
                    (:upstream spec) "  — " (or (:doc spec) (str "pool " (str/join "," (:pool spec)))))))
    (doseq [n invalid] (println (str "✗ " n "  (ignored: needs an https :upstream, or http on loopback)")))))

(defn- cmd-connect [ks args]
  (let [[conn-name] (positional args)
        {:keys [services]} (broker/services)
        route (get services conn-name)]
    (cond
      (nil? conn-name) (die USAGE)
      (not (contains? (pool-names services) conn-name))
      (die "ec api: no route uses a connection named " conn-name " (see: ec api services)")
      (= :oauth2 (:auth route)) (die "ec api: " conn-name " uses OAuth: ec api login " conn-name)
      :else
      (let [secret (str/trim (read-secret (str conn-name " token: ")))
            style (cond-> {}
                    (flag args "--header" nil) (assoc :header (flag args "--header" nil))
                    (flag args "--prefix" nil) (assoc :prefix (flag args "--prefix" nil)))]
        (when (= "" secret) (die "ec api: nothing entered; nothing stored"))
        (broker/connect! ks conn-name secret style)
        (println (str "connected " conn-name " (" (count secret) " chars, sealed in "
                      (broker/home) "/credentials)"))))))

(defn- cmd-login [ks args]
  (let [[conn-name] (positional args)
        env-file (flag args "--env" ".env")
        prefix (str/upper-case (str/replace (str conn-name) "-" "_"))
        e (env/read-file env-file)
        setting (fn [k] (or (env/lookup e (str prefix "_" k)) (ec.sys/env (str prefix "_" k))))
        cfg {:client-id (setting "OAUTH_CLIENT_ID")
             :client-secret (setting "OAUTH_CLIENT_SECRET")
             :redirect (or (setting "OAUTH_REDIRECT_URI") "http://127.0.0.1:0/callback")
             :scopes (let [s (setting "OAUTH_SCOPES")]
                       (if s (vec (str/split (str/trim s) #"\s+"))
                           ["openid" "email" "https://www.googleapis.com/auth/userinfo.profile"]))
             :state (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 16) :lower)}]
    (when-not (contains? (pool-names (:services (broker/services))) conn-name)
      (die "ec api: no route uses a connection named " conn-name))
    (when-not (and (:client-id cfg) (:client-secret cfg))
      (die "ec api: put " prefix "_OAUTH_CLIENT_ID and " prefix "_OAUTH_CLIENT_SECRET in " env-file))
    (let [begun (flow/begin! cfg)]
      (println "Open this URL to approve (listening on 127.0.0.1:" (:port begun) "):")
      (println (:url begun))
      (try (ec.sys/cmd "xdg-open" [(:url begun)] {}) (catch e nil))
      (let [got (flow/finish! cfg begun)
            grant (:ok got)]
        (if (nil? grant)
          (die "ec api: sign-in did not finish")
          (do (broker/connect-oauth! ks conn-name grant {:client-id (:client-id cfg) :client-secret (:client-secret cfg)})
              (println (str "connected " conn-name " — refresh token sealed, access renews automatically"))))))))

(defn- cmd-grant [ks args]
  (let [[route program] (positional args)
        ops (str/split (flag args "--ops" "get") #",")]
    (when-not (and route program) (die USAGE))
    (when-not (get (:services (broker/services)) route)
      (die "ec api: unknown route " route " (see: ec api services)"))
    (let [id (program-id program)]
      (when (and (str/starts-with? id "exe:") (identity/interpreter-exe? (subs id 4)))
        (println (str "warning: " (subs id 4) " is an interpreter — this grants EVERY program it runs."
                      " Grant the script instead.")))
      (let [g (broker/grant! ks id route ops)]
        (println (str "granted " (:id g) ": " id " → " route " " (str/join "," (:ops g))))))))

(defn- cmd-grants []
  (let [gs (broker/grants)]
    (when (empty? gs) (println "no grants yet — ec api grant ROUTE PROGRAM"))
    (doseq [g gs]
      (println (str (:id g) "  " (:service g) " " (str/join "," (:ops g)) "  " (:program g))))))

(defn- cmd-pending [ks]
  (let [denies (->> (broker/audit-tail 500)
                    (filter #(and (= "deny" (:verdict %)) (nil? (:reason %))))
                    (map #(select-keys % [:program :route :method]))
                    distinct
                    ;; a refusal a later grant already covers is not pending
                    (remove #(broker/authorize ks [(:program %)] (:route %) (:method %)))
                    (take-last 20))]
    (when (empty? denies) (println "no refusals recorded"))
    (doseq [d denies]
      (println (str "ec api grant " (:route d) " " (:program d)
                    (when-not (= "get" (:method d)) (str " --ops " (:method d))))))))

(defn- cmd-log [args]
  (doseq [e (broker/audit-tail (or (some-> (first (positional args)) parse-long) 20))]
    (println (pr-str e))))

(defn main [argv]
  (let [[cmd & args] argv
        isolated? (or (ec.io.files/exists? "/etc/enchant/isolated") (some #{"--station"} args))
        explicit-policy (flag args "--policy" nil)
        path (or explicit-policy (ec.sys/env "ENCHANT_API_POLICY"))]
    (when (and (some #{"--policy"} args)
               (or (str/blank? explicit-policy) (str/starts-with? explicit-policy "--")))
      (die "ec api: --policy requires a file path"))
    (when (and isolated? (contains? #{"login" "connect" "register" "disconnect"} cmd))
      (die "Manage these connections in ec api settings --station."))
    (broker/use-policy! path)
    (case cmd
      "serve" (broker/serve-with! path (when isolated? station/material))
      "services" (if isolated?
                   (if-let [rows (station/connections)]
                     (doseq [r rows] (println (:id r) (:status r)))
                     (die "Station vault unavailable"))
                   (cmd-services (broker/keys!)))
      "connect" (cmd-connect (broker/keys!) args)
      "register" (cond
                   (and (= 2 (count args)) (= "google" (first args))
                        (google/register! (broker/keys!) (second args)))
                   (println "Google desktop client saved")
                   (and (= 2 (count args)) (= "chatgpt" (first args))
                        (chatgpt/register! (broker/keys!) (second args)))
                   (println "ChatGPT OAuth client saved")
                   :else (die "Choose `ec api register google FILE` or `ec api register chatgpt CLIENT_ID|FILE`."))
      "login" (cond
                (= "chatgpt" (first args))
                (case (chatgpt/login! (broker/keys!))
                  :saved (println "ChatGPT connected")
                  :unregistered (die "Set up ChatGPT first with ec api register chatgpt CLIENT_ID")
                  (die "Sign-in did not finish. Try again."))
                (not (contains? google/profiles (first args))) (die "Choose chatgpt, google, google-drive or gmail.")
                (flag args "--env" nil) (if (= "google" (first args)) (cmd-login (broker/keys!) args)
                                         (die "Use the shared desktop registration for this profile."))
                :else (case (google/login! (broker/keys!) (first args))
                        :saved (println (get-in google/profiles [(first args) :title]) "connected")
                        :unregistered (die "Set up Google first with ec api register google FILE")
                        (die "Sign-in did not finish. Try again.")))
      "disconnect" (let [[n] (positional args)]
                     (broker/disconnect! (broker/keys!) n)
                     (println (str "disconnected " n " (local copy removed; revoke at the provider too)")))
      "grant" (cmd-grant (broker/keys!) args)
      "grants" (cmd-grants)
      "revoke" (if (broker/revoke! (first args)) (println "revoked" (first args)) (die "ec api: no grant " (first args)))
      "pending" (cmd-pending (broker/keys!))
      "log" (cmd-log args)
      "id" (let [pid (parse-long (str (first args)))
                 uid (some-> (some #(when (str/starts-with? % "Uid:") %)
                                   (str/split-lines (str (ec.io.files/read (str "/proc/" pid "/status")))))
                             (str/split #"\s+") second parse-long)]
             (println (pr-str (identity/identify {:pid pid :uid uid}))))
      (println USAGE))))
