;; ecvm/control/fleet.ec — ecvmd, the control plane.
;;
;; Owns a warm pool of standby ecvm processes (compiled, waiting), hands
;; them a snapshot to restore, and records every VM's timeline and lineage.
;; Also: templates built from Nix closures, jobs that bring a folder into a
;; VM (work run --vm), per-VM network egress through the vsock proxy, and a
;; journal of facts in ecinit's schema {:tx :ts :e :a :v}.
;; One loop thread owns all child processes and sockets; HTTP handlers only
;; read the published view and enqueue commands.
(ns ecvm.control.fleet
  (:require [clojure.string :as str]
            [ecvm.hypervisor.jail :as jail]
            [ecvm.network.proxy :as proxy]))

(def GS 29)
(def RS 30)
(def GS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 GS])))
(def RS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 RS])))

(def config (atom {}))
(def inbox (atom []))      ; commands from HTTP handlers
(def view (atom {}))       ; published fleet state for readers
(def fleet (atom {:vms {} :pool [] :seq 0 :template nil :log []}))

(defn now-us [] (quot (ec.kvm/mono-ns) 1000))

(defn log! [& xs]
  (let [line (str/join " " (map str xs))]
    (swap! fleet update :log (fn [l] (vec (take-last 200 (conj l {:t (now-us) :msg line})))))
    (println "[fleet]" line)))

;; ── Journal ─────────────────────────────────────────────────────────────

(def journal (atom {:tx 0 :facts []}))

(defn fact! [e a v]
  (let [j (swap! journal (fn [j]
                           (let [tx (inc (:tx j))
                                 f {:tx tx :ts (quot (ec.kvm/now-ns) 1000000) :e e :a a :v v}]
                             (assoc j :tx tx :last f :facts (vec (take-last 500 (conj (:facts j) f)))))))]
    (when-let [dir (:state-dir @config)]
      (try (ec.io.files/append (str dir "/journal.edn") (str (pr-str (:last j)) "\n")) (catch e nil)))
    (:last j)))

(defn next-id! []
  (let [n (:seq (swap! fleet update :seq inc))]
    (format "vm-%03d" n)))

;; ── Children ────────────────────────────────────────────────────────────

;; How to start an ecvm process: from the precompiled image when there is
;; one (~10 ms to start), else from source (compiled at every start).
(defn ecvm-argv [& args]
  (let [{:keys [ec ecvm image]} @config]
    (if image
      (into [ec "exec-image" image "(apply ecvm/-main *command-line-args*)" "--"] args)
      (into [ec "run" ecvm] args))))

(defn spawn-standby! []
  (let [[pid in out] (ec.kvm/spawn (if (:jail @config)
                                     (into jail/UNSHARE (ecvm-argv "standby" ":jail" "true" ":report" (str (boolean (:report @config)))))
                                     (ecvm-argv "standby")))
        id (next-id!)]
    (swap! fleet assoc-in [:vms id]
           {:id id :kind :vm :pid pid :in in :out out :state :warming :buf "" :output ""
            :born (now-us) :timeline []})
    id))

;; A helper process (template builder, job imager) whose GS events we handle.
(defn spawn-helper! [kind argv extra]
  (let [[pid in out] (ec.kvm/spawn argv)
        id (str (name kind) "-" (:seq (swap! fleet update :seq inc)))]
    (swap! fleet assoc-in [:vms id]
           (merge {:id id :kind kind :pid pid :in in :out out :state :running :buf "" :output ""
                   :born (now-us) :timeline [[:request (now-us)]]} extra))
    id))

(defn send! [vm text]
  (ec.kvm/write (:in vm) (ec.data.bytes/pack [:bytes text])))

(defn control! [vm line] (send! vm (str GS-STR line "\n")))

(defn update-vm! [id f & args]
  (swap! fleet (fn [st] (if (get-in st [:vms id]) (apply update-in st [:vms id] f args) st))))

(defn phase! [id label]
  (update-vm! id update :timeline conj [label (now-us)]))

;; ── Events from a child ─────────────────────────────────────────────────

(defn on-event [id ev]
  (case (:ev ev)
    :standby (do (update-vm! id assoc :state :standby)
                 (swap! fleet update :pool conj id))
    :image (when-let [f (get-in @fleet [:vms id :on-image])] (f ev))
    :restored (do (update-vm! id assoc :state :running :restore-ms (:ms ev) :marks (:marks ev))
                  (fact! id :vm/restored (:ms ev))
                  ;; The child measured its own restore; place it on our timeline.
                  (let [vm (get-in @fleet [:vms id])
                        t0 (second (first (:timeline vm)))]
                    (update-vm! id update :timeline conj [:restored (+ t0 (* 1000 (:ms ev)))])))
    :snapshot (let [waiting (get-in @fleet [:vms id :fork-waiting])]
                (update-vm! id dissoc :fork-waiting)
                (update-vm! id assoc :last-snapshot (:dir ev) :snapshot-ms (:ms ev))
                (when waiting (waiting (:dir ev) (:ms ev))))
    :stopped (do (update-vm! id assoc :state :stopped :stop-reason (:reason ev))
                 (fact! id :vm/stopped (:reason ev)))
    :jailed (update-vm! id assoc :jailed true)
    :first-result (update-vm! id assoc :vmm-result-ms (:ms ev) :vmm-result-at (now-us))
    :selftest (do (update-vm! id assoc :selftest (dissoc ev :ev))
                  (log! id "jail selftest: socket" (:socket ev) "| spawn" (:spawn ev)))
    nil))

(defn on-result [id code]
  (update-vm! id (fn [vm] (-> vm
                              (assoc :status (if (= code 0) :ok :failed) :exit code)
                              (update :timeline conj [:result (now-us)])
                              (update :runs (fnil inc 0)))))
  (fact! id :vm/result code)
  (when-let [f (get-in @fleet [:vms id :on-result])] (f code)))

;; Split a child's stdout into guest output, results (RS + code) and events
;; (GS + EDN line).
(defn consume-records [id chunk]
  (let [vm (get-in @fleet [:vms id])
        buf (str (:buf vm) chunk)]
    (loop [buf buf out ""]
      (let [gi (str/index-of buf GS-STR)
            ri (str/index-of buf RS-STR)
            nl (fn [from] (str/index-of buf "\n" from))]
        (cond
          (and gi (or (nil? ri) (< gi ri)))
          (if-let [e (nl gi)]
            (do (on-event id (read-string (subs buf (inc gi) e)))
                (recur (subs buf (inc e)) (str out (subs buf 0 gi))))
            (update-vm! id (fn [v] (-> v (assoc :buf (subs buf gi)) (update :output str out (subs buf 0 gi))))))
          ri
          (if-let [e (nl ri)]
            (do (update-vm! id update :output str out (subs buf 0 ri))
                (let [code (read-string (str/trim (subs buf (inc ri) e)))]
                  ;; the agent's READY banner shares the separator; only codes are results
                  (when (number? code) (on-result id code)))
                (recur (subs buf (inc e)) ""))
            (update-vm! id (fn [v] (-> v (assoc :buf (subs buf ri)) (update :output str out (subs buf 0 ri))))))
          :else
          (update-vm! id (fn [v] (-> v (assoc :buf "")
                                     (update :output (fn [o] (let [s (str o out buf)]
                                                               (if (and (not (:lease v)) (> (count s) 4000)) (subs s (- (count s) 4000)) s))))))))))))

(defn consume [id chunk]
  (let [vm (get-in @fleet [:vms id])]
    (if (and (:lease vm) (> (+ (count (:output vm)) (count (:buf vm)) (count chunk)) 8000000))
      (update-vm! id assoc :overflow true)
      (consume-records id chunk))))

;; ── Commands ────────────────────────────────────────────────────────────

(defn take-standby! []
  (let [st @fleet
        id (first (:pool st))]
    (when id
      (swap! fleet update :pool (fn [p] (vec (rest p))))
      id)))

;; Restore `snap` into a standby VM, then run `cmd` in it.
;; Every VM gets its own vsock CID; the proxy finds the VM (and its
;; network policy) by it.
;; A client left over from a daemon restart must not reconnect to a new
;; guest at the same predictable CID.
(def cid-seq (atom (+ 100000 (mod (ec.kvm/now-ns) 1000000000))))
(def cid->vm (atom {}))

(defn policy-of [cid]
  (let [id (get @cid->vm cid)
        vm (get-in @fleet [:vms id])]
    {:allow (or (:allow vm) (:default-allow @config) [])}))

(defn template-snap [name]
  (if name
    (get-in @fleet [:templates name :snap])
    (:template @fleet)))

(def leases (atom {}))

(defn disk-args [m]
  (apply str (map (fn [role] (when-let [p (get m role)] (str " " (name role) "=" p)))
                  [:work :profile :data :tap :mac])))

(defn launch! [snap cmd extra]
  (if-let [id (take-standby!)]
    (let [vm (get-in @fleet [:vms id])
          cid (swap! cid-seq inc)]
      (swap! cid->vm assoc cid id)
      (update-vm! id merge {:state :restoring :snap snap :cmd cmd :status :running :cid cid
                            :launched (:launch-seq (swap! fleet update :launch-seq (fnil inc 0)))
                            :timeline [[:request (now-us)]]} extra)
      (fact! id :vm/requested (if (:lease extra) {:leased true}
                                  {:snap snap :cmd cmd :cid cid :parent (:parent extra)}))
      ;; One write: the standby restores, then hands the rest to the guest.
      (reset! last-dispatch (now-us))
      (when-let [token (:lease extra)] (swap! leases assoc token id))
      (send! vm (str GS-STR "restore " snap " cid=" cid (disk-args extra) "\n" cmd "\n"))
      id)
    (do (log! "pool empty: request dropped") nil)))

(defn cmd-run [{:keys [cmd template allow]}]
  (let [id (launch! (template-snap template) cmd (cond-> {:parent nil :generation 0}
                                                    allow (assoc :allow allow)))]
    (when id (log! id "run:" cmd))
    id))

;; ── Jobs: a folder on this host, a command, a fresh VM (work run --vm) ──

(defn- close-vm-fds! [id vm]
  (when (and vm (not (:fds-closed vm)))
    (update-vm! id assoc :fds-closed true)
    (when (:in vm) (ec.kvm/close (:in vm)))
    (when (:out vm) (ec.kvm/close (:out vm)))))

(defn- kill-vm-proc! [vm]
  (when-let [pid (:pid vm)]
    (when-not (ec.kvm/kill-tree pid 9)
      (when-not (:reaped vm)
        (ec.os/kill pid 9)))))

(defn job! [jid f & args]
  (swap! fleet (fn [st] (apply update-in st [:jobs jid] f args))))

(defn cmd-job [{:keys [jid cmd tree template allow]}]
  (let [{:keys [ec ecvm state-dir]} @config
        img (str state-dir "/jobs/" jid ".erofs")]
    (swap! fleet update-in [:jobs jid] merge {:id jid :state :imaging :cmd cmd} (when-not (get-in @fleet [:jobs jid :t0]) {:t0 (now-us)}))
    (fact! jid :job/requested {:cmd cmd :tree tree})
    (let [start (fn [ev]
                  (job! jid assoc :state :starting :image-ms (:ms ev))
                  (let [wrapped (if tree (str "ecvm-work && cd /work && ( " cmd " )") cmd)
                        id (launch! (template-snap template) wrapped
                                    (cond-> {:parent nil :generation 0 :job jid}
                                      tree (assoc :work img)
                                      allow (assoc :allow allow)))]
                        (if id
                          (do (job! jid assoc :state :running :vm id)
                              (update-vm! id assoc :on-result
                                          (fn [code]
                                            (let [vm (get-in @fleet [:vms id])]
                                              (job! jid assoc :state :done :exit code :output (:output vm)
                                                    :ms (/ (- (now-us) (:t0 (get-in @fleet [:jobs jid]))) 1000.0))
                                              (fact! jid :job/done code)
                                              ;; one-shot: the VM goes away with its result
                                              (kill-vm-proc! vm)
                                              (update-vm! id assoc :state :killed)))))
                          (job! jid assoc :state :failed :error "no standby VM"))))]
      ;; a folder becomes a work disk first; a bare command starts at once
      (if tree
        (spawn-helper! :imager (ecvm-argv "image-dir" ":src" tree ":out" img) {:on-image start})
        (start {:ms 0})))))

;; ── Templates ───────────────────────────────────────────────────────────

(defn load-templates! []
  (let [dir (str (:state-dir @config) "/templates")
        [ok entries] (ec.io.files/ls-stat dir)]
    (when (= ok :ok)
      (doseq [e entries]
        (let [meta (str dir "/" (:name e) "/meta.edn")]
          (when (ec.io.files/exists? meta)
            (let [m (read-string (ec.io.files/read meta))]
              (swap! fleet assoc-in [:templates (:name m)] m))))))))

;; Build a template from Nix store paths in a child process.
(defn cmd-template-build [{:keys [name paths warm mem]}]
  (let [{:keys [ec ecvm state-dir kernel busybox ec-deps]} @config
        out (str state-dir "/templates/" name)]
    (fact! name :template/building {:paths paths})
    (log! "building template" name)
    (spawn-helper! :builder
                   (cond-> (ecvm-argv "template" ":out" out ":paths" (str/join " " paths)
                                      ":ec" ec ":ec-deps" (str/join " " ec-deps) ":kernel" kernel ":busybox" busybox)
                     warm (into [":warm" warm])
                     mem (into [":mem" (str mem)]))
                   {:template-name name
                    :fork-waiting (fn [snap ms]
                                    (let [m {:name name :snap snap :paths paths :warm warm :created (ec.kvm/now-ns)}]
                                      (ec.io.files/write (str out "/meta.edn") (pr-str m))
                                      (swap! fleet assoc-in [:templates name] m)
                                      (fact! name :template/ready snap)
                                      (log! "template" name "ready")))})))

(defn cmd-template-use [{:keys [name]}]
  (when-let [snap (template-snap name)]
    (swap! fleet assoc :template snap :template-name name)
    (fact! name :template/default true)))

(defn cmd-exec [{:keys [id cmd]}]
  (when-let [vm (get-in @fleet [:vms id])]
    (update-vm! id assoc :cmd cmd :status :running :timeline [[:request (now-us)] [:exec (now-us)]])
    (send! vm (str cmd "\n"))))

;; Snapshot a live VM, then restore that snapshot into n standby VMs.
;; `cmds` (optional) gives each child its own command.
(defn cmd-fork [{:keys [id n cmds]}]
  (when-let [vm (get-in @fleet [:vms id])]
    (let [dir (str (:state-dir @config) "/forks/" id "-" (now-us))
          t0 (now-us)]
      (log! id "fork x" n)
      (fact! id :vm/fork n)
      (update-vm! id assoc :fork-waiting
                  (fn [snap ms]
                    (let [gen (inc (or (:generation (get-in @fleet [:vms id])) 0))
                          kids (vec (keep identity
                                          (map (fn [k]
                                                 (launch! snap (nth cmds k (str "echo fork " k " of " id))
                                                          {:parent id :generation gen :fork-of id :fork-snapshot-ms ms
                                                           :fork-t0 t0}))
                                               (range n))))]
                      (update-vm! id update :children (fnil into []) kids)
                      (log! id "forked into" (count kids) "in" (format "%.1f" (/ (- (now-us) t0) 1000.0)) "ms"))))
      (control! vm (str "snapshot " dir)))))

(defn cmd-kill [{:keys [id]}]
  (when-let [vm (get-in @fleet [:vms id])]
    (kill-vm-proc! vm)
    (fact! id :vm/killed true)
    (update-vm! id assoc :state :killed)))

;; The VM becomes the template every new run starts from.
(defn cmd-keep [{:keys [id]}]
  (when-let [vm (get-in @fleet [:vms id])]
    (let [dir (str (:state-dir @config) "/kept/" id "-" (now-us))]
      (update-vm! id assoc :fork-waiting
                  (fn [snap ms]
                    (swap! fleet assoc :template snap)
                    (update-vm! id assoc :kept true)
                    (log! id "is the new template" snap)))
      (control! vm (str "snapshot " dir)))))

(defn cmd-selftest [{:keys [id]}]
  (when-let [vm (get-in @fleet [:vms id])] (control! vm "selftest")))

(defn cmd-clear [_]
  (doseq [[id vm] (:vms @fleet)]
    (when (and (not (:lease vm)) (#{:running :stopped :killed :restoring} (:state vm)))
      (when (#{:running :restoring} (:state vm)) (kill-vm-proc! vm))
      (close-vm-fds! id vm)
      (swap! fleet update :vms dissoc id))))

;; A lease is a private, renewable handle to an interactive guest. Only the
;; fleet loop changes ownership. Keep handles, commands and output out of
;; showcase views, the persisted journal and ordinary VM operations.
(def pending (atom []))
(def lease-us 90000000)

(defn leased-vm [token]
  (get-in @fleet [:vms (get @leases token)]))

(defn lease-view [token seqno]
  (if-let [vm (leased-vm token)]
    (cond
      (or (:reaped vm) (#{:killed :stopped} (:state vm))) {:state :lost}
      (:overflow vm) {:state :overflow}
      (or (= :running (:status vm)) (= seqno (:runs vm))) {:state :busy :cid (:cid vm)}
      :else (select-keys vm [:state :cid :runs :exit :output]))
    (if (some (fn [c] (= token (:token c))) @pending)
      {:state :queued}
      {:state :absent})))

(defn start-pending! []
  (loop []
    (when (and (seq @pending) (seq (:pool @fleet)))
      (let [{:keys [token snap cmd work profile until]} (first @pending)]
        (swap! pending (fn [q] (vec (rest q))))
        (when (> until (now-us))
          (launch! snap cmd {:work work :profile profile :allow []
                             :lease token :until until})))
      (recur))))

(defn lease-command! [{:keys [token action cmd seqno] :as request}]
  (let [vm (leased-vm token)
        id (:id vm)
        until (+ (now-us) lease-us)]
    (case action
      "open"
      (when (and (nil? vm) (not (some (fn [c] (= token (:token c))) @pending)))
        (swap! pending conj (assoc request :until until))
        (start-pending!))
      "exec"
      (when (and vm (= seqno (:runs vm)) (not= :running (:status vm))
                 (= :running (:state vm)) (not (:reaped vm)))
        (update-vm! id assoc :status :running :output "" :until until :timeline [])
        (send! vm (str cmd "\n")))
      "renew" (when vm (update-vm! id assoc :until until))
      "close" (do
                (swap! pending (fn [q] (vec (remove (fn [c] (= token (:token c))) q))))
                (when (and vm (not (:reaped vm))) (cmd-kill {:id id}))
                (swap! leases dissoc token))
      nil)))

(defn expire-leases! []
  (swap! pending (fn [q] (vec (filter (fn [c] (> (:until c) (now-us))) q))))
  (doseq [[id vm] (:vms @fleet)]
    (when (and (:lease vm) (not (:reaped vm)) (< (:until vm) (now-us))
               (not= :killed (:state vm)))
      (cmd-kill {:id id}))
    (when (and (:lease vm) (:reaped vm))
      (when (= id (get @leases (:lease vm))) (swap! leases dissoc (:lease vm)))
      (swap! cid->vm dissoc (:cid vm))
      (swap! fleet update :vms dissoc id))))

(defn dispatch-command [c]
  (try
    (cond
      (= :lease (:op c)) (lease-command! c)
      (get-in @fleet [:vms (:id c) :lease]) nil
      :else
      (case (:op c)
        "run" (cmd-run c)
        "exec" (cmd-exec c)
        "fork" (cmd-fork c)
        "kill" (cmd-kill c)
        "keep" (cmd-keep c)
        "clear" (cmd-clear c)
        "selftest" (cmd-selftest c)
        "job" (cmd-job c)
        "template-build" (cmd-template-build c)
        "template-use" (cmd-template-use c)
        (log! "unknown op" (:op c))))
    (catch e (log! "command failed:" (:op c) (ex-message e)))))

;; ── Loop ────────────────────────────────────────────────────────────────

(def last-dispatch (atom 0))

;; Keep supplying interactive launches even during a sustained batch.
;; Defer ordinary refills briefly to avoid perturbing restore measurements.
(defn refill-pool! []
  (when (or (seq @pending) (seq @leases) (> (- (now-us) @last-dispatch) 1500000))
    (refill-pool-now!)))

(defn refill-pool-now! []
  (let [st @fleet
        warming (count (filter (fn [[_ v]] (and (= :vm (:kind v)) (= :warming (:state v)))) (:vms st)))
        want (- (:pool-size @config) (count (:pool st)) warming)]
    (dotimes [_ (min want 4)] (spawn-standby!))))

(defn reap! []
  (doseq [[id vm] (:vms @fleet)]
    (when (and (:pid vm) (not (:reaped vm)))
      (when-let [st (ec.kvm/reap (:pid vm))]
        (update-vm! id assoc :reaped true :wait-status st
                    :state (if (#{:killed} (:state vm)) :killed (if (= :running (:state vm)) :crashed (:state vm))))
        (close-vm-fds! id vm))))
  ;; Sweep any adopted grandchildren reparented via PR_SET_CHILD_SUBREAPER.
  (ec.kvm/reap-orphans))

(defn vm-view [vm]
  (let [tl (:timeline vm)
        t0 (second (first tl))]
    (-> vm
        (select-keys [:id :state :status :cmd :exit :parent :generation :children :restore-ms :snapshot-ms
                      :kept :runs :snap :fork-snapshot-ms :stop-reason :jailed :selftest :vmm-result-ms])
        (assoc :output (let [o (:output vm "")] (if (> (count o) 1500) (subs o (- (count o) 1500)) o))
               :phases (mapv (fn [[l t]] [(name l) (/ (- t t0) 1000.0)]) tl)
               :marks (mapv (fn [[l us]] [(name l) (/ us 1000.0)]) (:marks vm))))))

(defn publish! []
  (let [st @fleet]
    (reset! view {:template (:template st)
                  :template-name (:template-name st)
                  :pool (count (:pool st))
                  :leased (count @leases)
                  :pending (count @pending)
                  :vms (->> (vals (:vms st))
                            (filter (fn [v] (and (= :vm (:kind v)) (not (:lease v)))))
                            (remove (fn [v] (#{:warming :standby} (:state v))))
                            (sort-by :launched)
                            (mapv vm-view))
                  :templates (vec (map (fn [[n m]] (select-keys m [:name :snap :paths :warm :created])) (:templates st)))
                  :builders (vec (keep (fn [[id v]] (when (= :builder (:kind v)) {:id id :name (:template-name v) :state (:state v)})) (:vms st)))
                  :jobs (vec (map (fn [[_ j]] (dissoc j :output)) (take-last 50 (sort-by (fn [[_ j]] (:t0 j)) (:jobs st)))))
                  :journal-tx (:tx @journal)
                  :log (take-last 30 (:log st))})))

(defmacro guarded [label & body]
  `(try (do ~@body) (catch e# (log! "error in" ~label (str e#)))))

(def px (atom nil))

(defn on-net-fact [cid a v]
  (let [id (get @cid->vm cid)]
    (fact! (or id (str "cid-" cid)) a v)
    (when id (update-vm! id update :net (fn [n] (vec (take-last 20 (conj (or n []) [(name a) v]))))))))

(defn pump-children! []
  (let [live (filter (fn [[_ v]] (and (:out v) (not (:reaped v)))) (:vms @fleet))
        by-fd (into {} (map (fn [[id v]] [(:out v) id]) live))
        pfds (when @px (proxy/fds @px))
        pset (set pfds)
        ready (ec.os/poll (vec (concat (keys by-fd) pfds)) 2)]
    (doseq [fd ready]
      (if (contains? pset fd)
        (swap! px (fn [p] (proxy/on-readable p fd policy-of on-net-fact)))
        (let [b (ec.kvm/read-nb fd 65536)]
          (when (and (not= b :eof) (pos? (count b)))
            (consume (get by-fd fd) (ec.data.bytes/to-string b))))))))

(def last-publish (atom 0))
(def last-housekeeping (atom 0))

(defn step! []
  (guarded "commands" (let [cmds (first (reset-vals! inbox []))]
                        (doseq [c cmds] (dispatch-command c))))
  (guarded "children" (pump-children!) (start-pending!))
  (when (> (- (now-us) @last-housekeeping) 100000)
    (reset! last-housekeeping (now-us))
    (guarded "reap" (reap!) (expire-leases!))
    (guarded "pool" (refill-pool!)))
  (when (> (- (now-us) @last-publish) 50000)
    (reset! last-publish (now-us))
    (guarded "publish" (publish!))))

(defn start! [opts]
  (reset! config opts)
  ;; Become a subreaper so orphaned grandchildren are reparented here and reaped.
  (ec.os/subreaper!)
  (doseq [d ["forks" "kept" "jobs" "templates"]] (ec.io.files/mkdir-p (str (:state-dir opts) "/" d)))
  (load-templates!)
  (swap! fleet assoc :template (or (template-snap (:template-name opts)) (:template opts))
         :template-name (:template-name opts))
  (try (reset! px (proxy/start)) (catch e (log! "vsock proxy unavailable:" (ex-message e))))
  (fact! "ecvmd" :plane/started {:pool (:pool-size opts) :template (:template @fleet)})
  (log! "ecvmd up; template" (:template @fleet) "pool" (:pool-size opts) "templates" (count (:templates @fleet)))
  (loop [] (step!) (recur)))
