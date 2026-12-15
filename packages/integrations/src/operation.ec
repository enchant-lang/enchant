(ns ^:native integrations.operation
  "Compile reviewed finite reads into existing Connections catalog entries."
  (:require [integrations.preview :as access] [integrations.sync.connected :as connected]
            [veritas :as v]))

(defn read-spec [{:keys [id provider revision resources results request project]}]
  (when-not (and (keyword? id) (string? provider) (seq provider)
                 (vector? resources) (every? string? resources) (vector? results)
                 (every? #(and (<= 1 (count %) 64) (= (count %) (count (distinct %))))
                         [resources results])
                 (every? some? results))
    (throw (ex-info "Invalid finite read" {:reason :invalid-domain})))
  (let [op {:id id :revision revision :request request :project project}
        spec {:provider provider :effect :read :revision (str revision)
              :resource (apply v/one-of resources) :result (apply v/one-of results) :read op}]
    (doseq [resource resources] (connected/plan op resource))
    spec))

(defn describe
  "Host diagnostics. Omit credential material, scopes, URLs and resource values."
  [host]
  (mapv (fn [[name spec]]
          {:operation name :provider (:provider spec) :revision (:revision spec)
           :effect (:effect spec) :resources (count (access/choices (:resource spec)))
           :accounts (vec (sort (for [[label binding] (:accounts host)
                                     :when (and (:connected? binding)
                                                (= (:provider binding) (:provider spec)))] label)))})
        (sort-by first (:catalog host))))
