(ns proto.onramp
  "The 4-Rung Graduation On-Ramp: Podman -> Hybrid `rig` Blueprint -> Native `ecvm` / Enchant Realm.

   Proves how a team starts with 100% existing `podman` commands, then incrementally
   graduates individual services to native Enchant without a big-bang rewrite:
     - Rung 0: Drop-in `podman` shim (1:1 CLI + socket parity)
     - Rung 1: Datom bitemporal mirror + `datom.world/overlay` dry-run + DBSP blast radius
     - Rung 2: Biscuit capability gates + Z3 formal isolation proofs + CL resumable restarts
     - Rung 3: Compile running containers into a Hybrid `rig` blueprint mixing
               `:kind :podman`, `:kind :proc`, and `:kind :value` in ONE reconciler,
               or eject untrusted workloads directly to `ecvm` KVM microVMs!"
  (:require [datom :as d]
            [rig.core :as rc]
            [rig.store :as rstore]))

;; ---------------------------------------------------------------------------
;; 1. Compile Reified Podman Containers -> Declarative `rig` Blueprint
;; ---------------------------------------------------------------------------

(defn container->rig-entry
  "Translate one reified Podman container entity from Datom into a `rig.core`
   component spec. Supports `:mode` = `:podman` (wrap OCI), `:proc` (native
   cgroup process), or `:value` (in-process Enchant fiber)."
  [pulled mode]
  (let [cname (:ctr/name pulled)
        deps (mapv keyword (or (:ctr/depends-on pulled) []))
        ports (vec (or (:ctr/host-port pulled) []))
        mem (or (:ctr/memory pulled) 0)
        env (or (:ctr/env-edn pulled) {})
        img (:ctr/image pulled)]
    (case mode
      :podman
      (cond-> {:kind :podman
               :image img
               :argv (vec (concat ["podman" "run" "--rm" "--name" cname]
                                  (mapcat (fn [p] ["-p" (str p ":" p)]) ports)
                                  [img]))
               :needs deps
               :env env}
        (pos? mem) (assoc :memory mem)
        (seq ports) (assoc :ports ports))

      :proc
      (cond-> {:kind :proc
               :argv ["ec" "run" (str "services/" cname ".ec")]
               :needs deps
               :env env}
        (pos? mem) (assoc :memory mem)
        (seq ports) (assoc :ports ports))

      :value
      (cond-> {:kind :value
               :start (symbol (str "app." cname "/start!"))
               :stop  (symbol (str "app." cname "/stop!"))
               :needs deps
               :env env}
        (pos? mem) (assoc :memory mem)
        (seq ports) (assoc :ports ports)))))

(defn eject->hybrid-rig-blueprint
  "Compile all running containers in `pw`'s Datom database into a hybrid `rig`
   blueprint, applying per-container graduation overrides `{name :proc|:value|:podman}`."
  [pw overrides]
  (let [db (d/db (:conn pw))
        eids (map first (d/q '[:find ?e :where [?e :ctr/name _]] db))]
    (reduce (fn [bp eid]
              (let [pulled (d/pull db '[*] eid)
                    cname (:ctr/name pulled)
                    k (keyword cname)
                    mode (get overrides cname :podman)]
                (assoc bp k (container->rig-entry pulled mode))))
            {}
            eids)))

;; ---------------------------------------------------------------------------
;; 2. Eject to `ecvm` KVM MicroVM or Capability-Sandboxed Enchant Realm
;; ---------------------------------------------------------------------------

(defn eject->ecvm-spec
  "Compile a Podman container entity into an `ecvm` KVM microVM profile with
   hardware isolation, read-only EROFS rootfs derived from the OCI image,
   microsecond snapshot base, and explicit egress proxy rules."
  [pulled]
  (let [mem-bytes (or (:ctr/memory pulled) (* 256 1024 1024))
        mem-mib (max 64 (quot mem-bytes (* 1024 1024)))
        ports (vec (or (:ctr/host-port pulled) []))]
    {:target :ecvm/microvm
     :name (:ctr/name pulled)
     :mem-mib mem-mib
     :vcpus 1
     :rootfs {:format :erofs :from-oci (:ctr/image pulled) :read-only? true}
     :isolation {:hypervisor :kvm :jail :seccomp+landlock :shared-host-kernel? false}
     :network {:mode :ecvm.network.proxy
               :expose-ports ports
               :egress-allow (vec (or (:ctr/depends-on pulled) []))}
     :snapshot {:enabled? true :resume-target-ms 15}}))

(defn eject->enchant-realm-spec
  "Compile a pure-service Podman container into a Biscuit-sandboxed Enchant realm
   (`auth.boundary.sandbox/sandbox-fork`) — zero OCI image, zero containerd/conmon,
   microsecond fork, live REPL hot-swap."
  [pulled]
  {:target :enchant/sandbox-realm
   :name (:ctr/name pulled)
   :origin-image (:ctr/image pulled)
   :isolation {:mechanism :auth.boundary.sandbox/sandbox-fork
               :capability-token :biscuit/ed25519
               :ambient-fs? false
               :ambient-net? false}
   :granted-caps (cond-> ["ec.core" "datom"]
                   (seq (:ctr/host-port pulled)) (conj "gateway.http"))
   :hot-reload? true})

;; ---------------------------------------------------------------------------
;; 3. Live `rig.core` Hybrid Reconciliation + Out-of-Band Drift Recovery
;; ---------------------------------------------------------------------------

(defn- drive-to-settle
  "Deterministically execute all actions emitted by `rig.core/step` in a simulated
   world until `rig.core/settled?` is true, honoring `:start`, `:stop`, and `:wake`
   backoff timers just like `rig`'s real owner loop."
  [world0 initial-event]
  (loop [r (rc/step world0 initial-event)
         trace []
         rounds 0]
    (let [acts (filterv #(contains? #{:start :stop} (:do %)) (:do r))
          wake (first (filter #(= :wake (:do %)) (:do r)))]
      (cond
        (> rounds 100)
        {:world (:world r) :trace trace :settled? (rc/settled? (:world r))}

        (seq acts)
        (let [t (+ (or (:now (:world r)) 0) 10)
              trace2 (into trace (mapv #(select-keys % [:do :key :gen :force]) acts))
              ;; Apply simulated completions (started / stopped) for each order
              w-next (reduce (fn [w a]
                               (rc/absorb w {:ev (if (= :start (:do a)) :started :stopped)
                                             :key (:key a)
                                             :gen (:gen a)
                                             :now t}))
                             (:world r)
                             acts)]
          (recur (rc/step w-next {:ev :tick :now t}) trace2 (inc rounds)))

        wake
        (let [t (:at wake)]
          (recur (rc/step (:world r) {:ev :tick :now t})
                 (conj trace {:do :wake :at t})
                 (inc rounds)))

        :else
        {:world (:world r) :trace trace :settled? (rc/settled? (:world r))}))))

(defn demonstrate-hybrid-reconciliation-and-drift!
  "1. Validates the hybrid blueprint (`:podman` + `:proc` + `:value`) in `rig.store/preview`.
   2. Plans ordered startup (dependencies first).
   3. Converges the hybrid system via `rig.core/step`.
   4. Injects realistic out-of-band Podman drift:
        - someone ran `podman kill postgres` outside the shim!
        - someone ran `podman run --name rogue alpine` outside the shim!
   5. Feeds a `:census` event into `rig.core/step` and proves automatic orphan
      termination + cascading dependent restart + full convergence!"
  [hybrid-bp limits]
  (let [want (rc/normalize hybrid-bp)
        conn (rstore/open)
        prev (rstore/preview conn want limits)
        _ (when (seq (:problems prev))
            (throw (ex-info "Hybrid blueprint rejected" {:problems (:problems prev)})))
        _ (rstore/commit-want! conn want limits)
        plan-actions (rc/plan {:want {} :is {} :now 1000} want)
        ;; Phase 1: Boot hybrid stack
        boot (drive-to-settle {:want {} :is {} :now 1000}
                              {:ev :want :want want :now 1000})
        w-up (:world boot)
        ;; Phase 2: Out-of-band drift!
        ;; Real world now has :worker (gen 1), :api (gen 1), AND unmanaged :rogue (gen 99),
        ;; while :postgres vanished (killed via raw `podman kill`)!
        running-after-drift {:worker (get-in w-up [:is :worker :gen])
                             :api    (get-in w-up [:is :api :gen])
                             :rogue  99}
        healed (drive-to-settle w-up
                                {:ev :census :running running-after-drift :now 5000})]
    {:preview-problems (:problems prev)
     :planned-order (mapv (fn [a] [(:do a) (:key a)]) plan-actions)
     :boot-settled? (:settled? boot)
     :boot-trace (:trace boot)
     :drift-healed? (:settled? healed)
     :drift-recovery-trace (:trace healed)
     :final-statuses (into {} (map (fn [[k v]] [k (:status v)]) (:is (:world healed))))
     :final-generations (into {} (map (fn [[k v]] [k (:gen v)]) (:is (:world healed))))}))
