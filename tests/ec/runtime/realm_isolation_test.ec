(ns test.ec.system.realm-isolation-test)

;; ============================================================================
;; Multi-Tenant Realm Isolation (RI-1..RI-5) + Bounded M:N HTTP Worker Pool
;; ============================================================================

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " expected " got " actual))))

(defn assert-true! [label cond]
  (when (not cond)
    (throw (str "FAIL " label ": expected truthy"))))

(defn assert-denied! [label thunk]
  (let [res (try
              (thunk)
              :unexpected-allow
              (catch e
                (str e)))]
    (assert-true! (str label " got: " res)
                  (and (string? res)
                       (ec.str/contains? res ":capability-denied")))))

;; 1. RI-1: Scoped ec.table/* across two realms + Ward reap_realm cleanup
(let [m-a (ec.realm/run-isolated
            {:return-meta? true}
            (fn []
              (ec.table/new :shared-sessions)
              (ec.table/put :shared-sessions :tok "secret-A")
              (ec.table/get :shared-sessions :tok)))
      rid-a (:realm-id m-a)
      m-b (ec.realm/run-isolated
            {:return-meta? true}
            (fn []
              ;; Realm B must NOT see Realm A's table before creating its own
              (let [before (ec.table/whereis :shared-sessions)]
                (ec.table/new :shared-sessions)
                (ec.table/put :shared-sessions :tok "secret-B")
                {:before before :mine (ec.table/get :shared-sessions :tok)})))
      rid-b (:realm-id m-b)]
  (assert-eq! "RI-1 realm A val" (:result m-a) "secret-A")
  (assert-eq! "RI-1 realm B isolation before create" (:before (:result m-b)) :undefined)
  (assert-eq! "RI-1 realm B val" (:mine (:result m-b)) "secret-B")
  ;; Re-enter realm A: still sees "secret-A", NOT "secret-B"
  (let [a-again (ec.realm/run-isolated {:realm-id rid-a}
                  (fn [] (ec.table/get :shared-sessions :tok)))]
    (assert-eq! "RI-1 realm A untouched by B" a-again "secret-A"))
  ;; Reap realm A -> drops realm A's table while preserving realm B's
  (ec.system.process/reap-realm rid-a)
  (let [a-after (ec.realm/run-isolated {:realm-id rid-a}
                  (fn [] (ec.table/whereis :shared-sessions)))
        b-after (ec.realm/run-isolated {:realm-id rid-b :reap? true}
                  (fn [] (ec.table/get :shared-sessions :tok)))]
    (assert-eq! "RI-1 realm A table reaped" a-after :undefined)
    (assert-eq! "RI-1 realm B table survived A reap" b-after "secret-B")))

;; 2. RI-2: Scoped ec.system.process/register & ec.pubsub/*
(let [res-a (ec.realm/run-isolated
              {:return-meta? true}
              (fn []
                (let [w (ec.system.process/spawn (fn []
                                         (receive
                                           [:ping from] (ec.system.process/send from [:pong :realm-a])
                                           (after 500 :timeout))))]
                  (ec.system.process/register :svc-router w)
                  (ec.pubsub/subscribe "orders" (ec.system.process/self))
                  (let [delivered (ec.pubsub/broadcast "orders" [:order :a])]
                    (ec.system.process/send :svc-router [:ping (ec.system.process/self)])
                    (let [pong (receive [:pong who] who (after 500 :timeout))]
                      {:delivered delivered :pong pong :subs (count (ec.pubsub/subscribers "orders"))})))))
      rid-a (:realm-id res-a)
      res-b (ec.realm/run-isolated
              {:reap? true}
              (fn []
                ;; Realm B sees neither Realm A's :svc-router nor its "orders" subscribers!
                {:whereis (ec.system.process/whereis :svc-router)
                 :subs    (count (ec.pubsub/subscribers "orders"))}))]
  (assert-eq! "RI-2 realm A registered send" (:pong (:result res-a)) :realm-a)
  (assert-eq! "RI-2 realm A pubsub delivered" (:delivered (:result res-a)) 1)
  (assert-eq! "RI-2 realm B cannot see A's registered name" (:whereis res-b) nil)
  (assert-eq! "RI-2 realm B cannot see A's pubsub subs" (:subs res-b) 0)
  (ec.system.process/reap-realm rid-a))

;; 3. RI-3: Per-realm env_overlay & virtual cwd (zero host mutation)
(let [tmp-dir (str (ec.sys/tmp-dir) "/ec_realm_iso_" (ec.sys/unique-id))]
  (ec.io.files/mkdir-p tmp-dir)
  (ec.io.files/write (str tmp-dir "/hello.txt") "from-virtual-cwd")
  (let [r1 (ec.realm/run-isolated
             {:env {"TENANT_SECRET" "alpha-only"}
              :cwd tmp-dir
              :reap? true}
             (fn []
               (ec.sys/set-env! "TENANT_MUTATED" "inside-realm")
               {:secret  (ec.sys/env "TENANT_SECRET")
                :mutated (ec.sys/env "TENANT_MUTATED")
                :cwd     (ec.sys/cwd)
                :rel     (ec.io.files/read "hello.txt")}))
        host-secret  (ec.sys/env "TENANT_SECRET")
        host-mutated (ec.sys/env "TENANT_MUTATED")]
    (assert-eq! "RI-3 realm sees env overlay" (:secret r1) "alpha-only")
    (assert-eq! "RI-3 realm sees own set-env!" (:mutated r1) "inside-realm")
    (assert-eq! "RI-3 realm virtual cwd" (:cwd r1) tmp-dir)
    (assert-eq! "RI-3 relative fs read uses virtual cwd" (:rel r1) "from-virtual-cwd")
    (assert-eq! "RI-3 host env unpolluted (overlay)" host-secret nil)
    (assert-eq! "RI-3 host env unpolluted (set-env!)" host-mutated nil))

  ;; 4. RI-5: TenantCaps fail-closed capability gates
  (ec.realm/run-isolated
    {:cwd tmp-dir
     :caps {:fs-roots [tmp-dir] :net false :cmd false :max-actors 2}
     :reap? true}
    (fn []
      ;; Allowed read inside fs-root succeeds
      (assert-eq! "RI-5 allowed fs read" (ec.io.files/read "hello.txt") "from-virtual-cwd")
      ;; Denied: absolute path outside fs-root
      (assert-denied! "RI-5 deny /etc/hostname"
                      (fn [] (ec.io.files/read "/etc/hostname")))
      ;; Denied: lexical .. traversal escape
      (assert-denied! "RI-5 deny .. traversal"
                      (fn [] (ec.io.files/read "../../../../../../etc/hostname")))
      ;; Denied: ec.sys/cmd
      (assert-denied! "RI-5 deny cmd"
                      (fn [] (ec.sys/cmd "echo" ["hi"])))
      ;; Denied: ec.http/serve! and ec.io.net/listen-tcp
      (assert-denied! "RI-5 deny http serve"
                      (fn [] (ec.http/serve! "127.0.0.1" 0 (fn [_] {:status 200 :resp-body "no"}))))
      (assert-denied! "RI-5 deny net listen"
                      (fn [] (ec.io.net/listen-tcp "127.0.0.1" 0)))
      ;; Max actors cap (current actor is 1, spawning 1 succeeds = 2, next spawn denied!)
      (let [p1 (ec.system.process/spawn (fn [] (receive [:done] :ok (after 500 :ok))))]
        (assert-denied! "RI-5 deny max-actors overflow"
                        (fn [] (ec.system.process/spawn (fn [] :never))))
        (ec.system.process/send p1 [:done]))))
  (ec.io.files/rm-rf tmp-dir))

;; 5. Bounded M:N HTTP Worker Pool verification
(let [srv  (ec.http/serve! "127.0.0.1" 0 (fn [conn] {:status 200 :resp-body (str "ok:" (:path conn))}))
      port (:port srv)
      base (str "http://127.0.0.1:" port)
      before-done (:completed (ec.http/pool-stats))]
  (loop [i 0]
    (when (< i 12)
      (let [resp (ec.http/request {:method "GET" :url (str base "/ping/" i)})]
        (assert-eq! (str "HTTP pool req " i) (:status resp) 200))
      (recur (+ i 1))))
  ;; A client can read the final response before the worker returns from its
  ;; handler and increments the completion counter.
  (let [deadline (+ (ec.core.time/mono :millisecond) 2000)
        st (loop []
             (let [stats (ec.http/pool-stats)]
               (if (or (>= (- (:completed stats) before-done) 12)
                       (>= (ec.core.time/mono :millisecond) deadline))
                 stats
                 (do (ec.system.process/sleep 1) (recur)))))]
    (ec.http/stop! (:id srv))
    (assert-true! "HTTP pool workers bounded" (and (>= (:workers st) 16) (<= (:workers st) 64)))
    (assert-true! "HTTP pool completed >= 12" (>= (- (:completed st) before-done) 12))
    (assert-eq! "HTTP pool zero rejected" (:rejected st) 0)))

(println "ALL realm_isolation_test checks passed!")
