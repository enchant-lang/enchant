;; Environment bindings become ordinary namespace vars. Applications neither
;; construct RPC requests nor select authentication adapters.
(ns auth.boundary.imports
 (:require [auth.boundary.interface :as namespace] [auth.boundary.transport :as transport]
           [auth.policy.logic :as logic] [auth.boundary.contract :as contract] [auth.policy.delegation :as delegation]
           [bl.env :as project-env] [vm.scope :as scope] [vm.service :as service]
           [auth.identity :as identity] [env]))
(defn- configuration-value [value]
 (cond
  (or (nil? value) (string? value) (int? value) (boolean? value)) value
  (keyword? value) ["keyword" (str value)]
  (symbol? value) ["symbol" (str value)]
  (sequential? value) ["sequence" (mapv configuration-value value)]
  (set? value) ["set" (vec (sort-by pr-str (map configuration-value value)))]
  (map? value) ["map" (vec (sort-by pr-str
                            (map (fn [[key value]] [(configuration-value key) (configuration-value value)]) value)))]
  :else (throw (ex-info "Auth environment declarations must contain data" {:kind :auth/configuration}))))
(defn- configuration-id [value] (logic/digest (pr-str (configuration-value value))))
(defn bind!
 "Host linker entry. Bind a finite imported surface into the current Env.
  endpoint may enter another realm or VM. Authority stays at the provider."
 [logical declaration provider endpoint]
 (let [logical (str logical) manifest (:manifest provider) wanted (:only declaration)
       exports (:exports manifest)]
  (when-not (and (vector? wanted) (seq wanted) (<= (count wanted) 64)
                 (= (:namespace declaration) (:namespace manifest))
                 (= (:version declaration) (:version manifest))
                 (every? #(contains? exports (str %)) wanted))
   (throw (ex-info "Imported namespace does not satisfy env.bl" {:kind :auth/contract-mismatch})))
  (let [relative (str (String/replace (String/replace logical "." "/") "-" "_") ".bl")
        owned (or (BeamLisp.AOT/sdk_library_unit? logical)
                  (some #(File/regular? (Path/join % relative)) (BeamLisp.Tiers/dirs)))]
   (when owned (throw (ex-info "An import cannot replace an SDK namespace" {:kind :auth/denied}))))
  (let [generation (ec.system.process/make-ref)]
  (BeamLisp.Env/put_key (tuple :auth/import-binding logical) generation)
  (BeamLisp.Env/declare_ns logical)
  (doseq [name wanted]
   (let [name (str name) arity (get exports name)]
    (BeamLisp.Env/intern logical name
     (fn [& arguments]
      (let [current (BeamLisp.Env/lookup (tuple :auth/import-binding logical))]
       (when-not (= (tuple :ok generation) current)
        (throw (ex-info "Imported interface belongs to a retired binding" {:kind :auth/stale-code}))))
      (when-not (= arity (count arguments))
       (throw (ex-info "Imported function arity mismatch" {:kind :auth/arity})))
      (let [request (namespace/request provider name (vec arguments))]
       (transport/result! request (endpoint request)))))
    (BeamLisp.Env/put_meta logical name {:import true :arglists (list (mapv #(symbol (str "arg" %)) (range arity)))
                                       :provider (:world provider) :contract-version (:version manifest)})))
  (BeamLisp.Env/mark_loaded logical)
  logical)))
(defn project [root]
 (let [value (project-env/project root)]
  (when (seq (:errors value))
   (throw (ex-info "Invalid auth project configuration" {:kind :auth/configuration :errors (:errors value)})))
  ;; Normalizer diagnostics are lazy sequences with runtime cache identities;
  ;; they must never enter a stable service/configuration fingerprint.
  (assoc (merge (select-keys value [:root :name :bl :paths]) (:auth/realm value))
    :imports (:auth/imports value) :realms (:auth/realms value))))
(defn- declaration-for [root logical]
 (let [config (project root) root (:root config) declaration (get (:imports config) (symbol logical))
       realm (get (:realms config) (:from declaration))
       provider-root (when (:root realm) (Path/expand (:root realm) root))
       provider-config (if provider-root (project provider-root) realm)
       config (merge provider-config realm)
       source (when (:source config) (Path/expand (:source config) (or provider-root root)))
       interface (when (:interface config) (Path/expand (:interface config) root))]
  (when-not (and declaration realm (if (= :remote (:transport realm)) interface source)) (throw (ex-info "No explicit namespace binding in env.bl" {:kind :auth/unbound-import})))
  {:declaration (update declaration :namespace str)
   :config (assoc config :root (or provider-root root) :source source :interface interface)}))
(declare unlink!)
(defn- host-factory [factory config]
 (let [parts (String/split (str factory) "/")]
  (when-not (= 2 (count parts))
   (throw (ex-info "A qualified host factory is required" {:kind :auth/configuration})))
  (BeamLisp.Loader/ensure_loaded (first parts))
  ((BeamLisp.Env/fetch! (first parts) (second parts)) config)))
(defn- local-provider [config]
 (BeamLisp.Loader/with_ambient_dirs (to-list (:paths config))
  (fn []
   (if (:factory config) (host-factory (:factory config) config)
    (namespace/open {:file (:source config) :world (:world config)})))))
(defn link!
 "Runtime linker. Project startup installs ordinary namespace vars directly;
  no source shim, application RPC wrapper, or consumer implementation is needed."
 ([logical] (link! (BeamLisp/cwd) logical))
 ([root logical]
 (let [logical (str logical) {:keys [declaration config]} (declaration-for root logical)]
  (when-not (contains? #{:local :remote} (:transport config))
   (throw (ex-info "Choose an explicit local or remote binding" {:kind :auth/configuration})))
  (unlink! logical)
  (if (= :remote (:transport config))
   (let [manifest (contract/read! (:interface config))
         provider {:world (:world config) :manifest manifest}
         broker (when (:delegation config) (delegation/broker (:delegation config)))]
    (bind! logical declaration provider (transport/endpoint (cond-> config broker (assoc :token-for broker)))))
   (let [realm (scope/current) slot (str "auth/import/" logical)
         acquire (fn [] (service/acquire realm slot (configuration-id config)
                          #(local-provider config) namespace/close!))
         owned (when realm (assoc (acquire) :realm realm :slot slot))
         provider (if owned (:value owned) (local-provider config))
         endpoint (if owned
                    (fn [request]
                     (let [principal (identity/current)]
                      (try
                       ;; Reacquire only before submission. An interrupted call
                       ;; is never retried, so an uncertain write cannot repeat.
                       (service/apply! (:pid (acquire))
                        (fn [value]
                         (if principal
                          (identity/with-verified principal #(namespace/dispatch value request))
                          (identity/without-identity #(namespace/dispatch value request)))))
                       (catch error
                        (throw (ex-info "Imported realm is unavailable"
                                 {:kind :auth/unavailable :outcome :uncertain}))))))
                    (namespace/endpoint provider))]
    (try
     (bind! logical declaration provider endpoint)
     (BeamLisp.Env/put_key (tuple :auth/import logical) (assoc provider :service owned))
     logical
     (catch error
      (if owned (service/stop! (:pid owned)) (namespace/close! provider)) (throw error))))))))
(defn unlink! [logical]
 (let [logical (str logical) key (tuple :auth/import logical)
       row (BeamLisp.Env/lookup_own key)]
  (BeamLisp.Env/put_key (tuple :auth/import-binding logical) (ec.system.process/make-ref))
  (when (and (ec.core.types/tuple? row) (= :ok (elem row 0)))
   (let [provider (elem row 1)]
    (try
     (if-let [owned (:service provider)]
      (when-let [live (service/lookup (:realm owned) (:slot owned))] (service/stop! (:pid live)))
      (namespace/close! provider))
     (finally (BeamLisp.Env/delete_key key)))))))
(defn close!
 "Retire all namespace imports owned by the current project binding. Realm
  service teardown also closes providers when a warm realm is retired."
 []
 (let [row (BeamLisp.Env/lookup_own (tuple :auth/project-imports))]
  (when (and (ec.core.types/tuple? row) (= :ok (elem row 0)))
   (doseq [logical (:names (elem row 1))] (unlink! logical))
   (BeamLisp.Env/delete_key (tuple :auth/project-imports)))))
(defn activate!
 "Native project startup hook, called before application compilation. Only
  explicit env.bl imports are linked; no ambient provider discovery or grant."
 [project]
 (let [root (:root project) names (vec (keys (:auth/imports project)))
       inputs (mapv (fn [logical]
                       (let [{:keys [config]} (declaration-for root (str logical))]
                        [config (logic/digest (File/read! (if (= :remote (:transport config))
                                                          (:interface config) (:source config))))])) names)
       fingerprint (configuration-id [root (:auth/imports project) inputs])
       key (tuple :auth/project-imports) previous (BeamLisp.Env/lookup_own key)]
  (when-not (and (ec.core.types/tuple? previous) (= fingerprint (:fingerprint (elem previous 1))))
   (close!)
   (try
    (doseq [logical names] (link! root logical))
    (BeamLisp.Env/put_key key {:fingerprint fingerprint :names names})
    (catch error (doseq [logical names] (unlink! logical)) (throw error))))
  :ok))
(defn prepare!
 "Materialize only declarative import shims. Each loads the generic linker;
  endpoints, grants and provider-specific credentials never enter generated code."
 [root]
 (let [config (project root) directory (str (Path/expand root) "/imports")]
  (doseq [[logical _] (:imports config)]
   (let [name (str logical)]
    (when-not (Regex/match? #"^[A-Za-z][A-Za-z0-9_.-]*$" name)
     (throw (ex-info "Invalid import namespace" {:kind :auth/configuration})))
    (let [file (str directory "/" (String/replace (String/replace name "." "/") "-" "_") ".bl")]
     (File/mkdir_p! (Path/dirname file))
     (File/write! file (str ";; Generated from env.bl by auth.boundary.imports; no credentials.\n"
                           "(ns " name " (:require [auth.boundary.imports :as imports]))\n"
                           "(imports/link! " (pr-str name) ")\n")))))
  directory))
