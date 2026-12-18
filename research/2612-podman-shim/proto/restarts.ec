(ns proto.restarts
  "In-Place Common Lisp / Smalltalk Resumable Restarts (`ec.core.conditions`)
   for Container Launch Pipelines.

   In standard Podman/Docker Compose, hitting a port collision, missing volume,
   or stale stopped container name kills the pipeline with exit 125 and forces
   manual cleanup + full restart. With Enchant's `ec.core.conditions`, the shim
   suspends IN PLACE on the live call stack, offers typed restarts
   (`:remap-host-port`, `:create-volume-and-retry`, `:reclaim-stopped-and-retry`,
   `:abort`), and resumes the exact failing container without tearing down
   already-running dependencies!"
  (:require [clojure.string :as str]
            [ec.core.conditions :as conds]
            [proto.shim :as shim]))

(defn- classify-podman-error
  "Inspect a Podman exit-125 failure and classify it into a structured Enchant condition."
  [ast res]
  (let [err (str (:stderr res))]
    (cond
      (str/includes? err "address already in use")
      {:type :podman/port-clash
       :name (get-in ast [:spec :name])
       :ports (get-in ast [:spec :ports])
       :stderr err}

      (str/includes? err "no such volume")
      (let [vol (some (fn [m] (when (= :volume (:kind m)) (:source m)))
                      (get-in ast [:spec :mounts]))]
        {:type :podman/missing-volume
         :name (get-in ast [:spec :name])
         :volume vol
         :stderr err})

      (str/includes? err "is already in use")
      {:type :podman/name-in-use
       :name (get-in ast [:spec :name])
       :stderr err}

      :else
      {:type :podman/unknown-error
       :name (get-in ast [:spec :name])
       :exit (:exit res)
       :stderr err})))

(defn- replace-host-port-in-argv
  "Return a new argv vector where `-p old:container` is rewritten to `-p new:container`."
  [argv old-host new-host]
  (let [old-prefix (str old-host ":")
        new-prefix (str new-host ":")]
    (mapv (fn [tok]
            (if (str/starts-with? tok old-prefix)
              (str new-prefix (subs tok (count old-prefix)))
              tok))
          argv)))

(defn run-resumable!
  "Execute `podman run ...` through `shim` wrapped in `ec.core.conditions/with-restarts`.
   If Podman fails with exit 125, signals a structured resumable condition on the live
   stack instead of aborting! Outer REPL debuggers, UI Restart Cards, or policy
   handlers can invoke a named restart to heal and resume in place."
  [shim-handle argv]
  (let [res ((:exec! shim-handle) argv)]
    (if (= 0 (:exit res))
      (assoc res :restarted? false)
      (let [ast (:ast res)
            condition (classify-podman-error ast res)]
        (conds/with-restarts
          {:remap-host-port
           (fn [old-port new-port]
             (let [argv2 (replace-host-port-in-argv argv old-port new-port)
                   r2 (run-resumable! shim-handle argv2)]
               (assoc r2 :restarted? true :resolution {:restart :remap-host-port
                                                       :from old-port :to new-port})))

           :create-volume-and-retry
           (fn [vol-name]
             ((:exec! shim-handle) ["volume" "create" vol-name])
             (let [r2 (run-resumable! shim-handle argv)]
               (assoc r2 :restarted? true :resolution {:restart :create-volume-and-retry
                                                       :volume vol-name})))

           :reclaim-stopped-and-retry
           (fn [ctr-name]
             ((:exec! shim-handle) ["rm" ctr-name])
             (let [r2 (run-resumable! shim-handle argv)]
               (assoc r2 :restarted? true :resolution {:restart :reclaim-stopped-and-retry
                                                       :reclaimed ctr-name})))

           :abort
           (fn [] (assoc res :restarted? false :aborted? true))}
          (fn []
            (conds/signal-condition condition)))))))

(defn launch-stack-with-policy!
  "Launch a multi-container stack `argvs` under a condition handler policy.
   Demonstrates resolving a missing volume, stale container name, and port clash
   IN PLACE while keeping the entire pipeline intact."
  [shim-handle argvs policy-fn]
  (let [log (atom [])]
    (conds/with-condition-handler
      (fn [condition restarts]
        (let [decision (policy-fn condition restarts)]
          (swap! log conj {:condition (:type condition)
                           :target (:name condition)
                           :offered (vec (sort (keys restarts)))
                           :chosen decision})
          decision))
      (fn []
        (let [outcomes (mapv (fn [argv] (run-resumable! shim-handle argv)) argvs)]
          {:all-started? (every? #(= 0 (:exit %)) outcomes)
           :outcomes outcomes
           :resolutions @log})))))
