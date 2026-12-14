;; Provider-neutral ingress. A header is a claim, not proof of its origin.
(ns auth.boundary.ingress (:require [auth.session.strategy :as strategy] [auth.identity :as identity] [bl.json :as json]))

(def ADAPTERS
 {:station "x-station-viewer" :tailscale "tailscale-user-login"
  :headscale "tailscale-user-login" :netbird "work-user-id"})
(defn- one-header [request header]
 (let [values (Plug.Conn/get_req_header request header)]
  (when (= 1 (count values)) (first values))))
(defn- port-of [address] (String/to_integer (last (String/split address ":")) 16))
(defn socket-uid
 "The actual connecting socket, not a forwarded identity supplied by a client.
  The prototype listener is IPv4 loopback; unknown transport evidence denies."
 [request server-port]
 (let [peer (Plug.Conn/get_peer_data request)]
  (when (= (tuple 127 0 0 1) (:address peer))
   (some (fn [line]
           (let [fields (String/split (String/trim line))]
            (when (and (> (count fields) 7)
                       (starts-with? (nth fields 1) "0100007F:")
                       (starts-with? (nth fields 2) "0100007F:")
                       (= (:port peer) (port-of (nth fields 1)))
                       (= server-port (port-of (nth fields 2))))
             (String/to_integer (nth fields 7)))))
         (String/split (File/read! "/proc/net/tcp") "\n")))))
(defn adapter
 "Host-owned adapter constructor. subjects maps verified external identifiers
  to stable app principals. Claims never carry roles. A custom verifier can
  replace the header adapter while preserving the normalized return interface.
  peer-uid is injectable by the trusted host for socket integration tests only."
 [{:keys [provider trusted-uids subjects application server-port peer-uid verify machine-addresses]}]
 (let [provider (or provider :station)
       peer-uid (or peer-uid socket-uid)
       trusted-uids (or trusted-uids #{})]
 (when-not (and (string? application) (map? subjects)
                (or verify (contains? ADAPTERS provider)))
  (throw (ex-info "Invalid identity adapter configuration" {:kind :auth/invalid-ingress})))
 (let [claims (strategy/claims-strategy :verified-claims
                (fn [value]
                  (when-let [subject (get subjects (:subject value))]
                   [["user" subject]])))]
  (fn [request]
   (try
    (let [external
          (if verify (verify request)
           (when (contains? trusted-uids (peer-uid request server-port))
            (let [raw-subject (one-header request (get ADAPTERS provider))
                  subject (if (and (contains? #{:tailscale :headscale} provider) (string? raw-subject))
                            (String/downcase (String/trim raw-subject)) raw-subject)
                  remote (one-header request "x-forwarded-for")
                  source (when remote (String/trim (last (String/split remote ","))))
                  person? (if (contains? #{:tailscale :headscale} provider)
                            ;; A shared/tagged/local node must not become a person.
                            ;; The configured ingress must enforce the same rule.
                            (and (set? machine-addresses) (seq machine-addresses) source
                                 (not (contains? machine-addresses source))
                                 (not (starts-with? source "127.")) (not= "::1" source))
                            true)]
             (when (and person? (string? subject) (<= 1 (count subject) 512)) {:subject subject}))))
          facts (when external (claims {:verified-claims external}))
          subject (second (first facts))]
     (when subject {:subject subject :application application :kind :person :provider provider}))
    (catch _ nil))))))
(defn authenticated
 "Install verified context around the existing host request handler. Unknown
  identity is refused; no anonymous or service-identity fallback is performed."
 [authenticate handler refuse]
 (fn [request]
  (if-let [principal (authenticate request)]
   (identity/with-verified principal #(handler request))
   (refuse request))))
(def ^:private machine-addresses-cache (atom nil))
(def ^:private machine-addresses-ttl-ms 30000)
(defn- machine-addresses [_settings]
 (let [now (System/monotonic_time :millisecond)
       cached @machine-addresses-cache]
  (if (and cached (< (- now (:at cached)) machine-addresses-ttl-ms))
   (:ips cached)
   (let [[out code] (System/cmd "timeout" (list "2s" "tailscale" "status" "--json"))
         ips (when (= 0 code) (set (get-in (json/decode out) ["Self" "TailscaleIPs"])))]
    (when (seq ips) (reset! machine-addresses-cache {:at now :ips ips}))
    ips))))
(defn configured
 "Station host integration. Mesh claims become a canonical station account
  before the app's provider-neutral account-to-principal mapping is consulted.
  Provider selection, mappings and trust data are re-read on every request."
 [{:keys [settings-file application server-port principal trusted-uids peer-uid machine-addresses-fn]}]
 (let [settings-file (or settings-file "/etc/workstation-endpoints.json")
       trusted-uids (or trusted-uids #{0})
       peer-uid (or peer-uid socket-uid)
       principal (or principal (fn [account _] account))
       machine-addresses-fn (or machine-addresses-fn machine-addresses)]
 (fn [request]
  (try
   (when (contains? trusted-uids (peer-uid request server-port))
    (let [settings (json/decode (File/read! settings-file))
          publication (get settings "publication" {})
          provider (case (get publication "identityAdapter" (get publication "provider" "tailscale"))
                     "tailscale" :tailscale "headscale" :headscale "netbird" :netbird "station" :station nil)
          accounts (case provider
                     :netbird (get publication "subjects" {})
                     :station (into {} (map (fn [account] [account account]) (get settings "users" [])))
                     (get settings "logins" {}))
          subjects (into {} (keep (fn [[external account]]
                                    (when-let [subject (principal account settings)]
                                     [(if (contains? #{:tailscale :headscale} provider)
                                        (String/downcase (String/trim external)) external) subject])) accounts))
          machine (when (contains? #{:tailscale :headscale} provider) (machine-addresses-fn settings))
          authenticate (adapter {:provider provider :application application :server-port server-port
                                  :trusted-uids trusted-uids :subjects subjects
                                  :machine-addresses machine :peer-uid peer-uid})]
     (authenticate request)))
   (catch _ nil)))))
