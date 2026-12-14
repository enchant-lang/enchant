; src/foundry/support/deployment-exec.bl — run one external program, bounded, with no shell.
;
; The single process primitive every Foundry mechanism uses (jobs, providers,
; keys, transfer, the host coordinator). It replaces Python's
; `subprocess.Popen(start_new_session=True)` + selector loop:
;
;   * argv only: `exe` is an absolute path, args a list of strings; never a
;     shell string, never PATH lookup.
;   * own process group: `setsid -w` starts a shell that leads a new
;     session+group and announces its pid (`pgid-marker`) before exec'ing the
;     program. A timeout or cancel kills that WHOLE group, so a grandchild
;     cannot outlive its step.
;   * environment: exactly `env` (a map; PATH defaults to the system tool dirs)
;     — nothing is inherited. The port's `:env` option only overlays the
;     parent environment, so the child is run through `env -i` to clear it.
;   * stdin: a string the child reads to EOF (`:stdin`), or none.
;   * portable: setsid/kill/head resolve on FHS hosts AND NixOS (`tool`).
;   * bounded capture: stdout+stderr merged, line-split, each line passed to
;     `:on-line` (streaming) and/or accumulated up to `:limit` bytes; beyond the
;     limit output is drained and dropped and `:truncated` is set.
;   * deadline: `:timeout-ms`; on expiry the group is SIGKILLed and the result
;     says `:timed-out`.
;
; Result: {:status :exited|:timed-out|:cancelled|:spawn-failed
;          :exit int|nil :out string :truncated bool :pid int|nil :error string|nil}

(ns dev.build.jobs.process)

(def env-bin "/usr/bin/env")

;; Where system tools live: FHS hosts (/usr/bin, /bin) and NixOS (only
;; /usr/bin/env and /bin/sh are FHS there; everything else is under the
;; system profile). First existing wins; nil when the tool is absent.
(def tool-dirs ["/run/current-system/sw/bin" "/usr/bin" "/bin"])

(defn explicit-tool-dirs
  "Absolute directories named by FOUNDRY_TOOL_PATH, in order (the operator's
   pinned secret-tools package). Empty/unset → []. A malformed entry is refused
   fail-closed rather than silently skipped: a bad entry must not fall through
   to a system tool of the same name.

   This is the ONE list every consumer resolves against — `tool`, `tool-path`
   and the child PATH built by `dev.build.jobs.runtime/step-path` — so a tool that
   resolves is also a tool that runs."
  []
  (let [v (System/get_env "FOUNDRY_TOOL_PATH")]
    (if (or (nil? v) (= "" v))
      []
      (let [parts (String/split v ":")]
        (doseq [p parts]
          (when-not (and (String/starts_with? p "/")
                         (not (some (fn [c] (or (= c 10) (= c 13) (= c 9) (= c 0)))
                                    (ec.data.bytes/to-list (str p)))))
            (throw (ex-info (str "FOUNDRY_TOOL_PATH entry is not an absolute directory path: " (pr-str p))
                            {"kind" "dev.build.jobs.process"}))))
        parts))))

(defn tool-dirs-all
  "Explicit operator tool dirs first, then the system dirs."
  []
  (into (vec (explicit-tool-dirs)) tool-dirs))

(defn tool
  "Absolute path of system tool `name`, or nil."
  [name]
  (some (fn [d] (let [p (str d "/" name)] (when (File/regular? p) p))) (tool-dirs-all)))

(defn tool-path
  "The PATH a child gets by default: the same dirs `tool` searches."
  []
  (join ":" (tool-dirs-all)))

(defn- tuple [& xs] (ec.core.collections.tuple/from-list (to-list xs)))
(defn- chars [s] (ec.data.bytes/to-list (str s)))

(defn- executable? [p]
  (and (string? p) (String/starts_with? p "/") (File/regular? p)))

(defn- signal-group! [resolve-tool sig pgid]
  (when (and (int? pgid) (> pgid 1) (resolve-tool "kill"))
    (try (System/cmd (resolve-tool "kill") (list sig "--" (str "-" pgid))
                     (list (tuple :stderr_to_stdout true)))
         (catch e nil)))
  nil)

(defn kill-group!
  "SIGKILL process group `pgid`. Idempotent: an already-gone group is not an
   error."
  [pgid]
  (signal-group! tool "-KILL" pgid))

(defn term-group!
  "SIGTERM process group `pgid` (a polite stop)."
  [pgid]
  (signal-group! tool "-TERM" pgid))

;; The session leader's first output line: its own pid, which IS the new
;; session's process-group id. Reading it from the child is exact; inferring it
;; from /proc after setsid's fork is a race (measured: it returned the wrong pid).
(def pgid-marker "@@foundry-pgid ")

(defn- env-argv
  "`setsid -w env -i K=V … /bin/sh -c LEADER N exe args…`: the shell leads a
   new session+group, announces `$$`, then runs the program (fed exactly N
   stdin bytes through `head -c`, so it sees EOF — an Erlang port cannot
   half-close a child's stdin). The shell text is a fixed literal; every value
   travels as a positional parameter, never interpolated."
  [default-path env exe args stdin-bytes stdout-file]
  (let [env (if (contains? (or env {}) "PATH") env (assoc (or env {}) "PATH" (default-path)))
        leader (cond
                 (and stdout-file (int? stdin-bytes))
                 (str "echo \"" pgid-marker "$$\"; umask 077; set -C; out=$1; shift; head -c \"$0\" | \"$@\" >\"$out\"")
                 stdout-file
                 (str "echo \"" pgid-marker "$$\"; umask 077; set -C; out=$1; shift; exec \"$@\" >\"$out\" </dev/null")
                 (int? stdin-bytes)
                 (str "echo \"" pgid-marker "$$\"; head -c \"$0\" | exec \"$@\"")
                 :else (str "echo \"" pgid-marker "$$\"; exec \"$@\" </dev/null"))]
    (to-list
      (concat ["-w" env-bin "-i"]
              (map (fn [k] (str k "=" (get env k))) (sort (keys env)))
              ["/bin/sh" "-c" leader (str (or stdin-bytes 0))]
              (when stdout-file [stdout-file]) [exe]
              args))))

(defn- read-pgid
  "Receive the leader's announcement. → [pgid leftover-binary] or [nil acc]
   when the child died or stayed silent past `ms`."
  [port acc ms]
  (let [i (index-of acc "\n")]
    (if (and (some? i) (String/starts_with? acc pgid-marker))
      [(try (ec.data.codec/parse-integer (subs acc (count pgid-marker) i)) (catch e nil))
       (subs acc (inc i))]
      (receive
        [p [:data d]] :when (== p port) (read-pgid port (str acc d) ms)
        (after ms [nil acc])))))

(defn- split-lines
  "→ [complete-lines rest] for buffered text."
  [buf]
  (let [parts (String/split buf "\n")]
    (if (String/ends_with? buf "\n")
      [(vec (butlast parts)) ""]
      [(vec (butlast parts)) (last parts)])))

(defn- private-output? [path]
  (and (string? path) (String/starts_with? path "/")
       (loop [part path first? true]
         (let [r (ec.core.functions/apply :file :read_link_info (list part))
               st (when (= :ok (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r))]
           (and (if first? (= :error (ec.core.collections.tuple/element-at-1 1 r))
                    (and st (not= :symlink (ec.core.collections.tuple/element-at-1 3 st))))
                (let [parent (Path/dirname part)]
                  (or (= part parent) (recur parent false))))))
       (let [r (ec.core.functions/apply :file :read_link_info (list (Path/dirname path)))]
         (and (= :ok (ec.core.collections.tuple/element-at-1 1 r))
              (= 0 (ec.core.numbers/bit-and (ec.core.collections.tuple/element-at-1 8 (ec.core.collections.tuple/element-at-1 2 r)) 63))))))

(defn- spawn-with
  "Start `exe` with `args`. → {:port p :pid n :pgid n} or {:error msg}. `pgid`
   is the child's own process group (kill it to stop every descendant). The
   caller owns the port (it dies with the calling BEAM process)."
  [resolve-tool default-path exe args opts]
  (cond
    (and (get opts :stdout-file) (not (private-output? (get opts :stdout-file))))
    {:error "stdout-file must be new, beneath a private directory, without symlink ancestors"}
    (nil? (resolve-tool "setsid")) {:error "setsid (util-linux) is not installed"}
    (not (executable? exe)) {:error (str "executable not found or not executable: " exe)}
    (and (some? (get opts :cwd)) (not (File/dir? (get opts :cwd))))
    {:error (str "working directory not found: " (get opts :cwd))}
    :else
    (try
      (let [stdin (get opts :stdin)
            port (ec.system.process/open-port
                   (tuple :spawn_executable (chars (resolve-tool "setsid")))
                   (to-list
                     (concat [:binary :exit_status :stderr_to_stdout :use_stdio
                              (tuple :args (to-list (map chars (env-argv default-path (get opts :env) exe (to-list (map str args))
                                                                         (when (some? stdin) (ec.str/byte-size (str stdin))) (get opts :stdout-file)))))]
                             (if (some? (get opts :cwd)) [(tuple :cd (chars (get opts :cwd)))] []))))
            pid (ec.core.collections.tuple/element-at-1 2 (ec.system.process/port-info port :os_pid))
            [pgid leftover] (read-pgid port "" 5000)]
        (when (some? stdin) (ec.system.process/write-port port (str stdin)))
        ;; whatever arrived with the announcement is real output: requeue it
        (when (not= "" leftover)
          (ec.system.process/send (ec.system.process/self) (tuple port (tuple :data leftover))))
        {:port port :pid pid :pgid pgid})
      (catch e {:error (str "could not start " exe ": " (ex-message e))}))))

(defn spawn [exe args opts] (spawn-with tool tool-path exe args opts))

(defn- now-ms [] (System/monotonic_time :millisecond))

(defn binary-part-safe
  "The first `n` bytes of binary `b` (n clamped to its size)."
  [b n]
  (let [sz (ec.str/byte-size b)]
    (if (>= n sz) b (ec.str/binary-part b 0 n))))

(defn- collect
  "Receive from `port` until exit, deadline or cancel. State threads the
   buffer, kept text, byte count and truncation. `pid` is the process group."
  [resolve-tool port pid st opts]
  (let [deadline (get st :deadline)
        left (max 0 (- deadline (now-ms)))
        poll (min left (or (get opts :poll-ms) 250))
        on-line (get opts :on-line)
        limit (or (get opts :limit) 1048576)
        cancel? (get opts :cancel?)]
    (receive
      [p [:data d]] :when (== p port)
      ;; keep at most `limit` bytes in total; past it, drain and drop
      (let [room (max 0 (- limit (get st :bytes)))
            keep (binary-part-safe d room)
            over? (> (ec.str/byte-size d) room)
            [lines rest] (split-lines (str (get st :buf) keep))]
        (when (fn? on-line) (doseq [l lines] (on-line l)))
        (when (and over? (not (get st :truncated)) (fn? (get opts :on-truncate)))
          ((get opts :on-truncate) limit))
        (collect resolve-tool port pid
                 (assoc st :bytes (+ (get st :bytes) (ec.str/byte-size keep))
                        :buf rest
                        :out (str (get st :out) keep)
                        :truncated (or (get st :truncated) over?))
                 opts))
      [p [:exit_status code]] :when (== p port)
      (do (when (and (fn? on-line) (not= "" (get st :buf))) (on-line (get st :buf)))
          (assoc st :status :exited :exit code))
      (after poll
        (cond
          (>= (now-ms) deadline)
          (do (signal-group! resolve-tool "-KILL" pid) (assoc st :status :timed-out))
          (and (fn? cancel?) (cancel?))
          (do (signal-group! resolve-tool "-TERM" pid)
              (receive [p [:exit_status code]] :when (== p port) (assoc st :status :cancelled :exit code)
                (after 500 (do (signal-group! resolve-tool "-KILL" pid) (assoc st :status :cancelled)))))
          :else (collect resolve-tool port pid st opts))))))

(defn- flush-port!
  "Drop any message still queued from `port`, so a long-lived caller's mailbox
   does not accumulate a finished child's output."
  [port]
  (receive
    [p _] :when (== p port) (flush-port! port)
    (after 0 nil)))

(defn- guard-owner! [resolve-tool pgid]
  ;; A killed diagnostic worker cannot run its finally block. Monitor its
  ;; lifetime in another BEAM process so its OS process group cannot survive.
  (let [owner (ec.system.process/self)]
    (ec.system.process/start
      (fn []
        (let [ref (ec.system.process/watch :process owner)]
          (receive
            [:DOWN r :process p _reason] :when (and (= r ref) (= p owner)) (signal-group! resolve-tool "-KILL" pgid)
            :finished (ec.system.process/unwatch ref (list :flush))))))))

(defn run-with-tools
  "Run `exe` with `args` to completion. opts: :env :cwd :stdin :timeout-ms
   :limit :on-line :on-truncate :cancel? :on-spawn. Never throws."
  [resolve-tool default-path exe args opts]
   (let [s (spawn-with resolve-tool default-path exe args opts)]
     (if (:error s)
       {:status :spawn-failed :exit nil :out "" :truncated false :pid nil :error (:error s)}
       (let [port (:port s) pid (:pgid s)
             guardian (guard-owner! resolve-tool pid)
             _ (when (fn? (get opts :on-spawn)) ((get opts :on-spawn) pid))
             st (try
                  (collect resolve-tool port pid {:deadline (+ (now-ms) (or (get opts :timeout-ms) 60000))
                                     :bytes 0 :buf "" :out "" :truncated false}
                           opts)
                  (finally
                    (signal-group! resolve-tool "-KILL" pid)
                    (try (ec.system.process/port-close port) (catch e nil))
                    (flush-port! port)
                    (ec.system.process/send guardian :finished)))
             status (get st :status)]
         {:status status
          :exit (get st :exit)
          :out (get st :out)
          :truncated (boolean (get st :truncated))
          :pid pid
          :error (case status
                   :timed-out (str "timeout after " (quot (or (get opts :timeout-ms) 60000) 1000) " s")
                   :cancelled "cancelled"
                   :exited (when (not= 0 (get st :exit)) (str "exited with code " (get st :exit)))
                   nil)}))))

(defn run
  "Run a bounded job with the project's tool lookup policy."
  ([exe args] (run exe args {}))
  ([exe args opts] (run-with-tools tool tool-path exe args opts)))

(defn ok? [r] (and (= :exited (:status r)) (= 0 (:exit r))))

(defn last-json
  "The last line of `text` that decodes as a JSON object, or nil. Helpers print
   one JSON object last; diagnostics may precede it."
  [text]
  (let [lines (reverse (filter (fn [l] (String/starts_with? (String/trim l) "{"))
                               (String/split (or text "") "\n")))]
    (some (fn [l] (try (let [v (Jason/decode! (String/trim l))] (when (map? v) v))
                       (catch e nil)))
          lines)))
