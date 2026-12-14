(ns test.ec.repl.interactive-repl-test
  (:require [dev.repl.core :as repl]
            [dev.repl.debugger :as dbg]
            [dev.repl.inspector :as insp]))

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL [" label "]: expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true! [label cond]
  (when-not cond
    (throw (str "FAIL [" label "]: expected truthy, got " (pr-str cond)))))

;; ── 1. Smalltalk Discoverability (browse, spotter, implementors, what-can, find-fn) ──

(defprotocol Priceable
  (unit-price [this]))

(extend-type map Priceable
  (unit-price [m] (or (:price m) 0)))

(defn double-inc
  "Double x and add one."
  [x]
  (+ (* x 2) 1))

(defn call-double-inc [n]
  (double-inc n))

;; doc & source & dir & apropos & find-doc
(let [d (repl/doc "test.ec.repl.interactive-repl-test/double-inc")]
  (assert-eq! "doc text" (:doc d) "Double x and add one.")
  (assert-eq! "doc arglists count" (count (:arglists d)) 1)
  (assert-true! "source captured" (ec.str/contains? (repl/source "test.ec.repl.interactive-repl-test/double-inc") "double-inc")))

(assert-true! "dir finds double-inc"
              (boolean (some (fn [s] (= s "double-inc")) (repl/dir "test.ec.repl.interactive-repl-test"))))
(assert-true! "dir on native prefix ec.io.net"
              (boolean (some (fn [s] (= s "listen-unix")) (repl/dir "ec.io.net"))))
(assert-true! "apropos finds builtins and vars"
              (and (boolean (some (fn [h] (= (:name h) "double-inc")) (repl/apropos "double-inc")))
                   (boolean (some (fn [h] (= (:qname h) "ec.io.net/listen-unix")) (repl/apropos "listen-unix")))))
(assert-true! "find-doc searches docstrings"
              (boolean (some (fn [h] (= (:qname h) "test.ec.repl.interactive-repl-test/double-inc"))
                             (repl/find-doc "Double x"))))

;; browse, implementors, what-can, senders, find-fn
(let [b (repl/browse "test.ec.repl.interactive-repl-test")]
  (assert-true! "browse ns has defs" (> (count (:defs b)) 3)))

(let [impl (repl/implementors "unit-price")]
  (assert-eq! "implementors kind" (:kind impl) :protocol-method)
  (assert-true! "implementors includes map" (boolean (some (fn [t] (= t "map")) (:types impl)))))

(let [wc (repl/what-can {:price 42 :sku "A1"})]
  (assert-eq! "what-can type-tag" (:type-tag wc) "map")
  (assert-true! "what-can responds to unit-price"
                (boolean (some (fn [m] (= m "unit-price")) (:protocol-methods wc))))
  (assert-true! "what-can lists keys" (= (count (:keys wc)) 2)))

(let [snd (repl/senders "test.ec.repl.interactive-repl-test/double-inc")]
  (assert-true! "live senders finds call-double-inc"
                (boolean (some (fn [c] (= (:name c) "call-double-inc")) (:live-callers snd)))))

(let [ff (repl/find-fn [5] 11 {:namespaces ["test.ec.repl.interactive-repl-test"]})]
  (assert-true! "find-fn discovers double-inc by example"
                (boolean (some (fn [m] (= m "test.ec.repl.interactive-repl-test/double-inc")) (:matches ff)))))

(let [ff2 (repl/find-fn ["hello" "ell"] true)]
  (assert-true! "find-fn discovers ec.str/contains? by example"
                (boolean (some (fn [m] (= m "ec.str/contains?")) (:matches ff2)))))

;; ── 2. Moldable Inspector & Live Tracing ────────────────────────────────────

(let [big-val {:users [{:name "Ada" :score 99} {:name "Alan" :score 100}]}
      i1      (insp/inspect big-val {:path [:users 1]})
      i2      (insp/inspect big-val {:view :keys})]
  (assert-eq! "inspector drill path" (:preview (:data i1)) {:name "Alan" :score 100})
  (assert-eq! "inspector keys view" (:keys (:data i2)) [:users]))

(repl/clear-trace-log!)
(repl/trace! "test.ec.repl.interactive-repl-test/double-inc")
(assert-eq! "traced fn still returns right value" (double-inc 10) 21)
(let [tlog (repl/trace-log 5)]
  (assert-eq! "trace recorded 1 call" (count tlog) 1)
  (assert-eq! "trace recorded args" (:args (first tlog)) [10])
  (assert-eq! "trace recorded result" (:result (first tlog)) 21))
(repl/untrace! "test.ec.repl.interactive-repl-test/double-inc")
(assert-eq! "untraced fn works" (double-inc 4) 9)

;; ── 3. Actor-Suspended Smalltalk/CL Debugger: Implement Missing Fn & Proceed ──

(let [s1 (dbg/start-debug-eval!
           "user"
           "(defn pipeline [x] (+ 100 (brand-new-transform x))) (pipeline 7)")]
  (assert-eq! "suspended on unbound symbol" (:status s1) :suspended)
  (assert-eq! "condition type is unbound-symbol" (:type (:condition s1)) :ec/unbound-symbol)
  (assert-true! "offers implement-and-retry restart"
                (boolean (some (fn [r] (= (:name r) :implement-and-retry)) (:restarts s1))))
  ;; Inspect outer frame local `x` WHILE SUSPENDED on live stack!
  (let [pframe (first (filter (fn [f] (= (:fn f) "pipeline")) (:frames s1)))
        probed (dbg/debug-command! s1 {:action :eval-in-frame :frame-id (:id pframe) :code "(* x 2)"})]
    (assert-eq! "eval-in-frame sees live x=7" (:value probed) 14))
  ;; Implement `brand-new-transform` live and resume in place!
  (let [resumed (dbg/debug-command!
                  s1
                  {:action  :restart
                   :restart :implement-and-retry
                   :code    "(defn brand-new-transform [n] (* n n))"})]
    (assert-eq! "resumed cleanly to :ok" (:status resumed) :ok)
    (assert-eq! "pipeline(7) = 100 + 49 = 149" (:value resumed) 149)))

;; ── 4. Actor-Suspended Debugger: Fix Bug in Frame & Restart Frame + Capture Example ──

(let [s2 (dbg/start-debug-eval!
           "user"
           "(defn buggy-pick [items idx] (let [offset 10] (+ offset (nth items idx)))) (buggy-pick [1 2] 9)")]
  (assert-eq! "suspended on index-oob" (:status s2) :suspended)
  (assert-eq! "condition type is index-oob" (:type (:condition s2)) :ec/index-oob)
  (let [bframe (first (filter (fn [f] (= (:fn f) "buggy-pick")) (:frames s2)))
        fid    (:id bframe)
        probe  (dbg/debug-command! s2 {:action :eval-in-frame :frame-id fid :code "(+ offset idx)"})
        cap    (dbg/debug-command! s2 {:action :capture-example :frame-id fid :expected 10})
        fixed  (dbg/debug-command!
                 s2
                 {:action   :restart
                  :restart  :redefine-and-retry-frame
                  :frame-id fid
                  :code     "(defn buggy-pick [items idx] (let [offset 10] (+ offset (if (< idx (count items)) (nth items idx) 0))))"})]
    (assert-eq! "eval-in-frame sees let-bound offset + idx" (:value probe) 19)
    (assert-true! "capture-example synthesized dev.test/defexample"
                  (ec.str/contains? (:form cap) "dev.test/defexample"))
    (assert-eq! "restarted frame completed" (:status fixed) :ok)
    (assert-eq! "buggy-pick([1 2], 9) now returns 10" (:value fixed) 10)))

;; ── 5. Live -> Source Promotion (`save-def!`) + Speculative Realm Fork (`fork!`) ──

(let [tmp-file (str "/tmp/ec_repl_save_test_" (ec.sys/unique-id) ".ec")]
  (try
    (ec.io.files/write tmp-file "(ns demo.saved)\n\n(defn calc [x] (+ x 1))\n")
    (ec.eval/eval-captured "demo.saved" "(defn calc [x] (* x 10))")
    (let [saved (repl/save-def! "demo.saved/calc" {:file tmp-file})
          disk  (ec.io.files/read tmp-file)]
      (assert-eq! "save-def ok" (:ok saved) true)
      (assert-eq! "save-def action replace" (:action saved) :replace)
      (assert-true! "disk file updated with new defn" (ec.str/contains? disk "(* x 10)")))
    (finally
      (when (ec.io.files/exists? tmp-file) (ec.io.files/rm tmp-file)))))

(let [fk (repl/fork! "(def only-in-fork 999) (+ only-in-fork 1)")]
  (assert-eq! "fork result ok" (:ok (:result fk)) true)
  (assert-eq! "fork computed 1000" (:value (:result fk)) 1000)
  (assert-eq! "parent realm unpolluted" (ec.ns/has-var? (ec.env/current-ns) "only-in-fork") false))

(println "ALL SLICE 2 INTERACTIVE REPL, DISCOVERABILITY & DEBUGGER TESTS PASSED!")

(let [path (str "/tmp/ec-guarded-definition-" (ec.sys/unique-id) ".ec")
      original "(ns guarded)\n(defn charge [n] (+ n 1))\n"
      safe "(defn charge [n] (+ n 2))"]
  (try
    (ec.io.files/write path original)
    (let [trial (repl/save-def! "guarded/charge" {:file path :code safe :dry-run true})
          refused (repl/save-def! "guarded/charge" {:file path :code "(defn charge [n] (/ 15 n))"})]
      (assert (:ok trial))
      (assert (= :rejected (:error refused)))
      (assert (= original (ec.io.files/read path)))
      (ec.io.files/write path (str original "; concurrent edit\n"))
      (assert (= :stale-source (:error (repl/save-def! "guarded/charge"
                                          {:file path :code safe :basis (:basis trial)}))))
      (assert (= (str original "; concurrent edit\n") (ec.io.files/read path))))
    (finally (ec.io.files/rm path))))

(require '[ec.system.realm.reload :as reload])
(let [dir (str "/tmp/ec-reload-" (ec.core.time/mono :nanosecond))
      a (str dir "/a.ec.org") b (str dir "/b.ec")
      doc (fn [n] (str "* Résumé\n#+begin_src enchant\n(ns ^:native reload.a)\n"
                       "(def cache (atom 14))\n(defn amount [x] (+ x " n "))\n#+end_src\n"))
      src (fn [expr] (str "(ns reload.b)\n(defn total [x] " expr ")\n"))
      call (fn [] (:value (ec.eval/eval-captured "reload.b" "(total 2)")))]
  (try
    (ec.io.files/mkdir-p dir)
    (ec.io.files/write a (doc 1))
    (ec.io.files/write b (src "(reload.a/amount x)"))
    (ec.sys/load-file a)
    (ec.sys/load-file b)
    (assert (= 3 (call)))
    (ec.eval/eval-captured "reload.a" "(reset! cache 55)")
    (assert (= 0 (:definitions (reload/reload-files! [a b]))))
    (ec.io.files/write a (doc 5))
    (ec.io.files/write b (src "(/ 15 x)"))
    (assert (= :refused (try (reload/reload-files! [a b]) :accepted (catch _ :refused))))
    (assert (= 3 (call)))
    (ec.io.files/write b (src "(inc (reload.a/amount x))"))
    (assert (= 2 (:definitions (reload/reload-files! [a b]))))
    (assert (= 8 (call)))
    (assert (= 55 (:value (ec.eval/eval-captured "reload.a" "@cache"))))
    (let [save (repl/save-def! "reload.a/amount" {:file a :code "(defn amount [x] (+ x 6))"})]
      (assert (:ok save))
      (assert (= (doc 6) (ec.io.files/read a))))
    (finally (ec.io.files/rm-rf dir))))
