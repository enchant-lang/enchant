;; ecinit/ecinit.ec — Pure Enchant PID 1.
;;
;; Zero Rust threads, zero Rust state maps, zero file-drop IPC.
;; One pure-Enchant `ec.os/poll` reactor watches:
;;   - signalfd (SIGTERM/SIGINT/SIGHUP/SIGPWR/SIGCHLD)
;;   - every managed service's pidfd (instant exit, zero PID-reuse race)
;;   - /run/ecinit/ctl.sock (AF_UNIX EDN RPC with SO_PEERCRED)
;;   - 0.0.0.0:8080 (in-VM Enchant live web dashboard & JSON/EDN API)
;;
;; Reads `/etc/ecinit/system.nix` natively via `ecinit.nix/parse` (no Nix->EDN
;; serialization hacks), maintains a queryable Datom-style event journal, and
;; isolates every service in its own cgroup v2 with atomic `cgroup.kill`.
(ns ecinit
  (:require [clojure.string :as str]
            [ecinit.nix :as nix]
            [ecinit.bridge-ui :as ui]))


(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn config-path [] (or (ec.sys/env "ECINIT_CONFIG") "/etc/ecinit/system.nix"))
(defn run-dir [] (or (ec.sys/env "ECINIT_RUN_DIR") "/run/ecinit"))
(defn ctl-sock [] (str (run-dir) "/ctl.sock"))
(defn notify-sock [] (str (run-dir) "/notify.sock"))
(defn log-dir [] (or (ec.sys/env "ECINIT_LOG_DIR") "/var/log/ecinit"))
(defn cg-root [] (or (ec.sys/env "ECINIT_CGROUP") "/sys/fs/cgroup/ecinit"))
(defn web-port [] (or (when-let [p (ec.sys/env "ECINIT_WEB_PORT")] (to-int p)) 8080))
(defn vnc-port [] (when-let [p (ec.sys/env "ECINIT_VNC_PORT")] (to-int p)))

(def SIGHUP 1)
(def SIGINT 2)
(def SIGKILL 9)
(def SIGTERM 15)
(def SIGCHLD 17)
(def SIGPWR 30)

(defn now [] (ec.core.time/monotonic-time :millisecond))

(defn log [& xs]
  (println (str "[ecinit +" (now) "ms] " (str/join " " (map str xs)))))

;; ── Datom-style event journal ───────────────────────────────────────────

(defn record-fact [st e a v]
  (let [tx (inc (:tx st 0))
        fact {:tx tx :ts (now) :e e :a a :v v}
        facts (conj (:facts st []) fact)
        facts (if (> (count facts) 1000) (subvec facts (- (count facts) 1000)) facts)]
    (assoc st :tx tx :facts facts)))


;; ── Pure-Enchant Early Boot (zero bash, zero systemd-sysctl/tmpfiles) ───

(defn apply-sysctl-file! [path]
  (let [lines (try (ec.io.files/read-lines path) (catch e []))]
    (reduce
     (fn [cnt ln]
       (let [t (str/trim ln)]
         (if (or (str/blank? t) (str/starts-with? t "#") (str/starts-with? t ";"))
           cnt
           (let [idx (str/index-of t "=")]
             (if idx
               (let [k (str/replace (str/trim (subs t 0 idx)) "." "/")
                     v (str/trim (subs t (inc idx)))
                     target (str "/proc/sys/" k)]
                 (if (try (ec.io.files/write target v) true (catch e false))
                   (inc cnt)
                   cnt))
               cnt)))))
     0 lines)))

(defn pure-early-boot! []
  (let [t0 (now)]
    (doseq [d ["/var/log/ecinit" "/var/empty" "/run/ecinit" "/tmp"]]
      (try (ec.io.files/mkdir-p d) (catch e nil)))
    (try (ec.io.files/chmod "/tmp" 1023) (catch e nil))
    (let [sysctl-files (concat
                        (if (ec.io.files/dir? "/etc/sysctl.d")
                          (map #(str "/etc/sysctl.d/" %) (sort (filter #(str/ends-with? % ".conf") (ec.io.files/ls "/etc/sysctl.d"))))
                          [])
                        (if (ec.io.files/exists? "/etc/sysctl.conf") ["/etc/sysctl.conf"] []))
          n-sysctl (reduce + 0 (map apply-sysctl-file! sysctl-files))]
      {:sysctl n-sysctl :ms (- (now) t0)})))

;; ── Cgroup v2 helpers ───────────────────────────────────────────────────

(defn mount-cgroups! []
  (when (and (ec.os/pid1?) (not (ec.io.files/exists? "/sys/fs/cgroup/cgroup.controllers")))
    (ec.io.files/mkdir-p "/sys/fs/cgroup")
    (ec.os/mount "cgroup2" "/sys/fs/cgroup" "cgroup2" 0 "nsdelegate"))
  (when (ec.io.files/exists? "/sys/fs/cgroup/cgroup.controllers")
    (let [root (cg-root)]
      ;; In Phase 2 subreaper mode, move ecinit itself into a sibling `supervisor` leaf
      ;; so cgroup v2's "no internal processes" rule allows enabling +memory +pids +cpu
      ;; on the delegated parent cgroup AND on `(cg-root)`.
      (when-not (ec.os/pid1?)
        (let [idx (str/last-index-of root "/")]
          (when (and idx (> idx 14))
            (let [parent (subs root 0 idx)
                  sup (str parent "/supervisor")]
              (try
                (ec.io.files/mkdir-p sup)
                (ec.io.files/write (str sup "/cgroup.procs") (str (ec.os/getpid)))
                (ec.io.files/write (str parent "/cgroup.subtree_control") "+memory +pids +cpu")
                (catch e nil))))))
      (ec.io.files/mkdir-p root)
      (try (ec.io.files/write "/sys/fs/cgroup/cgroup.subtree_control" "+memory +pids +cpu") (catch e nil))
      (try (ec.io.files/write (str root "/cgroup.subtree_control") "+memory +pids +cpu") (catch e nil))
      true)))

(defn cgroup-of [name]
  (str (cg-root) "/" (str/replace (str name) #"[^A-Za-z0-9_.-]" "_")))

(defn read-trim [p]
  (try (str/trim (ec.io.files/read p)) (catch e nil)))

(defn cgroup-stats [name]
  (let [cg (cgroup-of name)]
    (if (ec.io.files/exists? cg)
      (let [mem-cur (some-> (read-trim (str cg "/memory.current")) to-int)
            mem-max (read-trim (str cg "/memory.max"))
            pids-cur (some-> (read-trim (str cg "/pids.current")) to-int)
            pids-max (read-trim (str cg "/pids.max"))
            cpu-stat (read-trim (str cg "/cpu.stat"))
            cpu-usec (when cpu-stat
                       (some-> (re-find #"usage_usec\s+(\d+)" cpu-stat) second to-int))]
        {:mem-bytes mem-cur
         :mem-max mem-max
         :pids pids-cur
         :pids-max pids-max
         :cpu-ms (when cpu-usec (quot cpu-usec 1000))})
      {})))

(defn prepare-cgroup! [name spec]
  (let [cg (cgroup-of name)]
    (ec.io.files/mkdir-p cg)
    (when-let [m (:memory-max spec)]
      (try (ec.io.files/write (str cg "/memory.max") (str m)) (catch e nil)))
    (when-let [mh (:memory-high spec)]
      (try (ec.io.files/write (str cg "/memory.high") (str mh)) (catch e nil)))
    (when-let [mm (:memory-min spec)]
      (try (ec.io.files/write (str cg "/memory.min") (str mm)) (catch e nil)))
    (when-let [p (:pids-max spec)]
      (try (ec.io.files/write (str cg "/pids.max") (str p)) (catch e nil)))
    (when-let [c (:cpu-max spec)]
      (try (ec.io.files/write (str cg "/cpu.max") (str c)) (catch e nil)))
    (when-let [cw (:cpu-weight spec)]
      (try (ec.io.files/write (str cg "/cpu.weight") (str cw)) (catch e nil)))
    cg))

(defn reclaim-cgroup! [name]
  (let [p (str (cgroup-of name) "/memory.reclaim")]
    (when (ec.io.files/exists? p)
      (try (ec.io.files/write p "128M") true (catch e false)))))

(defn sample-psi []
  (let [parse (fn [path]
                (if-let [txt (read-trim path)]
                  (or (second (re-find #"some avg10=([0-9.]+)" txt)) "0.00")
                  "0.00"))]
    {:mem (parse "/proc/pressure/memory")
     :cpu (parse "/proc/pressure/cpu")}))

(defn cgroup-pids [name]
  (let [p (str (cgroup-of name) "/cgroup.procs")]
    (if (ec.io.files/exists? p)
      (->> (ec.io.files/read-lines p) (map str/trim) (remove str/blank?) (map to-int) (remove nil?))
      [])))

(defn freeze-cgroup! [name frozen?]
  (let [p (str (cgroup-of name) "/cgroup.freeze")]
    (when (ec.io.files/exists? p)
      (try (ec.io.files/write p (if frozen? "1" "0")) true (catch e false)))))

(defn kill-cgroup! [name sig]
  (let [cg (cgroup-of name)
        ck (str cg "/cgroup.kill")]
    (freeze-cgroup! name false)
    (if (and (= sig SIGKILL) (ec.io.files/exists? ck))
      (try (ec.io.files/write ck "1") (catch e (doseq [pid (cgroup-pids name)] (ec.os/kill pid sig))))
      (doseq [pid (cgroup-pids name)] (ec.os/kill pid sig)))))

;; ── Config loading (native Nix syntax + EDN fallback) ───────────────────

(defn normalize-spec [raw]
  (let [g (fn [k1 k2 d]
            (let [v (get raw k1 (get raw k2 ::miss))]
              (if (= v ::miss) d v)))]
    {:argv (g "argv" :argv [])
     :after (g "after" :after [])
     :restart (keyword (g "restart" :restart "always"))
     :oneshot (boolean (g "oneshot" :oneshot false))
     :env (g "env" :env {})
     :memory-max (g "memoryMax" :memory-max nil)
     :memory-high (g "memoryHigh" :memory-high nil)
     :memory-min (g "memoryMin" :memory-min nil)
     :pids-max (g "pidsMax" :pids-max nil)
     :cpu-max (g "cpuMax" :cpu-max nil)
     :cpu-weight (g "cpuWeight" :cpu-weight nil)
     :credentials (g "credentials" :credentials [])
     :exec-pre (g "execPre" :exec-pre nil)
     :uid (g "uid" :uid nil)
     :gid (g "gid" :gid nil)
     :cwd (g "cwd" :cwd nil)
     :stdio (keyword (g "stdio" :stdio "log"))
     :tty (g "tty" :tty nil)
     :in-vm (boolean (g "inVm" :in-vm false))
     :notify (boolean (g "notify" :notify false))
     :listen-ports (g "listenPorts" :listen-ports [])
     :stop-timeout-ms (g "stopTimeoutMs" :stop-timeout-ms 5000)}))

(defn lkg-path [] (str (run-dir) "/last-known-good.nix"))

(defn parse-config-file [path]
  (let [raw-text (ec.io.files/read path)
        parsed (if (str/ends-with? path ".nix")
                 (nix/parse raw-text)
                 (read-string raw-text))
        hostname (or (get parsed "hostname") (:hostname parsed))
        svcs-raw (or (get parsed "services") (:services parsed) {})
        svcs (into {} (map (fn [[k v]] [(str k) (normalize-spec v)]) svcs-raw))]
    {:hostname hostname :services svcs :raw raw-text}))

(defn load-config []
  (try
    (let [cfg (parse-config-file (config-path))]
      (try (ec.io.files/write (lkg-path) (:raw cfg)) (catch e nil))
      cfg)
    (catch e
      (log "config unreadable, attempting last-known-good fallback:" (ex-message e))
      (if (ec.io.files/exists? (lkg-path))
        (try
          (assoc (parse-config-file (lkg-path)) :fallback true)
          (catch e2
            (log "last-known-good also unreadable:" (ex-message e2))
            {:services {} :fallback true}))
        {:services {} :fallback true}))))

(defn initial-svc [spec]
  {:status (if (:in-vm spec) :in-vm :pending)
   :spec spec
   :restarts 0
   :since (when (:in-vm spec) (now))})

;; ── Service lifecycle state machine ─────────────────────────────────────

(defn deps-ready? [st name]
  (every? (fn [d] (contains? #{:running :done :in-vm} (get-in st [:svc d :status])))
          (get-in st [:svc name :spec :after] [])))

(defn alive? [s]
  (contains? #{:running :starting :stopping} (:status s)))

(defn start-svc [st name]
  (let [spec (get-in st [:svc name :spec])]
    (if (:in-vm spec)
      (-> st
          (update-in [:svc name] assoc :status :in-vm :since (now))
          (record-fact name :svc/status :in-vm))
      (let [cg (when (:cgroups st) (prepare-cgroup! name spec))
            ;; Native LoadCredential: materialize 0400 secret copies into /run/ecinit/creds/<svc>/
            creds (:credentials spec [])
            cred-dir (when (seq creds)
                       (let [d (str (run-dir) "/creds/" name)]
                         (try
                           (ec.io.files/mkdir-p d)
                           (ec.io.files/chmod d 493)
                           (doseq [entry creds]
                             (let [idx (str/index-of (str entry) ":")]
                               (when idx
                                 (let [cname (subs (str entry) 0 idx)
                                       csrc  (subs (str entry) (inc idx))
                                       cdst  (str d "/" cname)]
                                   (when (ec.io.files/exists? csrc)
                                     (ec.io.files/write cdst (ec.io.files/read csrc))
                                     (ec.io.files/chmod cdst 292))))))
                           d (catch e nil))))
            ;; Native ExecStartPre: run pre-start command synchronously before exec
            _ (when-let [pre (:exec-pre spec)]
                (when (seq pre)
                  (try (ec.sys/cmd "/bin/sh" ["-c" (str pre)] {}) (catch e nil))))
            ports (:listen-ports spec [])
            [st sock-fds] (reduce
                           (fn [[acc fds] port]
                             (if-let [existing (get-in acc [:sockets port])]
                               [acc (conj fds existing)]
                               (let [fd (ec.tcp/listen "0.0.0.0" port)]
                                 (log "socket-activated" name "port" port "fd" fd)
                                 [(assoc-in acc [:sockets port] fd) (conj fds fd)])))
                           [st []] ports)
            os-spec (cond-> {:argv (:argv spec)
                             :stdio (:stdio spec :log)
                             :log (str (log-dir) "/" name ".log")
                             :env (merge {"PATH" "/run/current-system/sw/bin:/usr/bin:/bin"
                                          "TERM" "xterm-256color"
                                          "NOTIFY_SOCKET" (notify-sock)
                                          "ECINIT_SERVICE" name}
                                         (when cred-dir {"CREDENTIALS_DIRECTORY" cred-dir})
                                         (:env spec))
                             :clear-env true}
                      cg (assoc :cgroup cg)
                      (seq sock-fds) (assoc :inherit-fds sock-fds)
                      (:uid spec) (assoc :uid (:uid spec))
                      (:gid spec) (assoc :gid (:gid spec))
                      (:cwd spec) (assoc :cwd (:cwd spec))
                      (:tty spec) (assoc :tty (:tty spec)))]
        (try
          (let [res (ec.os/clone-exec os-spec)
                pid (:pid res)
                pfd (:pidfd res)]
            (log "start" name "pid" pid (if pfd (str "pidfd=" pfd) "")
                 (if (seq sock-fds) (str "fds=" (count sock-fds)) ""))
            (-> st
                (update-in [:svc name] assoc
                           :status (if (or (:oneshot spec) (:notify spec)) :starting :running)
                           :pid pid
                           :pidfd pfd
                           :since (now)
                           :restart-at nil
                           :kill-at nil)
                (assoc-in [:by-pid pid] name)
                (cond-> pfd (assoc-in [:by-pidfd pfd] name))
                (record-fact name :svc/started {:pid pid})))
          (catch e
            (log "spawn failed" name (ex-message e))
            (-> st
                (update-in [:svc name] assoc :status :failed :last {:error (ex-message e)})
                (record-fact name :svc/failed (ex-message e)))))))))

(defn start-ready [st]
  (if (= :shutdown (:phase st))
    st
    (let [ready (filter (fn [[n s]] (and (= :pending (:status s)) (deps-ready? st n))) (:svc st))]
      (if (empty? ready)
        st
        (recur (reduce (fn [acc [n _]] (start-svc acc n)) st ready))))))

(defn backoff-ms [restarts]
  (min 30000 (bit-shift-left 250 (min restarts 7))))

(defn on-exit [st pid code sig]
  (if-let [name (get-in st [:by-pid pid])]
    (let [s (get-in st [:svc name])
          spec (:spec s)
          pfd (:pidfd s)
          _ (when pfd (ec.os/close-fd pfd))
          ok? (= 0 code)
          ran (- (now) (or (:since s) (now)))
          last-info {:code code :signal sig :ran-ms ran}
          st (-> st
                 (update :by-pid dissoc pid)
                 (cond-> pfd (update :by-pidfd dissoc pfd))
                 (update-in [:svc name] assoc :pid nil :pidfd nil :since nil :kill-at nil :last last-info)
                 (record-fact name :svc/exited last-info))]
      ;; Main pid exited: atomically kill any leaked grandchildren via cgroup.kill.
      (when (:cgroups st) (kill-cgroup! name SIGKILL))
      (log "exit" name "code" code "sig" sig "after" ran "ms")
      (cond
        (= :stopping (:status s))
        (if (contains? (:removed st #{}) name)
          (-> st (update :svc dissoc name) (update :removed disj name))
          (assoc-in st [:svc name :status] :stopped))

        (= :shutdown (:phase st))
        (assoc-in st [:svc name :status] :stopped)

        (:oneshot spec)
        (assoc-in st [:svc name :status] (if ok? :done :failed))

        (or (= :always (:restart spec :always))
            (and (= :on-failure (:restart spec)) (not ok?)))
        (let [n (if (> ran 10000) 0 (:restarts s))
              delay (backoff-ms n)]
          (log "restart" name "in" delay "ms")
          (-> st
              (update-in [:svc name] assoc :status :backoff :restarts (inc n) :restart-at (+ (now) delay))
              (record-fact name :svc/backoff {:in-ms delay :attempt (inc n)})))

        :else
        (assoc-in st [:svc name :status] (if ok? :stopped :failed))))
    st))

(defn stop-svc [st name]
  (let [s (get-in st [:svc name])]
    (cond
      (nil? s) st
      (= :in-vm (:status s)) (assoc-in st [:svc name :status] :stopped)
      (contains? #{:running :starting} (:status s))
      (do
        (log "stop" name)
        (if-let [pfd (:pidfd s)]
          (ec.os/pidfd-signal pfd SIGTERM)
          (when-let [pid (:pid s)] (ec.os/kill pid SIGTERM)))
        (when (:cgroups st) (kill-cgroup! name SIGTERM))
        (-> st
            (update-in [:svc name] assoc
                       :status :stopping
                       :kill-at (+ (now) (get-in s [:spec :stop-timeout-ms] 5000)))
            (record-fact name :svc/stopping true)))
      (= :backoff (:status s))
      (update-in st [:svc name] assoc :status :stopped :restart-at nil)
      :else st)))

(defn shutdown-step [st]
  (let [live (filter (fn [[_ s]] (alive? s)) (:svc st))
        needed (set (mapcat (fn [[_ s]] (get-in s [:spec :after] [])) live))
        leaves (filter (fn [[n s]]
                         (and (contains? #{:running :starting} (:status s))
                              (not (contains? needed n))))
                       live)]
    (reduce (fn [acc [n _]] (stop-svc acc n)) st leaves)))

(defn finished? [st]
  (not-any? alive? (vals (:svc st))))

(defn begin-shutdown [st how]
  (log "shutdown requested:" how)
  (-> st
      (assoc :phase :shutdown :then how)
      (record-fact :system :system/shutdown how)
      shutdown-step))

(defn reconcile [st cfg]
  (let [old (:svc st)
        new-specs (:services cfg {})
        removed (remove #(contains? new-specs %) (keys old))
        changed (filter (fn [[n spec]] (and (contains? old n) (not= spec (get-in old [n :spec])))) new-specs)
        added (remove #(contains? old %) (keys new-specs))
        st (reduce (fn [acc n]
                     (if (alive? (get-in acc [:svc n]))
                       (-> acc (update :removed (fnil conj #{}) n) (stop-svc n))
                       (update acc :svc dissoc n)))
                   st removed)
        st (reduce (fn [acc [n spec]]
                     (-> acc (stop-svc n) (assoc-in [:svc n :spec] spec)))
                   st changed)
        st (reduce (fn [acc n] (assoc-in acc [:svc n] (initial-svc (get new-specs n)))) st added)]
    (log "reload: +" (count added) "~" (count changed) "-" (count removed))
    (-> st
        (assoc :pending-restart (set (concat (map first changed) (:pending-restart st))))
        (record-fact :system :system/reloaded {:added (count added) :changed (count changed) :removed (count removed)}))))

(defn settle-timers [st]
  (let [t (now)]
    (reduce
     (fn [acc [n s]]
       (cond
         (and (= :backoff (:status s)) (:restart-at s) (>= t (:restart-at s)))
         (update-in acc [:svc n] assoc :status :pending :restart-at nil)

         (and (= :stopping (:status s)) (:kill-at s) (>= t (:kill-at s)))
         (do
           (log "stop timeout, SIGKILL" n)
           (if (:cgroups acc)
             (kill-cgroup! n SIGKILL)
             (when-let [p (:pid s)] (ec.os/kill p SIGKILL)))
           (assoc-in acc [:svc n :kill-at] nil))

         :else acc))
     st (:svc st))))

(defn settle-restarts [st]
  (reduce (fn [acc n]
            (if (alive? (get-in acc [:svc n]))
              acc
              (-> acc
                  (update :pending-restart disj n)
                  (assoc-in [:svc n :status] :pending))))
          st (or (:pending-restart st) #{})))

;; ── Status snapshot (with live cgroup metrics) ──────────────────────────

(defn status-view [st]
  (let [svcs (into (sorted-map)
                   (map (fn [[n s]]
                          (let [cg (when (:cgroups st) (cgroup-stats n))]
                            [n (cond-> {:status (:status s)
                                        :restarts (:restarts s)
                                        :oneshot (boolean (get-in s [:spec :oneshot]))
                                        :in-vm (boolean (get-in s [:spec :in-vm]))
                                        :frozen (boolean (:frozen s))}
                                 (:pid s) (assoc :pid (:pid s))
                                 (:since s) (assoc :up-ms (- (now) (:since s)))
                                 (:last s) (assoc :last (:last s))
                                 (:note s) (assoc :note (:note s))
                                 (seq cg) (assoc :cgroup cg))]))
                        (:svc st)))]
    {:phase (:phase st)
     :pid1 (ec.os/pid1?)
     :uptime-ms (now)
     :tx (:tx st 0)
     :hostname (or (read-trim "/proc/sys/kernel/hostname") "ecinit")
     :psi (sample-psi)
     :services svcs}))

;; ── Control plane (AF_UNIX /run/ecinit/ctl.sock) ────────────────────────

(defn handle-ctl [st req]
  (let [op (:op req)
        n (:name req)]
    (case op
      :status [st {:ok true :data (status-view st)}]
      :facts (let [lim (or (:limit req) 50)
                   fs (:facts st [])
                   tail (if (> (count fs) lim) (subvec fs (- (count fs) lim)) fs)]
               [st {:ok true :facts tail}])
      :start (if-let [s (get-in st [:svc n])]
               (if (contains? #{:stopped :failed :done} (:status s))
                 [(-> st (update-in [:svc n] assoc :status :pending :restarts 0)
                      (record-fact n :ctl/start true))
                  {:ok true :msg (str "starting " n)}]
                 [st {:ok true :msg (str n " already " (name (:status s)))}])
               [st {:ok false :error (str "unknown service: " n)}])
      :stop (if (contains? (:svc st) n)
              [(-> (stop-svc st n) (record-fact n :ctl/stop true))
               {:ok true :msg (str "stopping " n)}]
              [st {:ok false :error (str "unknown service: " n)}])
      :restart (if (contains? (:svc st) n)
                 [(-> (stop-svc st n)
                      (update :pending-restart (fnil conj #{}) n)
                      (record-fact n :ctl/restart true))
                  {:ok true :msg (str "restarting " n)}]
                 [st {:ok false :error (str "unknown service: " n)}])
      :limit (if (contains? (:svc st) n)
               (let [st2 (cond-> st
                           (:memory-max req) (assoc-in [:svc n :spec :memory-max] (:memory-max req))
                           (:pids-max req) (assoc-in [:svc n :spec :pids-max] (:pids-max req))
                           (:cpu-max req) (assoc-in [:svc n :spec :cpu-max] (:cpu-max req)))]
                 (when (:cgroups st2)
                   (prepare-cgroup! n (get-in st2 [:svc n :spec])))
                 [(record-fact st2 n :cgroup/limit (select-keys req [:memory-max :pids-max :cpu-max]))
                  {:ok true :msg (str "updated cgroup limits for " n)}])
               [st {:ok false :error (str "unknown service: " n)}])
      :freeze (if (contains? (:svc st) n)
                (do (when (:cgroups st)
                      (freeze-cgroup! n true)
                      (reclaim-cgroup! n))
                    [(-> st
                         (assoc-in [:svc n :frozen] true)
                         (record-fact n :cgroup/freeze true))
                     {:ok true :msg (str "frozen & reclaimed " n)}])
                [st {:ok false :error (str "unknown service: " n)}])
      :freeze-idle
      (let [idle-ms (* 60000 (or (:minutes req) 10))
            t (now)
            cands (keep (fn [[sn sv]]
                          (when (and (= :running (:status sv))
                                     (not (:frozen sv))
                                     (or (str/starts-with? sn "work-agy-terminal-")
                                         (str/starts-with? sn "run-"))
                                     (>= (- t (or (:last-active-ms sv) (:since sv) t)) idle-ms))
                            sn))
                        (:svc st))
            st2 (reduce (fn [acc sn]
                          (when (:cgroups acc)
                            (freeze-cgroup! sn true)
                            (reclaim-cgroup! sn))
                          (-> acc
                              (assoc-in [:svc sn :frozen] true)
                              (record-fact sn :cgroup/auto-freeze true)))
                        st cands)
            ;; Also freeze idle work-agy-session-*.service cgroups under system.slice
            sys-cands (keep (fn [[sname info]]
                              (let [cg (str "/sys/fs/cgroup/system.slice/" sname)]
                                (when (and (ec.io.files/exists? (str cg "/cgroup.freeze"))
                                           (not= "1" (read-trim (str cg "/cgroup.freeze")))
                                           (>= (- t (or (:last-active-ms info) t)) idle-ms))
                                  sname)))
                            (:ext-idle st2 {}))
            st3 (reduce (fn [acc sname]
                          (let [cg (str "/sys/fs/cgroup/system.slice/" sname)]
                            (try (ec.io.files/write (str cg "/cgroup.freeze") "1") (catch e nil))
                            (try (ec.io.files/write (str cg "/memory.reclaim") "128M") (catch e nil))
                            (record-fact acc sname :cgroup/auto-freeze true)))
                        st2 sys-cands)
            all-frz (vec (concat cands sys-cands))]
        [st3 {:ok true :frozen all-frz :msg (str "frozen " (count all-frz) " idle units")}])
      :switch
      (let [target (:toplevel req)
            prev (try (str/trim (first (ec.sys/cmd "readlink" ["-f" "/run/current-system"] {}))) (catch e nil))
            tok (str "sw-" (ec.sys/unique-id))
            timeout-ms (or (:confirm-timeout-ms req) 30000)]
        (if (and target (ec.io.files/exists? (str target "/activate")))
          (let [[out code] (ec.sys/cmd (str target "/activate") [] {:stderr_to_stdout true})]
            (if (= 0 code)
              (let [st2 (-> (reconcile st (load-config))
                            (assoc :pending-switch {:prev prev :next target :token tok :deadline (+ (now) timeout-ms)})
                            (record-fact :system :switch/pending {:prev prev :next target :timeout-ms timeout-ms}))]
                [st2 {:ok true :token tok :deadline-ms timeout-ms :msg (str "switched; confirm within " (quot timeout-ms 1000) "s with: ecctl confirm " tok)}])
              [st {:ok false :error (str "activate failed (" code "): " out)}]))
          [st {:ok false :error (str "invalid toplevel: " target)}]))
      :confirm
      (let [ps (:pending-switch st)]
        (if (and ps (= (:token req) (:token ps)))
          [(-> st (dissoc :pending-switch) (record-fact :system :switch/confirmed (:next ps)))
           {:ok true :msg "switch confirmed"}]
          [st {:ok false :error "no matching pending switch token"}]))
      :thaw (if (contains? (:svc st) n)
              (do (when (:cgroups st) (freeze-cgroup! n false))
                  [(-> st
                       (assoc-in [:svc n :frozen] false)
                       (record-fact n :cgroup/freeze false))
                   {:ok true :msg (str "thawed " n)}])
              [st {:ok false :error (str "unknown service: " n)}])
      :run (let [tname (or (:name req) (str "run-" (ec.sys/unique-id)))
                 spec (normalize-spec {:argv (:argv req)
                                       :oneshot (boolean (:oneshot req))
                                       :restart "no"
                                       :memory-max (:memory-max req)
                                       :pids-max (:pids-max req)
                                       :cwd (:cwd req)
                                       :env (or (:env req) {})
                                       :uid (:uid req)
                                       :gid (:gid req)})
                 st2 (-> st
                         (assoc-in [:svc tname] (initial-svc spec))
                         (start-svc tname))]
             [st2 {:ok true :name tname :pid (get-in st2 [:svc tname :pid]) :log (str (log-dir) "/" tname ".log")}])
      :reload [(reconcile st (load-config)) {:ok true :msg "reloaded"}]
      :poweroff [(begin-shutdown st :poweroff) {:ok true :msg "poweroff initiated"}]
      :reboot [(begin-shutdown st :reboot) {:ok true :msg "reboot initiated"}]
      [st {:ok false :error (str "unknown op: " op)}])))

(defn read-all-nonblock [fd]
  (loop [acc "" tries 0]
    (if (>= tries 16)
      acc
      (let [ch (ec.unix/read fd 65536)]
        (cond
          (or (= ch :eof) (= ch :closed)) acc
          (and (some? ch) (> (count (str ch)) 0))
          (let [next (str acc ch)]
            (if (str/includes? next "\n") next (recur next (inc tries))))
          :else (do (ec.os/poll [fd] 15) (recur acc (inc tries))))))))

(defn handle-ctl-conn [st cfd]
  (let [cred (ec.os/peercred cfd)
        raw (read-all-nonblock cfd)
        req (try (read-string raw) (catch e nil))
        op (when (map? req) (:op req))
        non-root? (and cred (not= 0 (:uid cred)))
        [st2 resp] (cond
                     (not (map? req))
                     [st {:ok false :error "malformed EDN request"}]

                     ;; Non-root callers may query :status/:facts, spawn :run strictly as their own kernel uid/gid,
                     ;; or :stop/:freeze/:thaw/:limit strictly their own owned transient units.
                     (and non-root? (= op :run))
                     (handle-ctl st (assoc req :uid (:uid cred) :gid (:gid cred)))

                     (and non-root? (contains? #{:stop :freeze :thaw :limit} op))
                     (let [owner (get-in st [:svc (:name req) :spec :uid])]
                       (if (and (some? owner) (= owner (:uid cred)))
                         (handle-ctl st req)
                         [st {:ok false :error "permission denied (unit not owned by caller uid)"}]))

                     (and non-root? (not (contains? #{:status :facts} op)))
                     [st {:ok false :error "permission denied (non-root uid)"}]

                     :else
                     (handle-ctl st req))]
    (ec.unix/write cfd (str (pr-str resp) "\n"))
    (ec.unix/close cfd)
    st2))

 ;; ── In-VM OpenBridge Web Dashboard (:8080, zero forks!) ────────────────

(defn url-decode [s]
  (-> (str s)
      (str/replace "+" " ")
      (str/replace "%20" " ")
      (str/replace "%2F" "/")
      (str/replace "%3D" "=")
      (str/replace "%2D" "-")))

(defn parse-query [qs]
  (if (str/blank? qs)
    {}
    (into {} (keep (fn [kv]
                     (let [i (str/index-of kv "=")]
                       (when i [(subs kv 0 i) (url-decode (subs kv (inc i)))])))
                   (str/split qs "&")))))

(defn sample-cpu-pair []
  (try
    (let [ln (first (ec.io.files/read-lines "/proc/stat"))
          parts (vec (remove str/blank? (str/split (str/trim (str ln)) " ")))
          nums (mapv #(or (to-int %) 0) (rest parts))]
      [(+ (nth nums 3 0) (nth nums 4 0)) (reduce + 0 nums)])
    (catch e [0 0])))

(defn sample-mem-detail []
  (try
    (let [m (into {} (keep (fn [l]
                             (when-let [[_ k v] (re-find #"^([^:]+):\s+(\d+)" l)]
                               [k (to-int v)]))
                           (ec.io.files/read-lines "/proc/meminfo")))
          tot (max 1 (get m "MemTotal" 1))
          avail (get m "MemAvailable" 0)
          cache (+ (get m "Buffers" 0) (get m "Cached" 0))
          used (- tot avail)]
      {:total-mb (quot tot 1024)
       :used-mb (quot used 1024)
       :cache-mb (quot cache 1024)
       :pct (min 100 (max 0 (quot (* used 100) tot)))})
    (catch e {:total-mb 0 :used-mb 0 :cache-mb 0 :pct 0})))

(defn sample-self-rss-mb []
  (try
    (let [txt (ec.io.files/read "/proc/self/status")
          kb (some-> (re-find #"VmRSS:\s+(\d+)" txt) second to-int)]
      (if kb (quot kb 1024) 0))
    (catch e 0)))

(defn update-telemetry [st]
  (let [t (now)]
    (if (< (- t (:tel-at st 0)) 1200)
      st
      (let [[i2 t2] (sample-cpu-pair)
            [i1 t1] (or (:prev-cpu st) [i2 t2])
            dt (- t2 t1)
            cpu (if (<= dt 0) 0 (min 100 (max 0 (quot (* (- dt (- i2 i1)) 100) dt))))
            mem (sample-mem-detail)
            ch (conj (:cpu-hist st []) cpu)
            ch (if (> (count ch) 30) (subvec ch (- (count ch) 30)) ch)
            mh (conj (:mem-hist st []) (:pct mem))
            mh (if (> (count mh) 30) (subvec mh (- (count mh) 30)) mh)]
        (assoc st :tel-at t :prev-cpu [i2 t2] :cpu-pct cpu :mem mem :cpu-hist ch :mem-hist mh)))))

(defn telemetry-payload [st]
  (let [sv (status-view st)
        mem (or (:mem st) (sample-mem-detail))
        loadavg (or (first (remove str/blank? (str/split (str/trim (or (read-trim "/proc/loadavg") "0.00")) " "))) "0.00")
        early-last (get-in st [:svc "early" :last])
        early-txt (if (and (map? early-last) (:sysctl early-last))
                    (str (:sysctl early-last) " sysctls in " (:ms early-last) "ms (0 forks)")
                    "pure Enchant")
        svcs-json (into {}
                        (map (fn [[n s]]
                               (let [cg (:cgroup s {})]
                                 [n {"status" (name (:status s))
                                     "pid" (:pid s)
                                     "in_vm" (boolean (:in-vm s)) "frozen" (boolean (:frozen s))
                                     "restarts" (:restarts s)
                                     "up_ms" (:up-ms s)
                                     "cgroup" {"mem_bytes" (:mem-bytes cg)
                                               "mem_max" (:mem-max cg)
                                               "pids" (:pids cg)
                                               "cpu_ms" (:cpu-ms cg)}}]))
                             (:services sv)))
        facts-json (mapv (fn [f]
                           {"tx" (:tx f) "ts" (:ts f) "e" (str (:e f))
                            "a" (str (:a f)) "v" (pr-str (:v f))})
                         (take-last 30 (:facts st [])))]
    {"hostname" (:hostname sv)
     "pid1" (:pid1 sv)
     "uptime_ms" (:uptime-ms sv)
     "tx" (:tx sv)
     "cgroups" (:cgroups st)
     "cpu_pct" (:cpu-pct st 0)
     "cpu_hist" (:cpu-hist st [0])
     "mem_pct" (:pct mem 0)
     "mem_used_mb" (:used-mb mem 0)
     "mem_total_mb" (:total-mb mem 0)
     "mem_cache_mb" (:cache-mb mem 0)
     "mem_hist" (:mem-hist st [0])
     "pid1_rss_mb" (sample-self-rss-mb)
     "loadavg" loadavg
     "psi_mem" (:mem (sample-psi))
     "psi_cpu" (:cpu (sample-psi))
     "pidfd_count" (count (:by-pidfd st {}))
     "socket_count" (count (:sockets st {}))
     "early_txt" early-txt
     "vnc_port" (vnc-port)
     "services" svcs-json
     "facts" facts-json}))

(defn http-resp [status ctype body]
  (str "HTTP/1.1 " status "\r\nContent-Type: " ctype
       "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n" body))

(defn handle-web-conn [st cfd]
  (try
    (let [raw (read-all-nonblock cfd)
          line (first (str/split-lines raw))
          full-path (or (second (str/split (or line "") " ")) "/")
          qidx (str/index-of full-path "?")
          path (if qidx (subs full-path 0 qidx) full-path)
          qs (if qidx (subs full-path (inc qidx)) "")
          [st2 resp]
          (cond
            (contains? #{"/ecwm/ui.css" "/ecwm/ledger.css" "/ecwm/reactor.css"} path)
            [st (http-resp "200 OK" "text/css" (ui/shell-stylesheet path))]

            (= path "/api/telemetry.json")
            [st (http-resp "200 OK" "application/json" (ui/to-json (telemetry-payload st)))]

            (= path "/api/status.edn")
            [st (http-resp "200 OK" "application/edn" (pr-str (status-view st)))]

            (= path "/api/reload")
            (let [[st2 r] (handle-ctl st {:op :reload})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (= path "/api/run")
            (let [q (parse-query qs)
                  cmd (or (get q "cmd") "echo ok")
                  mem (or (get q "mem") "32M")
                  [st2 r] (handle-ctl st {:op :run :memory-max mem :pids-max 16 :argv ["/bin/sh" "-c" cmd]})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (= path "/api/freeze-idle")
            (let [[st2 r] (handle-ctl st {:op :freeze-idle :minutes 10})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (str/starts-with? path "/api/freeze/")
            (let [n (url-decode (subs path 12))
                  [st2 r] (handle-ctl st {:op :freeze :name n})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (str/starts-with? path "/api/thaw/")
            (let [n (url-decode (subs path 10))
                  [st2 r] (handle-ctl st {:op :thaw :name n})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (str/starts-with? path "/api/restart/")
            (let [n (url-decode (subs path 13))
                  [st2 r] (handle-ctl st {:op :restart :name n})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (str/starts-with? path "/api/stop/")
            (let [n (url-decode (subs path 10))
                  [st2 r] (handle-ctl st {:op :stop :name n})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            (str/starts-with? path "/api/start/")
            (let [n (url-decode (subs path 11))
                  [st2 r] (handle-ctl st {:op :start :name n})]
              [st2 (http-resp "200 OK" "application/json" (ui/to-json r))])

            :else
            (let [nix-src (or (try (ec.io.files/read (config-path)) (catch e nil)) "# unavailable")]
              [st (http-resp "200 OK" "text/html; charset=utf-8"
                             (ui/render-bridge-html (ui/to-json (telemetry-payload st)) nix-src))]))]
      (ec.unix/write cfd resp)
      (ec.unix/close cfd)
      st2)
    (catch e
      (log "web handler error (isolated):" (ex-message e))
      (try (ec.unix/close cfd) (catch e2 nil))
      st)))

;; ── Signal & exit draining ──────────────────────────────────────────────

(defn reap-all [st]
  (loop [st st]
    (if-let [ev (ec.os/waitid nil)]
      (recur (on-exit st (:pid ev) (:code ev) (:signal ev)))
      st)))

(defn apply-notify [st msg]
  (let [lines (str/split-lines (str msg))
        kv (into {} (keep (fn [l]
                            (let [i (str/index-of l "=")]
                              (when i [(subs l 0 i) (subs l (inc i))])))
                          lines))
        svc-name (get kv "SERVICE")
        ready? (= "1" (get kv "READY"))
        status-txt (get kv "STATUS")]
    (if (and svc-name (contains? (:svc st) svc-name))
      (let [st (if status-txt (assoc-in st [:svc svc-name :note] status-txt) st)]
        (if (and ready? (= :starting (get-in st [:svc svc-name :status])))
          (do
            (log "ready" svc-name (or status-txt ""))
            (-> st
                (assoc-in [:svc svc-name :status] :running)
                (record-fact svc-name :svc/ready (or status-txt true))))
          st))
      st)))

(defn drain-notify [st nfd]
  (loop [st st]
    (if-let [msg (ec.os/dgram-recv nfd)]
      (recur (apply-notify st msg))
      st)))

(defn drain-signals [st sfd]
  (loop [st st]
    (if-let [sig (ec.os/read-signal sfd)]
      (let [st (cond
                 (= sig SIGCHLD) (reap-all st)
                 (or (= sig SIGTERM) (= sig SIGPWR)) (begin-shutdown st :poweroff)
                 (= sig SIGINT) (begin-shutdown st :reboot)
                 (= sig SIGHUP) (reconcile st (load-config))
                 :else st)]
        (recur st))
      st)))

;; ── Main pure-Enchant poll loop ─────────────────────────────────────────

(defn bless-efi-boot! [st]
  (if (or (:boot-blessed st) (not (ec.os/pid1?)) (< (now) 15000))
    st
    (let [entries-dir "/boot/loader/entries"]
      (when (ec.io.files/exists? entries-dir)
        (try
          (doseq [f (ec.io.files/list-dir entries-dir)]
            (when-let [[_ base] (re-find #"^(.+)\+[0-9]+(-[0-9]+)?\.conf$" f)]
              (ec.sys/cmd "mv" [(str entries-dir "/" f) (str entries-dir "/" base ".conf")] {})))
          (catch e nil)))
      (-> st (assoc :boot-blessed true) (record-fact :system :boot/blessed true)))))

(defn check-magic-rollback [st]
  (if-let [ps (:pending-switch st)]
    (if (>= (now) (:deadline ps))
      (do
        (log "MAGIC-ROLLBACK triggered: switch confirmation timed out; restoring" (:prev ps))
        (when-let [prev (:prev ps)]
          (try (ec.sys/cmd (str prev "/activate") [] {:stderr_to_stdout true}) (catch e nil)))
        (-> (reconcile st (load-config))
            (dissoc :pending-switch)
            (record-fact :system :switch/rolled-back (:prev ps))))
      st)
    st))

(defn read-cg-cpu-ms [cg-dir]
  (when-let [txt (read-trim (str cg-dir "/cpu.stat"))]
    (when-let [m (re-find #"usage_usec\s+(\d+)" txt)]
      (quot (to-int (second m)) 1000))))

(defn check-auto-freeze [st]
  (let [t (now)]
    (if (< (- t (:last-idle-check st 0)) 60000)
      st
      (let [st1 (assoc st :last-idle-check t)
            ;; 1. Watch ecinit-managed transient units (<100ms CPU/min = <0.16% core => idle)
            st2 (reduce
                 (fn [acc [sn sv]]
                   (if (and (= :running (:status sv))
                            (not (:frozen sv))
                            (or (str/starts-with? sn "work-agy-terminal-")
                                (str/starts-with? sn "run-")))
                     (let [cur-cpu (or (:cpu-ms (cgroup-stats sn)) 0)
                           prev-cpu (:last-cpu-ms sv -1)
                           delta (if (>= prev-cpu 0) (- cur-cpu prev-cpu) 1000)
                           last-act (if (>= delta 100) t (or (:last-active-ms sv) (:since sv) t))
                           acc2 (update-in acc [:svc sn] assoc :last-cpu-ms cur-cpu :last-active-ms last-act)]
                       (if (>= (- t last-act) 600000)
                         (do (when (:cgroups acc2)
                               (freeze-cgroup! sn true)
                               (reclaim-cgroup! sn))
                             (-> acc2
                                 (assoc-in [:svc sn :frozen] true)
                                 (record-fact sn :cgroup/auto-freeze true)))
                         acc2))
                     acc))
                 st1 (:svc st1))
            ;; 2. Watch system.slice/work-agy-session-*.service sandboxes (<100ms CPU/min for >=10m => freeze+reclaim)
            sys-dir "/sys/fs/cgroup/system.slice"
            entries (if (ec.io.files/exists? sys-dir)
                      (try (filter #(and (str/starts-with? % "work-agy-session-")
                                         (str/ends-with? % ".service"))
                                   (ec.io.files/list-dir sys-dir))
                           (catch e []))
                      [])]
        (reduce
         (fn [acc sname]
           (let [cg (str sys-dir "/" sname)
                 frz-p (str cg "/cgroup.freeze")]
             (if (and (ec.io.files/exists? frz-p) (not= "1" (read-trim frz-p)))
               (let [cur-cpu (or (read-cg-cpu-ms cg) 0)
                     prev (get-in acc [:ext-idle sname])
                     prev-cpu (if prev (:cpu-ms prev) -1)
                     delta (if (>= prev-cpu 0) (- cur-cpu prev-cpu) 1000)
                     last-act (if (>= delta 100) t (or (:last-active-ms prev) t))
                     acc2 (assoc-in acc [:ext-idle sname] {:cpu-ms cur-cpu :last-active-ms last-act})]
                 (if (>= (- t last-act) 600000)
                   (do (try (ec.io.files/write frz-p "1") (catch e nil))
                       (try (ec.io.files/write (str cg "/memory.reclaim") "128M") (catch e nil))
                       (record-fact acc2 sname :cgroup/auto-freeze true))
                   acc2))
               acc)))
         st2 entries)))))

(defn ping-watchdog [st]
  (if-let [wfd (:watchdog-fd st)]
    (let [t (now)]
      (if (>= (- t (:last-wd-ping st 0)) 5000)
        (do (ec.os/watchdog-ping wfd) (assoc st :last-wd-ping t))
        st))
    st))

(defn final! [how wfd]
  (log "all services stopped;" how)
  (when wfd (try (ec.os/watchdog-close wfd) (catch e nil)))
  (ec.os/sync)
  (when (ec.os/pid1?)
    (try (ec.sys/cmd "mount" ["-o" "remount,ro" "/"] {}) (catch e nil)))
  (ec.os/reboot how))

(defn run-loop [st]
  (let [st (-> st update-telemetry settle-timers settle-restarts start-ready
               check-magic-rollback check-auto-freeze bless-efi-boot! ping-watchdog)]
    (if (and (= :shutdown (:phase st)) (finished? st))
      (final! (:then st) (:watchdog-fd st))
      (let [sfd (:sfd st)
            ctl-fd (:ctl-fd st)
            nfd (:notify-fd st)
            web-fd (:web-fd st)
            pfds (vec (keys (:by-pidfd st)))
            watch-fds (vec (remove nil? (concat [sfd ctl-fd nfd web-fd] pfds)))
            ;; Event-driven 1000ms idle poll (wakes in <0.1ms on any fd/signal)
            ready (set (ec.os/poll watch-fds 1000))
            st (if (contains? ready sfd) (drain-signals st sfd) st)
            st (if (and nfd (contains? ready nfd)) (drain-notify st nfd) st)
            ;; Any ready pidfd triggers immediate reap.
            st (if (some #(contains? ready %) pfds) (reap-all st) st)
            ;; Accept all pending ctl.sock connections.
            st (if (and ctl-fd (contains? ready ctl-fd))
                 (loop [acc st]
                   (if-let [cfd (ec.unix/accept ctl-fd)]
                     (recur (try (handle-ctl-conn acc cfd) (catch e (log "ctl error (isolated):" (ex-message e)) (try (ec.unix/close cfd) (catch e2 nil)) acc)))
                     acc))
                 st)
            ;; Accept all pending in-VM web dashboard connections.
            st (if (and web-fd (contains? ready web-fd))
                 (loop [acc st]
                   (if-let [wfd (ec.tcp/accept web-fd)]
                     (recur (handle-web-conn acc wfd))
                     acc))
                 st)
            st (if (= :shutdown (:phase st)) (shutdown-step st) st)]
        (recur st)))))

(defn main []
  (log "✦ Enchant Native PID 1 booting; pid1=" (ec.os/pid1?) "config=" (config-path))
  (when-not (ec.os/pid1?) (ec.os/subreaper!))
  (let [early-res (when (ec.os/pid1?) (pure-early-boot!))
        _ (ec.io.files/mkdir-p (run-dir))
        _ (ec.io.files/mkdir-p (log-dir))
        sfd (ec.os/signalfd)
        cgroups (try (mount-cgroups!) (catch e (log "cgroups unavailable:" (ex-message e)) false))
        cfg (load-config)
        _ (when-let [h (:hostname cfg)] (ec.os/sethostname h))
        ctl-fd (try (let [fd (ec.unix/listen (ctl-sock))] (try (ec.io.files/chmod (ctl-sock) 438) (catch e nil)) fd) (catch e (log "ctl.sock err:" (ex-message e)) nil))
        notify-fd (try (let [fd (ec.os/dgram-listen (notify-sock))] (try (ec.io.files/chmod (notify-sock) 438) (catch e nil)) fd) (catch e (log "notify.sock err:" (ex-message e)) nil))
        web-fd (try (ec.tcp/listen "0.0.0.0" (web-port)) (catch e (log "web err:" (ex-message e)) nil))
        st (-> {                :svc (let [base (into {} (map (fn [[n spec]] [n (initial-svc spec)]) (:services cfg {})))]
                       (if (and (ec.os/pid1?) (not (contains? base "early")))
                         (assoc base "early" {:status :done :spec {:oneshot true :in-vm true} :restarts 0 :last early-res})
                         base))
                :by-pid {}
                :by-pidfd {}
                :sockets {}
                :phase :running
                :cgroups (boolean cgroups)
                :sfd sfd
                :ctl-fd ctl-fd
                :notify-fd notify-fd
                :web-fd web-fd
                :watchdog-fd (when (ec.os/pid1?) (try (ec.os/watchdog-open "/dev/watchdog" 30) (catch e nil)))
                :pending-restart #{}
                :removed #{}
                :tx 0
                :facts []}
               (record-fact :system :system/booted {:pid1 (ec.os/pid1?) :cgroups (boolean cgroups) :early early-res}))]
    (log (count (:svc st)) "services; cgroups:" (boolean cgroups)
         "ctl:" (ctl-sock) "web: :" (web-port))
    (run-loop st)))
