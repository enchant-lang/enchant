(ns ^:native ec.dev.live.repl.debugger
  (:require [ec.dev.live.repl.core :as repl]
            [ec.dev.live.repl.inspector :as insp]
            [ec.lang.conditions]))

;; ============================================================================
;; ec.dev.live.repl.debugger — Pure-Enchant Common Lisp + Smalltalk Condition Debugger
;;
;; 0 lines of Rust debugger state machine! Uses:
;;   - `ec.eval/with-condition-hook` + `ec.eval/in-frame` (tiny VM hooks)
;;   - `ec.runtime.process/spawn` + `ec.runtime.process/send` + `receive` (suspends live stack!)
;;   - `ec.dev.live.repl.core` + `ec.dev.live.repl.inspector` + `ec.anf/inspect` + `ec.dev.source.transaction`
;;
;; Works identically for terminal REPL, nREPL, `ec realm`, and `ec mcp` agents.
;; ============================================================================

(defn- make-arg-placeholders [argc]
  (if (<= argc 0)
    ""
    (ec.str/join " "
                 (loop [i 0 acc []]
                   (if (>= i argc)
                     acc
                     (recur (+ i 1) (conj acc (str "arg" (+ i 1)))))))))

(defn- fuzzy-symbol-candidates [sym-s cur-ns]
  (let [local-vars (ec.env/ns-vars cur-ns)
        core-vars  (ec.env/ns-vars "core")
        builtins   (ec.env/builtins)
        pool       (vec (concat local-vars core-vars builtins))
        scored     (reduce (fn [acc cand]
                             (let [d (repl/edit-distance sym-s cand)]
                               (if (<= d 3)
                                 (conj acc {:sym cand :distance d})
                                 acc)))
                           []
                           pool)
        sorted     (vec (sort-by :distance scored))]
    (vec (take 5 sorted))))

(defn- find-ns-providing-symbol [sym-s]
  (let [loaded-hits
        (reduce (fn [acc n]
                  (if (ec.ns/has-var? n sym-s)
                    (conj acc {:ns n :qname (str n "/" sym-s) :loaded? true})
                    acc))
                []
                (ec.env/namespaces))
        idx-hits
        (try
          (let [syms (ec.idx/symbols sym-s 20)]
            (vec (filter (fn [r] (= (:name r) sym-s)) syms)))
          (catch _ []))]
    (vec (take 5 (concat loaded-hits idx-hits)))))

(defn- find-protocol-for-method [method-s]
  (let [protos (ec.env/protocols)]
    (reduce (fn [found entry]
              (if found
                found
                (let [pname   (first entry)
                      methods (second entry)]
                  (if (some (fn [m] (= m method-s)) methods)
                    {:protocol pname :methods methods}
                    nil))))
            nil
            protos)))

(defn suggest-restarts
  "Analyze `condition` and `frames` to synthesize Common Lisp / Smalltalk
   actionable restarts (including pre-filled code skeletons and proof hints)."
  [condition frames]
  (let [ctype    (:type condition)
        cur-ns   (or (:ns condition) (ec.env/current-ns))
        top-f    (first frames)
        top-fid  (:id top-f)
        user-rs  (mapv (fn [rk]
                         {:name rk
                          :kind :workbench
                          :doc  (str "Invoke user restart " rk)})
                       (ec.lang.conditions/list-restarts))
        smart-rs
        (case ctype
          :ec/unbound-symbol
          (let [sym-s      (or (:sym condition) (:op condition) "")
                argc       (count (or (:args condition) []))
                ph         (make-arg-placeholders argc)
                slash-idx  (ec.str/index-of sym-s "/")
                short-s    (if (and (int? slash-idx) (> slash-idx 0))
                             (ec.str/subs sym-s (+ slash-idx 1) (count sym-s))
                             sym-s)
                target-ns  (if (and (int? slash-idx) (> slash-idx 0))
                             (ec.str/subs sym-s 0 slash-idx)
                             cur-ns)
                fuzzy      (fuzzy-symbol-candidates short-s cur-ns)
                providers  (find-ns-providing-symbol short-s)
                skeleton   (str "(defn " short-s " [" ph "]\n  ;; TODO: implement\n  nil)")
                rs         []]
            (let [rs (if (seq fuzzy)
                       (conj rs {:name       :use-symbol
                                 :doc        "Substitute a similarly named symbol and retry"
                                 :candidates (mapv :sym fuzzy)})
                       rs)
                  rs (if (seq providers)
                       (conj rs {:name      :require-ns
                                 :doc       "Require the namespace defining this symbol and retry"
                                 :providers providers})
                       rs)]
              (conj rs
                    {:name      :implement-and-retry
                     :doc       (str "Define `" sym-s "` live (optionally save to file) and resume call in place")
                     :target-ns target-ns
                     :skeleton  skeleton}
                    {:name      :stub-and-retry
                     :doc       (str "Bind temporary stub for `" sym-s "` returning {:value ...} and resume")
                     :target-ns target-ns}
                    {:name :use-value :doc "Supply a substitute value for this call and continue"}
                    {:name :abort :doc "Abort evaluation and return to REPL"})))

          :ec/no-protocol-impl
          (let [mname   (:method condition)
                ttag    (:type-tag condition)
                pinfo   (find-protocol-for-method mname)
                pname   (or (:protocol pinfo) "Protocol")
                methods (or (:methods pinfo) [mname])
                mskel   (ec.str/join "\n  "
                                     (mapv (fn [m] (str "(" m " [this] nil)")) methods))
                skel    (str "(extend-type " ttag " " pname "\n  " mskel ")")]
            [{:name      :extend-protocol-and-retry
              :doc       (str "Extend protocol `" pname "` for type `" ttag "` and resume call in place")
              :protocol  pname
              :type-tag  ttag
              :skeleton  skel}
             {:name :use-value :doc "Supply a substitute return value and continue"}
             {:name :abort :doc "Abort evaluation and return to REPL"}])

          :ec/wrong-arity
          [{:name     :retry-with-args
            :doc      "Retry this call with corrected argument vector {:args [...]}"
            :arglists (:arglists condition)}
           {:name     :redefine-and-retry-frame
            :doc      (str "Redefine `" (:fn condition) "` (e.g. add arity) and restart frame " top-fid)
            :frame-id top-fid}
           {:name :use-value :doc "Supply a substitute return value and continue"}
           {:name :abort :doc "Abort evaluation and return to REPL"}]

          :ec/missing-ns
          [{:name :create-ns-and-retry
            :doc  (str "Create namespace `" (:ns condition) "` live and retry require")}
           {:name :use-value :doc "Skip this require and continue"}
           {:name :abort :doc "Abort evaluation and return to REPL"}]

          ;; Default: runtime errors (:ec/div-by-zero, :ec/index-oob, :ec/runtime-error, :ec/throw)
          [{:name     :redefine-and-retry-frame
            :doc      (str "Fix function live and restart frame " top-fid " with original args")
            :frame-id top-fid
            :fn       (:fn top-f)
            :ns       (:ns top-f)}
           {:name     :retry-frame
            :doc      (str "Restart frame " top-fid " (optionally with new {:args [...]})")
            :frame-id top-fid}
           {:name :use-value :doc "Return substitute {:value ...} for the failing expression and continue"}
           {:name :abort :doc "Abort evaluation and return to REPL"}])]
    (vec (concat user-rs smart-rs))))

(defn- eval-in-ns! [target-ns code-s]
  (let [prev (ec.env/set-ns! target-ns)]
    (try
      (ec.sys/eval-string code-s)
      (finally
        (ec.env/set-ns! prev)))))

(defn- witness-hints-for-code [code-s]
  (try
    (let [info (ec.anf/inspect code-s)]
      (or (:witnesses (:deep info)) []))
    (catch _ [])))

(defn apply-restart!
  "Execute restart `restart-kw` with `payload` map while suspended on the live
   call stack. Returns `{:directive [...] :note ... :witnesses [...]}` where
   `:directive` is handed directly back to `EvalRuntime`."
  [condition frames restart-kw payload]
  (let [p        (or payload {})
        cur-ns   (or (:ns p) (:ns condition) (ec.env/current-ns))
        top-f    (first frames)
        user-rfn (get (ec.lang.conditions/current-restarts) restart-kw)]
    (cond
      (fn? user-rfn)
      (let [rargs (or (:args p) [])
            val   (apply user-rfn rargs)]
        {:directive [:use-value val]
         :note      (str "Invoked user restart " restart-kw)})

      (= restart-kw :use-value)
      {:directive [:use-value (:value p)]
       :note      "Resumed with supplied value"}

      (= restart-kw :abort)
      {:directive [:abort]
       :note      "Aborted evaluation"}

      (= restart-kw :retry)
      {:directive [:retry]
       :note      "Retrying failed operation"}

      (= restart-kw :retry-with-args)
      {:directive [:retry-with-args (or (:args p) [])]
       :note      "Retrying with updated args"}

      (= restart-kw :retry-frame)
      (let [fid (or (:frame-id p) (:id top-f) 0)]
        {:directive [:restart-frame fid (:args p)]
         :note      (str "Restarting frame " fid)})

      (= restart-kw :use-symbol)
      (let [sym-s (or (:sym p)
                      (first (:candidates (first (filter (fn [r] (= (:name r) :use-symbol))
                                                         (suggest-restarts condition frames))))))
            args  (or (:args condition) [])
            call-form (apply list (symbol sym-s) (mapv (fn [a] (list 'quote a)) args))
            val   (eval call-form)]
        {:directive [:use-value val]
         :note      (str "Substituted symbol `" sym-s "`")})

      (= restart-kw :require-ns)
      (let [req-ns (or (:ns p)
                       (let [provs (find-ns-providing-symbol (or (:sym condition) ""))]
                         (:ns (first provs))))]
        (when-not (string? req-ns)
          (throw "require-ns restart requires {:ns \"...\"}"))
        (ec.sys/ensure-loaded req-ns)
        ;; Also refer the missing symbol into caller ns if unqualified
        (let [sym-s (or (:sym condition) "")]
          (when (and (not (ec.str/contains? sym-s "/")) (ec.ns/has-var? req-ns sym-s))
            (let [v (ec.ns/fetch req-ns sym-s)]
              (eval-in-ns! cur-ns (str "(def " sym-s " " req-ns "/" sym-s ")")))))
        {:directive [:retry]
         :note      (str "Loaded namespace `" req-ns "` and retrying")})

      (= restart-kw :implement-and-retry)
      (let [code-s    (:code p)
            sym-s     (or (:sym condition) "")
            slash-idx (ec.str/index-of sym-s "/")
            target-ns (or (:ns p)
                          (if (and (int? slash-idx) (> slash-idx 0))
                            (ec.str/subs sym-s 0 slash-idx)
                            cur-ns))]
        (when-not (string? code-s)
          (throw "implement-and-retry requires {:code \"(defn ...)\"}"))
        (eval-in-ns! target-ns code-s)
        (let [wits   (witness-hints-for-code code-s)
              saved? (when (:save? p)
                       (let [short-s (if (and (int? slash-idx) (> slash-idx 0))
                                       (ec.str/subs sym-s (+ slash-idx 1) (count sym-s))
                                       sym-s)]
                         (repl/save-def! (str target-ns "/" short-s)
                                         (if (:file p) {:file (:file p) :code code-s} {:code code-s}))))]
          {:directive [:retry]
           :note      (str "Implemented in `" target-ns "` and retrying")
           :witnesses wits
           :saved     saved?}))

      (= restart-kw :stub-and-retry)
      (let [sym-s     (or (:sym condition) "")
            slash-idx (ec.str/index-of sym-s "/")
            short-s   (if (and (int? slash-idx) (> slash-idx 0))
                        (ec.str/subs sym-s (+ slash-idx 1) (count sym-s))
                        sym-s)
            target-ns (or (:ns p)
                          (if (and (int? slash-idx) (> slash-idx 0))
                            (ec.str/subs sym-s 0 slash-idx)
                            cur-ns))
            ret-v     (:value p)
            code-s    (str "(defn " short-s " [& _args] " (pr-str ret-v) ")")]
        (eval-in-ns! target-ns code-s)
        {:directive [:retry]
         :note      (str "Installed stub `" target-ns "/" short-s "` returning " (pr-str ret-v))})

      (= restart-kw :extend-protocol-and-retry)
      (let [code-s (:code p)]
        (when-not (string? code-s)
          (throw "extend-protocol-and-retry requires {:code \"(extend-type ...)\"}"))
        (eval-in-ns! cur-ns code-s)
        {:directive [:retry]
         :note      "Extended protocol and retrying"})

      (= restart-kw :create-ns-and-retry)
      (let [new-ns (or (:ns p) (:ns condition))]
        (eval-in-ns! new-ns (str "(ns " new-ns ")"))
        {:directive [:retry]
         :note      (str "Created namespace `" new-ns "` and retrying")})

      (= restart-kw :redefine-and-retry-frame)
      (let [fid      (or (:frame-id p) (:id top-f) 0)
            target-f (or (first (filter (fn [f] (= (:id f) fid)) frames)) top-f)
            f-ns     (or (:ns p) (:ns target-f) cur-ns)
            code-s   (:code p)]
        (when (string? code-s)
          (eval-in-ns! f-ns code-s))
        (let [wits  (if (string? code-s) (witness-hints-for-code code-s) [])
              saved (when (and (:save? p) (:fn target-f))
                      (repl/save-def! (str f-ns "/" (:fn target-f))
                                      (if (:file p) {:file (:file p) :code code-s} {:code code-s})))]
          {:directive [:restart-frame fid (:args p)]
           :note      (str "Redefined in `" f-ns "` and restarting frame " fid)
           :witnesses wits
           :saved     saved}))

      :else
      {:directive [:abort]
       :note      (str "Unknown restart " restart-kw)})))

;; ── Actor-Suspended Interactive Debugger Protocol ───────────────────────────
;;
;; Runs an eval in a child actor (`ec.runtime.process/spawn`). If an unhandled condition
;; fires, the worker suspends inside a pure-Enchant `receive` loop right on the
;; live call stack! The caller can send any number of inspect / eval-in-frame /
;; redefine / capture-example commands, and then send `:restart` to resume!

(defn- format-frames-summary [frames]
  (mapv (fn [f]
          {:id     (:id f)
           :fn     (:fn f)
           :ns     (:ns f)
           :file   (:file f)
           :line   (:line f)
           :args   (mapv (fn [a] (insp/summarize a {:max-depth 2 :max-items 8})) (:args f))
           :locals (insp/summarize (:locals f) {:max-depth 2 :max-items 12})})
        frames))

(defn start-debug-eval!
  "Spawn an interruptible, debuggable evaluation of `code` in `target-ns`.
   Returns `{:status :ok|:error|:suspended ...}`.
   When `:status` is `:suspended`, returns `:debug-id`, `:worker-pid`,
   `:condition`, `:frames`, `:restarts`, and `:proof-hints` — and the worker
   stays alive on the suspended stack waiting for `debug-command!`."
  ([code] (start-debug-eval! (ec.env/current-ns) code {}))
  ([target-ns code] (start-debug-eval! target-ns code {}))
  ([target-ns code opts]
   (let [caller     (ec.runtime.process/self)
         eval-id    (str "ev-" (ec.sys/unique-id))
         timeout-ms (or (:timeout-ms opts) 30000)
         worker     (ec.runtime.process/spawn
                      (fn []
                        (let [level-atom (atom 0)
                              hook
                              (fn [condition frames]
                                (let [lvl       (swap! level-atom inc)
                                      debug-id  (str "dbg-" (ec.sys/unique-id))
                                      restarts  (suggest-restarts condition frames)
                                      top-f     (first frames)
                                      proof-h   (when (and top-f (:fn top-f) (not= (:fn top-f) "<anon>"))
                                                  (try
                                                    (let [p (repl/proof (str (:ns top-f) "/" (:fn top-f)))]
                                                      (when (seq (:witnesses p)) (:witnesses p)))
                                                    (catch _ nil)))]
                                  (ec.runtime.process/send caller
                                                [:dbg/suspended eval-id
                                                 {:status      :suspended
                                                  :debug-id    debug-id
                                                  :eval-id     eval-id
                                                  :level       lvl
                                                  :worker-pid  (ec.runtime.process/self)
                                                  :condition   condition
                                                  :frames      (format-frames-summary frames)
                                                  :restarts    restarts
                                                  :proof-hints proof-h}])
                                  ;; Suspend right on the live Rust+Enchant call stack!
                                  (let [decision
                                        (loop []
                                          (receive
                                            [:dbg/cmd reply-pid cmd]
                                            (let [act (:action cmd)]
                                              (cond
                                                (= act :eval-in-frame)
                                                (let [fid (or (:frame-id cmd) (:id top-f) 0)
                                                      r   (try
                                                            {:ok true
                                                             :value (ec.eval/in-frame fid (:code cmd))}
                                                            (catch e
                                                              {:ok false :error (str e)}))]
                                                  (ec.runtime.process/send reply-pid [:dbg/reply r])
                                                  (recur))

                                                (= act :inspect)
                                                (let [fid   (or (:frame-id cmd) (:id top-f) 0)
                                                      expr  (:expr cmd)
                                                      r     (try
                                                              (let [val (if (string? expr)
                                                                          (ec.eval/in-frame fid expr)
                                                                          (let [f (or (first (filter (fn [x] (= (:id x) fid)) frames)) top-f)]
                                                                            (:locals f)))]
                                                                (insp/inspect val cmd))
                                                              (catch e
                                                                {:ok false :error (str e)}))]
                                                  (ec.runtime.process/send reply-pid [:dbg/reply r])
                                                  (recur))

                                                (= act :redefine)
                                                (let [r (try
                                                          (let [tns (or (:ns cmd) (:ns top-f) (ec.env/current-ns))]
                                                            (eval-in-ns! tns (:code cmd))
                                                            {:ok        true
                                                             :ns        tns
                                                             :witnesses (witness-hints-for-code (:code cmd))})
                                                          (catch e
                                                            {:ok false :error (str e)}))]
                                                  (ec.runtime.process/send reply-pid [:dbg/reply r])
                                                  (recur))

                                                (= act :capture-example)
                                                (let [fid (or (:frame-id cmd) (:id top-f) 0)
                                                      f   (or (first (filter (fn [x] (= (:id x) fid)) frames)) top-f)
                                                      r   (try
                                                            (repl/capture-example!
                                                              (str (:ns f) "/" (:fn f))
                                                              (:args f)
                                                              (:expected cmd)
                                                              cmd)
                                                            (catch e
                                                              {:ok false :error (str e)}))]
                                                  (ec.runtime.process/send reply-pid [:dbg/reply r])
                                                  (recur))

                                                (= act :restart)
                                                (let [rkw (or (:restart cmd) :abort)
                                                      res (try
                                                            {:ok true :applied (apply-restart! condition frames rkw cmd)}
                                                            (catch e
                                                              {:ok false :error (str e)}))]
                                                  (if (:ok res)
                                                    (do
                                                      ;; Hand control back to eval-caller so it receives
                                                      ;; either the final eval result or a subsequent suspension!
                                                      (ec.runtime.process/send reply-pid [:dbg/resuming (:applied res)])
                                                      (:directive (:applied res)))
                                                    (do
                                                      (ec.runtime.process/send reply-pid [:dbg/reply res])
                                                      (recur))))

                                                (= act :abort)
                                                (do
                                                  (ec.runtime.process/send reply-pid [:dbg/resuming {:directive [:abort] :note "Aborted"}])
                                                  [:abort])

                                                :else
                                                (do
                                                  (ec.runtime.process/send reply-pid [:dbg/reply {:ok false :error (str "unknown debug action: " act)}])
                                                  (recur))))))]
                                    (swap! level-atom dec)
                                    decision)))
                              res (try
                                    (ec.eval/with-condition-hook
                                      hook
                                      (fn []
                                        (ec.eval/eval-captured target-ns code)))
                                    (catch e
                                      {:ok false :error (str e) :ns target-ns :out ""}))]
                          (ec.runtime.process/send caller [:dbg/done eval-id res]))))]
     (receive
       [:dbg/suspended eid info]
       (if (= eid eval-id) info {:status :error :error "mismatched suspend id"})

       [:dbg/done eid res]
       (if (= eid eval-id)
         (assoc res :status (if (:ok res) :ok :error) :eval-id eval-id)
         {:status :error :error "mismatched done id"})

       (after timeout-ms
         (ec.runtime.process/exit worker :kill)
         {:status :timeout :eval-id eval-id :error (str "evaluation timed out after " timeout-ms "ms")})))))

(defn debug-command!
  "Send a command to a suspended debug session `sess` (returned by `start-debug-eval!`).
   Supported `:action` values:
     :eval-in-frame   {:frame-id N :code \"(+ a b)\"}
     :inspect         {:frame-id N :expr \"my-var\" :path [...] :view :summary}
     :redefine        {:ns \"...\" :code \"(defn ...)\"}
     :capture-example {:frame-id N :expected val :file \"...\"}
     :restart         {:restart :implement-and-retry|:redefine-and-retry-frame|:extend-protocol-and-retry|:use-value|:use-symbol|:require-ns|:stub-and-retry|:abort ...}
     :abort           {}"
  ([sess cmd] (debug-command! sess cmd 30000))
  ([sess cmd timeout-ms]
   (let [wpid    (:worker-pid sess)
         eval-id (:eval-id sess)]
     (when-not (ec.runtime.process/alive? wpid)
       (throw "debug session is no longer active"))
     (ec.runtime.process/send wpid [:dbg/cmd (ec.runtime.process/self) cmd])
     (receive
       [:dbg/reply r]
       r

       [:dbg/resuming applied]
       ;; Worker resumed — now wait for either final completion OR a nested/next suspension!
       (receive
         [:dbg/suspended eid next-info]
         (if (= eid eval-id)
           (assoc next-info :last-restart applied)
           {:status :error :error "mismatched suspend id"})

         [:dbg/done eid res]
         (if (= eid eval-id)
           (assoc res
                  :status (if (:ok res) :ok :error)
                  :eval-id eval-id
                  :last-restart applied)
           {:status :error :error "mismatched done id"})

         (after timeout-ms
           (ec.runtime.process/exit wpid :kill)
           {:status :timeout :error "resumed evaluation timed out"}))

       (after timeout-ms
         {:status :timeout :error "debug command timed out"})))))
