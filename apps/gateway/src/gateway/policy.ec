;; ec/api/policy.ec — routes and who may use them, as one live value.
;;
;; The policy is the service-gateway's EDN, unchanged, so the file NixOS
;; writes today is the file the broker reads:
;;
;;   {:listen {:unix "/run/…/gw.sock" :tcp 18080 :audit "/var/lib/…/audit.jsonl"}
;;    :users  {1000 {:name "othman" :routes #{"anthropic" "openai"}}}
;;    :routes {"anthropic" {:upstream "https://api.anthropic.com"
;;                          :paths ["/v1/messages" "/v1/models"]   ; prefixes
;;                          :apis {"models" {:paths ["/v1/models"]}} ; exact, named
;;                          :operations {"POST" ["/v1/messages"]}   ; strict
;;                          :pool ["claude-max" "anthropic-api"]
;;                          :dlp :redact}}}
;;
;; A route may also say how its credential rides (`:auth`, see
;; integrations.catalog) and which extra headers it adds (`:headers`). Without a
;; policy file (per-user mode) the routes are the built-in catalog plus the
;; user's services.edn, and nobody holds a uid-wide grant: every program
;; needs its own.
;;
;; The value is re-read when the file changes (mtime), never mid-request.
(ns ^:native gateway.policy
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [integrations.catalog :as catalog]))

(defn- mtime [path]
  (let [r (try (ec.io.files/stat path) (catch e nil))]
    (when (and (vector? r) (= :ok (first r))) (:mtime (second r)))))

(defn- read-edn [path]
  (try (edn/read-string (str (ec.io.files/read path))) (catch e nil)))

(defn- route-of
  "Normalize a route spec: `:base` is accepted for `:upstream`; the pool
   defaults to a connection named like the route."
  [name spec]
  (let [up (or (:upstream spec) (:base spec))]
    (-> spec
        (dissoc :base)
        (assoc :upstream up)
        (update :pool #(if (seq %) (vec %) [name])))))

(defn upstream-ok?
  "Credentials ride only to HTTPS, or to plain HTTP on loopback (local
   services and test fixtures)."
  [u]
  (boolean (and (string? u)
                (or (re-matches #"https://[^/?#@\s]+(/[^?#\s]*)?" u)
                    (re-matches #"http://(127\.0\.0\.1|localhost|\[::1\])(:\d+)?(/[^?#\s]*)?" u)))))

(defn build
  "policy file value (or nil) + per-user services → the working policy."
  [file-value user-services]
  (let [system? (map? file-value)
        raw (if system?
              (:routes file-value {})
              (:services (catalog/merged user-services)))
        routes (reduce (fn [acc [n spec]]
                         (let [r (route-of (name n) spec)]
                           (if (upstream-ok? (:upstream r))
                             (assoc acc (name n) r)
                             acc)))
                       {} (seq raw))]
    {:system? system?
     :listen (:listen file-value {})
     :users (into {} (map (fn [[uid u]] [(if (string? uid) (parse-long uid) uid) u]) (:users file-value {})))
     :routes routes
     :retry (:retry file-value {})
     :invalid (vec (remove #(contains? routes (name %)) (keys raw)))}))

(defn loader
  "A loader over `policy-path` (may be nil) and `services-path`. Call it
   for the current policy; it re-reads only when either file changed."
  [policy-path services-path]
  (let [state (atom nil)]
    (fn []
      (let [stamp [(when policy-path (mtime policy-path)) (when services-path (mtime services-path))]
            cur @state]
        (if (and cur (= stamp (:stamp cur)))
          (:policy cur)
          ;; An explicit policy must never fall back to the personal catalog.
          (let [p (if policy-path
                    (let [config (read-edn policy-path)]
                      (if (and (map? config) (map? (:routes config)))
                        (build config nil)
                        (assoc (build {} nil) :policy-error true)))
                    (build nil (when services-path (read-edn services-path))))]
            (reset! state {:stamp stamp :policy p})
            p))))))

;; ── reading a request against a route ────────────────────────────────

(defn route-for
  "`/<route>/<rest>` → {:route name :spec spec :path \"/rest\"} or nil."
  [policy target]
  (let [p (if (str/starts-with? target "/") (subs target 1) target)
        i (str/index-of p "/")
        n (if i (subs p 0 i) p)
        rest-path (if i (subs p i) "/")
        spec (get-in policy [:routes n])]
    (when spec {:route n :spec spec :path rest-path})))

(defn- path-only [p] (first (str/split p #"\?" 2)))

(defn api-for
  "The named API whose exact paths include `path`, or nil."
  [spec path]
  (let [p (path-only path)]
    (some (fn [[api clause]] (when (some #(= p %) (:paths clause)) api)) (:apis spec))))

(defn allowed?
  "Strict `:operations` bind method + exact path; named `:apis` allow exact
   paths; legacy `:paths` are prefixes; a route with none allows any path."
  [spec method path]
  (let [p (path-only path)
        m (str/upper-case (name method))]
    (cond
      (contains? spec :operations) (boolean (some #(= p %) (or (get (:operations spec) m)
                                                    (get (:operations spec) (keyword (str/lower-case m))))))
      (contains? spec :apis) (boolean (api-for spec p))
      (contains? spec :paths) (boolean (some #(str/starts-with? p %) (:paths spec)))
      :else true)))

(defn uid-routes
  "Routes the policy grants to every program of `uid` (gateway semantics)."
  [policy uid]
  (set (get-in policy [:users uid :routes])))
