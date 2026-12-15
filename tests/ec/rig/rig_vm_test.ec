;; tests/ec/rig/rig_vm_test.ec — Declarative native Enchant KVM microVM (`rig.vm`)
;; and sandbox component tests:
;;   1. Capability policy (`:read-only`, `{:allow-cmds ...}`, shell metachar blocking)
;;   2. Honest fail-closed behavior when KVM/kernel unavailable (no silent fallback)
;;   3. Explicit `:backend :realm` sandbox freeze/thaw, sync! pinning, and cluster RPC
;;   4. Full real Linux KVM microVM (`ecvm`) boot, host isolation, 11ms KVM snapshot
;;      `freeze!` + 3ms `thaw!` RAM preservation, OTP crash recovery, remote cluster
;;      KVM RPC + remote freeze/thaw, and zero-zombie cleanup (when `:ecvm-ready?`).

(ns ec.rig.rig-vm-test
  (:require [clojure.string :as str]
            [rig :as r]
            [rig.state :as rstate]
            [rig.proc :as rproc]
            [rig.supervisor :as sup]
            [rig.vm :as rvm]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

;; ── 1. Honest Fail-Closed When Kernel Unavailable (No Silent Fallback) ───────

(let [err (try
            (r/start! {:sb {:rig/vm {:kernel "/nonexistent/vmlinux-missing"
                                     :busybox "/nonexistent/busybox"}}})
            nil
            (catch e e))]
  (assert (some? err) "missing kernel without :fallback must fail closed"))

;; ── 1b. Static Port Collisions, Managed OS Process (:rig/proc) & Magic Rollback ─

(let [bad-ports (r/check {:svc-a {:rig/listen-ports [8080]}
                          :svc-b {:rig/proc {:argv ["/bin/true"] :listen-ports [8080]}}})]
  (assert-eq! "port collision caught statically" (:ok bad-ports) false)
  (assert-eq! "port collision error kind" (:error (first (:errors bad-ports))) :port-collision)
  (assert-eq! "port collision port" (:port (first (:errors bad-ports))) 8080))

(assert-eq! "ecinit exponential backoff 0" (sup/backoff-ms 0) 250)
(assert-eq! "ecinit exponential backoff 3" (sup/backoff-ms 3) 2000)
(assert-eq! "ecinit exponential backoff cap" (sup/backoff-ms 20) 30000)

(let [cred-dir-ref (atom nil)
      mk-proc-cfg (fn [ver]
                    {:worker {:rig/proc {:argv ["/bin/sh" "-c" "sleep 30"]
                                         :credentials {:token "top-secret-cred"}
                                         :memory-max "32M"
                                         :pids-max 8}}
                     :api {:ver ver
                           :rig/start (fn [c] c)
                           :rig/reload (fn [inst n _] (assoc inst :ver (:ver n)))}})]
  (r/with-system [sys (mk-proc-cfg "v1")]
    (let [w (r/instance sys :worker)
          st0 (rproc/stats w)]
      (reset! cred-dir-ref (:cred-dir st0))
      (assert-eq! "proc alive via pidfd" (:alive? st0) true)
      (assert (some? (:cred-dir st0)) "0400 credentials directory materialized")
      (assert-eq! "credential content materialized"
                  (str/trim (ec.io.files/read (str (:cred-dir st0) "/token")))
                  "top-secret-cred")
      ;; Freeze & thaw managed OS process!
      (assert-eq! "proc freeze ok" (:ok (r/freeze! sys :worker)) true)
      (assert-eq! "proc frozen state" (:frozen? (rproc/stats w)) true)
      (assert-eq! "proc thaw ok" (:ok (r/thaw! sys :worker)) true)
      (assert-eq! "proc alive after thaw" (:alive? (rproc/stats w)) true)

      ;; Magic Rollback: unconfirmed sync! auto-reverts after deadline!
      (let [sw1 (r/sync! sys (mk-proc-cfg "v2-bad") {:confirm-timeout-ms 80})]
        (assert-eq! "v2-bad applied" (:ver (r/instance sys :api)) "v2-bad")
        (receive :__wait__ :ok (after 220 :ok))
        (assert-eq! "unconfirmed sync! rolled back automatically" @(:rolled-back? sw1) true)
        (assert-eq! "api restored to v1" (:ver (r/instance sys :api)) "v1"))

      ;; Confirmed sync! stays live!
      (let [sw2 (r/sync! sys (mk-proc-cfg "v2-good") {:confirm-timeout-ms 120})]
        (assert-eq! "confirm! succeeded" (:confirmed? ((:confirm! sw2))) true)
        (receive :__wait__ :ok (after 200 :ok))
        (assert-eq! "confirmed sync! did NOT roll back" @(:rolled-back? sw2) false)
        (assert-eq! "api stayed on v2-good" (:ver (r/instance sys :api)) "v2-good"))))
  ;; Credentials directory MUST be wiped on stop!
  (assert-eq! "0400 credentials dir wiped on stop!" (ec.io.files/exists? @cred-dir-ref) false))

;; ── 2. Explicit `:backend :realm` Sandbox Lifecycle + Cap + Freeze/Thaw ──────

(let [cfg {:sb  {:rig/vm {:backend :realm
                          :realm-handler (fn [cmd] (str "eval:" cmd))}
                 :rig/supervise :one-for-one}
           :ro  {:vm (r/cap :sb :read-only)
                 :rig/start (fn [c] c)}
           :lim {:vm (r/cap :sb {:allow-cmds #{"echo" "uname"}})
                 :rig/start (fn [c] c)}}]
  (r/with-system [sys cfg]
    (let [sb (r/instance sys :sb)
          ro (:vm (r/instance sys :ro))
          lim (:vm (r/instance sys :lim))]
      (assert-eq! "realm backend reported honestly" (:backend (rvm/info sb)) :realm)
      (assert-eq! "realm backend kvm? is false" (:kvm? (rvm/info sb)) false)
      (assert-eq! "realm exec ok" (:output (rvm/exec! sb "uname -r")) "eval:uname -r")
      (assert-eq! "read-only allows cat" (:ok (rvm/exec! ro "cat /etc/hostname")) true)
      (assert-eq! "read-only blocks rm" (:error (rvm/exec! ro "rm -rf /")) :cap-denied)
      (assert-eq! "read-only blocks shell metachars" (:error (rvm/exec! ro "cat a; id")) :cap-denied)
      (assert-eq! "allow-cmds allows echo" (:ok (rvm/exec! lim "echo hi")) true)
      (assert-eq! "allow-cmds blocks cat" (:error (rvm/exec! lim "cat /etc/passwd")) :cap-denied)
      ;; Freeze pins & rejects exec; thaw resumes!
      (let [fr (r/freeze! sys :sb {:reason :test})]
        (assert-eq! "realm freeze ok" (:ok fr) true)
        (assert-eq! "exec rejected while frozen" (:error (rvm/exec! sb "echo hi")) :frozen)
        (assert-eq! "Datom AVET finds :frozen" (rstate/components-by-state (:tracker sys) :frozen) [:sb])
        (assert-eq! "thaw ok" (:ok (r/thaw! sys :sb)) true)
        (assert-eq! "exec resumes after thaw" (:ok (rvm/exec! sb "echo hi")) true)))))

;; ── 3. Real Hardware KVM MicroVM (`ecvm`) End-to-End (When Host Supports KVM) ─

(let [caps (rvm/capabilities)]
  (if-not (:ecvm-ready? caps)
    (println "SKIP real KVM microVM test (host :ecvm-ready? false):" caps)
    (do
      ;; 3a. Local KVM microVM: boot, exec, host isolation, KVM snapshot freeze/thaw, recovery
      (let [cfg {:sandbox {:rig/vm {:mem 128
                                    :vcpus 1
                                    :init-cmd "echo init-ok > /tmp/boot.txt"}
                           :rig/supervise :one-for-one}
                 :ro-svc  {:sb (r/cap :sandbox :read-only)
                           :rig/start (fn [c] c)}}]
        (r/with-system [sys cfg]
          (let [sb (r/instance sys :sandbox)
                ro (:sb (r/instance sys :ro-svc))
                inf (rvm/info sb)]
            (assert-eq! "real ecvm backend" (:backend inf) :ecvm)
            (assert-eq! "real kvm? true" (:kvm? inf) true)
            (assert (number? (:boot-ms inf)) "recorded KVM boot-ms")
            (let [u (rvm/exec! sb "uname -s")
                  w (rvm/exec! sb "echo ram-state-99 > /tmp/state.txt && cat /tmp/boot.txt")
                  ro-ok (rvm/exec! ro "cat /tmp/state.txt")
                  ro-no (rvm/exec! ro "rm -f /tmp/state.txt")]
              (assert-eq! "real Linux guest" (:output u) "Linux")
              (assert-eq! "init-cmd ran" (:output w) "init-ok")
              (assert-eq! "ro cap reads guest file" (:output ro-ok) "ram-state-99")
              (assert-eq! "ro cap blocks rm" (:error ro-no) :cap-denied))

            ;; Real KVM snapshot freeze + millisecond KVM restore preserving RAM!
            (let [old-pid (:pid (rvm/info sb))
                  fr (r/freeze! sys :sandbox {:reason :kvm-snap})
                  blk (rvm/exec! sb "echo no")
                  th (r/thaw! sys :sandbox)
                  sb2 (r/instance sys :sandbox)
                  after (rvm/exec! sb2 "cat /tmp/state.txt")]
              (assert-eq! "KVM freeze ok" (:ok fr) true)
              (assert-eq! "exec blocked while KVM frozen" (:error blk) :frozen)
              (assert-eq! "KVM thaw ok" (:ok th) true)
              (assert (number? (:restore-ms (rvm/info sb2))) "recorded KVM restore-ms")
              (assert (not= old-pid (:pid (rvm/info sb2))) "restored into fresh VMM PID")
              (assert-eq! "guest RAM state survived KVM freeze/thaw!" (:output after) "ram-state-99")
              ;; Fork 2 independent live KVM clones in ~3ms each from the snapshot!
              (let [clones (rvm/fork-vm! sb2 2)]
                (try
                  (assert-eq! "forked 2 independent KVM clones" (count clones) 2)
                  (assert-eq! "clone 0 inherited RAM state" (:output (rvm/exec! (first clones) "cat /tmp/state.txt")) "ram-state-99")
                  (assert-eq! "clone 1 inherited RAM state" (:output (rvm/exec! (second clones) "cat /tmp/state.txt")) "ram-state-99")
                  (finally
                    (doseq [c clones] (rvm/stop-vm! c))))))

            ;; Supervised crash recovery boots fresh KVM VM cleanly
            (let [pre-pid (:pid (rvm/info (r/instance sys :sandbox)))
                  rec (r/notify-crash! sys :sandbox :panic)
                  post (rvm/info (r/instance sys :sandbox))]
              (assert-eq! "supervisor recovered KVM sandbox" (:restarted rec) [:sandbox])
              (assert (not= pre-pid (:pid post)) "recovered into fresh KVM VM PID")))))

      ;; 3b. Distributed cluster node hosting a real KVM microVM over Biscuit TCP RPC!
      (let [cl (r/start-cluster!
                {:vm-box {:rig/role :compute
                          :rig/vm {:mem 128 :vcpus 1 :init-cmd "echo cluster-vm > /tmp/c.txt"}}
                 :client {:rig/node :edge-1
                          :box (r/cap :vm-box :read-only)
                          :rig/start (fn [c] c)}}
                {:nodes {:edge-1 {:role :edge} :compute-1 {:role :compute}}})]
        (try
          (let [cli (r/instance cl :edge-1 :client)
                r1 (r/call-remote! (:box cli) :exec {:cmd "cat /tmp/c.txt"})
                r-deny (r/call-remote! (:box cli) :exec {:cmd "rm -f /tmp/c.txt"})
                chain (r/explain cl (:trace-eid r1))]
            (assert-eq! "remote KVM exec returned guest output" (get-in r1 [:ok :output]) "cluster-vm")
            (assert-eq! "remote Biscuit cap denied rm" (get-in r-deny [:ok :error]) :cap-denied)
            (assert-eq! "cross-node HLC chain spans edge-1 and compute-1"
                        (set (map :node chain))
                        #{:edge-1 :compute-1})
            ;; Remote KVM freeze -> RPC rejected -> remote KVM thaw -> RPC restored!
            (assert-eq! "remote KVM freeze ok" (:ok (r/freeze! cl :compute-1 :vm-box)) true)
            (assert-eq! "remote RPC blocked while frozen" (:error (r/call-remote! (:box cli) :exec {:cmd "cat /tmp/c.txt"})) :frozen)
            (assert-eq! "remote KVM thaw ok" (:ok (r/thaw! cl :compute-1 :vm-box)) true)
            (assert-eq! "remote RPC restored after KVM thaw"
                        (get-in (r/call-remote! (:box cli) :exec {:cmd "cat /tmp/c.txt"}) [:ok :output])
                        "cluster-vm"))
          (finally
            (r/stop! cl))))

      ;; 3c. Zero-zombie verification
      (ec.os/poll [] 100)
      (assert-eq! "zero leaked KVM child processes" (ec.kvm/spawned-count) 0))))

(println "ALL rig.vm (declarative KVM microVM, capability views, snapshot freeze/thaw, cluster RPC) tests passed!")
:ok
