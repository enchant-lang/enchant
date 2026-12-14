; vm/client.bl — the `bl realm` lifecycle from the CLI (ports Daemon facade).
;
; The three verbs a terminal (and the launcher) drive:
;
;   (client/start-foreground root)  → become the daemon (blocks). The launcher
;      runs this detached; `bl realm start` in a terminal runs it foreground.
;   (client/status root)            → connect, print the daemon's status. 0/1.
;   (client/stop root)              → ask the daemon to drain and exit. 0/1.
;   (client/probe root)             → {:ok ready-meta} | {:error reason}, the
;      launcher's fast path and start's double-start guard.
;
; start becomes a pure-beam-lisp SESSION (vm.session composes vm.net + vm.io +
; vm.manager + bl.daemon/handle-in-vm); status/stop/probe are ordinary clients
; speaking vm.wire frames over the AF_UNIX socket — the SAME path a real client
; runs, so they exercise the transport end to end.

(ns vm.client
  (:require [vm.session :as session] [vm.paths :as paths] [vm.wire :as wire]))

(def CONNECT-TIMEOUT 500)
(def PT-STOP (tuple :vm_session :stop))

;; ── start (become the daemon) ───────────────────────────────────────────────

(defn start-foreground
  "Run as the warm VM for `root` (default: the cwd's tree), blocking until
   a :control :stop frame flips the stop flag, or the idle clock `opts` {:idle
   seconds} arms runs out. If one is already up for this tree, prints a notice
   and returns :already_running."
  ([root] (start-foreground root {}))
  ([root opts]
  (let [shared (= true (get opts :shared))
        root (if shared nil (or root (BeamLisp/cwd)))
        p (if shared (probe-shared) (probe root))]
    (if (contains? p :ok)
      (do (println (str "bl realm: already running for " (or root "the shared VM"))) :already_running)
      (let [r (session/start root opts)]
        (cond
          (contains? r :ok)
          (let [listener (:ok r)]
            (ec.core.functions/apply :persistent_term :put (list PT-STOP false))
            (finish-session listener)
            :ok)
          ;; lost the race to another starter: that one IS the daemon, which is
          ;; what the caller wanted. Not a failure.
          (= :already-running (:error r))
          (do (println (str "bl realm: already running for " (or root "the shared VM"))) :already_running)
          :else
          (do (IO/puts :stderr (str "bl realm: failed to start: " (pr-str r)))
              {:error r})))))))

(defn- finish-session [listener]
 (loop []
  (wait-for-stop)
  (if (= :waiting (:status (session/stop listener)))
   (do
    ;; Idle expiry or a concurrent accepted request may leave real custody.
    ;; Keep the foreground owner/listener and wait for an explicit stop retry.
    (ec.core.functions/apply :persistent_term :put (list PT-STOP false))
    (recur))
   :ok)))

(defn- wait-for-stop []
  (if (ec.core.functions/apply :persistent_term :get (list PT-STOP false))
    :ok
    (do (ec.core.functions/apply :timer :sleep (list 200)) (wait-for-stop))))

;; ── the client side (status / stop / probe) ─────────────────────────────────

(defn- resolve-root [root]
  (or root (BeamLisp/cwd)))

(defn- do-connect [sock-path]
  (let [r (gen_tcp/connect (tuple :local (ec.data.bytes/to-list sock-path)) 0
            (to-list [(tuple :inet_backend :inet) :local :binary
                      (tuple :packet 4) (tuple :active false)])
            CONNECT-TIMEOUT)]
    (if (= :ok (elem r 0)) {:ok (elem r 1)} {:error (elem r 1)})))

(defn- recv-frame [sock]
  (let [r (gen_tcp/recv sock 0 10000)]
    (if (= :ok (elem r 0))
      {:ok (BeamLisp.Env/decode_data_term! (elem r 1))}
      {:error (elem r 1)})))

(defn- connect-hello
  "Connect + the hello/token handshake; {:ok sock ready-meta} | {:error reason}.
   The 2-arg form dials the daemon of ANOTHER build — the one a machine-wide stop
   has to reach, since a daemon runs one build's code and answers to its own
   endpoint names."
  ([root] (connect-hello root nil))
  ([root build]
   (connect-hello* root build)))

(defn- connect-hello*
  "The handshake against an endpoint. `shared` picks the build's shared endpoint,
   which needs no `root`; the 2-arity asks the project's own declaration."
  ([root build] (connect-hello* root build (paths/shared? root (or build (paths/build-id)))))
  ([root build shared]
  (let [ep (paths/endpoints root (or build (paths/build-id)) shared)]
    (if (not (contains? ep :ok))
      {:error :no_endpoints}
      (let [em (:ok ep)]
        (if (not (File/exists? (:sock em)))
          {:error :no_socket}
          (let [token (File/read! (:token em))
                c (do-connect (:sock em))]
            (if (not (contains? c :ok))
              {:error (:error c)}
              (let [sock (:ok c)]
                (gen_tcp/send sock (ec.core.functions/apply :ec.data.bytes :term-encode
                                     (list (tuple :bl 1 :hello {:tree (paths/hello-fingerprint root (:build em) (:shared em)) :token token
                                                                :build (:build em)}))))
                (let [f (recv-frame sock)]
                  (if (not (contains? f :ok))
                    (do (gen_tcp/close sock) {:error (:error f)})
                    (let [frame (:ok f) tag (elem frame 2)]
                      (cond
                        (= tag :ready) {:ok sock :ready (elem frame 3)}
                        (= tag :reject) (do (gen_tcp/close sock) {:error (tuple :reject (elem frame 3))})
                        :else (do (gen_tcp/close sock) {:error frame}))))))))))))))

(defn- drain-to-exit
  "Read frames for request `id`, writing stdout/stderr, until :exit. Answers HOW it
   ended: {:ok :exit :code n} when the VM answered, {:error reason} when the
   connection ended without it (`:closed` when the VM went away, `:timeout` when it
   went quiet). Callers decide what each means for them (see `outcome`)."
  [sock id]
  (let [f (recv-frame sock)]
    (if (not (contains? f :ok))
      f
      (let [frame (:ok f) tag (elem frame 2)]
        (cond
          (and (= tag :stdout) (= (elem frame 3) id)) (do (IO/write (elem frame 5)) (drain-to-exit sock id))
          (and (= tag :stderr) (= (elem frame 3) id)) (do (IO/write :stderr (elem frame 5)) (drain-to-exit sock id))
          (and (= tag :exit) (= (elem frame 3) id)) {:ok :exit :code (elem frame 4)}
          :else (drain-to-exit sock id))))))

(defn outcome
  "The exit code of a control operation `op`, from how its connection `ended`
   (what `drain-to-exit` answered). Pure.

   `:stop` asks the VM to leave, so the VM closing the connection IS its answer: it
   is gone. Anything that asks the VM to do something and KEEP RUNNING (`{:close
   root}`) is only done when the VM says so with an exit frame; a closed connection
   there means it died or refused, and reporting success would be a lie. Silence is
   never confirmation. Explicit exit frames preserve their numeric failure code;
   a frame receipt without a code is incomplete and cannot report success."
  [op ended]
  (cond
    (= :exit (:ok ended)) (if (ec.core.types/integer? (:code ended)) (:code ended) 1)
    (and (= op :stop) (= :closed (:error ended))) 0
    :else 1))

(defn- control [root op done-msg]
  (let [root (resolve-root root)
        c (connect-hello root)]
    (if (contains? c :ok)
      (let [sock (:ok c)
            id (ec.core.functions/apply :crypto :strong_rand_bytes (list 16))]
        (gen_tcp/send sock (ec.core.functions/apply :ec.data.bytes :term-encode
                             (list (tuple :bl 1 :control id op))))
        (let [ended (drain-to-exit sock id)
              code (outcome op ended)]
          (gen_tcp/close sock)
          (when (and done-msg (= 0 code)) (println done-msg))
          code))
      c)))

(defn status
  "Print the daemon's status for `root`, or 'not running'. Returns 0/1."
  [root]
  (let [root (resolve-root root)
        r (control root :status nil)]
    (if (= 0 r) 0
      (do (println (str "bl realm: not running for " root " (" (pr-str (:error r)) ")")) 1))))

(def STOP-RETIRE-MS
  "How long `stop` waits, after the VM answered the stop, for it to retire."
  30000)
(def STOP-POLL-MS 50)

(defn- os-process-gone?
  "Whether OS process `pid` (a decimal binary, the hello's :pid) has exited.
   Without /proc it cannot be told; the socket alone then decides."
  [pid]
  (cond
    (not (File/dir? "/proc/self")) true
    (not (ec.core.types/binary? pid)) true
    :else (not (File/dir? (str "/proc/" pid)))))

(defn- retired?
  "The VM at `root` no longer accepts a hello, and its process `pid` is gone or
   its socket file is."
  [root pid]
  (let [c (connect-hello root)]
    (when (contains? c :ok) (gen_tcp/close (:ok c)))
    (and (not (contains? c :ok))
         (or (os-process-gone? pid)
             (let [ep (paths/endpoints root (paths/build-id) false)]
               (or (not (contains? ep :ok)) (not (File/exists? (:sock (:ok ep))))))))))

(defn await-retired
  "Wait, at most `limit-ms`, until the VM at `root` (OS pid `pid`) has retired:
   `:retired` or `:timeout`. A VM answers its stop before it leaves: it drains,
   raises its stop flag and only then closes its listener and exits. A command
   sent in that window reached the stopping VM and was told \"retirement
   pending\" instead of starting a fresh one (batch 22, a checkout-root VM on
   most stop → run cycles)."
  [root pid limit-ms]
  (let [deadline (+ (ec.core.time/monotonic-time :millisecond) limit-ms)]
    (loop []
      (cond
        (retired? root pid) :retired
        (> (ec.core.time/monotonic-time :millisecond) deadline) :timeout
        :else (do (Process/sleep STOP-POLL-MS) (recur))))))

(defn- stop-own
  "Stop the VM `root` owns and return only once it has retired (see
   `await-retired`). Returns an exit code, or the connection error."
  [root]
  (let [c (connect-hello root)]
    (if (not (contains? c :ok))
      c
      (let [sock (:ok c)
            pid (get (:ready c) :pid)
            id (ec.core.functions/apply :crypto :strong_rand_bytes (list 16))]
        (gen_tcp/send sock (ec.core.functions/apply :ec.data.bytes :term-encode
                             (list (tuple :bl 1 :control id :stop))))
        (let [ended (drain-to-exit sock id)
              code (outcome :stop ended)]
          (gen_tcp/close sock)
          (cond
            (not= 0 code) code
            (= :retired (await-retired root pid STOP-RETIRE-MS))
            (do (println (str "bl realm: stopped (" root ")")) 0)
            :else
            (do (println (str "bl realm: the VM for " root " (pid " pid ") accepted the stop but still answers after "
                              (quot STOP-RETIRE-MS 1000) " s; it has not retired"))
                1)))))))

(defn stop
  "End the project at `root`. A project with its own VM stops that VM. A project
   served by a shared VM closes only its REALM: the VM and every other project in
   it keep running (stop the process itself with `bl vm stop`). Returns 0 once
   the VM has retired (no hello is answered, and its process or socket is
   gone), nonzero when retirement is pending, the wait runs out, or no VM
   answers."
  [root]
  (let [root (resolve-root root)
        shared (paths/shared? root (paths/build-id))
        r (if shared
            (control root (tuple :close (ec.data.bytes/from-iolist (ec.data.bytes/to-list root))) nil)
            (stop-own root))]
    (if (ec.core.types/integer? r) r
      (do (println (str "bl realm: not running for " root)) 1))))

(defn- stdout-of
  "Run control op `op` against the endpoint `connect` reaches and collect what the VM
   prints, as one string; nil when it cannot be reached or does not confirm."
  [conn op]
  (if (contains? conn :ok)
    (let [sock (:ok conn)
          id (ec.core.functions/apply :crypto :strong_rand_bytes (list 16))]
      (gen_tcp/send sock (ec.core.functions/apply :ec.data.bytes :term-encode (list (tuple :bl 1 :control id op))))
      (let [text (loop [acc ""]
                   (let [f (recv-frame sock)]
                     (if (not (contains? f :ok))
                       nil
                       (let [frame (:ok f) tag (elem frame 2)]
                         (cond
                           (and (= tag :stdout) (= (elem frame 3) id))
                           (recur (str acc (ec.core.functions/apply :unicode :characters_to_binary (list (elem frame 5)))))
                           (and (= tag :exit) (= (elem frame 3) id))
                            (when (= 0 (elem frame 4)) acc)
                           :else (recur acc))))))]
        (gen_tcp/close sock)
        text))
    nil))

(defn- realm-op
  "Ask the VM that serves `root` to run `{op root}` and answer what it prints, or nil
   when it cannot be reached or does not confirm. A project with its own VM is asked
   at its own endpoint; a project that shares, at the build's shared one."
  [root op]
  (let [root (resolve-root root)
        c (connect-hello root)]
    (stdout-of c (tuple op (ec.data.bytes/from-iolist (ec.data.bytes/to-list root))))))

(defn members
  "The members of the realm at `root`: [{:pid :role :age-s}] as text-parsed rows, or
   nil when no VM answers for it."
  [root]
  (let [text (realm-op root :members)]
    (if (nil? text)
      nil
      (vec (map (fn [line]
                  (let [[pid role age] (String/split line " ")]
                    {:pid pid :role (keyword role) :age-s (ec.data.codec/parse-integer age)}))
                (filter (fn [l] (not= "" l)) (String/split text "\n")))))))

(defn show
  "What the VM says about the realm at `root` (alias, key, shadow chip, shared code, member
   count) as text, or nil when no VM answers for it or the realm is not open."
  [root]
  (let [text (realm-op root :show)]
    (if (or (nil? text) (= "" text)) nil text)))

(defn restart
  "Close and reopen the realm at `root`, leaving the VM and every other realm
   running. 0 when the VM confirms, 1 when it does not."
  [root]
  (if (nil? (realm-op root :restart)) 1 0))

(defn realms
  "The project roots the SHARED VM of `build` has open, as a list of strings; nil
   when no shared VM answers. Asked of the VM itself: a shared VM serves no one
   project, so no file names its realms."
  [build]
  (let [text (stdout-of (connect-hello* nil build true) :realms)]
    (if (nil? text)
      nil
      (to-list (filter (fn [l] (not= "" l)) (String/split text "\n"))))))

(defn probe
  "Whether a live, authenticated daemon answers for `root`. {:ok ready-meta} |
   {:error reason}. Used by the launcher's fast path and start's guard."
  [root]
  (let [c (connect-hello (resolve-root root))]
    (if (contains? c :ok)
      (do (gen_tcp/close (:ok c)) {:ok (:ready c)})
      c)))

(defn probe-shared
  "Whether a live, authenticated SHARED VM answers on this build's shared
   endpoint. No project is involved: the endpoint is the build's."
  []
  (let [c (connect-hello* nil (paths/build-id) true)]
    (if (contains? c :ok)
      (do (gen_tcp/close (:ok c)) {:ok (:ready c)})
      c)))

(defn request-stop
  "Ask the daemon for `root` that runs `build` to drain and exit. Unlike `stop`
   this names the build, so a VM on a superseded build can be reached from a
   newer one. {:ok :asked} | {:error reason}; prints nothing."
  [root build]
  (let [c (connect-hello (resolve-root root) build)]
    (if (contains? c :ok)
      (let [sock (:ok c)
            id (ec.core.functions/apply :crypto :strong_rand_bytes (list 16))]
        (gen_tcp/send sock (ec.core.functions/apply :ec.data.bytes :term-encode
                             (list (tuple :bl 1 :control id :stop))))
        (gen_tcp/close sock)
        {:ok :asked})
      c)))
