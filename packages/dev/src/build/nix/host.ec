;; dev.build.nix.host.ec — Enchant -> Nix compiler, static verifier, and live drift differ.
;;
;; Reads a declarative Enchant host spec (from `.ec` or literate `.ec.org`),
;; verifies invariants BEFORE Nix ever evaluates:
;;   1. Dependency DAG cycle detection (`:after`)
;;   2. Missing dependency detection
;;   3. Port collision detection across `listenPorts` and `webPort`
;;   4. Resource & privilege policy enforcement (`:require-limits?`, `:forbid-root-net?`)
;; Optionally diffs against a live host's `/api/status.edn`, then emits a
;; clean, formatted, hermetic NixOS `.nix` module via `dev.build.nix.data/emit`.
(ns dev.build.nix.host
  (:require [clojure.string :as str]
            [dev.build.nix.data :as nix]
            [dev.build.nix.drv :as drv]))

(defn extract-enchant-blocks
  "If `src` is a literate `.ec.org` file, extract all `#+begin_src enchant` blocks."
  [src]
  (if (str/includes? src "#+begin_src")
    (let [[_ acc]
          (reduce
           (fn [[in? out] ln]
             (let [t (str/trim ln)]
               (cond
                 (or (str/starts-with? t "#+begin_src enchant")
                     (str/starts-with? t "#+BEGIN_SRC enchant")
                     (str/starts-with? t "#+begin_src clojure"))
                 [true out]
                 (or (str/starts-with? t "#+end_src")
                     (str/starts-with? t "#+END_SRC"))
                 [false out]
                 in? [true (conj out ln)]
                 :else [false out])))
           [false []]
           (str/split src "\n"))]
      (str/join "\n" acc))
    src))

(defn load-host-spec [path]
  (let [raw (ec.io.files/read path)
        code (extract-enchant-blocks raw)
        form (read-string (str "[" code "]"))]
    ;; Last map in the file is the host specification.
    (or (last (filter map? form))
        (throw (ex-info (str "No host spec map found in " path) {:path path})))))

;; ── Static Verifiers (run BEFORE Nix ever evaluates!) ───────────────────

(defn check-missing-deps [svcs]
  (let [known (set (concat (keys svcs) ["early" "dashboard"]))]
    (reduce
     (fn [errs [n s]]
       (reduce
        (fn [e d]
          (if (contains? known d)
            e
            (conj e (str "missing dependency: service '" n "' has :after '" d "' which does not exist"))))
        errs (or (:after s) [])))
     [] svcs)))

(defn check-cycles [svcs]
  (letfn [(dfs [node visiting visited]
            (cond
              (contains? visiting node) [node]
              (contains? visited node) nil
              :else
              (let [deps (get-in svcs [node :after] [])
                    v2 (conj visiting node)]
                (some #(dfs % v2 visited) deps))))]
    (reduce
     (fn [errs n]
       (if-let [cyc (dfs n #{} #{})]
         (conj errs (str "dependency cycle detected involving service '" (first cyc) "'"))
         errs))
     [] (keys svcs))))

(defn check-port-collisions [spec]
  (let [web-port (or (:web-port spec) 8080)
        rescue-port (when (get-in spec [:rescue-sshd :enable])
                      (or (get-in spec [:rescue-sshd :port]) 2222))
        svcs (or (:services spec) {})
        init-ports (cond-> {web-port "ecinit/dashboard"}
                     rescue-port (assoc rescue-port "ecinit/rescue-sshd"))
        [seen1 errs1]
        (reduce
         (fn [[seen errs] [n s]]
           (reduce
            (fn [[sn er] p]
              (if-let [owner (get sn p)]
                [sn (conj er (str "port collision on :" p " between '" owner "' and '" n "'"))]
                [(assoc sn p n) er]))
            [seen errs] (or (:listen-ports s) [])))
         [init-ports []] svcs)
        ;; Check per-user workspace & daemon ports for collisions if declared
        [_ errs2]
        (reduce
         (fn [[sn er] [uname u]]
           (reduce
            (fn [[s2 e2] [label p]]
              (if (nil? p)
                [s2 e2]
                (if-let [owner (get s2 p)]
                  [s2 (conj e2 (str "port collision on :" p " between '" owner "' and '" uname "/" label "'"))]
                  [(assoc s2 p (str uname "/" label)) e2])))
            [sn er]
            [["workspace" (:workspace-port u)]
             ["enchant-daemon" (:daemon-port u)]]))
         [seen1 errs1] (or (:user-supervisors spec) {}))]
    errs2))

(defn check-policy [spec]
  (let [pol (or (:policy spec) {})
        req-lim? (:require-limits? pol)
        no-root-net? (:forbid-root-net? pol)
        pid1-safety? (:require-pid1-safety? pol)
        svcs (or (:services spec) {})
        errs (reduce
              (fn [errs [n s]]
                (let [os-long? (and (not (:oneshot s)) (not (:in-vm s)))
                      errs (if (and req-lim? os-long? (or (nil? (:memory-max s)) (nil? (:pids-max s))))
                             (conj errs (str "policy(:require-limits?): service '" n "' must set :memory-max and :pids-max"))
                             errs)
                      errs (if (and no-root-net? (seq (:listen-ports s)) (nil? (:uid s)))
                             (conj errs (str "policy(:forbid-root-net?): network service '" n "' must set non-root :uid"))
                             errs)]
                  errs))
              [] svcs)]
    (if (and pid1-safety? (= :pid1 (:mode spec)))
      (cond-> errs
        (not (get-in spec [:rescue-sshd :enable]))
        (conj (str "policy(:require-pid1-safety?): PID 1 host '" (:hostname spec) "' must enable :rescue-sshd (Gate 4)"))
        (not= "127.0.0.1" (or (:web-host spec) "127.0.0.1"))
        (conj (str "policy(:require-pid1-safety?): PID 1 host '" (:hostname spec) "' must bind :web-host to 127.0.0.1"))
        (not (:systemd-initrd-bridge spec))
        (conj (str "policy(:require-pid1-safety?): PID 1 host '" (:hostname spec) "' must enable :systemd-initrd-bridge (Phase 4)")))
      errs)))

(defn verify-host [spec]
  (let [svcs (or (:services spec) {})]
    (vec (concat (check-missing-deps svcs)
                 (check-cycles svcs)
                 (check-port-collisions spec)
                 (check-policy spec)))))

;; ── Live Drift Diff against running host Datom status ───────────────────

(defn diff-live [spec live-status]
  (let [desired (set (keys (or (:services spec) {})))
        running (set (keys (or (:services live-status) {})))
        to-add (sort (remove #(contains? running %) desired))
        to-keep (sort (filter #(contains? running %) desired))]
    {:added (vec to-add) :existing (vec to-keep)}))

;; ── Enchant -> NixOS Module Emitter ─────────────────────────────────────

(defn svc->nix-attr [s]
  (cond-> {}
    (:argv s) (assoc "argv" (:argv s))
    (:after s) (assoc "after" (:after s))
    (:restart s) (assoc "restart" (name (:restart s)))
    (:oneshot s) (assoc "oneshot" true)
    (:critical s) (assoc "critical" true)
    (:in-vm s) (assoc "inVm" true)
    (:notify s) (assoc "notify" true)
    (seq (:listen-ports s)) (assoc "listenPorts" (:listen-ports s))
    (seq (:listen-unix s)) (assoc "listenUnix" (:listen-unix s))
    (seq (:env s)) (assoc "env" (:env s))
    (:memory-min s) (assoc "memoryMin" (:memory-min s))
    (:memory-high s) (assoc "memoryHigh" (:memory-high s))
    (:memory-max s) (assoc "memoryMax" (:memory-max s))
    (:pids-max s) (assoc "pidsMax" (:pids-max s))
    (:cpu-max s) (assoc "cpuMax" (:cpu-max s))
    (:cpu-weight s) (assoc "cpuWeight" (:cpu-weight s))
    (seq (:credentials s)) (assoc "credentials" (:credentials s))
    (seq (:encrypted-credentials s)) (assoc "encryptedCredentials" (:encrypted-credentials s))
    (seq (:ambient-caps s)) (assoc "ambientCaps" (:ambient-caps s))
    (seq (:extra-gids s)) (assoc "extraGids" (:extra-gids s))
    (:limit-nofile s) (assoc "limitNofile" (:limit-nofile s))
    (:umask s) (assoc "umask" (:umask s))
    (:exec-pre s) (assoc "execPre" (:exec-pre s))
    (:exec-post s) (assoc "execPost" (:exec-post s))
    (:uid s) (assoc "uid" (:uid s))
    (:gid s) (assoc "gid" (:gid s))
    (:cwd s) (assoc "cwd" (:cwd s))
    (:stdio s) (assoc "stdio" (name (:stdio s)))
    (:tty s) (assoc "tty" (:tty s))
    (:stop-timeout-ms s) (assoc "stopTimeoutMs" (:stop-timeout-ms s))))

(defn timer->nix-attr [t]
  (cond-> {"service" (:service t)}
    (some? (:on-boot-ms t)) (assoc "onBootMs" (:on-boot-ms t))
    (some? (:every-ms t)) (assoc "everyMs" (:every-ms t))
    (:on-calendar t) (assoc "onCalendar" (:on-calendar t))))

(defn user-sup->nix-attr [u]
  (let [svcs (into {} (map (fn [[k v]] [k (svc->nix-attr v)]) (or (:services u) {})))]
    (cond-> {"services" svcs}
      (some? (:uid u)) (assoc "uid" (:uid u))
      (some? (:gid u)) (assoc "gid" (:gid u))
      (:memory-max u) (assoc "memoryMax" (:memory-max u))
      (:pids-max u) (assoc "pidsMax" (:pids-max u)))))

(defn ecinit-config-attr [spec]
  (let [svcs (into {} (map (fn [[k v]] [k (svc->nix-attr v)]) (or (:services spec) {})))
        timers (into {} (map (fn [[k v]] [k (timer->nix-attr v)]) (or (:timers spec) {})))
        usups (into {} (map (fn [[k v]] [k (user-sup->nix-attr v)]) (or (:user-supervisors spec) {})))
        force? (boolean (:force-mode? spec))]
    (cond-> {"enable" true
             "mode" (let [m (name (or (:mode spec) :pid1))]
                      (if force? {:nix/mk-force m} m))
             "webHost" (or (:web-host spec) "127.0.0.1")
             "webPort" (or (:web-port spec) 8080)}
      (seq svcs) (assoc "services" svcs)
      (seq timers) (assoc "timers" timers)
      (seq usups) (assoc "userSupervisors" usups)
      (:systemd-initrd-bridge spec) (assoc "systemdInitrdBridge" true)
      (:bless-ms spec) (assoc "blessMs" (:bless-ms spec))
      (:bless-hold-ms spec) (assoc "blessHoldMs" (:bless-hold-ms spec))
      (:rescue-sshd spec)
      (assoc "rescueSshd" (cond-> {"enable" (boolean (get-in spec [:rescue-sshd :enable]))}
                            (get-in spec [:rescue-sshd :port])
                            (assoc "port" (get-in spec [:rescue-sshd :port]))))
      (:work-infra spec)
      (assoc "workInfra" {"enable" (boolean (get-in spec [:work-infra :enable]))})
      (:package spec)
      (assoc "package" (if force? {:nix/mk-force (:package spec)} (:package spec)))
      (seq (:adopt-systemd spec))
      (assoc "adoptSystemdServices" (if force? {:nix/mk-force (:adopt-systemd spec)} (:adopt-systemd spec)))
      (seq (:adopt-systemd-timers spec))
      (assoc "adoptSystemdTimers" (if force? {:nix/mk-force (:adopt-systemd-timers spec)} (:adopt-systemd-timers spec))))))

(defn emit-nixos-module
  "Compile a verified Enchant host spec into a clean, hermetic NixOS module."
  [spec source-name]
  (let [ecinit-cfg (ecinit-config-attr spec)
        fwd (mapv (fn [p]
                    {"from" "host"
                     "host" {"address" "0.0.0.0" "port" (:host p)}
                     "guest" {"port" (:guest p)}})
                  (or (:forward-ports spec) []))
        cfg (if (:overlay? spec)
              (cond-> {"services" {"ecinit" ecinit-cfg}}
                (seq (:imports spec)) (assoc "imports" (vec (:imports spec)))
                (seq (:extra-config spec)) (merge (:extra-config spec)))
              (cond->
                {"system" {"stateVersion" (or (:state-version spec) "26.11")}
                 "networking" {"hostName" (or (:hostname spec) "enchanted")
                               "useDHCP" (boolean (:use-dhcp spec))
                               "firewall" {"enable" false}}
                 "services" {"ecinit" ecinit-cfg
                             "openssh" {"enable" true
                                        "settings" {"PermitRootLogin" "prohibit-password"
                                                    "UsePAM" false}}}
                 "users" {"users" (merge
                                   {"root" {"password" "enchant"
                                            "openssh" {"authorizedKeys" {"keys" (or (:ssh-keys spec) [])}}}}
                                   (or (:users spec) {}))
                          "groups" (or (:groups spec) {})}}
                (seq fwd)
                (assoc "virtualisation"
                       {"graphics" false
                        "memorySize" (or (:memory-mb spec) 1024)
                        "cores" (or (:cores spec) 2)
                        "diskImage" nil
                        "forwardPorts" fwd})))]
    (str "# AUTO-GENERATED by `ec nix` from " source-name "\n"
         "# Verified in pure Enchant (0 cycles, 0 port collisions, policy checked).\n"
         "{ config, pkgs, lib, ... }:\n"
         (nix/emit cfg)
         "\n")))

;; ── Multi-Host Intranet Fleet Compiler ──────────────────────────────────

(defn expand-fleet-host
  "Merge fleet-level defaults, policies, and unified workspace config into one host spec."
  [fleet host-name]
  (let [raw-host (get-in fleet [:hosts host-name])
        _ (when-not raw-host
            (throw (ex-info (str "Unknown fleet host '" host-name "'")
                            {:host host-name :available (sort (keys (:hosts fleet)))})))
        defaults (or (:defaults fleet) {})
        policy (merge (or (:policy fleet) {}) (or (:policy raw-host) {}))
        workspace (merge (or (:workspace fleet) {}) (or (:workspace raw-host) {}))]
    (-> defaults
        (merge raw-host)
        (assoc :hostname (or (:hostname raw-host) host-name)
               :policy policy
               :workspace workspace))))

(defn verify-fleet
  "Statically verify an entire multi-host Intranet fleet spec BEFORE Nix evaluates."
  [fleet]
  (let [hosts (or (:hosts fleet) {})
        fleet-pol (or (:policy fleet) {})
        host-errs
        (reduce
         (fn [errs [hname _]]
           (let [hspec (expand-fleet-host fleet hname)
                 herrs (map #(str "[" hname "] " %) (verify-host hspec))
                 ws-errs (when (and (:forbid-workspace-split? fleet-pol)
                                    (get-in hspec [:workspace :enable]))
                           (let [prov (get-in hspec [:workspace :provider])]
                             (when-not (= :stellar prov)
                               [(str "[" hname "] policy(:forbid-workspace-split?): workspace provider must be unified :stellar (got " prov ")")])))
                 uid-errs (let [usups (or (:user-supervisors hspec) {})
                                uids (keep (fn [[u cfg]] (when (:uid cfg) [(:uid cfg) u])) usups)]
                            (second
                             (reduce
                              (fn [[seen er] [uid u]]
                                (if-let [prev (get seen uid)]
                                  [seen (conj er (str "[" hname "] duplicate UID " uid " between '" prev "' and '" u "'"))]
                                  [(assoc seen uid u) er]))
                              [{} []] uids)))]
             (vec (concat errs herrs ws-errs uid-errs))))
         [] (sort-by first hosts))
        drv-errs
        (reduce
         (fn [errs [dname dspec]]
           (let [d2 (assoc dspec :name (or (:name dspec) (:pname dspec) (name dname)))]
             (vec (concat errs (map #(str "[drv:" (name dname) "] " %) (drv/verify-drv d2))))))
         [] (sort-by (comp str first) (or (:derivations fleet) {})))]
    (vec (concat host-errs drv-errs))))

(defn emit-fleet-host
  "Verify the fleet and emit a clean NixOS module for one host."
  [fleet host-name source-name]
  (let [errs (verify-fleet fleet)]
    (when (seq errs) (throw (ex-info (str/join "\n" errs) {:errors errs})))
    (emit-nixos-module (expand-fleet-host fleet host-name) (str source-name " (host=" host-name ")"))))

(defn emit-fleet-drvs
  "Verify the fleet and emit all Enchant-declared Nix derivations as a `.nix` package set."
  [fleet source-name]
  (let [errs (verify-fleet fleet)]
    (when (seq errs) (throw (ex-info (str/join "\n" errs) {:errors errs})))
    (drv/emit-drv-file
     {:params (or (:derivation-params fleet) ["pkgs" "lib ? pkgs.lib"])
      :lets (or (:derivation-lets fleet) {})
      :drvs (or (:derivations fleet) {})}
     (str source-name " (derivations)"))))
