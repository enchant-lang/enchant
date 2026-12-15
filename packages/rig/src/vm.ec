;; rig.vm — Declarative Native Enchant KVM MicroVM & Sandbox Components
;;
;; Turns any Rig component into a real hardware-isolated Linux KVM microVM
;; powered by Enchant's pure-Enchant `ecvm` hypervisor (`ec.kvm/*`):
;;
;;   {:sandbox {:rig/vm {:mem 128 :vcpus 1 :init-cmd "mkdir -p /tmp/jobs"}}
;;    :api     {:sandbox (r/cap :sandbox {:allow-cmds #{"uname" "sha256sum" "cat"}})}}
;;
;; Features:
;;   - Verified KVM detection (`kvm-available?` probes real `/dev/kvm` RW access;
;;     never advertises KVM without verified access!).
;;   - Real `ecvm serve` guest execution over `virtio-console` (`/dev/hvc0`).
;;   - Real KVM memory + vCPU snapshots on `rig/freeze!` and millisecond
;;     `ecvm restore` on `rig/thaw!` (preserving live guest RAM & tmpfs state!).
;;   - Structural zero-zombie teardown (`ec.kvm/spawn` + `:die-with-parent true` +
;;     `ec.kvm/kill-tree`).
;;   - Built-in capability attenuation for `r/cap` (`:read-only`, `{:allow-cmds #{...}}`).
;;   - Built-in `:rpc` handlers (`:exec`, `:info`, `:health`) for distributed clusters.
;;   - Explicit opt-in `:fallback :realm` mode for non-KVM hosts (clearly tagged
;;     `{:backend :realm :kvm? false}`).

(ns ^:native rig.vm
  "Declarative native Enchant KVM microVM (ecvm) and sandbox components for Rig."
  (:require [clojure.string :as str]
            [clojure.edn :as edn]))

(def ^:private GS 29)
(def ^:private RS 30)
(def ^:private GS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 GS])))
(def ^:private RS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 RS])))

(def DEFAULT-MEM-MIB 128)
(def DEFAULT-VCPUS 1)
(def DEFAULT-BOOT-TIMEOUT-MS 15000)
(def DEFAULT-EXEC-TIMEOUT-MS 10000)

(def ^:private READ-ONLY-CMDS
  #{"uname" "cat" "ls" "pwd" "id" "whoami" "echo" "head" "tail" "wc"
    "sha256sum" "md5sum" "grep" "env" "date" "uptime" "true" "false" "stat"})

(def ^:private SHELL-METACHARS
  [";" "&&" "||" "|" "`" "$(" ">" "<" "\n" "\r"])

;; ── Verified Host Capability & Asset Discovery ───────────────────────────────

(defn kvm-available?
  "Verify real read/write access to `/dev/kvm` on this host (never guesses)."
  []
  (try
    (let [fd (ec.kvm/open "/dev/kvm")]
      (if (and (int? fd) (>= fd 0))
        (do
          (try (ec.kvm/close fd) (catch _ nil))
          true)
        false))
    (catch _ false)))

(defn- first-existing [paths]
  (first (filter #(and (string? %) (> (count %) 0) (ec.io.files/exists? %)) paths)))

(defn- scan-nix-store [substr suffix]
  (try
    (let [raw (ec.io.files/ls "/nix/store")
          entries (cond
                    (and (vector? raw) (= :ok (first raw))) (second raw)
                    (vector? raw) raw
                    :else [])]
      (first
       (keep (fn [entry]
               (let [nm (if (map? entry) (:name entry) (str entry))]
                 (when (str/includes? nm substr)
                   (let [p (if (str/starts-with? nm "/")
                             (str nm suffix)
                             (str "/nix/store/" nm suffix))]
                     (when (ec.io.files/exists? p) p)))))
             entries)))
    (catch _ nil)))

(defn discover-kernel
  "Locate an `ecvm` guest `vmlinux` kernel. When `:kernel` is explicitly supplied
   in `opts`, verifies that exact path (never silently substituting another kernel)."
  ([] (discover-kernel {}))
  ([opts]
   (if (contains? opts :kernel)
     (first-existing [(:kernel opts)])
     (or (first-existing [(try (ec.sys/env "ECVM_KERNEL") (catch _ nil))])
         (scan-nix-store "ecvm-guest-kernel" "/vmlinux")))))

(defn discover-busybox
  "Locate a static `busybox` binary for the `ecvm` guest initramfs. When `:busybox`
   is explicitly supplied in `opts`, verifies that exact path."
  ([] (discover-busybox {}))
  ([opts]
   (if (contains? opts :busybox)
     (first-existing [(:busybox opts)])
     (or (first-existing [(try (ec.sys/env "ECVM_BUSYBOX") (catch _ nil))
                          "/usr/bin/busybox"
                          "/bin/busybox"])
         (scan-nix-store "busybox" "/bin/busybox")))))

(defn discover-ec-bin
  "Locate the native `ec` executable for spawning `ecvm` child VMM processes."
  ([] (discover-ec-bin {}))
  ([opts]
   (or (first-existing [(:ec-bin opts)
                        (try (ec.sys/env "ECVM_EC_BIN") (catch _ nil))
                        (str (ec.sys/cwd) "/runtime/target/release/enchant-native")
                        (str (ec.sys/cwd) "/bin/ec")])
       "ec")))

(defn discover-ecvm-src
  "Locate `packages/ecvm/src/ecvm.ec`."
  ([] (discover-ecvm-src {}))
  ([opts]
   (first-existing [(:ecvm-src opts)
                    (str (ec.sys/cwd) "/packages/ecvm/src/ecvm.ec")
                    (when-let [core (try (ec.sys/env "ENCHANT_CORE") (catch _ nil))]
                      (str core "/../packages/ecvm/src/ecvm.ec"))])))

(defn capabilities
  "Inspect verified host VM capabilities and discovered guest assets."
  ([] (capabilities {}))
  ([opts]
   (let [kvm? (kvm-available?)
         kernel (discover-kernel opts)
         busybox (discover-busybox opts)
         ec-bin (discover-ec-bin opts)
         ecvm-src (discover-ecvm-src opts)]
     {:kvm? kvm?
      :kernel kernel
      :busybox busybox
      :ec-bin ec-bin
      :ecvm-src ecvm-src
      :ecvm-ready? (boolean (and kvm? kernel busybox ecvm-src))})))

;; ── Wire Protocol Framing (`ecvm serve` / `ecvm restore`) ────────────────────

(defn- gen-snap-dir [base-dir]
  (let [root (or base-dir "/tmp")
        tok (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))]
    (str root "/ec-rig-vmsnap-" (ec.sys/pid) "-" tok)))

(defn- parse-gs-events
  "Split any complete `\\x1d<edn>\\n` control event lines out of `buf`, returning
   `{:buf remaining :events parsed-events :guest-text non-event-text}`."
  [buf]
  (loop [cur buf
         out ""
         evs []]
    (let [gi (str/index-of cur GS-STR)]
      (if-not gi
        {:buf "" :guest-text (str out cur) :events evs}
        (let [nl (str/index-of cur "\n" gi)]
          (if-not nl
            {:buf (subs cur gi) :guest-text (str out (subs cur 0 gi)) :events evs}
            (let [raw-ev (subs cur (inc gi) nl)
                  parsed (try (edn/read-string raw-ev) (catch _ {:ev :raw :text raw-ev}))]
              (recur (subs cur (inc nl))
                     (str out (subs cur 0 gi))
                     (conj evs parsed)))))))))

(defn- pump-vm!
  "Read available non-blocking bytes from VM stdout and merge parsed control
   events + guest stream text into `st-atom`."
  [st-atom poll-ms]
  (let [st @st-atom
        out-fd (:out st)]
    (when (and out-fd (:alive? st))
      (when (> poll-ms 0)
        (ec.os/poll [out-fd] poll-ms))
      (let [b (try (ec.kvm/read-nb out-fd 65536) (catch _ :eof))]
        (cond
          (= b :eof)
          (swap! st-atom assoc :alive? false :eof? true)

          (pos? (count b))
          (let [chunk (ec.data.bytes/to-string b)]
            (swap! st-atom
                   (fn [cur]
                     (let [combined (str (:gs-buf cur) chunk)
                           parsed (parse-gs-events combined)]
                       (-> cur
                           (assoc :gs-buf (:buf parsed))
                           (update :guest-buf str (:guest-text parsed))
                           (update :events into (:events parsed)))))))

          :else nil)))))

(defn- wait-vm! [st-atom pred timeout-ms]
  (let [end (+ (ec.kvm/mono-ns) (* (or timeout-ms DEFAULT-EXEC-TIMEOUT-MS) 1000000))]
    (loop []
      (let [st @st-atom]
        (cond
          (pred st) {:ok true :state st}
          (not (:alive? st)) {:ok false :error :vm-exited :state st}
          (> (ec.kvm/mono-ns) end) {:ok false :error :timeout :state st}
          :else (do
                  (pump-vm! st-atom 15)
                  (recur)))))))

(defn- send-raw! [st-atom text]
  (let [in-fd (:in @st-atom)]
    (when-not (and in-fd (:alive? @st-atom))
      (throw (ex-info "ecvm process is not running" {:type :rig.vm/not-running})))
    (ec.kvm/write in-fd (ec.data.bytes/pack [:bytes text]))))

(defn- pop-guest-result! [st-atom]
  (let [res (atom nil)]
    (swap! st-atom
           (fn [cur]
             (let [gb (:guest-buf cur)
                   ri (str/index-of gb RS-STR)]
               (if-not ri
                 cur
                 (let [nl (str/index-of gb "\n" ri)]
                   (if-not nl
                     cur
                     (let [before (subs gb 0 ri)
                           code-str (str/trim (subs gb (inc ri) nl))
                           after (subs gb (inc nl))]
                       (reset! res {:output before :code-str code-str})
                       (assoc cur :guest-buf after))))))))
    @res))

;; ── Command Policy & Capability Attenuation ──────────────────────────────────

(defn- check-cmd-policy [cap-spec cmd]
  (let [trimmed (str/trim (str cmd))]
    (cond
      (nil? cap-spec) {:ok true}
      (= cap-spec :full) {:ok true}
      (= cap-spec :denied) {:ok false :reason :cap-denied}
      :else
      (let [allow-cmds (cond
                         (= cap-spec :read-only) READ-ONLY-CMDS
                         (and (map? cap-spec) (set? (:allow-cmds cap-spec))) (:allow-cmds cap-spec)
                         (set? cap-spec) cap-spec
                         :else nil)
            allow-shell? (and (map? cap-spec) (boolean (:allow-shell? cap-spec)))
            has-meta? (and (not allow-shell?)
                           (some #(str/includes? trimmed %) SHELL-METACHARS))
            prog (first (str/split trimmed #"\s+"))]
        (cond
          has-meta?
          {:ok false :reason :shell-metachar-denied :cmd trimmed}

          (and allow-cmds (not (contains? allow-cmds prog)))
          {:ok false :reason :cmd-not-allowed :cmd trimmed :program prog :allowed allow-cmds}

          :else
          {:ok true})))))

;; ── Public VM Operations (`exec!`, `info`, `health`, `boot!`, `freeze!`, `thaw!`, `stop!`) ─

(defn exec!
  "Execute `cmd` inside a live Rig VM/sandbox handle (or capability-attenuated view).
   Returns `{:ok bool :exit int :output str :backend :ecvm|:realm :kvm? bool}`."
  ([vm cmd] (exec! vm cmd {}))
  ([vm cmd opts]
   (let [pol (check-cmd-policy (:cap vm) cmd)]
     (if-not (:ok pol)
       {:ok false :error :cap-denied :reason (:reason pol) :cmd cmd :backend (:backend vm)}
       (let [st-atom (:state vm)
             st @st-atom]
         (cond
           (:frozen? st)
           {:ok false :error :frozen :backend (:backend vm) :snap-dir (:snap-dir st)}

           (= :realm (:backend vm))
           (let [r (ec.realm/run-isolated
                    {:return-meta? true}
                    (fn []
                      (if-let [h (:realm-handler (:opts vm))]
                        (h cmd)
                        (str "[realm-sandbox] " cmd))))]
             (try (ec.system.process/reap-realm (:realm-id r)) (catch _ nil))
             {:ok true
              :exit 0
              :output (str (:result r))
              :backend :realm
              :kvm? false})

           (not (:alive? st))
           {:ok false :error :vm-not-alive :backend :ecvm :kvm? true}

           :else
           (do
             ;; Drain any stale output before issuing command
             (swap! st-atom assoc :guest-buf "")
             (send-raw! st-atom (str cmd "\n"))
             (let [timeout-ms (or (:timeout-ms opts) (:exec-timeout-ms (:opts vm)) DEFAULT-EXEC-TIMEOUT-MS)
                   got (atom nil)
                   w (wait-vm! st-atom
                               (fn [_]
                                 (if-let [r (pop-guest-result! st-atom)]
                                   (if (= "READY" (:code-str r))
                                     false
                                     (do (reset! got r) true))
                                   false))
                               timeout-ms)]
               (if (:ok w)
                 (let [r @got
                       code (or (try (edn/read-string (:code-str r)) (catch _ nil)) -1)
                       clean-out (str/trim (str/replace (:output r) "\r" ""))]
                   {:ok (= code 0)
                    :exit code
                    :output clean-out
                    :backend :ecvm
                    :kvm? true
                    :pid (:pid @st-atom)})
                 {:ok false
                  :error (:error w)
                  :backend :ecvm
                  :kvm? true})))))))))

(defn info
  "Return metadata and live state summary for VM handle `vm`."
  [vm]
  (let [st @(:state vm)]
    {:backend (:backend vm)
     :kvm? (= :ecvm (:backend vm))
     :alive? (boolean (:alive? st))
     :frozen? (boolean (:frozen? st))
     :pid (:pid st)
     :mem-mib (:mem-mib st)
     :vcpus (:vcpus st)
     :boot-ms (:boot-ms st)
     :restore-ms (:restore-ms st)
     :snapshot-ms (:snapshot-ms st)
     :snap-dir (:snap-dir st)
     :cap (:cap vm)}))

(defn health
  "Probe whether VM handle `vm` is healthy (`:healthy`, `:frozen`, or `{:degraded ...}`)."
  [vm]
  (let [st @(:state vm)]
    (cond
      (:frozen? st) :frozen
      (= :realm (:backend vm)) :healthy
      (not (:alive? st)) {:degraded :vm-not-alive}
      :else
      (let [r (exec! (dissoc vm :cap) "echo ok" {:timeout-ms 3000})]
        (if (and (:ok r) (= "ok" (:output r)))
          :healthy
          {:degraded (or (:error r) :probe-failed)})))))

(defn- make-handle [backend st-atom opts cap]
  (let [h {:rig.vm/handle true
           :backend backend
           :kvm? (= :ecvm backend)
           :state st-atom
           :opts opts
           :cap cap}]
    (assoc h
           :exec! (fn ([cmd] (exec! h cmd))
                    ([cmd eopts] (exec! h cmd eopts)))
           :info (fn [] (info h)))))

(defn view-vm
  "Default Rig `:view` capability projector for `:rig/vm` components."
  [vm cap-spec _ctx]
  (if (= cap-spec :denied)
    :denied
    (make-handle (:backend vm) (:state vm) (:opts vm) cap-spec)))

(defn- spawn-ecvm-process! [argv mem-mib vcpus opts ready-ev-kw]
  (let [[pid in out] (ec.kvm/spawn argv)
        st-atom (atom {:pid pid
                       :in in
                       :out out
                       :gs-buf ""
                       :guest-buf ""
                       :events []
                       :alive? true
                       :frozen? false
                       :mem-mib mem-mib
                       :vcpus vcpus
                       :snap-dir nil
                       :boot-ms nil
                       :restore-ms nil
                       :snapshot-ms nil})
        w (wait-vm! st-atom
                    (fn [st]
                      (some #(= ready-ev-kw (:ev %)) (:events st)))
                    (or (:boot-timeout-ms opts) DEFAULT-BOOT-TIMEOUT-MS))]
    (if-not (:ok w)
      (do
        (try (ec.kvm/kill-tree pid 9) (catch _ nil))
        (try (ec.kvm/close in) (catch _ nil))
        (try (ec.kvm/close out) (catch _ nil))
        (throw (ex-info (str "ecvm failed to reach " ready-ev-kw ": " (:error w))
                        {:type :rig.vm/boot-failed
                         :reason (:error w)
                         :events (:events (:state w))
                         :output (:guest-buf (:state w))})))
      (let [ev (first (filter #(= ready-ev-kw (:ev %)) (:events (:state w))))]
        (if (= ready-ev-kw :ready)
          (swap! st-atom assoc :boot-ms (:ms ev))
          (swap! st-atom assoc :restore-ms (:ms ev)))
        ;; Clear READY banner from guest-buf
        (swap! st-atom assoc :guest-buf "")
        st-atom))))

(defn boot-vm!
  "Boot a declarative Rig VM component from `vm-opts`."
  [vm-opts]
  (let [opts (if (map? vm-opts) vm-opts {})
        caps (capabilities opts)
        mem-mib (or (:mem opts) (:mem-mib opts) DEFAULT-MEM-MIB)
        vcpus (or (:vcpus opts) DEFAULT-VCPUS)]
    (cond
      (= :realm (:backend opts))
      (make-handle :realm
                   (atom {:alive? true :frozen? false :mem-mib mem-mib :vcpus vcpus :realm-state {}})
                   opts nil)

      (:ecvm-ready? caps)
      (let [argv (cond-> [(:ec-bin caps) "run" (:ecvm-src caps) "serve"
                          ":kernel" (:kernel caps)
                          ":busybox" (:busybox caps)
                          ":mem" (str mem-mib)
                          ":vcpus" (str vcpus)
                          ":die-with-parent" "true"]
                   (:jail? opts) (conj ":jail" "true")
                   (:disk opts) (conj ":disk" (:disk opts))
                   (:rw-disk opts) (conj ":rw-disk" (:rw-disk opts)))
            st-atom (spawn-ecvm-process! argv mem-mib vcpus opts :ready)
            h (make-handle :ecvm st-atom opts nil)]
        (when-let [icmd (:init-cmd opts)]
          (let [ir (exec! h icmd)]
            (when-not (:ok ir)
              (throw (ex-info (str "ecvm :init-cmd failed: " (:output ir))
                              {:type :rig.vm/init-cmd-failed :result ir})))))
        h)

      (= :realm (:fallback opts))
      (make-handle :realm
                   (atom {:alive? true :frozen? false :mem-mib mem-mib :vcpus vcpus :realm-state {}})
                   opts nil)

      :else
      (throw (ex-info "KVM/ecvm unavailable on this host (pass :fallback :realm to allow non-KVM fallback)"
                      {:type :rig.vm/kvm-unavailable :capabilities caps})))))

(defn- terminate-process! [st-atom]
  (let [st @st-atom]
    (when (:alive? st)
      (try (send-raw! st-atom (str GS-STR "stop\n")) (catch _ nil))
      (ec.os/poll [] 40)
      (try (ec.kvm/kill-tree (:pid st) 9) (catch _ nil)))
    (when (:in st) (try (ec.kvm/close (:in st)) (catch _ nil)))
    (when (:out st) (try (ec.kvm/close (:out st)) (catch _ nil)))
    (swap! st-atom assoc :alive? false :in nil :out nil)))

(defn freeze-vm!
  "Freeze a live Rig VM component: takes a REAL KVM memory+vCPU snapshot via
   `ecvm` (`\\x1dsnapshot <dir>`), halts the vCPU, and returns a frozen VM handle
   pointing at `:snap-dir`."
  [vm]
  (let [st-atom (:state vm)]
    (if (= :realm (:backend vm))
      (do
        (swap! st-atom assoc :frozen? true)
        vm)
      (let [opts (:opts vm)
            snap-dir (gen-snap-dir (:snapshot-dir opts))
            prev-count (count (:events @st-atom))]
        (send-raw! st-atom (str GS-STR "snapshot " snap-dir "\n"))
        (let [w (wait-vm! st-atom
                          (fn [st]
                            (some #(= :snapshot (:ev %)) (drop prev-count (:events st))))
                          (or (:snapshot-timeout-ms opts) 10000))]
          (when-not (:ok w)
            (throw (ex-info (str "ecvm snapshot failed: " (:error w))
                            {:type :rig.vm/snapshot-failed :error (:error w)})))
          (let [sev (first (filter #(= :snapshot (:ev %)) (drop prev-count (:events (:state w)))))]
            (terminate-process! st-atom)
            (swap! st-atom assoc
                   :frozen? true
                   :snap-dir snap-dir
                   :snapshot-ms (:ms sev))
            vm))))))

(defn thaw-vm!
  "Thaw a frozen Rig VM component: restores the exact KVM memory+vCPU snapshot
   in milliseconds via `ecvm restore` (or unfreezes a `:realm` fallback)."
  [vm _cfg]
  (let [st-atom (when (map? vm) (:state vm))
        snap-dir (cond
                   (and (map? vm) (:snap-dir vm)) (:snap-dir vm)
                   st-atom (:snap-dir @st-atom)
                   :else nil)]
    (cond
      (and (map? vm) (= :realm (:backend vm)))
      (do
        (swap! st-atom assoc :frozen? false)
        vm)

      (not (and (string? snap-dir) (ec.io.files/exists? snap-dir)))
      (throw (ex-info "cannot thaw ecvm: missing snapshot directory"
                      {:type :rig.vm/missing-snapshot :snap-dir snap-dir}))

      :else
      (let [opts (or (:opts vm) {})
            caps (capabilities opts)
            mem-mib (or (when st-atom (:mem-mib @st-atom)) (:mem opts) DEFAULT-MEM-MIB)
            vcpus (or (when st-atom (:vcpus @st-atom)) (:vcpus opts) DEFAULT-VCPUS)
            argv (cond-> [(:ec-bin caps) "run" (:ecvm-src caps) "restore"
                          ":snap" snap-dir
                          ":die-with-parent" "true"]
                   (:jail? opts) (conj ":jail" "true"))
            new-st-atom (spawn-ecvm-process! argv mem-mib vcpus opts :restored)]
        (swap! new-st-atom assoc :snap-dir snap-dir)
        (when st-atom
          (reset! st-atom @new-st-atom))
        (make-handle :ecvm (or st-atom new-st-atom) opts (:cap vm))))))

(defn snapshot-vm
  "Extract serializable snapshot metadata from a Rig VM handle for Datom `:rig.snap/*`."
  [vm]
  (info vm))

(defn fork-vm!
  "Clone `n` (default 1) independent live KVM microVMs in milliseconds from a
   frozen or live Rig VM handle (like `ecctl vm fork`).
   When `vm` is already frozen, restores `n` clones directly from its `:snap-dir`.
   When `vm` is live, takes a non-destructive KVM snapshot first (leaving `vm` running)
   and restores `n` clones from that exact point-in-time RAM + vCPU state.
   Caller owns stopping each returned clone via `stop-vm!`."
  ([vm] (first (fork-vm! vm 1)))
  ([vm n]
   (let [count-n (max 1 (or n 1))]
     (if (= :realm (:backend vm))
       (mapv (fn [_]
               (make-handle :realm (atom @(:state vm)) (:opts vm) (:cap vm)))
             (range count-n))
       (let [st-atom (:state vm)
             st @st-atom
             opts (:opts vm)
             snap-dir (if (and (:snap-dir st) (ec.io.files/exists? (:snap-dir st)))
                        (:snap-dir st)
                        (let [dir (gen-snap-dir (:snapshot-dir opts))
                              prev-count (count (:events @st-atom))]
                          (send-raw! st-atom (str GS-STR "snapshot " dir "\n"))
                          (let [w (wait-vm! st-atom
                                            (fn [s]
                                              (some #(= :snapshot (:ev %)) (drop prev-count (:events s))))
                                            (or (:snapshot-timeout-ms opts) 10000))]
                            (when-not (:ok w)
                              (throw (ex-info (str "ecvm fork snapshot failed: " (:error w))
                                              {:type :rig.vm/fork-failed :error (:error w)})))
                            (swap! st-atom assoc :snap-dir dir)
                            dir)))
             caps (capabilities opts)
             mem-mib (or (:mem-mib st) (:mem opts) DEFAULT-MEM-MIB)
             vcpus (or (:vcpus st) (:vcpus opts) DEFAULT-VCPUS)
             clone-opts (assoc opts :keep-snapshots? true)]
         (mapv (fn [_]
                 (let [argv (cond-> [(:ec-bin caps) "run" (:ecvm-src caps) "restore"
                                     ":snap" snap-dir
                                     ":die-with-parent" "true"]
                              (:jail? opts) (conj ":jail" "true"))
                       cst (spawn-ecvm-process! argv mem-mib vcpus clone-opts :restored)]
                   (swap! cst assoc :snap-dir snap-dir :forked-from (:pid st))
                   (make-handle :ecvm cst clone-opts (:cap vm))))
               (range count-n)))))))

(defn stop-vm!
  "Cleanly halt and reap a Rig VM component (zero zombies, cleans temporary snapshots)."
  [vm]
  (when (and (map? vm) (:state vm))
    (let [st-atom (:state vm)
          snap-dir (:snap-dir @st-atom)
          keep? (:keep-snapshots? (:opts vm))]
      (when (= :ecvm (:backend vm))
        (terminate-process! st-atom))
      (when (and snap-dir (not keep?) (ec.io.files/exists? snap-dir))
        (try (ec.io.files/rm-rf snap-dir) (catch _ nil)))))
  :ok)

(defn component-spec
  "Build a full Rig component specification map for a declarative `:rig/vm` config."
  [vm-opts]
  {:start (fn [resolved-cfg]
            (let [merged (if (map? vm-opts) vm-opts {})
                  ;; Allow domain config overrides (e.g. :init-cmd or :mem) cleanly
                  eff (merge merged (select-keys (if (map? resolved-cfg) resolved-cfg {})
                                                 [:mem :mem-mib :vcpus :init-cmd :jail? :fallback :kernel :busybox :disk :rw-disk]))]
              (boot-vm! eff)))
   :stop stop-vm!
   :freeze freeze-vm!
   :thaw thaw-vm!
   :snapshot snapshot-vm
   :health health
   :view view-vm
   :rpc {:exec (fn [vm args _ctx] (exec! vm (:cmd args) args))
         :info (fn [vm _ _ctx] (info vm))
         :health (fn [vm _ _ctx] (health vm))}})
