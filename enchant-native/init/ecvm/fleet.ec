;; ecvm/fleet.ec — the sandbox controller behind the showcase.
;;
;; Owns a warm pool of standby ecvm processes (compiled, waiting), hands
;; them a snapshot to restore, and records every VM's timeline and lineage.
;; One loop thread owns all child processes; HTTP handlers only read the
;; published view and enqueue commands.
(ns ecvm.fleet
  (:require [clojure.string :as str]
            [ecvm.jail :as jail]))

(def GS 29)
(def RS 30)
(def GS-STR (ec.bytes/to-string (ec.bytes/pack [:u8 GS])))
(def RS-STR (ec.bytes/to-string (ec.bytes/pack [:u8 RS])))

(def config (atom {}))
(def inbox (atom []))      ; commands from HTTP handlers
(def view (atom {}))       ; published fleet state for readers
(def fleet (atom {:vms {} :pool [] :seq 0 :template nil :log []}))

(defn now-us [] (quot (ec.kvm/mono-ns) 1000))

(defn log! [& xs]
  (let [line (str/join " " (map str xs))]
    (swap! fleet update :log (fn [l] (vec (take-last 200 (conj l {:t (now-us) :msg line})))))
    (println "[fleet]" line)))

(defn next-id! []
  (let [n (:seq (swap! fleet update :seq inc))]
    (format "vm-%03d" n)))

;; ── Children ────────────────────────────────────────────────────────────

(defn spawn-standby! []
  (let [{:keys [ec ecvm]} @config
        [pid in out] (ec.kvm/spawn (if (:jail @config)
                                     (into jail/UNSHARE [ec "run" ecvm "standby" ":jail" "true" ":report" (str (boolean (:report @config)))])
                                     [ec "run" ecvm "standby"]))
        id (next-id!)]
    (swap! fleet assoc-in [:vms id]
           {:id id :pid pid :in in :out out :state :warming :buf "" :output ""
            :born (now-us) :timeline []})
    id))

(defn send! [vm text]
  (ec.kvm/write (:in vm) (ec.bytes/pack [:bytes text])))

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
    :restored (do (update-vm! id assoc :state :running :restore-ms (:ms ev) :marks (:marks ev))
                  ;; The child measured its own restore; place it on our timeline.
                  (let [vm (get-in @fleet [:vms id])
                        t0 (second (first (:timeline vm)))]
                    (update-vm! id update :timeline conj [:restored (+ t0 (* 1000 (:ms ev)))])))
    :snapshot (let [waiting (get-in @fleet [:vms id :fork-waiting])]
                (update-vm! id dissoc :fork-waiting)
                (update-vm! id assoc :last-snapshot (:dir ev) :snapshot-ms (:ms ev))
                (when waiting (waiting (:dir ev) (:ms ev))))
    :stopped (update-vm! id assoc :state :stopped :stop-reason (:reason ev))
    :jailed (update-vm! id assoc :jailed true)
    :first-result (update-vm! id assoc :vmm-result-ms (:ms ev) :vmm-result-at (now-us))
    :selftest (do (update-vm! id assoc :selftest (dissoc ev :ev))
                  (log! id "jail selftest: socket" (:socket ev) "| spawn" (:spawn ev)))
    nil))

(defn on-result [id code]
  (update-vm! id (fn [vm] (-> vm
                              (assoc :status (if (= code 0) :ok :failed) :exit code)
                              (update :timeline conj [:result (now-us)])
                              (update :runs (fnil inc 0))))))

;; Split a child's stdout into guest output, results (RS + code) and events
;; (GS + EDN line).
(defn consume [id chunk]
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
                (on-result id (read-string (str/trim (subs buf (inc ri) e))))
                (recur (subs buf (inc e)) ""))
            (update-vm! id (fn [v] (-> v (assoc :buf (subs buf ri)) (update :output str out (subs buf 0 ri))))))
          :else
          (update-vm! id (fn [v] (-> v (assoc :buf "")
                                     (update :output (fn [o] (let [s (str o out buf)]
                                                               (if (> (count s) 4000) (subs s (- (count s) 4000)) s))))))))))))

;; ── Commands ────────────────────────────────────────────────────────────

(defn take-standby! []
  (let [st @fleet
        id (first (:pool st))]
    (when id
      (swap! fleet update :pool (fn [p] (vec (rest p))))
      id)))

;; Restore `snap` into a standby VM, then run `cmd` in it.
(defn launch! [snap cmd extra]
  (if-let [id (take-standby!)]
    (let [vm (get-in @fleet [:vms id])]
      (update-vm! id merge {:state :restoring :snap snap :cmd cmd :status :running
                            :launched (:launch-seq (swap! fleet update :launch-seq (fnil inc 0)))
                            :timeline [[:request (now-us)]]} extra)
      ;; One write: the standby restores, then hands the rest to the guest.
      (reset! last-dispatch (now-us))
      (send! vm (str GS-STR "restore " snap "\n" cmd "\n"))
      id)
    (do (log! "pool empty: request dropped") nil)))

(defn cmd-run [{:keys [cmd]}]
  (let [id (launch! (:template @fleet) cmd {:parent nil :generation 0})]
    (when id (log! id "run:" cmd))
    id))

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
    (ec.os/kill (:pid vm) 9)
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
    (when (#{:running :stopped :killed :restoring} (:state vm))
      (when (= :running (:state vm)) (ec.os/kill (:pid vm) 9))
      (swap! fleet update :vms dissoc id))))

(defn dispatch-command [c]
  (try
    (case (:op c)
      "run" (cmd-run c)
      "exec" (cmd-exec c)
      "fork" (cmd-fork c)
      "kill" (cmd-kill c)
      "keep" (cmd-keep c)
      "clear" (cmd-clear c)
      "selftest" (cmd-selftest c)
      (log! "unknown op" (:op c)))
    (catch e (log! "command failed:" (:op c) (ex-message e)))))

;; ── Loop ────────────────────────────────────────────────────────────────

(def last-dispatch (atom 0))

;; Spawning a standby costs a process start and a compile. Never do it while
;; VMs are being restored: hold refills for 1.5 s after any dispatch.
(defn refill-pool! []
  (when (> (- (now-us) @last-dispatch) 1500000)
    (refill-pool-now!)))

(defn refill-pool-now! []
  (let [st @fleet
        warming (count (filter (fn [[_ v]] (= :warming (:state v))) (:vms st)))
        want (- (:pool-size @config) (count (:pool st)) warming)]
    (dotimes [_ (min want 4)] (spawn-standby!))))

(defn reap! []
  (doseq [[id vm] (:vms @fleet)]
    (when (and (:pid vm) (not (:reaped vm)))
      (when-let [st (ec.kvm/reap (:pid vm))]
        (update-vm! id assoc :reaped true :wait-status st
                    :state (if (#{:killed} (:state vm)) :killed (if (= :running (:state vm)) :crashed (:state vm))))
        (ec.kvm/close (:in vm))
        (ec.kvm/close (:out vm))))))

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
                  :pool (count (:pool st))
                  :vms (->> (vals (:vms st))
                            (remove (fn [v] (#{:warming :standby} (:state v))))
                            (sort-by :launched)
                            (mapv vm-view))
                  :log (take-last 30 (:log st))})))

(defmacro guarded [label & body]
  `(try (do ~@body) (catch e# (log! "error in" ~label (str e#)))))

(defn pump-children! []
  (let [live (filter (fn [[_ v]] (and (:out v) (not (:reaped v)))) (:vms @fleet))
        by-fd (into {} (map (fn [[id v]] [(:out v) id]) live))
        ready (ec.os/poll (vec (keys by-fd)) 2)]
    (doseq [fd ready]
      (let [b (ec.kvm/read-nb fd 65536)]
        (when (and (not= b :eof) (pos? (count b)))
          (consume (get by-fd fd) (ec.bytes/to-string b)))))))

(def last-publish (atom 0))
(def last-housekeeping (atom 0))

(defn step! []
  (guarded "commands" (let [cmds (let [c @inbox] (reset! inbox []) c)]
                        (doseq [c cmds] (dispatch-command c))))
  (guarded "children" (pump-children!))
  (when (> (- (now-us) @last-housekeeping) 100000)
    (reset! last-housekeeping (now-us))
    (guarded "reap" (reap!))
    (guarded "pool" (refill-pool!)))
  (when (> (- (now-us) @last-publish) 50000)
    (reset! last-publish (now-us))
    (guarded "publish" (publish!))))

(defn start! [opts]
  (reset! config opts)
  (swap! fleet assoc :template (:template opts))
  (ec.fs/mkdir-p (str (:state-dir opts) "/forks"))
  (ec.fs/mkdir-p (str (:state-dir opts) "/kept"))
  (log! "fleet up; template" (:template opts) "pool" (:pool-size opts))
  (loop [] (step!) (recur)))
