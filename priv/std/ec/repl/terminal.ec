(ns ec.repl.terminal
  (:require [ec.realm.host :as realm-host]))

;; ============================================================================
;; ec.repl.terminal — Pure-Enchant Smart Interactive Terminal REPL
;;
;; Runs on top of `ec.realm.host` (either attached to `.enchant/realm.sock` or
;; in-process from `env.ec`) so humans get the exact same Common Lisp/Smalltalk
;; suspended debugger, restarts, moldable inspector, and discoverability verbs
;; as agents over `ec mcp`!
;; ============================================================================

(defn- form-balanced? [s]
  (let [n (count s)]
    (loop [i 0 depth 0 in-str false esc false in-com false]
      (if (>= i n)
        (and (not in-str) (<= depth 0))
        (let [c (ec.str/subs s i (+ i 1))]
          (cond
            in-com
            (recur (+ i 1) depth false false (not= c "\n"))

            in-str
            (cond
              esc         (recur (+ i 1) depth true false false)
              (= c "\\")  (recur (+ i 1) depth true true false)
              (= c "\"")  (recur (+ i 1) depth false false false)
              :else       (recur (+ i 1) depth true false false))

            (= c ";")  (recur (+ i 1) depth false false true)
            (= c "\"") (recur (+ i 1) depth true false false)
            (or (= c "(") (= c "[") (= c "{"))
            (recur (+ i 1) (+ depth 1) false false false)
            (or (= c ")") (= c "]") (= c "}"))
            (recur (+ i 1) (- depth 1) false false false)
            :else
            (recur (+ i 1) depth false false false)))))))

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
  (println "  :save-def <sym> [file]   Promote REPL def to .ec file via ec.edit + verify")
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

(defn- debug-loop! [dispatch! susp]
  (loop [cur susp]
    (print-suspended! cur)
    (print (str "DBG:" (or (:level cur) 1) "=> "))
    (let [line (ec.io/read-line)]
      (if (or (nil? line) (= line :eof))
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
                     (if (ec.fs/exists? sock-path)
                       (try (realm-host/rpc-unix sock-path req)
                            (catch _ (realm-host/handle-op! realm req)))
                       (realm-host/handle-op! realm req)))]
     (println (str "Enchant Smart Realm REPL (" (:project realm) ", ns: " (:init-ns realm) ") — :help for commands, :quit to exit"))
     (loop [buf ""]
       (let [st (dispatch! {:op "status"})
             ns (or (:ns st) (get st "ns") "user")]
         (if (= buf "")
           (print (str ns "=> "))
           (print "... "))
         (let [line (ec.io/read-line)]
           (when (and (string? line) (not= line :eof))
             (let [trimmed (ec.str/trim line)]
               (if (and (= buf "") (= trimmed ""))
                 (recur "")
                 (if (and (= buf "") (ec.str/starts-with? trimmed ":"))
                   (let [mc (handle-meta-cmd! dispatch! trimmed)]
                     (cond
                       (= mc :quit) nil
                       (= mc :handled) (recur "")
                       :else (recur "")))
                   (let [next-buf (if (= buf "") line (str buf "\n" line))]
                     (if-not (form-balanced? next-buf)
                       (recur next-buf)
                       (let [res (dispatch! {:op "eval" :code next-buf})
                             final (if (= (:status res) "suspended")
                                     (debug-loop! dispatch! res)
                                     res)]
                         (when (and (string? (:out final)) (> (count (:out final)) 0))
                           (print (:out final)))
                         (if (:ok final)
                           (println (or (:value final) "nil"))
                           (println (str "error: " (or (:error final) (:status final)))))
                         (recur ""))))))))))))))
