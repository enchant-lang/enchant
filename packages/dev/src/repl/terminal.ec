(ns ^:native dev.repl.terminal
  (:require [dev.realm.host :as realm-host]
            [dev.repl.line-editor :as le]))

;; ============================================================================
;; dev.repl.terminal — Pure-Enchant Smart Interactive Terminal REPL
;;
;; Runs on top of `dev.realm.host` (either attached to `.enchant/realm.sock` or
;; in-process from `env.ec`) so humans get the exact same Common Lisp/Smalltalk
;; suspended debugger, restarts, moldable inspector, and discoverability verbs
;; as agents over `ec mcp`!
;; ============================================================================

(defn- print-help! []
  (println "Enchant Smart Realm REPL commands:")
  (println "  :help                    Show this help")
  (println "  :status                  Show living project realm status")
  (println "  :browse [ns|:protocols]  Smalltalk System Browser")
  (println "  :spotter <query>         Omnibox search (vars, builtins, protocols, ecidx)")
  (println "  :doc <sym>               Show docstring, arglists, and source location")
  (println "  :source <sym>            Print live or file source of a symbol")
  (println "  :senders <sym>           Find callers (ecidx + live REPL)")
  (println "  :implementors <sym>      Show types/dispatch values implementing protocol/multimethod")
  (println "  :what-can <expr>         Show messages/protocols an object understands")
  (println "  :inspect [expr]          Moldable inspector (defaults to *1)")
  (println "  :proof <sym>             Show purity, AARA heap cap, & concolic witnesses")
  (println "  :trace <sym> / :untrace  Trace live calls without editing files")
  (println "  :dirty                   List unsaved REPL definitions")
  (println "  :save-def <sym> [file]   Promote REPL def to .ec file via dev.source.edit + verify")
  (println "  :fork <expr>             Test expression in an isolated speculative realm")
  (println "  :reload <file>           Reload a file into the live realm")
  (println "  :quit                    Exit REPL")
  (println "")
  (println "In debugger breakloop ([DBG:N]=>):")
  (println "  :frames                  Show live call stack frames")
  (println "  :in <fid> <expr>         Evaluate expression inside frame <fid>'s live locals")
  (println "  :impl <code>             Implement missing fn/protocol and retry in place")
  (println "  :fix <fid> <code>        Redefine buggy fn and restart frame <fid>")
  (println "  :use <val-expr>          Resume with substitute value")
  (println "  :abort                   Abort back to top-level prompt"))

(defn- print-suspended! [susp]
  (let [c  (:condition susp)
        fs (:frames susp)
        rs (:restarts susp)]
    (println (str "\n── CONDITION [" (or (get c "type") (:type c)) "] ────────────────────────"))
    (println (str "  " (or (get c "message") (:message c))))
    (when (seq (:proof_hints susp))
      (println (str "  Proof witnesses: " (pr-str (:proof_hints susp)))))
    (println "  Frames:")
    (reduce (fn [_ f]
              (println (str "    #" (get f "id") " " (get f "ns") "/" (get f "fn")
                            " args=" (pr-str (get f "args"))))
              nil)
            nil
            (take 6 fs))
    (println "  Restarts:")
    (reduce (fn [_ r]
              (println (str "    :" (get r "name") " — " (get r "doc")))
              (when (get r "skeleton")
                (println (str "      template: " (get r "skeleton"))))
              (when (seq (get r "candidates"))
                (println (str "      did you mean: " (ec.str/join ", " (get r "candidates")))))
              nil)
            nil
            rs)))

;; ── input ───────────────────────────────────────────────────────────────────
;; On a terminal the line editor owns the prompt, as in OTP's edlin: it draws
;; prompt + line, redraws on every key, and writes the newline on Enter. With
;; piped stdin the REPL keeps the plain print + read-line path byte for byte.

(defn- make-reader [dispatch!]
  {:tty?     (and (ec.tty/isatty?) (not= "dumb" (ec.sys/env "TERM")))
   :history  (atom [])
   :pending  (atom [])   ; keys typed or pasted past the last Enter
   :complete (fn [word]
               (let [r (try (dispatch! {:op "discover" :kind "complete" :target word})
                            (catch _ nil))
                     res (or (:result r) (get r "result"))]
                 (vec (or (:candidates res) (get res "candidates") []))))})

(def ^:private meta-commands
  [":help" ":status" ":browse" ":spotter" ":doc" ":source" ":senders"
   ":implementors" ":what-can" ":inspect" ":proof" ":trace" ":untrace"
   ":trace-log" ":dirty" ":save-def" ":fork" ":reload" ":quit"])

(defn- tab-complete
  "Handle Tab at state `st`: returns [new-state output-to-write]."
  [rd st]
  (let [[start word] (le/word-at-cursor st)]
    (if (= word "")
      [st ""]
      (let [cands (if (and (zero? start) (ec.str/starts-with? word ":"))
                    meta-commands
                    ((:complete rd) word))
            {:keys [state matches]} (le/complete st cands)
            width (or (:cols (ec.tty/size)) 80)]
        (cond
          (seq matches)
          [state (str "\r\n" (ec.str/join "\r\n" (le/format-columns (take 200 matches) width))
                      (if (> (count matches) 200) (str "\r\n… " (- (count matches) 200) " more") "")
                      "\r\n")]
          (= state st) [st "\u0007"]          ; nothing to add: ring the bell
          :else [state ""])))))

(defn- remember! [rd text]
  ;; A multi-line form is recalled as one line.
  (swap! (:history rd) le/add-history (ec.str/replace (str text) "\n" " ")))

(defn- tty-read-line! [rd prompt]
  (ec.tty/line-enter)
  (try
    (loop [st (le/new-state @(:history rd)) ks @(:pending rd)]
      (if (seq ks)
        (if (= (first ks) :tab)
          (if (seq (rest ks))
            (recur (le/apply-key st {:char " "}) (rest ks)) ; Tab inside a paste: indentation
            (let [[nxt out] (tab-complete rd st)]
              (when (not= out "") (ec.sys/write-out out))
              (recur nxt (rest ks))))
        (let [nxt (le/apply-key st (first ks))
              done (:done nxt)]
          (if done
            (let [end (assoc nxt :cursor (count (:buf nxt)))]
              (reset! (:pending rd) (vec (rest ks)))
              (ec.sys/write-out (str (le/render prompt end)
                                     (if (= done :interrupt) "^C" "")
                                     "\r\n"))
              (if (= done :enter) (:buf nxt) done))
            (recur nxt (rest ks)))))
        (do
          (reset! (:pending rd) [])
          (ec.sys/write-out (le/render prompt st))
          (let [chunk (ec.tty/read 4096)]
            (cond
              (= chunk :eof) :eof
              (nil? chunk) (recur st [])
              :else (recur st (le/decode-keys (str chunk))))))))
    (finally (ec.tty/line-exit))))

(defn- read-line!
  "Show `prompt` and return the next line, :eof, or (terminal only) :interrupt."
  [rd prompt]
  (if (:tty? rd)
    (tty-read-line! rd prompt)
    (do (print prompt)
        (let [line (ec.io/read-line)]
          (if (string? line) line :eof)))))

(defn- debug-loop! [rd dispatch! susp]
  (loop [cur susp]
    (print-suspended! cur)
    (let [line (read-line! rd (str "DBG:" (or (:level cur) 1) "=> "))]
      (if (or (nil? line) (= line :eof) (= line :interrupt))
        (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "abort"})
        (let [t (ec.str/trim line)]
          (cond
            (= t "") (recur cur)

            (or (= t ":abort") (= t ":a") (= t ":q"))
            (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "abort"})

            (= t ":frames")
            (do
              (println (pr-str (:frames cur)))
              (recur cur))

            (ec.str/starts-with? t ":in ")
            (let [rest-s (ec.str/trim (ec.str/subs t 4 (count t)))
                  sp     (ec.str/index-of rest-s " ")
                  fid    (first (ec.str/parse-int (ec.str/subs rest-s 0 sp)))
                  code   (ec.str/trim (ec.str/subs rest-s (+ sp 1) (count rest-s)))
                  r      (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "eval-in-frame" :frame_id fid :code code})]
              (println (pr-str r))
              (recur cur))

            (ec.str/starts-with? t ":impl ")
            (let [code  (ec.str/trim (ec.str/subs t 6 (count t)))
                  ctype (get (:condition cur) "type")
                  rname (if (= ctype "ec/no-protocol-impl") "extend-protocol-and-retry" "implement-and-retry")
                  next  (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "restart" :restart rname :code code})]
              (if (= (:status next) "suspended")
                (recur next)
                next))

            (ec.str/starts-with? t ":fix ")
            (let [rest-s (ec.str/trim (ec.str/subs t 5 (count t)))
                  sp     (ec.str/index-of rest-s " ")
                  fid    (first (ec.str/parse-int (ec.str/subs rest-s 0 sp)))
                  code   (ec.str/trim (ec.str/subs rest-s (+ sp 1) (count rest-s)))
                  next   (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "restart" :restart "redefine-and-retry-frame" :frame_id fid :code code})]
              (if (= (:status next) "suspended")
                (recur next)
                next))

            (ec.str/starts-with? t ":use ")
            (let [expr (ec.str/trim (ec.str/subs t 5 (count t)))
                  val  (ec.edn/read-string expr)
                  next (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "restart" :restart "use-value" :value val})]
              (if (= (:status next) "suspended")
                (recur next)
                next))

            :else
            ;; Default: evaluate inside top frame!
            (let [top-fid (get (first (:frames cur)) "id")
                  r       (dispatch! {:op "debug" :debug_id (:debug_id cur) :action "eval-in-frame" :frame_id top-fid :code t})]
              (println (pr-str r))
              (recur cur))))))))

(defn- handle-meta-cmd! [dispatch! trimmed]
  (let [parts (ec.str/split trimmed " ")
        cmd   (first parts)
        arg   (when (> (count trimmed) (+ (count cmd) 1))
                (ec.str/trim (ec.str/subs trimmed (+ (count cmd) 1) (count trimmed))))]
    (case cmd
      (":q" ":quit" ":exit" ":repl/quit") :quit
      (":h" ":help")        (do (print-help!) :handled)
      ":status"             (do (println (pr-str (dispatch! {:op "status"}))) :handled)
      ":browse"             (do (println (pr-str (dispatch! {:op "discover" :kind "browse" :target arg}))) :handled)
      ":spotter"            (do (println (pr-str (dispatch! {:op "discover" :kind "spotter" :target arg}))) :handled)
      ":doc"                (do (println (pr-str (dispatch! {:op "discover" :kind "doc" :target arg}))) :handled)
      ":source"             (do (println (or (get-in (dispatch! {:op "discover" :kind "source" :target arg}) [:result "source"]) "nil")) :handled)
      ":senders"            (do (println (pr-str (dispatch! {:op "discover" :kind "senders" :target arg}))) :handled)
      ":implementors"       (do (println (pr-str (dispatch! {:op "discover" :kind "implementors" :target arg}))) :handled)
      ":what-can"           (do (println (pr-str (dispatch! {:op "discover" :kind "what-can" :target arg}))) :handled)
      ":proof"              (do (println (pr-str (dispatch! {:op "discover" :kind "proof" :target arg}))) :handled)
      ":trace"              (do (println (pr-str (dispatch! {:op "discover" :kind "trace" :target arg}))) :handled)
      ":untrace"            (do (println (pr-str (dispatch! {:op "discover" :kind "untrace" :target arg}))) :handled)
      ":trace-log"          (do (println (pr-str (dispatch! {:op "discover" :kind "trace-log"}))) :handled)
      ":dirty"              (do (println (pr-str (dispatch! {:op "discover" :kind "dirty"}))) :handled)
      ":inspect"            (do (println (pr-str (dispatch! {:op "inspect" :target (or arg "*1")}))) :handled)
      ":fork"               (do (println (pr-str (dispatch! {:op "fork" :code (or arg "nil")}))) :handled)
      ":reload"             (do (println (pr-str (dispatch! {:op "reload" :files (if arg [arg] [])}))) :handled)
      ":save-def"           (let [ps (if arg (ec.str/split arg " ") [])]
                              (println (pr-str (dispatch! {:op "commit-def" :symbol (first ps) :file (second ps)})))
                              :handled)
      nil)))

(defn run-repl!
  "Start the pure-Enchant interactive terminal REPL for project `root`."
  ([] (run-repl! "."))
  ([root]
   (let [realm     (realm-host/boot-project-realm! root)
         sock-path (str root "/.enchant/realm.sock")
         dispatch! (fn [req]
                     (if (ec.io.files/exists? sock-path)
                       (try (realm-host/rpc-unix sock-path req)
                            (catch _ (realm-host/handle-op! realm req)))
                       (realm-host/handle-op! realm req)))]
     (println (str "Enchant Smart Realm REPL (" (:project realm) ", ns: " (:init-ns realm) ") — :help for commands, :quit to exit"))
     (let [rd (make-reader dispatch!)]
       (loop [buf ""]
         (let [st (dispatch! {:op "status"})
               ns (or (:ns st) (get st "ns") "user")
               line (read-line! rd (if (= buf "") (str ns "=> ") "... "))]
           (cond
             (= line :interrupt) (recur "")   ; Ctrl-C drops the line being typed
             (string? line)
             (let [trimmed (ec.str/trim line)]
               (if (and (= buf "") (= trimmed ""))
                 (recur "")
                 (if (and (= buf "") (ec.str/starts-with? trimmed ":"))
                   (let [mc (do (remember! rd trimmed) (handle-meta-cmd! dispatch! trimmed))]
                     (cond
                       (= mc :quit) nil
                       (= mc :handled) (recur "")
                       :else (recur "")))
                   (let [next-buf (if (= buf "") line (str buf "\n" line))]
                     (if (= :incomplete (ec.edn/form-status next-buf))
                       (recur next-buf)
                       (let [_ (remember! rd next-buf)
                             res (dispatch! {:op "eval" :code next-buf})
                             final (if (= (:status res) "suspended")
                                     (debug-loop! rd dispatch! res)
                                     res)]
                         (when (and (string? (:out final)) (> (count (:out final)) 0))
                           (print (:out final)))
                         (if (:ok final)
                           (println (or (:value final) "nil"))
                           (println (str "error: " (or (:error final) (:status final)))))
                         (recur ""))))))))))))))
