;; examples/rig/sandbox_app.ec — ForgeRunner: Sandboxed Job Execution & Audit Platform
;;
;; A complete end-to-end Enchant application wired purely with `rig` where
;; untrusted workloads run inside hardware-isolated Linux KVM microVMs (`ecvm`)
;; declared directly in the system blueprint via `:rig/vm`:
;;   1. Parallel boot of TWO real Linux KVM microVMs + isolated Datom audit DB
;;   2. Host-filesystem isolation & `r/cap` command capability attenuation
;;   3. Real KVM hardware snapshot freeze (`r/freeze!`), pinned O(Delta) `r/sync!`,
;;      and millisecond KVM restore (`r/thaw!`) preserving live guest RAM state
;;   4. DAG-aware OTP crash recovery of a live KVM sandbox (zero zombies!)
;;   5. Distributed multi-node cluster calling a remote KVM sandbox over
;;      Ed25519 Biscuit TCP RPC with cross-node HLC causal tracing (`r/explain`)
;;
;; Run: ./bin/ec run examples/rig/sandbox_app.ec

(ns examples.rig.sandbox-app
  (:require [clojure.string :as str]
            [datom]
            [rig :as r]
            [rig.state :as rstate]
            [rig.proc :as rproc]
            [rig.vm :as rvm]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(def audit-schema
  [{:db/ident :job/id      :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :job/cmd     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/exit    :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :job/output  :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/backend :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :job/at      :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

(defn make-app-blueprint
  "Pure-data Rig blueprint for ForgeRunner. Note how `:vm/runner` and
   `:vm/verifier` are declaratively declared as native Enchant KVM microVMs!"
  [api-version]
  {:app/env
   {:api-version api-version
    :profile     (r/profile {:dev :local-dev :prod :production})
    :vm-mem      (r/env "FORGE_VM_MEM" 128 :int)}

   ;; Application business DB (completely separate from Rig's control-plane Datom!)
   :app/audit-db
   {:rig/supervise :rest-for-one
    :rig/start     (fn [_]
                     (let [conn (datom/connect)]
                       (datom/install-schema! conn audit-schema)
                       {:conn conn :started-at (ec.core.time/system-time :millisecond)}))
    :rig/stop      (fn [{:keys [conn]}] (datom/close! conn))
    :rig/health    (fn [{:keys [conn]}] (if (some? (datom/db conn)) :healthy :dead))
    :rig/view      (fn [{:keys [conn]} cap _]
                     (case cap
                       :read-only
                       {:read-only? true
                        :list-jobs (fn []
                                     (let [db (datom/db conn)
                                           eids (mapv first (datom/q '[:find ?e :where [?e :job/id _]] db))]
                                       (if (seq eids) (vec (datom/pull-many db '[*] eids)) [])))}
                       {:conn conn}))}

   ;; Tier 2: ecinit-style managed OS process (`pidfd` + `0400` credentials + freeze/thaw)
   :proc/signer
   {:rig/proc {:argv ["/bin/sh" "-c"
                      "cat \"$CREDENTIALS_DIRECTORY/signing_key\" > \"$CREDENTIALS_DIRECTORY/seen.txt\" 2>/dev/null || true; sleep 30"]
               :credentials {:signing_key "ed25519-ephemeral-secret"}
               :memory-max "32M"
               :pids-max 8}}

   ;; Tier 3: Hardware-isolated Linux KVM microVM #1: runs untrusted job payloads
   :vm/runner
   {:rig/vm        {:mem 128
                    :vcpus 1
                    :fallback :realm
                    :init-cmd "mkdir -p /tmp/workspace && echo 'v1-seed' > /tmp/workspace/env.txt"}
    :rig/supervise :one-for-one}

   ;; Hardware-isolated Linux KVM microVM #2: independent read-only verifier VM
   ;; (zero deps on :vm/runner -> boots IN PARALLEL on the same DAG level!)
   :vm/verifier
   {:rig/vm        {:mem 128
                    :vcpus 1
                    :fallback :realm
                    :init-cmd "echo 'verifier-ready' > /tmp/verifier.txt"}
    :rig/supervise :one-for-one}

   ;; Dispatcher executes jobs in :vm/runner, audits in :app/audit-db, checks :vm/verifier
   :app/dispatcher
   {:runner   (r/cap :vm/runner {:allow-cmds #{"echo" "cat" "uname" "sha256sum" "ls" "wc" "sh"}
                                 :allow-shell? true})
    :verifier (r/cap :vm/verifier :read-only)
    :audit-db (r/ref :app/audit-db)
    :rig/start
    (fn [{:keys [runner verifier audit-db]}]
      {:runner runner
       :verifier verifier
       :run-job! (fn [job-id cmd]
                   (let [res (rvm/exec! runner cmd)]
                     (when (nil? (:error res))
                       (datom/transact!
                        (:conn audit-db)
                        [{:db/id -1
                          :job/id job-id
                          :job/cmd cmd
                          :job/exit (or (:exit res) -1)
                          :job/output (or (:output res) "")
                          :job/backend (:backend res)
                          :job/at (ec.core.time/system-time :millisecond)}]))
                     res))})}

   ;; HTTP/API facade: read-only view of audit DB + hot-reloadable version banner
   :app/api
   {:version    (r/ref :app/env :api-version)
    :dispatcher (r/ref :app/dispatcher)
    :audit      (r/cap :app/audit-db :read-only)
    :rig/start  (fn [c] c)
    :rig/reload (fn [inst new-c _] (assoc inst :version (:version new-c)))}})

(defn run-app! []
  (let [caps (rvm/capabilities)]
    (println "=== ForgeRunner: Pure-Enchant Rig + Native KVM MicroVM Application ===")
    (println "Host VM capabilities:" (select-keys caps [:kvm? :ecvm-ready? :kernel :busybox]))

    ;; 1. Static check & parallel DAG topology preview
    (let [chk (r/check (make-app-blueprint "v1") {:profile :dev})]
      (assert-eq! "static check ok" (:ok chk) true)
      (println "1. Static check OK | parallel boot levels:" (:levels chk)))

    ;; 2. Boot entire application (2 real Linux KVM microVMs + isolated Datom DB!)
    (r/with-system [sys (make-app-blueprint "v1") {:profile :dev}]
      (let [runner   (r/instance sys :vm/runner)
            verifier (r/instance sys :vm/verifier)
            disp     (r/instance sys :app/dispatcher)
            api      (r/instance sys :app/api)
            r-info   (rvm/info runner)
            v-info   (rvm/info verifier)]
        (println "2. Booted system:" (select-keys (r/status sys) [:total :counts]))
        (println "   :vm/runner   ->" (select-keys r-info [:backend :kvm? :pid :boot-ms]))
        (println "   :vm/verifier ->" (select-keys v-info [:backend :kvm? :pid :boot-ms]))

        ;; 3. Execute real jobs inside KVM sandbox & prove host isolation + capability bounds
        (let [j1 ((:run-job! disp) "job-01" "uname -s -r")
              j2 ((:run-job! disp) "job-02" "echo 'artifact-payload-42' > /tmp/workspace/job-42.out && cat /tmp/workspace/env.txt")
              ;; Host repo file MUST NOT exist inside the guest KVM microVM!
              iso (rvm/exec! runner "test -f /home/claude/Code/github.com/enchant-lang/enchant/env.ec && echo LEAKED || echo ISOLATED")
              ;; Verifier holds :read-only cap: allows `cat`, blocks `rm` & shell chaining!
              v-ok (rvm/exec! (:verifier disp) "cat /tmp/verifier.txt")
              v-blocked-rm (rvm/exec! (:verifier disp) "rm -rf /tmp/verifier.txt")
              v-blocked-chain (rvm/exec! (:verifier disp) "cat /tmp/verifier.txt; id")]
          (r/trace-event! sys :vm/runner :job/executed {:job-id "job-02" :exit (:exit j2)})
          (println "3. Job 1 inside KVM VM:" (:output j1))
          (println "   Job 2 guest seed:   " (:output j2))
          (println "   Host FS isolation:  " (:output iso))
          (println "   Verifier :read-only allowed cat:" (:output v-ok))
          (println "   Verifier :read-only blocked rm: " (:error v-blocked-rm) (:reason v-blocked-rm))
          (println "   Verifier :read-only blocked ';':" (:error v-blocked-chain) (:reason v-blocked-chain))
          (println "   Audit DB (via :read-only API cap):" (count ((:list-jobs (:audit api)))) "recorded jobs")
          (assert-eq! "job-01 ok" (:ok j1) true)
          (assert-eq! "job-02 ok" (:ok j2) true)
          (assert-eq! "verifier blocked rm" (:error v-blocked-rm) :cap-denied)
          (assert-eq! "verifier blocked shell metachar" (:error v-blocked-chain) :cap-denied)
          (when (:kvm? r-info)
            (assert-eq! "host filesystem isolated" (:output iso) "ISOLATED")
            (assert (str/includes? (:output j1) "Linux") "real Linux kernel running inside KVM")))

        ;; 4. Real KVM Freeze -> Pinned O(Delta) sync! -> Millisecond KVM Thaw!
        (let [fr (r/freeze! sys :vm/runner {:reason :checkpoint-before-deploy})
              blocked-while-frozen (rvm/exec! runner "echo should-fail")
              plan-v2 (r/plan sys (make-app-blueprint "v2"))]
          (println "4. Froze :vm/runner ->"
                   {:ok (:ok fr)
                    :snapshot-ms (:snapshot-ms (rvm/info runner))
                    :frozen-in-datom (rstate/components-by-state (:tracker sys) :frozen)
                    :exec-while-frozen (:error blocked-while-frozen)})
          (assert-eq! "freeze ok" (:ok fr) true)
          (assert-eq! "exec blocked while frozen" (:error blocked-while-frozen) :frozen)
          (assert-eq! "sync! pins frozen :vm/runner" (some #(= :vm/runner %) (:frozen plan-v2)) nil)

          ;; Hot-reload :app/api to v2 while :vm/runner stays frozen on disk!
          (r/sync! sys (make-app-blueprint "v2"))
          (assert-eq! "api reloaded to v2" (:version (r/instance sys :app/api)) "v2")
          (assert-eq! ":vm/runner still frozen after sync!"
                      (rstate/components-by-state (:tracker sys) :frozen)
                      [:vm/runner])

          ;; Thaw :vm/runner -> restores live KVM VM in milliseconds with guest RAM intact!
          (let [th (r/thaw! sys :vm/runner)
                restored-runner (r/instance sys :vm/runner)
                survived (rvm/exec! restored-runner "cat /tmp/workspace/job-42.out")
                ;; Fork an independent live KVM clone in ~3ms from the frozen snapshot!
                clone (rvm/fork-vm! restored-runner)]
            (try
              (let [clone-ram (rvm/exec! clone "cat /tmp/workspace/job-42.out")]
                (println "   Thawed :vm/runner ->"
                         {:ok (:ok th)
                          :restore-ms (:restore-ms (rvm/info restored-runner))
                          :new-pid (:pid (rvm/info restored-runner))
                          :ram-survived (:output survived)})
                (println "   Forked KVM clone  ->"
                         {:clone-pid (:pid (rvm/info clone))
                          :restore-ms (:restore-ms (rvm/info clone))
                          :ram-cloned (:output clone-ram)})
                (assert-eq! "thaw ok" (:ok th) true)
                (when (:kvm? r-info)
                  (assert-eq! "guest RAM file survived full KVM snapshot/restore!"
                              (:output survived)
                              "artifact-payload-42")
                  (assert-eq! "forked KVM clone inherited exact RAM state!"
                              (:output clone-ram)
                              "artifact-payload-42")))
              (finally
                (rvm/stop-vm! clone)))))

        ;; 4b. Tier 2 (:rig/proc — ecinit pidfd + 0400 credentials + freeze/thaw)
        ;;     & Magic Rollback (`sync!` with `:confirm-timeout-ms`)
        (let [signer (r/instance sys :proc/signer)
              s-pre (rproc/stats signer)]
          (r/freeze! sys :proc/signer)
          (let [s-frz (rproc/stats signer)]
            (r/thaw! sys :proc/signer)
            (println "4b. Managed OS process (:rig/proc):"
                     {:pid (:pid s-pre)
                      :alive? (:alive? s-pre)
                      :cred-dir? (some? (:cred-dir s-pre))
                      :freeze-mode (:freeze-mode s-frz)})
            (assert-eq! "signer proc alive" (:alive? s-pre) true)
            (assert-eq! "signer proc froze cleanly" (:frozen? s-frz) true)))

        ;; Unconfirmed sync! automatically triggers ecinit-style Magic Rollback!
        (let [sw (r/sync! sys (make-app-blueprint "v3-unconfirmed") {:confirm-timeout-ms 100})]
          (assert-eq! "v3 active immediately" (:version (r/instance sys :app/api)) "v3-unconfirmed")
          (receive :__wait__ :ok (after 250 :ok))
          (println "4c. Magic Rollback (unconfirmed sync!):"
                   {:rolled-back? @(:rolled-back? sw)
                    :api-version-restored (:version (r/instance sys :app/api))})
          (assert-eq! "magic rollback triggered" @(:rolled-back? sw) true)
          (assert-eq! "api rolled back to v2 automatically" (:version (r/instance sys :app/api)) "v2"))

        ;; 5. Supervised Crash Recovery of a Live KVM Sandbox!
        (let [old-pid (:pid (rvm/info (r/instance sys :vm/runner)))
              rec (r/notify-crash! sys :vm/runner :simulated-guest-panic)
              fresh (r/instance sys :vm/runner)
              fresh-seed (rvm/exec! fresh "cat /tmp/workspace/env.txt")]
          (println "5. Supervised KVM recovery:"
                   {:ok (:ok rec)
                    :restarted (:restarted rec)
                    :old-pid old-pid
                    :new-pid (:pid (rvm/info fresh))
                    :fresh-boot-ok (:ok fresh-seed)})
          (assert-eq! "supervisor restarted :vm/runner" (:restarted rec) [:vm/runner])
          (when (:kvm? r-info)
            (assert (not= old-pid (:pid (rvm/info fresh))) "new KVM process spawned on recovery")
            (assert-eq! "fresh KVM VM re-ran :init-cmd" (:output fresh-seed) "v1-seed")))

        ;; 6. Full HLC Causal Ancestry on :vm/runner
        (let [tail-ev (last (r/trace sys {:key :vm/runner}))
              chain (r/explain sys (:eid tail-ev))]
          (println "6. Causal trace on :vm/runner:" (mapv :op chain))
          (assert (some #(= :freeze (:op %)) chain) "causal trace contains :freeze")
          (assert (some #(= :thaw (:op %)) chain) "causal trace contains :thaw")
          (assert (some #(= :recovered (:op %)) chain) "causal trace contains :recovered"))))

    ;; 7. Distributed Cluster with Remote KVM Sandbox over Ed25519 Biscuit TCP RPC!
    (let [cl-cfg {:remote-vm {:rig/role :sandbox
                              :rig/vm {:mem 128 :vcpus 1 :fallback :realm
                                       :init-cmd "echo cluster-kvm-ok > /tmp/cl.txt"}}
                  :gateway   {:rig/node :edge-1
                              :vm (r/cap :remote-vm :read-only)
                              :rig/start (fn [c] c)}}
          cl (r/start-cluster! cl-cfg {:nodes {:edge-1 {:role :edge}
                                               :compute-1 {:role :sandbox}}})]
      (try
        (let [gw (r/instance cl :edge-1 :gateway)
              res (r/call-remote! (:vm gw) :exec {:cmd "cat /tmp/cl.txt"})
              denied (r/call-remote! (:vm gw) :exec {:cmd "rm -rf /tmp/cl.txt"})
              chain (r/explain cl (:trace-eid res))]
          (println "7. Distributed remote KVM RPC:" (:ok res))
          (println "   Remote Biscuit :read-only cap blocked rm:" (get-in denied [:ok :error]))
          (println "   Cross-node HLC causal trace:" (mapv (fn [e] [(:node e) (:op e)]) chain))
          (assert-eq! "remote KVM exec ok" (get-in res [:ok :ok]) true)
          (assert-eq! "remote Biscuit cap enforced" (get-in denied [:ok :error]) :cap-denied)
          (assert-eq! "causal chain spans both cluster nodes"
                      (set (map :node chain))
                      #{:edge-1 :compute-1})

          ;; Remote KVM freeze over TCP -> RPC rejected with {:error :frozen} -> remote thaw!
          (let [rfr (r/freeze! cl :compute-1 :remote-vm)
                rblk (r/call-remote! (:vm gw) :exec {:cmd "cat /tmp/cl.txt"})
                rth (r/thaw! cl :compute-1 :remote-vm)
                rok (r/call-remote! (:vm gw) :exec {:cmd "cat /tmp/cl.txt"})]
            (println "   Remote KVM freeze/thaw:"
                     {:frozen (:ok rfr)
                      :rpc-while-frozen (:error rblk)
                      :thawed (:ok rth)
                      :rpc-after-thaw (get-in rok [:ok :output])})
            (assert-eq! "remote freeze ok" (:ok rfr) true)
            (assert-eq! "remote RPC rejected while frozen" (:error rblk) :frozen)
            (assert-eq! "remote thaw ok" (:ok rth) true)
            (assert-eq! "remote RPC succeeds after KVM restore" (get-in rok [:ok :ok]) true)))
        (finally
          (r/stop! cl))))

    ;; Verify zero leaked KVM child processes!
    (ec.os/poll [] 100)
    (println "8. Cleanup verified: active KVM child processes =" (ec.kvm/spawned-count))
    (assert-eq! "zero leaked KVM child processes" (ec.kvm/spawned-count) 0)
    (println "=== ForgeRunner completed successfully! ===")))

(run-app!)
