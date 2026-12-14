(ns integrations.provider
  "Providers implement versioned operations. Domains own the shape of each result.")

(defn operation [domain version op schema valid?]
  {:key [domain version op] :schema schema :valid? valid?})

(defn implement [spec operation handler]
  (let [k (:key operation)]
    (when (contains? (:operations spec) k)
      (throw (ex-info "Duplicate provider operation" {:operation k})))
    (assoc-in spec [:operations k] handler)))

(defn supports? [connection operation]
  (some? (get-in connection [:spec :operations (:key operation)])))

(defn invoke [connection operation opts]
  (if-let [handler (get-in connection [:spec :operations (:key operation)])]
    (let [r (handler connection opts)]
      (cond
        (and (map? r) (some? (:error r)) (not (contains? r :ok))) r
        (and (map? r) (not (contains? r :error)) (contains? r :ok)
             ((:valid? operation) (:ok r))) r
        :else {:error :invalid-result :operation (:key operation)}))
    {:error :unsupported-operation :operation (:key operation)}))
