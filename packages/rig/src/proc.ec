;; rig.proc — Ecinit-Style Managed OS Process Components (`:rig/proc`)
;;
;; Bridges in-process Realms (`:rig/realm`) and full KVM microVMs (`:rig/vm`)
;; with `ecinit`'s OS-level process supervision primitives:
;;   - `ec.os/clone-exec` + Linux `pidfd` (instant exit detection, zero PID-reuse race)
;;   - Delegated cgroup v2 resource limits (`:memory-max`, `:pids-max`, `:cpu-max`,
;;     `:cpu-weight`), `cgroup.freeze` + `memory.reclaim`, and atomic `cgroup.kill`
;;     (honestly falling back to `pidfd` `SIGSTOP`/`SIGCONT`/`SIGTERM`/`SIGKILL`
;;     when unprivileged without delegated cgroups)
;;   - `0400` materialized `:credentials` (`CREDENTIALS_DIRECTORY`), wiped on stop
;;   - Socket activation (`:listen-ports` -> `ec.tcp/listen` + `:inherit-fds`)
;;   - Synchronous `:exec-pre` hook and live process/cgroup `stats`

(ns ^:native rig.proc
  "Managed OS process components with pidfd, cgroup v2, 0400 credentials, and socket activation."
  (:require [clojure.string :as str]))

(def ^:private SIGKILL 9)
(def ^:private SIGTERM 15)
(def ^:private SIGCONT 18)
(def ^:private SIGSTOP 19)

(def DEFAULT-STOP-TIMEOUT-MS 2000)

(defn- gen-token []
  (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6)))

(defn- read-trim [p]
  (try (str/trim (ec.io.files/read p)) (catch _ nil)))

(defn- safe-int [s]
  (when (and (string? s) (seq s))
    (let [p (try (Integer/parse (str/trim s) 10) (catch _ nil))]
      (cond
        (int? p) p
        (and (tuple? p) (int? (elem p 0))) (elem p 0)
        :else nil))))

;; ── Delegated Cgroup v2 Helpers (Only When Writable) ─────────────────────────

(defn- prepare-cgroup! [cg-root unit-name spec]
  (when (and (string? cg-root) (seq cg-root) (ec.io.files/exists? cg-root))
    (let [safe-name (str/replace (str unit-name) #"[^A-Za-z0-9_.-]" "_")
          cg (str cg-root "/" safe-name)]
      (try
        (ec.io.files/mkdir-p cg)
        (when-let [m (:memory-max spec)]
          (try (ec.io.files/write (str cg "/memory.max") (str m)) (catch _ nil)))
        (when-let [mh (:memory-high spec)]
          (try (ec.io.files/write (str cg "/memory.high") (str mh)) (catch _ nil)))
        (when-let [p (:pids-max spec)]
          (try (ec.io.files/write (str cg "/pids.max") (str p)) (catch _ nil)))
        (when-let [c (:cpu-max spec)]
          (try (ec.io.files/write (str cg "/cpu.max") (str c)) (catch _ nil)))
        (when-let [cw (:cpu-weight spec)]
          (try (ec.io.files/write (str cg "/cpu.weight") (str cw)) (catch _ nil)))
        (when (ec.io.files/exists? (str cg "/cgroup.procs"))
          cg)
        (catch _ nil)))))

(defn- cgroup-stats [cg]
  (when (and cg (ec.io.files/exists? cg))
    (let [cpu-stat (read-trim (str cg "/cpu.stat"))
          cpu-usec (when cpu-stat
                     (some-> (re-find #"usage_usec\s+(\d+)" cpu-stat) second safe-int))]
      {:mem-bytes (some-> (read-trim (str cg "/memory.current")) safe-int)
       :mem-max (read-trim (str cg "/memory.max"))
       :pids (some-> (read-trim (str cg "/pids.current")) safe-int)
       :pids-max (read-trim (str cg "/pids.max"))
       :cpu-ms (when cpu-usec (quot cpu-usec 1000))})))

(defn- cgroup-freeze! [cg frozen?]
  (let [p (when cg (str cg "/cgroup.freeze"))]
    (if (and p (ec.io.files/exists? p))
      (try
        (ec.io.files/write p (if frozen? "1" "0"))
        (when frozen?
          (let [rp (str cg "/memory.reclaim")]
            (when (ec.io.files/exists? rp)
              (try (ec.io.files/write rp "64M") (catch _ nil)))))
        true
        (catch _ false))
      false)))

(defn- cgroup-kill! [cg]
  (let [ck (when cg (str cg "/cgroup.kill"))]
    (if (and ck (ec.io.files/exists? ck))
      (try (ec.io.files/write ck "1") true (catch _ false))
      false)))

;; ── 0400 Materialized Credentials (`CREDENTIALS_DIRECTORY`) ──────────────────

(defn- materialize-credentials! [creds]
  (when (seq creds)
    (let [dir (str "/tmp/ec-rig-creds-" (ec.sys/pid) "-" (gen-token))]
      (ec.io.files/mkdir-p dir)
      (try (ec.io.files/chmod dir 448) (catch _ nil)) ;; 0700
      (cond
        (map? creds)
        (doseq [[k v] (seq creds)]
          (let [fname (if (keyword? k) (name k) (str k))
                dst (str dir "/" fname)]
            (ec.io.files/write dst (str v))
            (try (ec.io.files/chmod dst 256) (catch _ nil)))) ;; 0400

        (sequential? creds)
        (doseq [entry creds]
          (let [s (str entry)
                idx (str/index-of s ":")]
            (when idx
              (let [cname (subs s 0 idx)
                    csrc (subs s (inc idx))
                    dst (str dir "/" cname)]
                (when (ec.io.files/exists? csrc)
                  (ec.io.files/write dst (ec.io.files/read csrc))
                  (try (ec.io.files/chmod dst 256) (catch _ nil)))))))

        :else nil)
      dir)))

;; ── Process Lifecycle (`start-proc!`, `freeze-proc!`, `thaw-proc!`, `stop-proc!`) ─

(defn- proc-exited? [st]
  (cond
    (not (:alive? st)) true
    (nil? (:pidfd st)) false
    :else
    (let [ready (try (ec.os/poll [(:pidfd st)] 0) (catch _ []))]
      (boolean (seq ready)))))

(defn start-proc!
  "Spawn a managed OS process via `ec.os/clone-exec` with `pidfd`, optional
   delegated cgroup v2 limits, `0400` materialized `:credentials`, socket
   activation (`:listen-ports`), and `:exec-pre`."
  [proc-opts]
  (let [opts (if (map? proc-opts) proc-opts {})
        argv (vec (or (:argv opts) []))]
    (when (empty? argv)
      (throw (ex-info ":rig/proc requires non-empty :argv" {:type :rig.proc/missing-argv})))
    (when-let [pre (:exec-pre opts)]
      (when (seq pre)
        (ec.sys/cmd "/bin/sh" ["-c" (str pre)] {})))
    (let [unit-name (or (:name opts) (str "rig-proc-" (gen-token)))
          cred-dir (materialize-credentials! (:credentials opts))
          cg (prepare-cgroup! (:cgroup-root opts) unit-name opts)
          ports (vec (or (:listen-ports opts) []))
          sock-fds (mapv (fn [p] (ec.tcp/listen (or (:bind-host opts) "127.0.0.1") p)) ports)
          log-file (or (:log opts)
                       (when (= :log (:stdio opts))
                         (str "/tmp/ec-rig-proc-" (ec.sys/pid) "-" (gen-token) ".log")))
          base-env (merge {"PATH" (or (try (ec.sys/env "PATH") (catch _ nil)) "/usr/bin:/bin")}
                          (when cred-dir {"CREDENTIALS_DIRECTORY" cred-dir})
                          (or (:env opts) {}))
          os-spec (cond-> {:argv argv
                           :env base-env
                           :stdio (or (:stdio opts) (if log-file :log :null))}
                    log-file (assoc :log log-file)
                    cg (assoc :cgroup cg)
                    (seq sock-fds) (assoc :inherit-fds sock-fds)
                    (:cwd opts) (assoc :cwd (:cwd opts))
                    (:uid opts) (assoc :uid (:uid opts))
                    (:gid opts) (assoc :gid (:gid opts))
                    (:clear-env opts) (assoc :clear-env true))
          res (try
                (ec.os/clone-exec os-spec)
                (catch e
                  (doseq [fd sock-fds] (try (ec.os/close-fd fd) (catch _ nil)))
                  (when cred-dir (try (ec.io.files/rm-rf cred-dir) (catch _ nil)))
                  (throw e)))
          st-atom (atom {:pid (:pid res)
                         :pidfd (:pidfd res)
                         :alive? true
                         :frozen? false
                         :freeze-mode nil
                         :cgroup cg
                         :cred-dir cred-dir
                         :ports ports
                         :sock-fds sock-fds
                         :log log-file
                         :started-at (ec.core.time/system-time :millisecond)})]
      {:rig.proc/handle true
       :state st-atom
       :opts opts})))

(defn stats
  "Return live process & optional cgroup v2 stats for a `:rig/proc` handle."
  [proc]
  (let [st @(:state proc)
        exited? (proc-exited? st)]
    (when (and exited? (:alive? st))
      (swap! (:state proc) assoc :alive? false))
    (cond-> {:pid (:pid st)
             :alive? (and (:alive? st) (not exited?))
             :frozen? (boolean (:frozen? st))
             :freeze-mode (:freeze-mode st)
             :cgroup? (some? (:cgroup st))
             :ports (:ports st)
             :cred-dir (:cred-dir st)
             :log (:log st)}
      (:cgroup st) (assoc :cgroup (cgroup-stats (:cgroup st))))))

(defn health
  "Return `:healthy`, `:frozen`, or `{:degraded :process-exited}` for `proc`."
  [proc]
  (let [s (stats proc)]
    (cond
      (:frozen? s) :frozen
      (:alive? s) :healthy
      :else {:degraded :process-exited :pid (:pid s)})))

(defn freeze-proc!
  "Freeze a running `:rig/proc` using cgroup v2 `cgroup.freeze` + `memory.reclaim`
   when delegated, or `pidfd` `SIGSTOP` otherwise."
  [proc]
  (let [st @(:state proc)]
    (when (:alive? st)
      (let [used-cg? (cgroup-freeze! (:cgroup st) true)]
        (when-not used-cg?
          (if-let [pfd (:pidfd st)]
            (try (ec.os/pidfd-signal pfd SIGSTOP) (catch _ nil))
            (try (ec.os/kill (:pid st) SIGSTOP) (catch _ nil))))
        (swap! (:state proc) assoc
               :frozen? true
               :freeze-mode (if used-cg? :cgroup :sigstop)))))
  proc)

(defn thaw-proc!
  "Thaw a frozen `:rig/proc` via cgroup v2 `cgroup.freeze=0` or `pidfd` `SIGCONT`."
  [proc _cfg]
  (let [st @(:state proc)]
    (when (:frozen? st)
      (if (= :cgroup (:freeze-mode st))
        (cgroup-freeze! (:cgroup st) false)
        (if-let [pfd (:pidfd st)]
          (try (ec.os/pidfd-signal pfd SIGCONT) (catch _ nil))
          (try (ec.os/kill (:pid st) SIGCONT) (catch _ nil))))
      (swap! (:state proc) assoc :frozen? false :freeze-mode nil)))
  proc)

(defn stop-proc!
  "Gracefully stop a `:rig/proc` (`SIGTERM` -> poll `pidfd` -> `SIGKILL` / `cgroup.kill`),
   reap with `ec.os/waitid`, close sockets/pidfd, and wipe `0400` credentials."
  [proc]
  (when (and (map? proc) (:state proc))
    (let [st @(:state proc)
          pfd (:pidfd st)
          pid (:pid st)
          cg (:cgroup st)
          timeout-ms (or (:stop-timeout-ms (:opts proc)) DEFAULT-STOP-TIMEOUT-MS)]
      (when (:frozen? st)
        (thaw-proc! proc nil))
      (when (:alive? st)
        (if pfd
          (try (ec.os/pidfd-signal pfd SIGTERM) (catch _ nil))
          (when pid (try (ec.os/kill pid SIGTERM) (catch _ nil))))
        (when pfd
          (let [ready (try (ec.os/poll [pfd] timeout-ms) (catch _ []))]
            (when (empty? ready)
              (when-not (cgroup-kill! cg)
                (try (ec.os/pidfd-signal pfd SIGKILL) (catch _ nil)))
              (try (ec.os/poll [pfd] 500) (catch _ nil))))))
      (when pid
        (try (ec.os/waitid pid) (catch _ nil)))
      (when pfd
        (try (ec.os/close-fd pfd) (catch _ nil)))
      (doseq [fd (or (:sock-fds st) [])]
        (try (ec.os/close-fd fd) (catch _ nil)))
      (when-let [cdir (:cred-dir st)]
        (try (ec.io.files/rm-rf cdir) (catch _ nil)))
      (swap! (:state proc) assoc :alive? false :frozen? false :pidfd nil :sock-fds [])))
  :ok)

(defn component-spec
  "Build a full Rig component specification map for a declarative `:rig/proc` config."
  [proc-opts]
  {:start (fn [resolved-cfg]
            (let [merged (if (map? proc-opts) proc-opts {})
                  eff (merge merged (select-keys (if (map? resolved-cfg) resolved-cfg {})
                                                 [:argv :env :cwd :credentials :listen-ports :memory-max :pids-max :cpu-max :log]))]
              (start-proc! eff)))
   :stop stop-proc!
   :freeze freeze-proc!
   :thaw thaw-proc!
   :snapshot stats
   :health health
   :rpc {:stats (fn [p _ _ctx] (stats p))
         :health (fn [p _ _ctx] (health p))}})
