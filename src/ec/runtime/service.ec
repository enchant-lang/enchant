(ns ^:native ec.runtime.service
  (:require [ec.data.history :as img] [ec.data.history.owner :as owner] [ec.dev.live.realm.revision :as rev] [ec.runtime.cluster.trace :as causal] [ec.data.lens :as lens]))

(defn- own-image [image]
  {:writer (owner/start! image) :bindings (atom {})})

(defn open!
  ([] (open! nil))
  ([dir] (own-image (if dir (img/open-store-image dir) (img/new-image)))))

(defn fork-at [image basis]
  "Give an in-memory historical branch its own writer and executable bindings. Close it with close!."
  (own-image (img/branch-from image basis)))

(defn close! [svc] (owner/close! (:writer svc)))
(defn image [svc] @(:image (:writer svc)))

(defn- at [im key] (get-in (img/current-world im) [key :value]))
(defn- put [key value] [:add key :value value])

(defn- binding! [svc revision]
  (or (get @(:bindings svc) (:id revision))
      (let [f (rev/bind revision)]
        (swap! (:bindings svc) assoc (:id revision) f)
        f)))

(defn- run-change! [svc f]
  (let [r (owner/change! (:writer svc) nil f)]
    (if (:ok r) (:value r) r)))

(defn- migration-check [f opts state]
  (let [policy (:migration opts)]
    (cond
      (:backward policy)
      (let [conversion (lens/make-migration-lens #(f :migrate [%]) #(f (:backward policy) [%]) #(f :valid [%]))
            result (lens/verify-roundtrip conversion (conj (vec (:samples policy)) state))]
        (when-not (:ok result) (throw (str "migration failed round trip " (pr-str result))))
        result)
      (:lossy policy)
      (do (when-not (and (keyword? (:recover policy)) (= true (f (:recover policy) [state (f :migrate [state])])))
            (throw "lossy migration requires a passing forward recovery check"))
          {:recovery (:recover policy) :checked 1})
      :else nil)))

(defn- fold-receipts [f name entry state entries]
  (reduce (fn [s tx]
            (reduce (fn [acc [op key attr receipt]]
                      (if (and (= op :add) (= attr :value) (vector? key)
                               (= :receipt (first key)) (= name (second key)))
                        (f entry [acc receipt]) acc))
                    s (:datoms tx)))
          state entries))

(defn- data-basis [im name ids]
  (let [world (img/current-world im)]
    (into {} (mapv (fn [id] [id (get world [:data name id])]) ids))))

(defn- prepare-data [f name spec before]
  (let [result (f (:entry spec) [before])]
    (when-not (and (= true (:ok result)) (vector? (:datoms result)))
      (throw (str "candidate refused stored data " (pr-str (:why result)))))
    (mapv (fn [d]
            (let [[op id] d]
              (when-not (and (contains? before id)
                             (or (and (= :add op) (= 4 (count d)))
                                 (and (= :retract op) (= 3 (count d)))))
                (throw "data migration wrote outside its declared inputs"))
              (assoc d 1 [:data name id])))
          (:datoms result))))

(defn publish!
  "Prepare outside the writer, then atomically publish code, current migrated
   state and an activation receipt. Retries reuse the same operation id."
  [svc name operation expected revision opts]
  (let [checked (rev/verify revision)
        id (:id checked)
        f (binding! svc checked)
        key [:activation name operation]
        spec [expected id (:evidence checked) opts]
        rebuild (:rebuild-from-receipts opts)
        snapshot (image svc)
        change (:data-migration opts)
        inputs (when change (data-basis snapshot name (:keys change)))
        data (when (and change (not (at snapshot key)))
               (prepare-data f name change inputs))
        prepared (when (and rebuild (not (at snapshot key)))
                   (fold-receipts f name (:entry rebuild) (:seed rebuild) (:tx-log snapshot)))]
    (run-change! svc
      (fn [im]
        (let [before (at im [:service name])
              prev (at im key)]
          (cond
            prev (if (= spec (:spec prev)) [nil prev] (throw "activation id already used"))
            (not= expected (if (map? expected) (select-keys before [:revision :activation]) (:revision before))) [nil {:ok false :error :stale-revision :active (:revision before)}]
            (and change (not= inputs (data-basis im name (:keys change))))
            [nil {:ok false :error :stale-data}]
            :else
            (let [started (ec.lang.time/mono :nanosecond)
                  evidence (when before (migration-check f opts (:state before)))
                  state (cond
                          rebuild (fold-receipts f name (:entry rebuild) prepared
                                    (subvec (:tx-log im) (img/latest-tx snapshot)))
                          before (f :migrate [(:state before)])
                          :else (:initial-state opts))
                  selection {:revision id :activation (inc (img/latest-tx im)) :state state :protocol (:protocol opts) :schema (:schema opts)}
                  receipt {:ok true :migration evidence :rebuild-basis (when rebuild (img/latest-tx snapshot)) :owner name :id operation :basis (img/latest-tx im)
                           :tx (inc (img/latest-tx im)) :spec spec :revision id :evidence (:evidence checked)}]
              (when-not (= true (f :valid [state])) (throw "migrated state violates candidate invariant"))
              (when (and before (not= (:protocol before) (:protocol opts)))
                (let [exports (set (mapv (fn [[_ src]] (second (read-string src))) (:files checked)))
                      open-clients (filter (fn [[k e]]
                                             (and (vector? k) (= [:client name] (vec (take 2 k)))
                                                  (= :open (:status (:value e)))
                                                  (nil? (:entry (:value e)))
                                                  (not= (:protocol opts) (:protocol (:value e)))))
                                           (img/current-world im))]
                  (when (and (seq open-clients) (not (and (contains? exports 'decode) (contains? exports 'encode))))
                    (throw "open client protocol requires decode and encode"))))
              (let [elapsed (- (ec.lang.time/mono :nanosecond) started)
                    receipt (assoc receipt :migration-ns elapsed)]
                (when (> elapsed (* 1000000 (get opts :migration-budget-ms 250)))
                  (throw "migration exceeded owner time budget"))
                [(into [(put [:revision id] (or (at im [:revision id]) checked))
                (put [:evidence (:evidence checked)] (:examples checked))
                (put [:service name] selection) (put key receipt)] data) receipt]))))))))

(defn- compute [f service protocol request]
  (let [input (if (= protocol (:protocol service)) request (f :decode [protocol request]))
        response (f :handle [(:state service) input])
        next (:state response)]
    (when-not (and (map? response) (contains? response :reply) (= true (f :valid [next])))
      (throw "handler violated state or reply contract"))
    {:state next :reply (if (= protocol (:protocol service)) (:reply response)
                          (f :encode [protocol (:reply response)]))}))

(defn request!
  "Process a request or return its durable original receipt on a matching retry."
  ([svc name id request] (request! svc name id request nil))
  ([svc name id request lease] (request! svc name id request lease nil))
  ([svc name id request lease cause]
   (run-change! svc
     (fn [im]
       (let [key [:receipt name id]
             previous (at im key)
             service (at im [:service name])]
         (cond
           previous (if (= [request lease cause] [(:input previous) (:lease previous) (:cause previous)]) [nil previous]
                      (throw "request id reused with different input"))
           (nil? service) (throw "unknown service")
           :else
           (let [client (when lease (at im [:client name lease]))
                 protocol (if lease (:protocol client) (:protocol service))
                 _ (when (and lease (or (:entry client) (not= :open (:status client)))) (throw "client lease closed"))
                 revision (:revision service)
                 f (binding! svc (at im [:revision revision]))
                 result (compute f service protocol request)
                 receipt {:ok true :id id :owner name :revision revision :basis (img/latest-tx im)
                          :tx (inc (img/latest-tx im)) :input request :lease lease
                          :protocol protocol :cause cause :reply (:reply result)}]
             [[(put [:service name] (assoc service :state (:state result))) (put key receipt)] receipt])))))))

(defn acquire!
  "Pin the current client protocol, or one callable entry from its serving revision."
  ([svc name token] (acquire! svc name token nil))
  ([svc name token entry]
  (run-change! svc
    (fn [im]
      (let [s (at im [:service name]) key [:client name token] old (at im key)]
        (when-not s (throw "unknown service"))
        (if old
          (if (= entry (:entry old)) [nil old] (throw "lease token reused for a different entry"))
          (let [lease {:status :open :revision (:revision s) :protocol (:protocol s) :entry entry}]
            [[(put key lease)] lease])))))))

(defn invoke-retained! [svc name token args]
  (run-change! svc
    (fn [im]
      (let [lease (at im [:client name token])]
        (when-not (and (= :open (:status lease)) (:entry lease)) (throw "callable lease closed or absent"))
        (let [f (binding! svc (at im [:revision (:revision lease)]))]
          [nil (f (:entry lease) args)])))))


(defn release! [svc name token]
  (run-change! svc
    (fn [im]
      (let [key [:client name token] lease (at im key)]
        (when-not lease (throw "unknown lease"))
        (if (= :closed (:status lease)) [nil :closed]
          [[(put key (assoc lease :status :closed))] :closed])))))

(defn enqueue! [svc name id entry args]
  (run-change! svc
    (fn [im]
      (let [key [:job name id] prior (at im key) s (at im [:service name])]
        (when-not s (throw "unknown service"))
        (if prior
          (if (= [entry args] [(:entry prior) (:args prior)]) [nil prior] (throw "job id reused"))
          (let [job {:status :pending :revision (:revision s) :entry entry :args args}]
            [[(put key job)] job]))))))

(defn drain! [svc name id]
  (run-change! svc
    (fn [im]
      (let [key [:job name id] job (at im key)]
        (when-not job (throw "unknown job"))
        (if (= :done (:status job)) [nil job]
          (let [f (binding! svc (at im [:revision (:revision job)]))
                done (assoc job :status :done :result (f (:entry job) (:args job)))]
            [[(put key done)] done]))))))

(defn retire! [svc name id]
  (let [result
        (run-change! svc
          (fn [im]
            (let [world (img/current-world im) key [:retirement name id]
                  pins (filterv (fn [[k e]]
                                  (let [v (:value e)]
                                    (and (vector? k) (= name (second k)) (= id (:revision v))
                                         (or (and (= :client (first k)) (= :open (:status v)))
                                             (and (= :job (first k)) (= :pending (:status v)))))))
                                (vec world))]
              (cond
                (not (at im [:revision id])) (throw "unknown revision")
                (= id (:revision (at im [:service name]))) [nil {:ok false :error :active}]
                (seq pins) [nil {:ok false :error :pinned :pins (mapv first pins)}]
                (at im key) [nil {:ok true}]
                :else [[(put key true)] {:ok true}]))))]
    (when (:ok result) (swap! (:bindings svc) dissoc id))
    result))

(defn inspect-receipt [im name id]
  (let [r (at im [:receipt name id])]
    (when-not r (throw "unknown receipt"))
    (let [world (img/as-of im (:basis r))]
      {:receipt r :revision (get-in world [[:revision (:revision r)] :value])
       :service (get-in world [[:service name] :value])})))

(defn replay
  "Reproduce a receipt or compare a prepared candidate in an isolated realm."
  ([im name id] (replay im name id nil))
  ([im name id candidate] (replay im name id candidate {}))
  ([im name id candidate options]
   (let [{:keys [receipt revision service]} (inspect-receipt im name id)
         selected (or candidate revision)]
     (cond
       (not (and selected service)) {:ok false :error :missing-evidence :basis (:basis receipt)}
       (not= (:runtime selected) (ec.sys/runtime-id))
       {:ok false :error :runtime-unavailable :required (:runtime selected)}
       :else
       (let [f (rev/bind selected)
             trial (if candidate (merge service (select-keys options [:protocol :schema]) {:state (f :migrate [(:state service)])}) service)
             result (compute f trial (:protocol receipt) (:input receipt))]
         {:ok true :revision (:id selected) :reply (:reply result)
          :recorded (:reply receipt) :matches (= (:reply result) (:reply receipt))})))))

(defn ancestry
  "Follow durable receipt references [owner request-id] with the flight recorder's
   parent semantics. Missing remote receipts remain visible as a partial trace."
  [im name id]
  (loop [ref [name id] seen #{} events []]
    (when (contains? seen ref) (throw "cyclic receipt ancestry"))
    (let [r (at im (into [:receipt] ref))]
      (if r
        (let [next-events (conj events {:eid ref :parent (:cause r) :receipt r})]
          (if (:cause r)
            (recur (:cause r) (conj seen ref) next-events)
            {:complete true :events (causal/trace-ancestry next-events (first next-events))}))
        {:complete false :missing ref :events (vec (reverse events))}))))


(defn shrink-witness
  "Remove unrelated receipts from a captured schedule while retaining the
   reproduced discrepancy and every causal parent of the selected request."
  [im name id schedule expected]
  (let [chain (ancestry im name id)
        outcome (replay im name id)]
    (cond
      (not (:complete chain)) {:ok false :error :missing-parent :missing (:missing chain)}
      (not (:ok outcome)) outcome
      (= expected (:reply outcome)) {:ok false :error :no-discrepancy}
      :else
      (let [required (mapv :eid (:events chain))
            complete? (fn [xs] (= required (filterv (set required) xs)))]
        (if (complete? schedule)
          {:ok true :schedule (causal/shrink-distributed-anomaly! schedule complete?) :observed (:reply outcome)}
          {:ok false :error :incomplete-schedule})))))

(defn capture-example
  "Capture a portable regression from a receipt. Keep the full parent chain and
   the original immutable data basis. The returned canary runs in revision/prepare."
  [im name id expected-result]
  (let [{:keys [receipt revision service]} (inspect-receipt im name id)
        chain (ancestry im name id)]
    (if-not (:complete chain)
      {:ok false :error :missing-parent :missing (:missing chain)}
      (let [f (rev/bind revision)
            input (if (= (:protocol service) (:protocol receipt)) (:input receipt)
                    (f :decode [(:protocol receipt) (:input receipt)]))
            state (:state service)]
        {:ok true :basis (:basis receipt) :revision (:id revision)
         :parents (mapv :eid (:events chain)) :input input :observed (:reply receipt)
         :canary [:handle [state input] expected-result]}))))
