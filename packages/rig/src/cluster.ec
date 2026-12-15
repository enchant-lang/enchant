;; rig.cluster — Multi-Node Dynamic Distributed Rig (TCP Term-RPC, Biscuit & 2PC)
;;
;; 100% pure native Enchant built on `ec.system.cluster`, `ec.io.net`, and
;; `auth.biscuit.crypto`:
;;   - Declarative placement by explicit `:rig/node` OR dynamic `:rig/role`
;;     (so adding/removing nodes at runtime requires ZERO code changes!).
;;   - Live peer-table remote proxies: cross-node `(r/ref ...)` and `(r/cap ...)`
;;     route dynamically across all live nodes serving the target component with
;;     Ed25519 Biscuit verification and remote `:view` capability enforcement.
;;   - Dynamic scale-out & drain (`join-node!`, `leave-node!`): new nodes join
;;     with a role, automatically project & boot their slice, and immediately
;;     participate in routing and 2PC syncs.
;;   - Choreography-projected Two-Phase Commit (`cluster-sync!`): atomic
;;     prepare/commit across all live nodes; any veto or partition triggers abort.

(ns ^:native rig.cluster
  "Dynamic multi-node placement, Biscuit RPC proxies, join/leave, and atomic 2PC sync."
  (:require [clojure.edn :as edn]
            [auth.biscuit.crypto :as bc]
            [ec.system.cluster :as ec-cluster]
            [rig.graph :as graph]
            [rig.signal :as sig]
            [rig.supervisor :as sup]
            [rig.state :as state]
            [rig.trace :as rtrace]))

(def DEFAULT-NODE :local)
(def DEFAULT-RPC-TIMEOUT-MS 2000)

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

;; ── Role & Node Placement ────────────────────────────────────────────────────

(defn component-target
  "Return `{:kind :role|:node :target kw}` for component `k` in expanded `config`."
  ([expanded k] (component-target expanded k {}))
  ([expanded k opts]
   (let [raw (get expanded k)
         sp (sig/resolve-spec k raw opts)
         role (or (when (map? raw) (:rig/role raw)) (:role sp))
         node (or (when (map? raw) (:rig/node raw)) (:node sp))]
     (cond
       role {:kind :role :target role}
       node {:kind :node :target node}
       :else {:kind :node :target (or (:default-node opts) DEFAULT-NODE)}))))

(defn- norm-roles [nid spec]
  (let [rs (cond
             (set? spec) spec
             (keyword? spec) #{spec}
             (map? spec) (into #{} (concat (when (:role spec) [(:role spec)])
                                           (or (:roles spec) [])))
             :else #{})]
    (conj rs nid)))

(defn components-for-node
  "Return vector of component keys in `expanded` that belong on `node-id` given
   its `node-roles` set."
  [expanded node-id node-roles opts]
  (vec
   (filter (fn [k]
             (let [{:keys [kind target]} (component-target expanded k opts)]
               (if (= kind :role)
                 (contains? node-roles target)
                 (= target node-id))))
           (graph/component-keys expanded))))

(defn placement
  "Compute cluster placement across `expanded` and optional `:nodes` role map
   `{node-id {:role :worker ...}}`.
   Returns `{:by-key {k [node-id...]} :by-node {node-id [k...]} :roles {node-id #{...}} :nodes [...]}`."
  ([expanded] (placement expanded {}))
  ([expanded opts]
   (let [ks (graph/component-keys expanded)
         explicit-nodes (or (:nodes opts) {})
         ;; Infer default single nodes for any :rig/node or :rig/role without an explicit node entry
         explicit-roles (reduce-kv (fn [acc nid spec] (assoc acc nid (norm-roles nid spec))) {} explicit-nodes)
         all-explicit-role-set (reduce into #{} (vals explicit-roles))
         inferred-roles
         (reduce (fn [acc k]
                   (let [{:keys [kind target]} (component-target expanded k opts)]
                     (if (= kind :role)
                       (if (contains? all-explicit-role-set target)
                         acc
                         (assoc acc target #{target}))
                       (if (contains? acc target)
                         acc
                         (assoc acc target #{target})))))
                 explicit-roles
                 ks)
         node-ids (vec (sort-by pr-str (keys inferred-roles)))
         by-node (reduce (fn [acc nid]
                           (assoc acc nid (components-for-node expanded nid (get inferred-roles nid) opts)))
                         {}
                         node-ids)
         by-key (reduce (fn [acc nid]
                          (reduce (fn [a k]
                                    (assoc a k (conj (or (get a k) []) nid)))
                                  acc
                                  (get by-node nid)))
                        {}
                        node-ids)]
     {:by-key by-key
      :by-node by-node
      :roles inferred-roles
      :nodes node-ids})))

;; ── Biscuit-Signed Dynamic Remote Proxy & RPC Client ─────────────────────────

(defn- mint-remote-biscuit [root-priv {:keys [consumer target node cap]}]
  (bc/authority root-priv
                (pr-str {:consumer consumer
                         :target target
                         :node node
                         :cap cap
                         :issued-ms (now-ms)})))

(defn- verify-remote-biscuit [cluster-pub token expected-node expected-target]
  (cond
    (not (map? token))
    {:ok false :reason :missing-token}

    (not (try (bc/verify cluster-pub token) (catch _ false)))
    {:ok false :reason :invalid-signature}

    :else
    (let [raw (get-in token [:authority :data])
          s (if (string? raw) raw (ec.data.bytes/utf8 raw))
          claims (try (edn/read-string s) (catch _ nil))]
      (cond
        (not (map? claims))
        {:ok false :reason :corrupt-token}

        (and (some? (:node claims)) (not= (:node claims) expected-node))
        {:ok false :reason :wrong-node :expected expected-node :got (:node claims)}

        (not= (:target claims) expected-target)
        {:ok false :reason :wrong-target :expected expected-target :got (:target claims)}

        :else
        {:ok true :claims claims}))))

(defn- resolve-proxy-endpoints
  "Resolve live `{:node :host :port}` targets for `proxy` from its live
   `peers-atom` (supporting dynamic `join-node!` / `leave-node!`) or static peer."
  [proxy]
  (if-let [pa (:peers-atom proxy)]
    (let [peers @pa
          target-spec (:target-spec proxy)
          tk (:key proxy)]
      (vec
       (keep (fn [[nid info]]
               (when (and (:host info) (:port info)
                          (or (contains? (set (:keys info)) tk)
                              (and target-spec
                                   (if (= :role (:kind target-spec))
                                     (contains? (:roles info) (:target target-spec))
                                     (= nid (:target target-spec))))))
                 {:node nid :host (:host info) :port (:port info)}))
             (sort-by #(pr-str (first %)) (seq peers)))))
    (if (and (:host proxy) (:port proxy))
      [{:node (:node proxy) :host (:host proxy) :port (:port proxy)}]
      [])))

(defn proxy-targets
  "Return the current live endpoint nodes backing remote `proxy`."
  [proxy]
  (mapv :node (resolve-proxy-endpoints proxy)))

(defn call-remote!
  "Invoke operation `op` with `args` on a remote component `proxy` over TCP
   binary-framed term RPC with Ed25519 Biscuit authentication and automatic
   cross-node HLC causal trace propagation.
   When backed by a dynamic role pool, round-robins across all live nodes
   serving the component (zero code changes on `join-node!` / `leave-node!`)."
  ([proxy op] (call-remote! proxy op {} DEFAULT-RPC-TIMEOUT-MS))
  ([proxy op args] (call-remote! proxy op args DEFAULT-RPC-TIMEOUT-MS))
  ([proxy op args timeout-ms]
   (if-not (and (map? proxy) (:rig/remote? proxy))
     {:error :not-a-remote-proxy :proxy proxy}
     (let [eps (resolve-proxy-endpoints proxy)]
       (if (empty? eps)
         {:error :node-unreachable :key (:key proxy) :reason :no-live-nodes}
         (let [idx (if-let [rr (:rr-atom proxy)]
                     (mod (dec (swap! rr inc)) (count eps))
                     0)
               ep (nth eps idx)
               tok (or (:biscuit proxy)
                       (when-let [rp (:root-priv proxy)]
                         (mint-remote-biscuit rp {:consumer (:consumer proxy)
                                                  :target (:key proxy)
                                                  :node nil
                                                  :cap (:cap proxy)})))
               tracer (:tracer proxy)
               caller-node (or (:caller-node proxy) :client)
               parent-eid (when tracer
                            (or (when (map? args) (:rig.trace/parent args))
                                (rtrace/active-span tracer caller-node (:consumer proxy))))
               send-ev (when tracer
                         (rtrace/record! tracer
                                         {:node caller-node
                                          :key (:consumer proxy)
                                          :op :rpc-send
                                          :parent parent-eid
                                          :payload {:target-node (:node ep)
                                                    :target-key (:key proxy)
                                                    :op op}}))
               trace-ctx (when send-ev
                           {:parent-eid (:eid send-ev)
                            :hlc (:hlc send-ev)
                            :from-node (:node send-ev)})
               frame (if trace-ctx
                       [:rig/rpc (:key proxy) op (or args {}) tok trace-ctx]
                       [:rig/rpc (:key proxy) op (or args {}) tok])
               r (ec-cluster/rpc! (:host ep)
                                  (:port ep)
                                  frame
                                  (or timeout-ms DEFAULT-RPC-TIMEOUT-MS))]
           (if (:ok r)
             (let [reply (:ok r)
                   norm (if (and (map? reply) (or (contains? reply :ok) (contains? reply :error)))
                          (assoc reply :node (:node ep))
                          {:ok reply :node (:node ep)})
                   reply-ev (when tracer
                              (rtrace/record! tracer
                                              {:node caller-node
                                               :key (:consumer proxy)
                                               :op :rpc-reply
                                               :parent (or (:trace-eid norm) (:eid send-ev))
                                               :remote-hlc (:trace-hlc norm)
                                               :payload {:target-node (:node ep)
                                                         :target-key (:key proxy)
                                                         :op op
                                                         :ok? (contains? norm :ok)}
                                               :error (:error norm)}))]
               (when (and reply-ev (some? (rtrace/active-span tracer caller-node (:consumer proxy))))
                 (rtrace/set-active-span! tracer caller-node (:consumer proxy) (:eid reply-ev)))
               (if reply-ev
                 (assoc norm :trace-eid (:eid reply-ev) :trace-hlc (:hlc reply-ev))
                 norm))
             (let [err-ev (when tracer
                            (rtrace/record! tracer
                                            {:node caller-node
                                             :key (:consumer proxy)
                                             :op :rpc-error
                                             :parent (:eid send-ev)
                                             :payload {:target-node (:node ep)
                                                       :target-key (:key proxy)
                                                       :op op}
                                             :error (:error r)}))]
               (let [base {:error :node-unreachable
                           :node (:node ep)
                           :key (:key proxy)
                           :detail (:error r)}]
                 (if err-ev
                   (assoc base :trace-eid (:eid err-ev) :trace-hlc (:hlc err-ev))
                   base))))))))))

(defn broadcast-remote!
  "Invoke `op` with `args` on EVERY live node currently hosting `proxy`'s component."
  ([proxy op] (broadcast-remote! proxy op {} DEFAULT-RPC-TIMEOUT-MS))
  ([proxy op args] (broadcast-remote! proxy op args DEFAULT-RPC-TIMEOUT-MS))
  ([proxy op args timeout-ms]
   (let [eps (resolve-proxy-endpoints proxy)]
     (reduce (fn [acc ep]
               (let [single (assoc proxy :peers-atom nil :node (:node ep) :host (:host ep) :port (:port ep))]
                 (assoc acc (:node ep) (call-remote! single op args timeout-ms))))
             {}
             eps))))

(defn make-remote-proxy
  "Build a transparent remote component proxy. Accepts either a static `peer`
   `{:host :port}` OR a live `:peers-atom` for dynamic role-based routing."
  [peer {:keys [node key consumer cap root-priv peers-atom target-spec timeout-ms tracer caller-node]}]
  (let [tok (when (and root-priv (nil? peers-atom))
              (mint-remote-biscuit root-priv
                                   {:consumer consumer
                                    :target key
                                    :node node
                                    :cap cap}))
        rr (atom 0)
        base {:rig/remote? true
              :node node
              :key key
              :consumer consumer
              :caller-node caller-node
              :tracer tracer
              :host (:host peer)
              :port (:port peer)
              :peers-atom peers-atom
              :target-spec target-spec
              :rr-atom rr
              :cap cap
              :biscuit tok
              :root-priv (when peers-atom root-priv)}]
    (assoc base
           :call! (fn ([op] (call-remote! base op {} (or timeout-ms DEFAULT-RPC-TIMEOUT-MS)))
                    ([op args] (call-remote! base op args (or timeout-ms DEFAULT-RPC-TIMEOUT-MS))))
           :broadcast! (fn ([op] (broadcast-remote! base op {} (or timeout-ms DEFAULT-RPC-TIMEOUT-MS)))
                         ([op args] (broadcast-remote! base op args (or timeout-ms DEFAULT-RPC-TIMEOUT-MS)))))))

(defn- rewrite-remote-refs
  "Replace any cross-node `(ref ...)` or `(cap ...)` inside `raw-cfg` with a
   live dynamic `make-remote-proxy` backed by `peers-atom`."
  [node-id local-key-set comp-k raw-cfg expanded peers-atom root-priv tracer opts]
  (graph/walk-data
   (fn [x]
     (cond
       (or (graph/ref? x) (graph/cap? x))
       (let [tk (:key x)]
         (if (contains? local-key-set tk)
           x
           (let [tspec (component-target expanded tk opts)]
             (make-remote-proxy nil {:node (:target tspec)
                                     :key tk
                                     :consumer comp-k
                                     :caller-node node-id
                                     :tracer tracer
                                     :cap (when (graph/cap? x) (:cap x))
                                     :peers-atom peers-atom
                                     :target-spec tspec
                                     :root-priv root-priv
                                     :timeout-ms (:rpc-timeout-ms opts)}))))
       :else x))
   raw-cfg))

(defn project-node-config
  "Project expanded cluster blueprint `expanded` onto `node-id` (with `node-roles`),
   keeping ONLY `node-id`'s components and replacing cross-node refs with live
   dynamic proxies backed by `peers-atom`."
  ([expanded node-id node-roles peers-atom root-priv opts]
   (project-node-config expanded node-id node-roles peers-atom root-priv nil opts))
  ([expanded node-id node-roles peers-atom root-priv tracer opts]
   (let [local-ks (components-for-node expanded node-id node-roles opts)
         local-set (set local-ks)]
     (reduce (fn [acc k]
               (assoc acc k (rewrite-remote-refs node-id local-set k (get expanded k)
                                                 expanded peers-atom root-priv tracer opts)))
             (if (contains? expanded :rig/plugins)
               {:rig/plugins (:rig/plugins expanded)}
               {})
             local-ks))))

(defn- strip-fns
  "Strip function values (and fn-only hook maps like `:rig/rpc` / `:rig/signals`)
   so a config delta can cross TCP via `term-encode`."
  [v]
  (cond
    (fn? v) :rig.cluster/fn-omitted
    (map? v)
    (reduce (fn [acc k]
              (let [val (get v k)]
                (cond
                  (fn? val) acc
                  (and (contains? #{:rig/rpc :rig/signals} k) (map? val)) acc
                  :else (assoc acc k (strip-fns val)))))
            {}
            (keys v))
    (vector? v) (mapv strip-fns v)
    (set? v) (set (map strip-fns v))
    :else v))

(defn- merge-preserved-hooks
  "Preserve inline `:rig/*` fn hooks and `:rig/rpc`/`:rig/signals` maps from
   running local configs when a wire 2PC slice arrives with serializable data."
  [old-local-cfg wire-slice]
  (reduce (fn [acc k]
            (let [new-c (get wire-slice k)
                  old-c (get old-local-cfg k)]
              (if (and (map? new-c) (map? old-c))
                (let [old-hooks (reduce (fn [h hk]
                                          (let [hv (get old-c hk)]
                                            (if (and (not (contains? new-c hk))
                                                     (or (fn? hv)
                                                         (contains? #{:rig/rpc :rig/signals} hk)))
                                              (assoc h hk hv)
                                              h)))
                                        {}
                                        (keys old-c))]
                  (assoc acc k (merge old-hooks new-c)))
                (assoc acc k new-c))))
          {}
          (keys wire-slice)))

;; ── Node Server RPC Dispatch & Lifecycle ─────────────────────────────────────

(defn- handle-component-rpc [sys-atom cluster-pub node-id k op args token tracer trace-ctx]
  (let [v (verify-remote-biscuit cluster-pub token node-id k)]
    (if-not (:ok v)
      (let [ev (when tracer
                 (rtrace/record! tracer
                                 {:node node-id :key k :op :rpc-unauthorized
                                  :parent (:parent-eid trace-ctx)
                                  :remote-hlc (:hlc trace-ctx)
                                  :error (:reason v)}))
            base {:error :unauthorized :reason (:reason v)}]
        (if ev (assoc base :trace-eid (:eid ev) :trace-hlc (:hlc ev)) base))
      (let [claims (:claims v)
            sys @sys-atom]
        (cond
          (not (contains? (:instances sys) k))
          (let [ev (when tracer
                     (rtrace/record! tracer
                                     {:node node-id :key k :op :rpc-not-found
                                      :parent (:parent-eid trace-ctx)
                                      :remote-hlc (:hlc trace-ctx)
                                      :error :component-not-found}))
                base {:error :component-not-found :node node-id :key k}]
            (if ev (assoc base :trace-eid (:eid ev) :trace-hlc (:hlc ev)) base))

          (contains? (or (:frozen sys) #{}) k)
          (let [ev (when tracer
                     (rtrace/record! tracer
                                     {:node node-id :key k :op :rpc-rejected-frozen
                                      :parent (:parent-eid trace-ctx)
                                      :remote-hlc (:hlc trace-ctx)
                                      :payload {:op op :consumer (:consumer claims)}
                                      :error :frozen}))
                base {:error :frozen :node node-id :key k}]
            (if ev (assoc base :trace-eid (:eid ev) :trace-hlc (:hlc ev)) base))

          :else
          (let [recv-ev (when tracer
                          (rtrace/record! tracer
                                          {:node node-id
                                           :key k
                                           :op :rpc-recv
                                           :parent (:parent-eid trace-ctx)
                                           :remote-hlc (:hlc trace-ctx)
                                           :payload {:op op :consumer (:consumer claims)
                                                     :from-node (:from-node trace-ctx)}}))
                raw-inst (get-in sys [:instances k])
                spec (get-in sys [:specs k])
                cap-spec (:cap claims)
                projected (if (and (some? cap-spec) (fn? (:view spec)))
                            ((:view spec) raw-inst cap-spec {:consumer (:consumer claims)
                                                             :target k
                                                             :remote? true})
                            raw-inst)]
            (if (= projected :denied)
              (let [ev (when tracer
                         (rtrace/record! tracer
                                         {:node node-id :key k :op :rpc-cap-denied
                                          :parent (:eid recv-ev)
                                          :payload {:op op :cap cap-spec}
                                          :error :cap-denied}))
                    base {:error :cap-denied :node node-id :key k :cap cap-spec}]
                (if ev (assoc base :trace-eid (:eid ev) :trace-hlc (:hlc ev)) base))
              (let [rpc-fn (get-in spec [:rpc op])
                    prev-span (rtrace/active-span tracer node-id k)
                    _ (when recv-ev (rtrace/set-active-span! tracer node-id k (:eid recv-ev)))
                    out (try
                          (cond
                            (fn? rpc-fn)
                            (try {:ok (rpc-fn projected args {:consumer (:consumer claims)
                                                              :cap cap-spec
                                                              :node node-id
                                                              :key k
                                                              :tracer tracer
                                                              :trace-eid (:eid recv-ev)
                                                              :trace-hlc (:hlc recv-ev)})}
                                 (catch e {:error :rpc-exception :message (str e)}))

                            (= op :get)
                            {:ok projected}

                            (= op :health)
                            (if (fn? (:health spec))
                              {:ok ((:health spec) raw-inst)}
                              {:ok :healthy})

                            :else
                            {:error :unknown-op :node node-id :key k :op op})
                          (finally
                            nil))
                    tail-eid (or (rtrace/active-span tracer node-id k) (:eid recv-ev))
                    _ (rtrace/set-active-span! tracer node-id k prev-span)
                    done-ev (when tracer
                              (rtrace/record! tracer
                                              {:node node-id
                                               :key k
                                               :op :rpc-complete
                                               :parent tail-eid
                                               :payload {:op op :ok? (contains? out :ok)}
                                               :error (:error out)}))]
                (if done-ev
                  (assoc out :trace-eid (:eid done-ev) :trace-hlc (:hlc done-ev))
                  out)))))))))

(defn- make-node-handler [node-id sys-atom tracker prepared-atom cluster-pub peers-atom root-priv tracer opts]
  (fn [req]
    (if-not (vector? req)
      {:error :invalid-rpc-frame}
      (let [tag (first req)]
        (case tag
          :rig/ping
          [:pong node-id]

          :rig/health
          (let [r (sig/send-signal! @sys-atom :health)]
            [:health node-id (:results r)])

          :rig/status
          [:status node-id (if tracker (state/status tracker) {:total (count (:order @sys-atom))})]

          :rig/rpc
          (let [k (nth req 1)
                op (nth req 2)
                args (nth req 3)
                tok (nth req 4)
                trace-ctx (when (> (count req) 5) (nth req 5))]
            (handle-component-rpc sys-atom cluster-pub node-id k op args tok tracer trace-ctx))

          :rig/freeze
          (let [k (nth req 1)
                fopts (or (when (> (count req) 2) (nth req 2)) {})]
            (try
              (let [r (sig/freeze-one! @sys-atom k fopts)
                    snap (:snapshot r)]
                (reset! sys-atom (:system r))
                (when tracker
                  (state/record-system! tracker (:system r))
                  (state/record-snapshot! tracker snap)
                  (state/record-event! tracker k :frozen {:snapshot-id (:id snap) :digest (:digest snap)}))
                [:frozen node-id k (strip-fns snap)])
              (catch e
                [:freeze-error node-id k (str e)])))

          :rig/thaw
          (let [k (nth req 1)
                topts (or (when (> (count req) 2) (nth req 2)) {})]
            (try
              (let [r (sig/thaw-one! @sys-atom k topts)]
                (reset! sys-atom (:system r))
                (when tracker
                  (state/record-system! tracker (:system r))
                  (state/record-event! tracker k :started {:thawed-from (:thawed-from r)}))
                [:thawed node-id k {:thawed-from (:thawed-from r)}])
              (catch e
                [:thaw-error node-id k (str e)])))

          :rig/signal
          (let [sig-kw (nth req 1)
                args (nth req 2)
                r (sig/send-signal! @sys-atom sig-kw args)]
            (reset! sys-atom (:system r))
            (when tracker
              (state/record-event! tracker :rig/cluster-signal sig-kw {:node node-id}))
            [:signal-ok node-id sig-kw (:results r)])

          :rig/prepare
          (let [tx-id (nth req 1)
                wire-slice (nth req 2)
                target-specs (nth req 3)
                cur-prep @prepared-atom]
            (cond
              (and (some? cur-prep) (not= tx-id (:tx-id cur-prep)))
              [:vote-no node-id tx-id :busy]

              :else
              (let [hydrated (merge-preserved-hooks (:config @sys-atom) wire-slice)
                    local-set (set (graph/component-keys hydrated))
                    fake-exp (reduce-kv (fn [a k ts]
                                          (assoc a k (if (= :role (:kind ts))
                                                       {:rig/role (:target ts)}
                                                       {:rig/node (:target ts)})))
                                        {}
                                        (or target-specs {}))
                    rebound (reduce (fn [acc k]
                                      (assoc acc k (rewrite-remote-refs node-id local-set k (get hydrated k)
                                                                        fake-exp peers-atom root-priv tracer opts)))
                                    {}
                                    (keys hydrated))
                    chk (graph/check rebound (assoc opts :schemas (sig/registered-schemas)))]
                (if-not (:ok chk)
                  [:vote-no node-id tx-id {:schema-or-graph-errors (:errors chk)}]
                  (let [pl (sig/plan-delta @sys-atom (:expanded chk) opts)]
                    (reset! prepared-atom {:tx-id tx-id :expanded (:expanded chk) :plan pl})
                    [:vote-yes node-id tx-id pl])))))

          :rig/commit
          (let [tx-id (nth req 1)
                prep @prepared-atom]
            (if (or (nil? prep) (not= tx-id (:tx-id prep)))
              [:commit-error node-id tx-id :unknown-tx]
              (try
                (let [nxt (sig/reconcile! @sys-atom (:expanded prep) opts)]
                  (reset! sys-atom nxt)
                  (reset! prepared-atom nil)
                  (when tracker
                    (state/record-system! tracker nxt)
                    (state/record-event! tracker :rig/cluster-sync :committed {:tx-id tx-id :plan (:last-plan nxt)}))
                  [:committed node-id tx-id (:last-plan nxt)])
                (catch e
                  (reset! prepared-atom nil)
                  [:commit-error node-id tx-id (str e)]))))

          :rig/abort
          (let [tx-id (nth req 1)]
            (when (= tx-id (:tx-id @prepared-atom))
              (reset! prepared-atom nil))
            [:aborted node-id tx-id])

          {:error :unknown-tag :tag tag})))))

(defn- spawn-accept-loop! [lsock stop? handler]
  (ec.system.process/spawn
   (fn []
     (loop []
       (when-not @stop?
         (let [ar (try (ec.io.net/accept lsock 50) (catch _ [:error :closed]))]
           (when (= (first ar) :ok)
             (let [csock (second ar)]
               (try
                 (let [rr (ec.io.net/recv csock 0 2000)]
                   (when (= (first rr) :ok)
                     (let [req (ec-cluster/decode-wire (second rr))
                           reply (try (handler req)
                                      (catch e {:error :handler-error :message (str e)}))]
                       (ec.io.net/send csock (ec-cluster/encode-wire reply)))))
                 (catch _ nil)
                 (finally
                   (try (ec.io.net/close csock) (catch _ nil)))))))
         (recur))))))

(defn stop-node!
  "Gracefully shut down a live cluster node (TCP listener, supervisor, components, Realms, Datom)."
  [node]
  (when node
    (reset! (:stop? node) true)
    (try (ec.io.net/close (:lsock node)) (catch _ nil))
    (try (ec.system.process/exit (:accept-pid node) :kill) (catch _ nil))
    (when (:supervisor node)
      (try (sup/stop-supervisor! (:supervisor node)) (catch _ nil)))
    (when (:sys-atom node)
      (let [stopped (sig/stop-graph! @(:sys-atom node))]
        (reset! (:sys-atom node) stopped)))
    (when (:tracker node)
      (try (state/close! (:tracker node)) (catch _ nil))))
  :stopped)

(defn- boot-one-node! [nid node-roles b exp peers-atom kp tracer eff-opts]
  (let [node-opts (if tracer
                    (assoc eff-opts :plugins (conj (vec (or (:plugins eff-opts) []))
                                                   (rtrace/trace-plugin tracer nid)))
                    eff-opts)
        local-cfg (project-node-config exp nid node-roles peers-atom (:private kp) tracer node-opts)
        sys (sig/start-graph! local-cfg node-opts)
        sys-atom (atom sys)
        datom? (if (contains? node-opts :datom?) (boolean (:datom? node-opts)) true)
        tracker (when datom?
                  (let [tr (state/open! {:sys-id (str "cluster-" (name nid))})]
                    (state/record-system! tr sys)
                    tr))
        sup-h (when (:supervise? node-opts)
                (sup/start-supervisor! sys-atom {:default-strategy (or (:default-strategy node-opts) :rest-for-one)}))
        prep-atom (atom nil)
        stop? (atom false)
        handler (make-node-handler nid sys-atom tracker prep-atom (:public kp) peers-atom (:private kp) tracer node-opts)
        apid (spawn-accept-loop! (:lsock b) stop? handler)]
    {:id nid
     :roles node-roles
     :host (:host b)
     :port (:port b)
     :lsock (:lsock b)
     :stop? stop?
     :accept-pid apid
     :sys-atom sys-atom
     :tracker tracker
     :tracer tracer
     :supervisor sup-h
     :prepared-atom prep-atom}))

;; ── Multi-Node Cluster Boot, Dynamic Join/Leave, 2PC Sync & Signals ──────────

(defn start-cluster!
  "Boot a multi-node distributed `rig` cluster over real TCP sockets from one
   blueprint using `:rig/node` or dynamic `:rig/role` placements.

   `opts`:
     :nodes        — optional initial node-to-role map `{:w1 {:role :worker} :w2 {:role :worker}}`
     :host         — bind host (default \"127.0.0.1\")
     :ports        — optional `{node-id port}` map (0 = ephemeral)
     :root-keypair — optional Ed25519 keypair for Biscuit RPC auth
     :supervise?   — enable per-node DAG OTP supervisor
     :trace?       — enable unified cross-node HLC causal tracing (default true)

   Returns a live cluster handle supporting `join-node!`, `leave-node!`,
   `cluster-sync!`, `cluster-signal!`, `cluster-freeze!`, `cluster-thaw!`,
   `cluster-trace`, `cluster-explain`, and `cluster-health`."
  ([config] (start-cluster! config {}))
  ([config opts]
   (let [kp (or (:root-keypair opts) (bc/keypair))
         eff-opts (assoc opts :root-keypair kp)
         exp (graph/expand config eff-opts)
         chk (graph/check exp (assoc eff-opts :schemas (sig/registered-schemas)))]
     (when-not (:ok chk)
       (throw (ex-info (str "cluster config validation failed: " (pr-str (:errors chk))) chk)))
     (let [pl (placement exp eff-opts)
           node-ids (:nodes pl)
           roles-map (:roles pl)
           by-node (:by-node pl)
           host (or (:host opts) "127.0.0.1")
           port-map (or (:ports opts) {})
           trace? (if (contains? opts :trace?) (boolean (:trace? opts)) true)
           tracer (when trace? (rtrace/new-tracer (conj node-ids :rig/coordinator)))
           ;; Phase 1: bind TCP listener on every initial node
           bound (reduce (fn [acc nid]
                           (let [req-port (or (get port-map nid) 0)
                                 lr (ec.io.net/listen-tcp host req-port :line)
                                 _ (when (not= :ok (first lr))
                                     (throw (ex-info (str "failed to bind TCP listener for node " nid) {:res lr})))
                                 lsock (second lr)
                                 actual-port (second (ec.io.net/port lsock))]
                             (assoc acc nid {:host host :port actual-port :lsock lsock})))
                         {}
                         node-ids)
           peers-atom (atom (reduce-kv (fn [acc nid b]
                                         (assoc acc nid {:host (:host b)
                                                         :port (:port b)
                                                         :roles (get roles-map nid #{nid})
                                                         :keys (get by-node nid [])}))
                                       {}
                                       bound))
           nodes-atom (atom {})]
       (try
         (doseq [nid node-ids]
           (let [node (boot-one-node! nid (get roles-map nid #{nid}) (get bound nid)
                                      exp peers-atom kp tracer eff-opts)]
             (swap! nodes-atom assoc nid node)))
         {:rig/cluster? true
          :nodes-atom nodes-atom
          :peers-atom peers-atom
          :config (atom exp)
          :root-keypair kp
          :tracer tracer
          :opts eff-opts}
         (catch e
           (doseq [[_ n] @nodes-atom] (stop-node! n))
           (doseq [[nid b] bound]
             (when-not (contains? @nodes-atom nid)
               (try (ec.io.net/close (:lsock b)) (catch _ nil))))
           (throw e)))))))

(defn cluster-nodes
  "Return the map `{node-id node}` of all currently joined live nodes."
  [cluster]
  @(:nodes-atom cluster))

(defn cluster-peers
  "Return the live peer directory `{node-id {:host :port :roles :keys}}`."
  [cluster]
  @(:peers-atom cluster))

(defn join-node!
  "Dynamically join a new node `node-id` into a running `cluster` with ZERO code
   changes and ZERO restarts of existing nodes!

   `opts`: `{:role :worker}` or `{:roles #{:worker :api} :host \"127.0.0.1\" :port 0}`.
   Automatically projects the cluster's active blueprint for `node-id`'s roles,
   boots its local slice, binds TCP RPC, and registers it in every existing
   node's live routing table."
  ([cluster node-id] (join-node! cluster node-id {}))
  ([cluster node-id opts]
   (when (contains? @(:nodes-atom cluster) node-id)
     (throw (ex-info (str "node already joined: " node-id) {:type :rig.cluster/duplicate-node :node node-id})))
   (let [exp @(:config cluster)
         eff-opts (:opts cluster)
         kp (:root-keypair cluster)
         tracer (:tracer cluster)
         peers-atom (:peers-atom cluster)
         node-roles (norm-roles node-id opts)
         host (or (:host opts) (:host eff-opts) "127.0.0.1")
         req-port (or (:port opts) 0)
         lr (ec.io.net/listen-tcp host req-port :line)
         _ (when (not= :ok (first lr))
             (throw (ex-info (str "failed to bind TCP listener for joining node " node-id) {:res lr})))
         lsock (second lr)
         actual-port (second (ec.io.net/port lsock))
         local-ks (components-for-node exp node-id node-roles eff-opts)
         b {:host host :port actual-port :lsock lsock}]
     (try
       ;; Register in live peer directory BEFORE booting so proxies see it immediately
       (swap! peers-atom assoc node-id {:host host :port actual-port :roles node-roles :keys local-ks})
       (let [node (boot-one-node! node-id node-roles b exp peers-atom kp tracer eff-opts)]
         (swap! (:nodes-atom cluster) assoc node-id node)
         (when tracer
           (rtrace/record! tracer {:node :rig/coordinator :key node-id :op :join-node
                                   :payload {:roles node-roles :keys local-ks :port actual-port}}))
         node)
       (catch e
         (swap! peers-atom dissoc node-id)
         (try (ec.io.net/close lsock) (catch _ nil))
         (throw e))))))

(defn leave-node!
  "Gracefully remove and stop `node-id` from a running `cluster` without
   restarting remaining nodes."
  [cluster node-id]
  (let [node (get @(:nodes-atom cluster) node-id)]
    (swap! (:peers-atom cluster) dissoc node-id)
    (swap! (:nodes-atom cluster) dissoc node-id)
    (when node
      (stop-node! node))
    (when-let [tracer (:tracer cluster)]
      (rtrace/record! tracer {:node :rig/coordinator :key node-id :op :leave-node :payload {}}))
    :left))

(defn stop-cluster!
  "Gracefully stop every node in `cluster`."
  [cluster]
  (when cluster
    (doseq [[_ n] (seq @(:nodes-atom cluster))]
      (stop-node! n))
    (reset! (:nodes-atom cluster) {})
    (reset! (:peers-atom cluster) {}))
  :stopped)

(defn node-instance
  "Read the local instance of component `k` on node `node-id` inside `cluster`."
  [cluster node-id k]
  (when-let [n (get @(:nodes-atom cluster) node-id)]
    (get-in @(:sys-atom n) [:instances k])))

(defn cluster-health
  "Probe every currently joined node in `cluster` over live TCP RPC."
  ([cluster] (cluster-health cluster DEFAULT-RPC-TIMEOUT-MS))
  ([cluster timeout-ms]
   (let [res (reduce-kv
              (fn [acc nid peer]
                (let [r (ec-cluster/rpc! (:host peer) (:port peer) [:rig/health] timeout-ms)]
                  (if (and (:ok r) (vector? (:ok r)) (= :health (first (:ok r))))
                    (let [hmap (nth (:ok r) 2)
                          ok? (every? #(= :healthy %) (vals hmap))]
                      (assoc acc nid {:reachable? true :healthy? ok? :components hmap}))
                    (assoc acc nid {:reachable? false :healthy? false :error (:error r)}))))
              {}
              @(:peers-atom cluster))]
     {:healthy? (every? :healthy? (vals res))
      :nodes res})))

(defn cluster-signal!
  "Broadcast signal `sig-kw` (`:health`, `:drain`, `:suspend`, `:resume`, or custom)
   to every live node in `cluster` over TCP RPC."
  ([cluster sig-kw] (cluster-signal! cluster sig-kw {} DEFAULT-RPC-TIMEOUT-MS))
  ([cluster sig-kw args] (cluster-signal! cluster sig-kw args DEFAULT-RPC-TIMEOUT-MS))
  ([cluster sig-kw args timeout-ms]
   (let [res (reduce-kv
              (fn [acc nid peer]
                (let [r (ec-cluster/rpc! (:host peer) (:port peer) [:rig/signal sig-kw args] timeout-ms)]
                  (if (and (:ok r) (vector? (:ok r)) (= :signal-ok (first (:ok r))))
                    (assoc acc nid {:ok true :results (nth (:ok r) 3)})
                    (assoc acc nid {:ok false :error (or (:error r) (:ok r))}))))
              {}
              @(:peers-atom cluster))]
     {:ok (every? :ok (vals res))
      :signal sig-kw
      :nodes res})))

(defn cluster-freeze!
  "Freeze component `k` on remote `node-id` over TCP RPC: captures a SHA-256
   snapshot in Datom, rejects incoming RPCs with `{:error :frozen}`, and pins
   the component against `cluster-sync!` restarts."
  ([cluster node-id k] (cluster-freeze! cluster node-id k {}))
  ([cluster node-id k opts]
   (let [peer (get @(:peers-atom cluster) node-id)
         timeout-ms (or (:timeout-ms opts) DEFAULT-RPC-TIMEOUT-MS)
         tracer (:tracer cluster)]
     (if-not peer
       {:ok false :error :unknown-node :node node-id :key k}
       (let [r (ec-cluster/rpc! (:host peer) (:port peer)
                                [:rig/freeze k (strip-fns (or opts {}))]
                                timeout-ms)
             rep (:ok r)]
         (if (and (vector? rep) (= :frozen (first rep)))
           (let [snap (nth rep 3)]
             (when tracer
               (rtrace/record! tracer {:node :rig/coordinator :key k :op :cluster-freeze
                                       :payload {:target-node node-id :snapshot-id (:id snap)}}))
             {:ok true :node node-id :key k :frozen? true :snapshot snap})
           {:ok false :node node-id :key k :error (or rep (:error r))}))))))

(defn cluster-thaw!
  "Thaw a frozen component `k` on remote `node-id` over TCP RPC, resuming live
   RPC traffic and optionally restoring from `:snapshot`."
  ([cluster node-id k] (cluster-thaw! cluster node-id k {}))
  ([cluster node-id k opts]
   (let [peer (get @(:peers-atom cluster) node-id)
         timeout-ms (or (:timeout-ms opts) DEFAULT-RPC-TIMEOUT-MS)
         tracer (:tracer cluster)]
     (if-not peer
       {:ok false :error :unknown-node :node node-id :key k}
       (let [r (ec-cluster/rpc! (:host peer) (:port peer)
                                [:rig/thaw k (strip-fns (or opts {}))]
                                timeout-ms)
             rep (:ok r)]
         (if (and (vector? rep) (= :thawed (first rep)))
           (do
             (when tracer
               (rtrace/record! tracer {:node :rig/coordinator :key k :op :cluster-thaw
                                       :payload {:target-node node-id}}))
             {:ok true :node node-id :key k :frozen? false :detail (nth rep 3)})
           {:ok false :node node-id :key k :error (or rep (:error r))}))))))

(defn cluster-trace
  "Return the globally HLC-ordered causal trace timeline across all nodes in `cluster`."
  ([cluster] (cluster-trace cluster {}))
  ([cluster filter-opts]
   (rtrace/events (:tracer cluster) filter-opts)))

(defn cluster-explain
  "Walk backward across nodes via HLC causal `:parent` links from `target`
   (an event id or event map) to its root cause."
  [cluster target]
  (rtrace/explain (:tracer cluster) target))

(defn cluster-sync!
  "Atomically roll out `new-config` across ALL live nodes (including dynamically
   joined nodes!) via choreography-projected Two-Phase Commit:
     1. `:prepare` — every node validates schema & computes O(Delta) plan.
     2. If ALL nodes vote `:vote-yes`, sends `:commit` (O(Delta) `reconcile!`).
     3. If ANY node vetoes or is unreachable/partitioned, sends `:abort` to
        every node — zero partial/split-brain rollouts!"
  ([cluster new-config] (cluster-sync! cluster new-config {}))
  ([cluster new-config opts]
   (let [tx-id (or (:tx-id opts) (gen-id "csync"))
         timeout-ms (or (:timeout-ms opts) DEFAULT-RPC-TIMEOUT-MS)
         eff-opts (merge (:opts cluster) opts)
         exp (graph/expand new-config eff-opts)
         peers @(:peers-atom cluster)
         node-ids (vec (keys peers))
         tracer (:tracer cluster)
         prep-ev (when tracer
                   (rtrace/record! tracer {:node :rig/coordinator :key :rig/cluster-sync
                                           :op :2pc-prepare
                                           :payload {:tx-id tx-id :nodes node-ids}}))
         target-specs (reduce (fn [acc k] (assoc acc k (component-target exp k eff-opts)))
                              {}
                              (graph/component-keys exp))
         ;; Verify deadlock-free 2PC choreography projection for current live participants
         _ (ec-cluster/two-pc-projection :rig/coordinator node-ids)
         ;; Phase 1: Prepare every live node over TCP
         votes (mapv (fn [nid]
                       (let [peer (get peers nid)
                             local-ks (components-for-node exp nid (:roles peer) eff-opts)
                             raw-slice (reduce (fn [acc k] (assoc acc k (get exp k))) {} local-ks)
                             wire-slice (strip-fns raw-slice)
                             r (ec-cluster/rpc! (:host peer) (:port peer)
                                                [:rig/prepare tx-id wire-slice target-specs]
                                                timeout-ms)]
                         {:node nid :keys local-ks :rpc r}))
                     node-ids)
         all-yes? (every? (fn [v]
                            (let [rep (get-in v [:rpc :ok])]
                              (and (vector? rep) (= :vote-yes (first rep)) (= tx-id (nth rep 2)))))
                          votes)]
     (if all-yes?
       ;; Phase 2a: Commit on all nodes & update peer key directory
       (let [commits (mapv (fn [nid]
                             (let [peer (get peers nid)]
                               {:node nid
                                :rpc (ec-cluster/rpc! (:host peer) (:port peer)
                                                      [:rig/commit tx-id]
                                                      timeout-ms)}))
                           node-ids)
             all-ok? (every? (fn [c]
                               (let [rep (get-in c [:rpc :ok])]
                                 (and (vector? rep) (= :committed (first rep)) (= tx-id (nth rep 2)))))
                             commits)]
         (when all-ok?
           (reset! (:config cluster) exp)
           (doseq [v votes]
             (swap! (:peers-atom cluster) assoc-in [(:node v) :keys] (:keys v))))
         (when tracer
           (rtrace/record! tracer {:node :rig/coordinator :key :rig/cluster-sync
                                   :op :2pc-commit
                                   :parent (:eid prep-ev)
                                   :payload {:tx-id tx-id :ok? all-ok?}}))
         {:status (if all-ok? :committed :uncertain)
          :tx-id tx-id
          :votes votes
          :commits commits})
       ;; Phase 2b: Abort on all reachable nodes — zero split-brain!
       (let [aborts (mapv (fn [nid]
                            (let [peer (get peers nid)]
                              {:node nid
                               :rpc (ec-cluster/rpc! (:host peer) (:port peer)
                                                     [:rig/abort tx-id]
                                                     timeout-ms)}))
                          node-ids)]
         (when tracer
           (rtrace/record! tracer {:node :rig/coordinator :key :rig/cluster-sync
                                   :op :2pc-abort
                                   :parent (:eid prep-ev)
                                   :payload {:tx-id tx-id}
                                   :error :vetoed}))
         {:status :aborted
          :tx-id tx-id
          :votes votes
          :aborts aborts})))))
