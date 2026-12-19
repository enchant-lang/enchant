;; rig — The only impure part: one owner fiber performs the orders `step`
;; gives and turns what happens into events.
;;
;; The owner is the single writer of the database and the only holder of
;; process handles. Everything else talks to it by message. Kinds:
;;   :proc   an OS process tree (clone-exec + pidfd), killed as a whole through
;;           its own cgroup when one can be made, else through its process group
;;   :podman a Podman OCI container compiled via `rig.podman/run-argv` and
;;           supervised through its process tree with generation-scoped labels
;;   :value  a fiber that owns an instance built by a function named in the
;;           spec; other components get its address, never the instance

(ns ^:native rig
  "Live driver: owner fiber, Datom-backed world, process trees, Podman containers, component fibers."
  (:require [clojure.string :as str]
            [datom]
            [rig.core :as c]
            [rig.podman :as podman]
            [rig.store :as store]))

(def ^:private SIGKILL 9)
(def ^:private SIGTERM 15)
(def KILL-MS 2000)

(defn- now-ms [] (ec.core.time/system-time :millisecond))
(defn- self [] (ec.system.process/self))
(defn- tell [pid msg] (ec.system.process/send pid msg))

;; ── Process trees ────────────────────────────────────────────────────────────

(defn own-cgroup
  "The cgroup this OS process runs in, when it can hold children of its own."
  []
  (try
    (let [line (str/trim (ec.io.files/read "/proc/self/cgroup"))
          dir (str "/sys/fs/cgroup" (second (str/split line #"::")))]
      (when (ec.io.files/exists? (str dir "/cgroup.procs")) dir))
    (catch _ nil)))

(defn- make-cgroup [root token k gen spec]
  (when root
    (try
      (let [dir (str root "/rig-" token "-" (str/replace (pr-str k) #"[^A-Za-z0-9_.-]" "_") "-" gen)]
        (ec.io.files/mkdir-p dir)
        (when (ec.io.files/exists? (str dir "/cgroup.kill"))
          (let [limit (:memory spec)
                file (str dir "/memory.max")
                limited? (and limit (ec.io.files/exists? file)
                              (try (ec.io.files/write file (str limit)) true (catch _ false)))]
            {:dir dir :memory (cond (nil? limit) :none limited? :enforced :else :not-available)})))
      (catch _ nil))))

(defn- signal-tree! [l sig]
  (try
    (cond
      (and (:cg l) (= sig SIGKILL)) (ec.io.files/write (str (:dir (:cg l)) "/cgroup.kill") "1")
      (:cg l) (doseq [p (str/split (str/trim (ec.io.files/read (str (:dir (:cg l)) "/cgroup.procs"))) #"\s+")]
                (when-let [n (podman/parse-int p)] (try (ec.os/kill n sig) (catch _ nil))))
      :else (ec.os/kill (- (:pid l)) sig))
    (catch _ nil)))

(defn- bury! [l]
  ;; the leader is gone: nothing of its tree may outlive it
  (signal-tree! l SIGKILL)
  (when (and (= :podman (:kind l)) (:container-name l) (not (seq (:argv (:spec l)))))
    (let [rm-cmd (podman/stop-argv (:spec l) (:container-name l) true)]
      (try (ec.sys/cmd (first rm-cmd) (vec (rest rm-cmd)) {}) (catch _ nil))))
  (try (ec.os/waitid (:pid l)) (catch _ nil))
  (try (ec.os/close-fd (:pidfd l)) (catch _ nil))
  (when (:cg l)
    (loop [n 0]
      (let [gone? (try (= 0 (second (ec.sys/cmd "rmdir" [(:dir (:cg l))] {}))) (catch _ true))]
        (when (and (not gone?) (< n 20))
          (ec.system.process/sleep 10)
          (recur (inc n)))))))

;; ── Component fibers ─────────────────────────────────────────────────────────

(defn- component-fiber
  "Body of the fiber that owns one :value component."
  [owner k gen spec inputs]
  (fn []
    (let [cfg (dissoc spec :hash :kind :needs :start :stop :handle :start-ms :stop-ms)
          built (try {:instance ((eval (:start spec)) cfg inputs)}
                     (catch e {:error (str e)}))]
      (if (:error built)
        (tell owner [:rig/event {:ev :start-failed :key k :gen gen :error (:error built)}])
        (let [inst (:instance built)]
          (tell owner [:rig/event {:ev :started :key k :gen gen}])
          (loop []
            (receive
              [:rig/ask from r msg]
              (do (tell from [:rig/answer r (if (:handle spec) ((eval (:handle spec)) inst msg) inst)])
                  (recur))
              [:rig/stop]
              (do (when (:stop spec) ((eval (:stop spec)) inst))
                  (tell owner [:rig/event {:ev :stopped :key k :gen gen}])))))))))

(defn ask
  "Send `msg` to the component behind `address` and return its answer.
   Throws when the component is gone or does not answer in `timeout-ms`."
  ([address msg] (ask address msg 2000))
  ([address msg timeout-ms]
   (let [pid (:rig/fiber address)
         r (ec.system.process/make-ref)
         m (ec.system.process/monitor pid)]
     (tell pid [:rig/ask (self) r msg])
     (let [out (receive
                 [:rig/answer got v] :when (= got r) {:ok v}
                 [:DOWN got _ _ reason] :when (= got m) {:gone reason}
                 (after timeout-ms {:gone :timeout}))]
       (ec.system.process/demonitor m)
       (if (contains? out :ok)
         (:ok out)
         (throw (ex-info "component did not answer" {:key (:rig/key address) :reason (:gone out)})))))))

;; ── The owner ────────────────────────────────────────────────────────────────

(defn- push! [st ev] (swap! st update :queue conj (assoc ev :now (now-ms))))

(defn- address-of [st k]
  (let [l (get (:live @st) k)]
    (cond
      (:fiber l) {:rig/key k :rig/gen (:gen l) :rig/fiber (:fiber l)}
      (:pid l) (cond-> {:rig/key k :rig/gen (:gen l) :pid (:pid l)}
                 (:container-name l) (assoc :container-name (:container-name l) :kind :podman))
      :else nil)))

(defn- start! [st a]
  (let [k (:key a) gen (:gen a) spec (:spec a)]
    (if (<= gen (get (:dead @st) k 0))
      ;; told to stop this generation before its start arrived: never start it
      (push! st {:ev :stopped :key k :gen gen})
      (try
        (cond
          (= :proc (:kind spec))
          (let [cg (make-cgroup (:cgroup-root @st) (:token @st) k gen spec)
                r (ec.os/clone-exec (cond-> {:argv (:argv spec)
                                             :env (merge {"PATH" (or (ec.sys/env "PATH") "/usr/bin:/bin")} (:env spec))
                                             :stdio :null}
                                      cg (assoc :cgroup (:dir cg))
                                      (not cg) (assoc :setsid true)))]
            (swap! st assoc-in [:live k] {:pid (:pid r) :pidfd (:pidfd r) :gen gen :cg cg})
            (push! st {:ev :started :key k :gen gen
                       :info {:pid (:pid r) :tree (if cg :cgroup :process-group) :memory (or (:memory cg) :none)}}))

          (= :podman (:kind spec))
          (let [cg (make-cgroup (:cgroup-root @st) (:token @st) k gen spec)
                cname (or (:container-name spec) (podman/managed-container-name (:token @st) k gen))
                argv (podman/run-argv (:token @st) k gen spec)
                r (ec.os/clone-exec (cond-> {:argv argv
                                             :env (merge {"PATH" (or (ec.sys/env "PATH") "/usr/bin:/bin")} (:env spec))
                                             :stdio :null}
                                      cg (assoc :cgroup (:dir cg))
                                      (not cg) (assoc :setsid true)))]
            (swap! st assoc-in [:live k] {:pid (:pid r) :pidfd (:pidfd r) :gen gen :cg cg
                                          :kind :podman :container-name cname :spec spec})
            (push! st {:ev :started :key k :gen gen
                       :info {:pid (:pid r) :kind :podman :container-name cname :image (:image spec)
                              :argv argv :tree (if cg :cgroup :process-group)
                              :memory (or (:memory cg) :none)}}))

          :else
          (let [inputs (reduce (fn [m n] (assoc m n (address-of st n))) {} (:needs a))
                fiber (spawn (component-fiber (self) k gen spec inputs))
                m (ec.system.process/monitor fiber)]
            (swap! st assoc-in [:live k] {:fiber fiber :mref m :gen gen})))
        (catch e
          (push! st {:ev :start-failed :key k :gen gen :error (str e)}))))))

(defn- stop! [st a]
  (let [k (:key a) gen (:gen a)
        held (get (:live @st) k)
        l (when (= gen (:gen held)) held)]
    (swap! st update-in [:dead k] (fn [g] (max gen (or g 0))))
    (cond
      ;; an order applies only to the generation it names
      (nil? l) (push! st {:ev :stopped :key k :gen gen})
      (:pidfd l) (if (:force a)
                   (signal-tree! l SIGKILL)
                   (do (signal-tree! l SIGTERM)
                       (swap! st assoc-in [:live k :kill-at] (+ (now-ms) KILL-MS))))
      (:force a) (do (ec.system.process/demonitor (:mref l))
                     (ec.system.process/exit (:fiber l) :kill)
                     (swap! st update :live dissoc k)
                     (push! st {:ev :stopped :key k :gen gen}))
      :else (tell (:fiber l) [:rig/stop]))))

(defn- drain!
  "Feed queued events through `step` until nothing is left to do right now."
  [st]
  (loop [n 0]
    (let [q (:queue @st)]
      (when (and (seq q) (< n 10000))
        (swap! st assoc :queue (subvec q 1))
        (let [w (:world @st)
              r (c/step w (first q))]
          (store/record! (:conn @st) (:is w) (:is (:world r)))
          (swap! st assoc :world (:world r))
          (doseq [a (:do r)]
            (case (:do a)
              :start (start! st a)
              :stop (stop! st a)
              :wake (swap! st assoc :wake (:at a))
              nil)))
        (recur (inc n))))))

(defn- watch-processes! [st]
  (let [procs (filterv (fn [e] (:pidfd (val e))) (:live @st))
        ready (set (ec.os/poll (mapv (fn [e] (:pidfd (val e))) procs) 0))
        now (now-ms)]
    (doseq [e procs]
      (let [k (key e) l (val e)]
        (cond
          (contains? ready (:pidfd l))
          (do (bury! l)
              (swap! st update :live dissoc k)
              (push! st {:ev :exited :key k :gen (:gen l) :error :exited}))
          (and (:kill-at l) (>= now (:kill-at l)))
          (do (signal-tree! l SIGKILL)
              (swap! st update-in [:live k] dissoc :kill-at)))))))

(defn- fiber-down! [st mref reason]
  (when-let [k (first (filter (fn [k] (= mref (:mref (get (:live @st) k)))) (keys (:live @st))))]
    (let [l (get (:live @st) k)]
      (swap! st update :live dissoc k)
      (push! st {:ev :exited :key k :gen (:gen l) :error (str reason)}))))

(defn- fiber-event! [st ev]
  ;; a component fiber that reports it has stopped no longer holds anything
  (when (and (= :stopped (:ev ev)) (= (:gen ev) (:gen (get (:live @st) (:key ev)))))
    (ec.system.process/demonitor (:mref (get (:live @st) (:key ev))))
    (swap! st update :live dissoc (:key ev)))
  (push! st ev))

(defn- answer-waiters! [st]
  (let [w (:world @st) now (now-ms)]
    (swap! st update :waiters
           (fn [ws]
             (filterv (fn [x]
                        (let [done? ((:done? x) w (:live @st))]
                          (if (or done? (>= now (:until x)))
                            (do (tell (:from x) [:rig/reply (:ref x) (boolean done?)]) false)
                            true)))
                      ws)))))

(defn- serve! [st from r op args]
  (let [reply (fn [v] (tell from [:rig/reply r v]))
        conn (:conn @st)]
    (try
      (case op
        :apply (let [want (c/normalize (first args))
                     tx (store/commit-want! conn want (:limits @st))]
                 (push! st {:ev :want :want want})
                 (reply tx))
        :plan (let [want (c/normalize (first args))
                    p (store/preview conn want (:limits @st))]
                (reply (if (seq (:problems p))
                         {:refused (:problems p)}
                         {:actions (c/plan (assoc (:world @st) :now (now-ms)) want)})))
        :status (let [w (if (first args)
                          (store/world (datom/as-of (datom/db conn) (first args)))
                          (:world @st))]
                  (reply (reduce (fn [m k] (assoc m k (get-in w [:is k :status]))) {} (keys (:is w)))))
        :why (reply (c/why (:world @st) (first args)))
        :info (reply (get-in (:world @st) [:is (first args) :info]))
        :address (reply (address-of st (first args)))
        :db (reply (datom/db conn))
        :census (do (push! st {:ev :census
                               :running (reduce (fn [m k] (assoc m k (:gen (get (:live @st) k)))) {} (keys (:live @st)))})
                    (reply :ok))
        :resume (do
                  ;; this OS process holds nothing of what the database believes is running
                  (doseq [k (keys (:is (:world @st)))]
                    (let [is (get-in (:world @st) [:is k])]
                      (when (and (contains? #{:up :starting :stopping} (:status is))
                                 (not (contains? (:live @st) k)))
                        (push! st {:ev :exited :key k :gen (:gen is) :error :supervisor-restarted}))))
                  (push! st {:ev :tick})
                  (reply :ok))
        :await (swap! st update :waiters conj
                      {:from from :ref r :until (+ (now-ms) (first args))
                       :done? (fn [w live] (and (empty? (:queue @st)) (c/settled? w)))})
        :abandon (do
                   ;; die as a crashed supervisor would: children gone, desired state untouched
                   (doseq [k (keys (:live @st))]
                     (let [l (get (:live @st) k)]
                       (if (:pidfd l) (bury! l) (ec.system.process/exit (:fiber l) :kill))))
                   (datom/close! conn)
                   (swap! st assoc :halted true)
                   (reply :ok))
        :close (do (store/commit-want! conn {} (:limits @st))
                   (push! st {:ev :want :want {}})
                   (swap! st assoc :closing {:from from :ref r :until (+ (now-ms) 15000)}))
        (reply {:rig/error (str "unknown request " op)}))
      (catch e
        (reply {:rig/error (ex-message e) :rig/data (ex-data e)})))))

(defn- owner-loop [st]
  (loop []
    (let [wake (:wake @st)
          nap (if wake (max 0 (min 20 (- wake (now-ms)))) 20)]
      (receive
        [:rig/call from r op args] (serve! st from r op args)
        [:rig/event ev] (fiber-event! st ev)
        [:DOWN m _ _ reason] (fiber-down! st m reason)
        (after nap nil))
      (watch-processes! st)
      (when (and (:wake @st) (>= (now-ms) (:wake @st)))
        (swap! st assoc :wake nil)
        (push! st {:ev :tick}))
      (drain! st)
      (answer-waiters! st)
      (let [closing (:closing @st)]
        (cond
          (:halted @st) :halted
          (and closing (or (and (empty? (:live @st)) (empty? (:is (:world @st))))
                             (>= (now-ms) (:until closing))))
          (do
            ;; whatever did not stop in time is killed outright
            (doseq [k (keys (:live @st))]
              (let [l (get (:live @st) k)]
                (if (:pidfd l) (bury! l) (ec.system.process/exit (:fiber l) :kill))))
            (datom/close! (:conn @st))
            (tell (:from closing) [:rig/reply (:ref closing) :ok]))
          :else (recur))))))

;; ── What callers use ─────────────────────────────────────────────────────────

(defn- call
  ([h op args] (call h op args 10000))
  ([h op args timeout-ms]
   (let [r (ec.system.process/make-ref)]
     (tell (:owner h) [:rig/call (self) r op args])
     (let [v (receive
               [:rig/reply got v] :when (= got r) v
               (after timeout-ms {:rig/error "the owner did not answer"}))]
       (if (and (map? v) (contains? v :rig/error))
         (throw (ex-info (:rig/error v) (or (:rig/data v) {})))
         v)))))

(defn open
  "Start a system owner. opts:
     :dir path           durable database (else in memory)
     :limits {:memory n} budget a blueprint must fit
     :cgroup-root path   where to make one cgroup per process (default: this
                         process's own cgroup when usable; false for none)"
  ([] (open {}))
  ([opts]
   (let [conn (if (:dir opts) (store/open (:dir opts)) (store/open))
         root (cond (false? (:cgroup-root opts)) nil
                    (:cgroup-root opts) (:cgroup-root opts)
                    :else (own-cgroup))
         st (atom {:conn conn
                   :limits (or (:limits opts) {})
                   :cgroup-root root
                   ;; two systems in one OS process must not share cgroup names
                   :token (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 4))
                   :world (assoc (store/world (datom/db conn)) :now (now-ms))
                   :live {} :dead {} :queue [] :wake nil :waiters [] :closing nil})]
     {:owner (spawn (fn [] (owner-loop st)))})))

(defn apply!
  "Commit `blueprint` as the desired state. Refused (throws, with :problems)
   if it breaks a rule. Returns the transaction id; reconciling goes on in
   the background, see `await`."
  [h blueprint]
  (call h :apply [blueprint]))

(defn plan
  "What applying `blueprint` would do, or why it would be refused. Nothing moves."
  [h blueprint]
  (call h :plan [blueprint]))

(defn await
  "Wait up to `ms` for the system to be at rest as wanted. True if it is."
  [h ms]
  (call h :await [ms] (+ ms 5000)))

(defn status
  "{k status} now, or as of transaction `t`."
  ([h] (call h :status [nil]))
  ([h t] (call h :status [t])))

(defn why "Root causes keeping `k` from being up." [h k] (call h :why [k]))
(defn info "What the machine reported when `k` started (pid, tree, memory)." [h k] (call h :info [k]))
(defn address "The address of running component `k`, for `ask`." [h k] (call h :address [k]))
(defn db "The current database value, for queries." [h] (call h :db []))
(defn census! "Compare belief with what this owner actually holds." [h] (call h :census []))
(defn resume! "After reopening a durable system in a new OS process: bring it back." [h] (call h :resume []))

(defn abandon!
  "Die as a crashed supervisor would: everything it held is killed, the
   database is released, and the desired state is left as it was."
  [h]
  (call h :abandon []))

(defn close!
  "Stop everything, leaves first, and release the database."
  [h]
  (call h :close [] 20000))
