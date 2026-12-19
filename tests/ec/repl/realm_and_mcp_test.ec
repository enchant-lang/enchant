(ns test.ec.repl.realm-and-mcp-test
  (:require [dev.mcp.instructions :as instr]
            [dev.mcp.server :as mcp]
            [dev.realm.host :as realm-host]))

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL [" label "]: expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true! [label cond]
  (when-not cond
    (throw (str "FAIL [" label "]: expected truthy, got " (pr-str cond)))))

;; ── 1. Living Project Realm Host (`dev.realm.host`) + Unix Socket RPC ────────

;; Keep realm startup and journal recovery independent of other test workers.
(def project-root (str (ec.sys/tmp-dir) "/ec_realm_project_" (ec.sys/pid) "_" (ec.sys/unique-id)))
(ec.io.files/mkdir-p project-root)
(ec.io.files/write (str project-root "/env.ec") "{:paths []}")
(let [realm     (realm-host/boot-project-realm! project-root)
      sock-path (str "/tmp/ec_realm_host_test_" (ec.sys/unique-id) ".sock")
      srv-pid   (ec.system.process/spawn (fn [] (realm-host/serve-unix! realm sock-path)))]
  ;; Wait briefly for socket bind
  (loop [i 0]
    (when (and (< i 50) (not (ec.io.files/exists? sock-path)))
      (ec.system.process/sleep 10)
      (recur (+ i 1))))
  (assert-true! "unix socket created" (ec.io.files/exists? sock-path))
  (try
    (let [st (realm-host/rpc-unix sock-path {"op" "status"})]
      (assert-eq! "realm status ok" (get st "ok") true)
      (assert-true! "realm loaded namespaces > 0" (> (get st "namespaces") 0)))
    (let [r1 (realm-host/rpc-unix sock-path {"op" "eval" "code" "(def realm-val 41) (+ realm-val 1)"})
          r2 (realm-host/rpc-unix sock-path {"op" "eval" "code" "(* realm-val 2)"})]
      (assert-eq! "eval 1 persisted state" (get r1 "value") "42")
      (assert-eq! "eval 2 reads persisted realm-val" (get r2 "value") "82"))
    (let [fk (realm-host/rpc-unix sock-path {"op" "fork" "code" "(def secret-in-fork 7) (+ secret-in-fork 3)"})]
      (assert-eq! "fork ok" (get fk "ok") true)
      (assert-eq! "fork value" (get (get fk "result") "value") 10))
    (finally
      (try (realm-host/rpc-unix sock-path {"op" "stop"}) (catch _ nil))
      (ec.system.process/sleep 20)
      (when (ec.io.files/exists? sock-path) (ec.io.files/rm sock-path)))))

;; ── 2. Pure-Enchant Stateful MCP Server (`dev.mcp.server`) ───────────────────

(defn call-mcp [srv req-map]
  (let [raw (mcp/handle-jsonrpc! srv (ec.data.json/encode req-map))]
    (when raw (ec.data.json/decode raw))))

(defn call-mcp-tool [srv id tool-name args]
  (let [resp (call-mcp srv {"jsonrpc" "2.0"
                            "id"      id
                            "method"  "tools/call"
                            "params"  {"name" tool-name "arguments" args}})
        text (get (first (get (get resp "result") "content")) "text")]
    (ec.data.json/decode text)))

(let [srv (mcp/new-server project-root {:socket "/tmp/nonexistent-ec-realm.sock"})]
  ;; 2a. initialize returns REPL-first instructions automatically!
  (let [init-r (call-mcp srv {"jsonrpc" "2.0"
                              "id"      1
                              "method"  "initialize"
                              "params"  {"protocolVersion" "2024-11-05"}})
        res    (get init-r "result")]
    (assert-true! "initialize includes instructions"
                  (ec.str/contains? (get res "instructions") "enchant_repl_eval"))
    (assert-true! "instructions mention CL/Smalltalk restarts"
                  (ec.str/contains? (get res "instructions") "implement-and-retry")))

  ;; 2b. Notification returns nil (JSON-RPC 2.0 compliance)
  (assert-eq! "notification returns nil"
              (mcp/handle-jsonrpc! srv "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
              nil)

  ;; 2c. tools/list exposes all stateful REPL + Smalltalk + proof tools
  (let [tl    (call-mcp srv {"jsonrpc" "2.0" "id" 2 "method" "tools/list"})
        names (mapv (fn [t] (get t "name")) (get (get tl "result") "tools"))]
    (assert-true! "has enchant_memory" (boolean (some (fn [n] (= n "enchant_memory")) names)))
    (let [snapshot (call-mcp-tool srv 101 "enchant_memory" {})]
      (assert-eq! "process scope" (get snapshot "scope") "process")
      (assert-eq! "memory PID" (get snapshot "pid") (ec.sys/pid))
      (assert-true! "reports reclamation" (number? (get-in snapshot ["counters" "atom-reclaimed"]))))
    (assert-true! "has enchant_repl_eval" (boolean (some (fn [n] (= n "enchant_repl_eval")) names)))
    (assert-true! "has enchant_repl_debug" (boolean (some (fn [n] (= n "enchant_repl_debug")) names)))
    (assert-true! "has enchant_repl_discover" (boolean (some (fn [n] (= n "enchant_repl_discover")) names)))
    (assert-true! "has enchant_repl_inspect" (boolean (some (fn [n] (= n "enchant_repl_inspect")) names)))
    (assert-true! "has enchant_repl_commit_def" (boolean (some (fn [n] (= n "enchant_repl_commit_def")) names)))
    (assert-true! "has enchant_repl_fork" (boolean (some (fn [n] (= n "enchant_repl_fork")) names))))

  ;; 2d. Stateful eval -> suspend on missing fn -> implement-and-retry -> resume in place!
  (let [ev1 (call-mcp-tool srv 3 "enchant_repl_eval"
                           {"code" "(defn mcp-flow [n] (+ 1 (mcp-missing-step n))) (mcp-flow 9)"})]
    (assert-eq! "mcp eval suspended" (get ev1 "status") "suspended")
    (let [did  (get ev1 "debug_id")
          f    (first (filter (fn [x] (= (get x "fn") "mcp-flow")) (get ev1 "frames")))
          fid  (get f "id")
          prb  (call-mcp-tool srv 4 "enchant_repl_debug"
                              {"debug_id" did "action" "eval-in-frame" "frame_id" fid "code" "(* n 10)"})
          done (call-mcp-tool srv 5 "enchant_repl_debug"
                              {"debug_id" did
                               "action"   "restart"
                               "restart"  "implement-and-retry"
                               "code"     "(defn mcp-missing-step [k] (* k 2))"})]
      (assert-eq! "mcp eval-in-frame sees n=9" (get prb "value") 90)
      (assert-eq! "mcp resumed ok" (get done "ok") true)
      (assert-eq! "mcp-flow(9) = 1 + 18 = 19" (get done "value") "19")))

  ;; 2e. Smalltalk discoverability over MCP (`find-fn`, `browse`, `dirty`) + Moldable Inspector
  (let [ff  (call-mcp-tool srv 6 "enchant_repl_discover"
                           {"kind" "find-fn" "args" [9] "expected" 19 "namespaces" ["user"]})
        drt (call-mcp-tool srv 7 "enchant_repl_discover" {"kind" "dirty" "target" "user"})
        ins (call-mcp-tool srv 8 "enchant_repl_inspect" {"target" "{:a [10 20 30]}" "path" ["a" 2]})]
    (assert-true! "mcp find-fn finds mcp-flow by example"
                  (boolean (some (fn [m] (= m "user/mcp-flow")) (get (get ff "result") "matches"))))
    (assert-true! "mcp dirty tracks unsaved REPL defs"
                  (> (count (get (get drt "result") "vars")) 0))
    (assert-eq! "mcp inspect drills into live value" (get ins "ok") true))

  ;; 2f. Single-source markdown instructions render cleanly
  (assert-true! "markdown instructions non-empty"
                (ec.str/contains? (instr/render-markdown-section) "Living Project Realm REPL"))

  ;; 2g. enchant_ask mode="modules" honors `ns`, mode="dir" lists native runtime builtins
  (let [m-resp (call-mcp-tool srv 901 "enchant_ask" {"mode" "modules" "ns" "ui.render" "tree" true})
        d-resp (call-mcp-tool srv 902 "enchant_ask" {"mode" "dir" "ns" "ec.io.crypto"})]
    (assert-eq! "enchant_ask modules honors ns parameter" (get m-resp "prefix") "ui.render")
    (assert-true! "enchant_ask dir lists native ec.io.crypto builtins" (>= (get d-resp "count") 5))))

(ec.io.files/rm-rf project-root)

(println "ALL SLICE 3 REALM HOST & PURE-ENCHANT MCP TESTS PASSED!")
