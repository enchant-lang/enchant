;; rig.podman — Pure-Enchant Podman compatibility layer for `rig`:
;;   1. Lossless Podman CLI parser + `:kind :podman` blueprint compiler & ejectors
;;   2. Bitemporal Datom mirror + O(Δ) `datom/with` speculative dry-run + DBSP reachability
;;   3. Offline-attenuable Ed25519 Biscuit capability gate (`auth`) for CLI & REST
;;   4. Live Pure-Enchant `podman.sock` Unix-socket HTTP/1.1 + `Upgrade: tcp` hijack proxy
;;      built directly on `ec.io.net/{listen-unix, connect-unix, accept, recv, send, close}`.

(ns ^:native rig.podman
  "Pure-Enchant Podman compatibility shim, `:kind :podman` spec compiler,
   Biscuit capability gate, bitemporal Datom mirror, and live Unix-socket
   HTTP/1.1 + hijack proxy."
  (:require [auth :as auth]
            [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.certified :as cert]
            [datom.change.dbsp.epistemic :as epi]
            [datom.change.dbsp.reach :as reach]
            [datom.inspect :as dinspect]
            [datom.store.durable :as durable]
            [datom.world :as dworld]
            [ec.core.conditions :as conds]
            [rig.mesh.agent :as magent]
            [rig.mesh.world :as mworld]
            [smt :as smt]))

;; ---------------------------------------------------------------------------
;; 1. Parsing Helpers & Lossless Podman CLI AST
;; ---------------------------------------------------------------------------

(defn parse-int
  "Parse base-10 integer strings cleanly, handling Elixir-style `{int, rest}` tuples."
  [x]
  (let [p (try (Integer/parse (str/trim (str x)) 10) (catch _ nil))]
    (cond (int? p) p
          (and (tuple? p) (int? (elem p 0))) (elem p 0)
          :else nil)))

(defn- parse-port-spec
  "Parse `[host-ip:]host-port:container-port[/proto]` into canonical map."
  [s]
  (let [[main proto] (str/split (str s) #"/" 2)
        parts (str/split main #":")
        proto-kw (get {"tcp" :tcp "udp" :udp "sctp" :sctp} (str/lower-case (or proto "tcp")) :tcp)]
    (case (count parts)
      1 {:host nil :container (parse-int (nth parts 0)) :proto proto-kw :raw s}
      2 {:host (parse-int (nth parts 0)) :container (parse-int (nth parts 1)) :proto proto-kw :raw s}
      3 {:ip (nth parts 0) :host (parse-int (nth parts 1)) :container (parse-int (nth parts 2)) :proto proto-kw :raw s}
      {:raw s})))

(defn- parse-volume-spec
  "Parse `source:target[:opts]` into canonical mount map."
  [s]
  (let [parts (str/split (str s) #":")
        src (nth parts 0 "")
        tgt (if (>= (count parts) 2) (nth parts 1) src)
        opts (if (>= (count parts) 3) (str/split (nth parts 2) #",") [])
        host-path? (or (str/starts-with? src "/")
                       (str/starts-with? src ".")
                       (str/starts-with? src "~"))]
    {:source src
     :target tgt
     :kind (if host-path? :bind :volume)
     :ro? (boolean (some #(= % "ro") opts))
     :opts (vec opts)
     :raw s}))

(defn- parse-memory-bytes
  "Parse Podman memory strings (`256m`, `1g`, `512k`, raw bytes)."
  [s]
  (cond
    (int? s) s
    (string? s)
    (let [t (str/lower-case (str/trim s))
          n (count t)]
      (when (pos? n)
        (let [last-ch (subs t (dec n))
              mult (get {"b" 1 "k" 1024 "m" 1048576 "g" 1073741824} last-ch)
              digits (if mult (subs t 0 (dec n)) t)
              num (parse-int digits)]
          (when (int? num) (* num (or mult 1))))))
    :else nil))

(def ^:private run-value-flags
  #{"-p" "--publish" "-v" "--volume" "--mount" "-e" "--env" "--name"
    "--network" "--net" "--pod" "-m" "--memory" "--cpus" "--restart"
    "-w" "--workdir" "-u" "--user" "-l" "--label" "--cap-add" "--cap-drop"
    "--depends-on"})

(def ^:private ec-bool-flags
  #{"--ec-dry-run" "--ec-why" "--ec-blast-radius" "--ec-prove"
    "--ec-restarts" "--ec-edn" "--ec-nav"})

(def ^:private ec-value-flags
  #{"--ec-as-of" "--ec-token" "--ec-policy" "--ec-eject"})

(defn- expand-combined-short [arg]
  (if (and (str/starts-with? arg "-")
           (not (str/starts-with? arg "--"))
           (> (count arg) 2))
    (let [chars (subs arg 1)
          all-bool? (every? (fn [i] (contains? #{"d" "i" "t" "P" "a" "q" "f"} (subs chars i (inc i))))
                            (range (count chars)))]
      (if all-bool?
        (mapv (fn [i] (str "-" (subs chars i (inc i)))) (range (count chars)))
        [arg]))
    [arg]))

(defn- split-eq-flag [arg]
  (let [idx (str/index-of arg "=")]
    (when (and idx (str/starts-with? arg "-"))
      [(subs arg 0 idx) (subs arg (inc idx))])))

(defn parse-argv
  "Losslessly parse a Podman CLI argv vector into canonical AST + `:passthrough-argv`."
  [argv]
  (let [v (vec argv)
        n (count v)
        cmd (first v)
        rest-v (if (> n 1) (subvec v 1) [])]
    (if-not (or (= cmd "run") (= cmd "create"))
      {:cmd cmd :raw-argv v :passthrough-argv v :args rest-v :ec-opts {}}
      (loop [i 0
             m (count rest-v)
             spec {:ports [] :mounts [] :env {} :labels {} :networks []
                   :caps-add [] :caps-drop [] :depends-on []
                   :detach? false :interactive? false :tty? false :rm? false
                   :privileged? false :read-only? false
                   :image nil :cmd [] :unknown-flags []}
             ec-opts {}
             pass [cmd]]
        (if (>= i m)
          {:cmd cmd :spec spec :ec-opts ec-opts :raw-argv v :passthrough-argv pass}
          (let [tok (nth rest-v i)]
            (cond
              (some? (:image spec))
              (recur (inc i) m (update spec :cmd conj tok) ec-opts (conj pass tok))

              (= tok "--")
              (let [tail (subvec rest-v (inc i))]
                {:cmd cmd
                 :spec (assoc spec :image (first tail) :cmd (if (> (count tail) 1) (subvec tail 1) []))
                 :ec-opts ec-opts
                 :raw-argv v
                 :passthrough-argv (into (conj pass "--") tail)})

              (contains? ec-bool-flags tok)
              (recur (inc i) m spec (assoc ec-opts (keyword (subs tok 2)) true) pass)

              (contains? ec-value-flags tok)
              (recur (+ i 2) m spec
                     (assoc ec-opts (keyword (subs tok 2)) (when (< (inc i) m) (nth rest-v (inc i))))
                     pass)

              (str/starts-with? tok "-")
              (let [eq (split-eq-flag tok)
                    exp (if eq [tok] (expand-combined-short tok))]
                (if (> (count exp) 1)
                  (let [s2 (reduce (fn [s f]
                                     (case f
                                       "-d" (assoc s :detach? true)
                                       "-i" (assoc s :interactive? true)
                                       "-t" (assoc s :tty? true)
                                       "-P" (assoc s :publish-all? true)
                                       s))
                                   spec exp)]
                    (recur (inc i) m s2 ec-opts (conj pass tok)))
                  (let [flag (if eq (first eq) tok)
                        takes-val? (contains? run-value-flags flag)
                        val (cond eq (second eq)
                                  (and takes-val? (< (inc i) m)) (nth rest-v (inc i))
                                  :else nil)
                        next-i (if (and takes-val? (not eq)) (+ i 2) (inc i))
                        pass2 (if (and takes-val? (not eq) (< (inc i) m))
                                (conj pass tok val)
                                (conj pass tok))
                        s2 (case flag
                             ("--name") (assoc spec :name val)
                             ("-p" "--publish") (update spec :ports conj (parse-port-spec val))
                             ("-v" "--volume") (update spec :mounts conj (parse-volume-spec val))
                             ("-e" "--env") (let [[ek ev] (str/split (str val) #"=" 2)]
                                              (assoc-in spec [:env ek] (or ev "")))
                             ("-l" "--label") (let [[lk lv] (str/split (str val) #"=" 2)]
                                                (assoc-in spec [:labels lk] (or lv "")))
                             ("--network" "--net") (update spec :networks conj val)
                             ("--pod") (assoc spec :pod val)
                             ("-m" "--memory") (assoc spec :memory (parse-memory-bytes val))
                             ("--cap-add") (update spec :caps-add conj (str/upper-case (str val)))
                             ("--cap-drop") (update spec :caps-drop conj (str/upper-case (str val)))
                             ("--depends-on") (update spec :depends-on conj val)
                             ("-d" "--detach") (assoc spec :detach? true)
                             ("-i" "--interactive") (assoc spec :interactive? true)
                             ("-t" "--tty") (assoc spec :tty? true)
                             ("--rm") (assoc spec :rm? true)
                             ("--privileged") (assoc spec :privileged? true)
                             ("--read-only") (assoc spec :read-only? true)
                             (update spec :unknown-flags conj tok))]
                    (recur next-i m s2 ec-opts pass2))))

              :else
              (recur (inc i) m (assoc spec :image tok) ec-opts (conj pass tok)))))))))

;; ---------------------------------------------------------------------------
;; 2. `:kind :podman` Blueprint Compiler & Graduation Ejectors
;; ---------------------------------------------------------------------------

(defn- sanitize-name [s]
  (str/replace (str s) #"[^A-Za-z0-9_.-]" "_"))

(defn managed-container-name
  "Deterministic, generation-scoped container name owned by a `rig` instance."
  [token k gen]
  (str "rig-" token "-" (sanitize-name (if (keyword? k) (name k) (str k))) "-" gen))

(defn run-argv
  "Compile a `:kind :podman` component spec into an exact `podman run` argv vector
   suitable for `rig`'s `ec.os/clone-exec` owner loop. If `:argv` is supplied directly
   on `spec`, it is honored (useful for custom wrappers or deterministic tests)."
  [token k gen spec]
  (if (seq (:argv spec))
    (vec (:argv spec))
    (let [bin (or (:podman-bin spec) "podman")
          cname (or (:container-name spec) (managed-container-name token k gen))
          ports (or (:ports spec) [])
          mounts (or (:mounts spec) [])
          nets (or (:networks spec) [])
          env (or (:env spec) {})
          mem (:memory spec)
          img (or (:image spec)
                  (throw (ex-info ":kind :podman spec requires :image (or explicit :argv)"
                                  {:key k :spec spec})))]
      (vec
       (concat
        [bin "run" "--rm" "--name" cname
         "--label" (str "enchant.rig.key=" (if (keyword? k) (name k) (str k)))
         "--label" (str "enchant.rig.gen=" gen)]
        (when (:privileged? spec) ["--privileged"])
        (when (:read-only? spec) ["--read-only"])
        (when mem ["-m" (str mem)])
        (mapcat (fn [p]
                  (if (map? p)
                    ["-p" (or (:raw p) (str (:host p) ":" (or (:container p) (:host p))))]
                    ["-p" (str p ":" p)]))
                ports)
        (mapcat (fn [m]
                  ["-v" (if (map? m) (or (:raw m) (str (:source m) ":" (:target m))) (str m))])
                mounts)
        (mapcat (fn [n] ["--network" (str n)]) nets)
        (mapcat (fn [[ek ev]] ["-e" (str ek "=" ev)]) (sort-by #(str (first %)) env))
        [img]
        (or (:cmd spec) []))))))

(defn stop-argv
  "Command to cleanly stop a managed `:kind :podman` container by name."
  ([spec cname] (stop-argv spec cname false))
  ([spec cname force?]
   (let [bin (or (:podman-bin spec) "podman")]
     (if force?
       [bin "rm" "-f" cname]
       [bin "stop" "-t" "2" cname]))))

(defn eject->rig-entry
  "Translate a reified container map into a `rig` blueprint entry at the chosen
   graduation tier (`:podman`, `:proc`, or `:value`)."
  [ctr mode]
  (let [cname (or (:ctr/name ctr) (:name ctr))
        deps (mapv keyword (or (:ctr/depends-on ctr) (:depends-on ctr) []))
        ports (vec (or (:ctr/host-port ctr) (:ports ctr) []))
        mem (or (:ctr/memory ctr) (:memory ctr) 0)
        env (or (:ctr/env-edn ctr) (:env ctr) {})
        img (or (:ctr/image ctr) (:image ctr))]
    (case mode
      :podman (cond-> {:kind :podman :image img :needs deps :env env}
                (pos? mem) (assoc :memory mem)
                (seq ports) (assoc :ports ports))
      :proc   (cond-> {:kind :proc :argv ["ec" "run" (str "services/" cname ".ec")] :needs deps :env env}
                (pos? mem) (assoc :memory mem)
                (seq ports) (assoc :ports ports))
      :value  (cond-> {:kind :value
                       :start (symbol (str "app." cname "/start!"))
                       :stop  (symbol (str "app." cname "/stop!"))
                       :needs deps :env env}
                (pos? mem) (assoc :memory mem)
                (seq ports) (assoc :ports ports)))))

(defn eject->ecvm-spec
  "Compile a container map into a hardware-isolated `ecvm` KVM microVM profile."
  [ctr]
  (let [mem-bytes (or (:ctr/memory ctr) (:memory ctr) (* 256 1048576))
        mem-mib (max 64 (quot mem-bytes 1048576))]
    {:target :ecvm/microvm
     :name (or (:ctr/name ctr) (:name ctr))
     :mem-mib mem-mib
     :vcpus 1
     :rootfs {:format :erofs :from-oci (or (:ctr/image ctr) (:image ctr)) :read-only? true}
     :isolation {:hypervisor :kvm :jail :seccomp+landlock :shared-host-kernel? false}
     :network {:mode :ecvm.network.proxy
               :expose-ports (vec (or (:ctr/host-port ctr) (:ports ctr) []))
               :egress-allow (vec (or (:ctr/depends-on ctr) (:depends-on ctr) []))}
     :snapshot {:enabled? true :resume-target-ms 15}}))

(defn eject->realm-spec
  "Compile a container map into a Biscuit-sandboxed native Enchant Realm spec."
  [ctr]
  {:target :enchant/sandbox-realm
   :name (or (:ctr/name ctr) (:name ctr))
   :origin-image (or (:ctr/image ctr) (:image ctr))
   :isolation {:mechanism :auth.boundary.sandbox/sandbox-fork
               :capability-token :biscuit/ed25519
               :ambient-fs? false
               :ambient-net? false}
   :granted-caps (cond-> ["ec.core" "datom"]
                   (seq (or (:ctr/host-port ctr) (:ports ctr))) (conj "gateway.http"))
   :hot-reload? true})

;; ---------------------------------------------------------------------------
;; 3. Bitemporal Datom Mirror, Speculative Dry-Run & DBSP Reachability
;; ---------------------------------------------------------------------------

(def schema
  [{:db/ident :ctr/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :ctr/id          :db/valueType :db.type/string}
   {:db/ident :ctr/image       :db/valueType :db.type/string}
   {:db/ident :ctr/host        :db/valueType :db.type/string}
   {:db/ident :ctr/status      :db/valueType :db.type/keyword :db/index true}
   {:db/ident :ctr/memory      :db/valueType :db.type/long}
   {:db/ident :ctr/privileged? :db/valueType :db.type/boolean}
   {:db/ident :ctr/host-port   :db/valueType :db.type/long    :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/network     :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/depends-on  :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/mount-src   :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/env-edn     :db/valueType :db.type/term}
   {:db/ident :db/expires-at   :db/valueType :db.type/long}
   {:db/ident :net/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :net/internal?   :db/valueType :db.type/boolean}
   {:db/ident :vol/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}])

(defn open-world
  "Create a bitemporal Datom + DBSP reachability world tracking Podman state.
   opts:
     :dir    optional directory path for durable on-disk Datom storage (else in memory)
     :limits {:memory bytes} host memory budget for speculative dry-runs"
  ([] (open-world {}))
  ([{:keys [dir limits] :or {limits {:memory (* 2 1024 1024 1024)}}}]
   (let [conn (if dir
                (d/connect-with (durable/open dir) schema)
                (d/connect schema))]
     (when-not (d/entity (d/db conn) [:net/name "podman"])
       (d/transact! conn [{:db/id -1 :net/name "podman" :net/internal? false}]))
     (let [world {:conn conn
                  :dir dir
                  :limits limits
                  :reach (atom nil)
                  :reach-basis (atom 0)
                  :events (atom [])}
           ;; Hydrate DBSP reachability from existing durable edges on reopen
           dep-rows (d/q '[:find ?nm ?dep :where [?e :ctr/name ?nm] [?e :ctr/depends-on ?dep]]
                         (d/db conn))]
       (when (seq dep-rows)
         (let [st (reach/advance nil {:query :rig.podman/deps
                                      :previous nil
                                      :basis (swap! (:reach-basis world) inc)
                                      :added (set (mapv (fn [[a b]] [(str a) (str b)]) dep-rows))
                                      :removed #{}})]
           (reset! (:reach world) st)))
       world))))

(defn close-world!
  "Release a durable (or in-memory) Podman Datom world cleanly."
  [world]
  (when-let [conn (:conn world)]
    (d/close! conn))
  :ok)

(defn- advance-reach! [world added removed]
  (let [prev @(:reach world)
        prev-b (when prev (:basis prev))
        next-b (swap! (:reach-basis world) inc)
        st (reach/advance prev {:query :rig.podman/deps
                                :previous prev-b
                                :basis next-b
                                :added (set added)
                                :removed (set removed)})]
    (reset! (:reach world) st)
    st))

(defn record-container!
  "Commit an observed container into the bitemporal Datom world and update DBSP reachability."
  [world {:keys [name id image host status memory privileged? ports networks depends-on mounts env expires-at]}]
  (let [ports-v (vec (keep (fn [p] (if (map? p) (:host p) (when (int? p) p))) (or ports [])))
        nets-v (vec (if (seq networks) networks ["podman"]))
        deps-v (vec (or depends-on []))
        mnt-v (vec (map (fn [m] (if (map? m) (:source m) (str m))) (or mounts [])))
        ent (cond-> {:db/id -1
                     :ctr/name (str name)
                     :ctr/id (str (or id name))
                     :ctr/image (str (or image ""))
                     :ctr/host (str (or host "local"))
                     :ctr/status (or status :created)
                     :ctr/memory (or memory 0)
                     :ctr/privileged? (boolean privileged?)
                     :ctr/env-edn (or env {})}
              (int? expires-at) (assoc :db/expires-at expires-at)
              (seq ports-v) (assoc :ctr/host-port ports-v)
              (seq nets-v)  (assoc :ctr/network nets-v)
              (seq deps-v)  (assoc :ctr/depends-on deps-v)
              (seq mnt-v)   (assoc :ctr/mount-src mnt-v))
        rep (d/transact! (:conn world) [ent])]
    (when (seq deps-v)
      (advance-reach! world (mapv (fn [dep] [(str name) (str dep)]) deps-v) []))
    (swap! (:events world) conj {:tx (:tx rep) :op :record :name name :status (or status :created)})
    rep))

(defn record-status!
  "Update a container's observed lifecycle status (`:running`, `:exited`, `:removed`)."
  [world cname new-status]
  (let [db (d/db (:conn world))
        ent (d/entity db [:ctr/name (str cname)])]
    (when ent
      (let [rep (if (= new-status :removed)
                  (d/transact! (:conn world) [[:db/retractEntity (:db/id ent)]])
                  (d/transact! (:conn world) [[:db/add (:db/id ent) :ctr/status new-status]]))]
        (swap! (:events world) conj {:tx (:tx rep) :op :status :name cname :status new-status})
        rep))))

(defn sync-ps-json!
  "Plane C drift truth: parse `podman ps -a --format json` output and reconcile
   observed container state into the bitemporal Datom world."
  [world ps-json-str]
  (let [known (vec (map first (d/q '[:find ?nm :where [?e :ctr/name ?nm]] (d/db (:conn world)))))
        items (let [decoded (try (ec.data.json/decode (str ps-json-str)) (catch _ []))]
                (if (sequential? decoded) decoded []))
        seen (atom #{})]
    (doseq [it items]
      (let [names (get it "Names")
            cname (cond
                    (and (sequential? names) (seq names)) (str (first names))
                    (string? names) names
                    :else (str (or (get it "Name") (get it "Id") "unknown")))
            cid (str (or (get it "Id") cname))
            img (str (or (get it "Image") ""))
            raw-st (str/lower-case (str (or (get it "State") "unknown")))
            st-kw (get {"running" :running "created" :created "exited" :exited
                        "stopped" :exited "paused" :paused "dead" :failed}
                       raw-st :unknown)
            raw-ports (or (get it "Ports") [])
            ports (vec (keep (fn [p]
                               (when (map? p)
                                 (or (parse-int (get p "host_port"))
                                     (parse-int (get p "HostPort")))))
                             raw-ports))
            raw-nets (or (get it "Networks") ["podman"])
            nets (if (sequential? raw-nets) (mapv str raw-nets) ["podman"])
            labels (or (get it "Labels") {})
            dep-str (when (map? labels) (get labels "enchant.depends-on"))
            deps (if (and (string? dep-str) (seq dep-str))
                   (vec (remove str/blank? (str/split dep-str #",")))
                   [])]
        (swap! seen conj cname)
        (record-container! world {:name cname :id cid :image img :status st-kw
                                  :ports ports :networks nets :depends-on deps})))
    ;; Mark previously known containers missing from `podman ps -a` as removed
    (let [vanished (vec (remove #(contains? @seen %) known))]
      (doseq [nm vanished]
        (record-status! world nm :removed))
      {:synced (count @seen) :removed vanished})))

;; ---------------------------------------------------------------------------
;; 3b. Homoiconic Z3 Multi-Hop Isolation Prover (`smt`)
;; ---------------------------------------------------------------------------

(defn- shares-network? [a b]
  (boolean (some (set (:networks a)) (:networks b))))

(defn- try-run-z3 [smt-text tag]
  (let [tmp (str "/tmp/enchant_rig_podman_" tag "_" (ec.core.time/system-time :nanosecond) ".smt2")]
    (ec.io.files/write tmp smt-text)
    (try
      (let [res (try (ec.sys/cmd "z3" [tmp])
                     (catch _
                       (try (ec.sys/cmd "/home/othman/.nix-profile/bin/z3" [tmp])
                            (catch _ nil))))]
        (if (and (vector? res) (>= (count res) 2) (string? (nth res 0)))
          (let [out (str/trim (nth res 0))
                line1 (first (str/split-lines out))]
            (if (or (= line1 "sat") (= line1 "unsat"))
              {:available? true :status (if (= line1 "sat") :sat :unsat) :raw out}
              {:available? false :raw out}))
          {:available? false}))
      (finally
        (try (ec.io.files/rm tmp) (catch _ nil))))))

(defn- bfs-attack-path [fleet]
  (let [by-nm (into {} (map (fn [c] [(:name c) c]) fleet))
        starts (mapv :name (filter :public? fleet))
        targets (set (map :name (filter :vault? fleet)))]
    (loop [q (mapv (fn [s] {:at s :path [s]}) starts)
           seen (set starts)]
      (if (empty? q)
        nil
        (let [cur (first q)
              rest-q (subvec q 1)]
          (if (contains? targets (:at cur))
            (:path cur)
            (let [ci (get by-nm (:at cur))
                  nxts (keep (fn [cj]
                               (when (and (not (contains? seen (:name cj)))
                                          (or (shares-network? ci cj)
                                              (:privileged? ci)
                                              (:socket-mount? ci)))
                                 (:name cj)))
                             fleet)]
              (recur (into rest-q (mapv (fn [nm] {:at nm :path (conj (:path cur) nm)}) nxts))
                     (into seen nxts)))))))))

(defn prove-isolation
  "Compile a container fleet `[{:name :public? :vault? :networks :privileged? :socket-mount?}]`
   into quoted SMT-LIB (`smt/script`) and prove via live Z3 whether any multi-hop lateral
   or privilege-escape path reaches a `:vault?` container."
  ([fleet] (prove-isolation fleet "iso"))
  ([fleet tag]
   (let [n (count fleet)
         max-hops 4
         decls (mapcat (fn [t]
                         (map (fn [i] (smt/declare-const (smt/sym 'r_ t "_" i) 'Bool))
                              (range n)))
                       (range (inc max-hops)))
         init (mapv (fn [i]
                      (smt/assert (list '= (smt/sym 'r_ 0 "_" i) (boolean (:public? (nth fleet i))))))
                    (range n))
         steps (mapcat (fn [t]
                         (map (fn [j]
                                (let [cj (nth fleet j)
                                      prev-j (smt/sym 'r_ t "_" j)
                                      next-j (smt/sym 'r_ (inc t) "_" j)
                                      preds (keep (fn [i]
                                                    (when (not= i j)
                                                      (let [ci (nth fleet i)]
                                                        (when (or (shares-network? ci cj)
                                                                  (:privileged? ci)
                                                                  (:socket-mount? ci))
                                                          (smt/sym 'r_ t "_" i)))))
                                                  (range n))]
                                  (smt/assert (list '= next-j (if (seq preds) (apply list 'or prev-j preds) prev-j)))))
                              (range n)))
                       (range max-hops))
         vault-idxs (keep-indexed (fn [i c] (when (:vault? c) i)) fleet)
         bad (if (seq vault-idxs)
               (smt/assert (apply list 'or (map (fn [i] (smt/sym 'r_ max-hops "_" i)) vault-idxs)))
               (smt/assert 'false))
         forms (vec (concat [(list 'set-logic 'QF_LIA)] decls init steps [bad '(check-sat)]))
         z3 (try-run-z3 (smt/script forms) tag)
         witness (bfs-attack-path fleet)
         verdict (if (:available? z3) (:status z3) (if witness :sat :unsat))]
     {:verdict verdict
      :isolated? (= :unsat verdict)
      :z3-used? (:available? z3)
      :witness witness
      :smt-forms (count forms)})))

;; ---------------------------------------------------------------------------
;; 3c. Common Lisp In-Place Resumable Restarts (`ec.core.conditions`)
;; ---------------------------------------------------------------------------

(defn- classify-exit-error
  "Classify a Podman exit-125 stderr string into a structured resumable condition."
  [ast res]
  (let [err (str (:stderr res))]
    (cond
      (str/includes? err "address already in use")
      {:type :podman/port-clash
       :name (get-in ast [:spec :name])
       :ports (get-in ast [:spec :ports])
       :stderr err}

      (str/includes? err "no such volume")
      {:type :podman/missing-volume
       :name (get-in ast [:spec :name])
       :volume (some (fn [m] (when (= :volume (:kind m)) (:source m)))
                     (get-in ast [:spec :mounts]))
       :stderr err}

      (str/includes? err "is already in use")
      {:type :podman/name-in-use
       :name (get-in ast [:spec :name])
       :stderr err}

      :else
      {:type :podman/command-error
       :name (get-in ast [:spec :name])
       :exit (:exit res)
       :stderr err})))

(defn- rewrite-host-port [argv old-port new-port]
  (let [old-p (str old-port ":")
        new-p (str new-port ":")]
    (mapv (fn [tok]
            (if (str/starts-with? tok old-p)
              (str new-p (subs tok (count old-p)))
              tok))
          argv)))

(defn exec-resumable!
  "Execute Podman `argv` via `(exec-fn argv)` inside `ec.core.conditions/with-restarts`.
   On non-zero exit, signals a structured condition with live restarts:
     :remap-host-port, :create-volume-and-retry, :reclaim-stopped-and-retry, :abort."
  [exec-fn argv]
  (let [ast (parse-argv argv)
        res (exec-fn (:passthrough-argv ast))]
    (if (= 0 (:exit res))
      (assoc res :restarted? false :ast ast)
      (let [condition (classify-exit-error ast res)]
        (conds/with-restarts
          {:remap-host-port
           (fn [old-port new-port]
             (let [r2 (exec-resumable! exec-fn (rewrite-host-port argv old-port new-port))]
               (assoc r2 :restarted? true :resolution {:restart :remap-host-port :from old-port :to new-port})))

           :create-volume-and-retry
           (fn [vol-name]
             (exec-fn ["volume" "create" (str vol-name)])
             (let [r2 (exec-resumable! exec-fn argv)]
               (assoc r2 :restarted? true :resolution {:restart :create-volume-and-retry :volume vol-name})))

           :reclaim-stopped-and-retry
           (fn [ctr-name]
             (exec-fn ["rm" (str ctr-name)])
             (let [r2 (exec-resumable! exec-fn argv)]
               (assoc r2 :restarted? true :resolution {:restart :reclaim-stopped-and-retry :reclaimed ctr-name})))

           :abort
           (fn [] (assoc res :restarted? false :aborted? true :ast ast))}
          (fn []
            (conds/signal-condition condition)))))))

;; ---------------------------------------------------------------------------
;; 3d. Multi-World Epistemic Datalog (`datom.world` + `datom.change.dbsp.epistemic`)
;;     & Proof-Carrying Self-Correcting Container Agents (`rig.mesh.agent`)
;; ---------------------------------------------------------------------------

(def ^:private q-running-containers
  '[:find ?e ?name ?img ?host
    :where
    [?e :ctr/name ?name]
    [?e :ctr/image ?img]
    [?e :ctr/host ?host]
    [?e :ctr/status :running]])

(def ^:private q-stopped-containers
  '[:find ?e ?name ?host
    :where
    [?e :ctr/name ?name]
    [?e :ctr/host ?host]
    [:not [?e :ctr/status :running]]])

(defn epistemic-views
  "Materialize three-valued (`:present` / `:absent-complete` / `:unknown`) Epistemic
   DBSP views over `world` at logical time `now`, with optional per-entity
   (`{[eid :ctr/status] {:complete? true :expires-at T}}`) and per-host
   (`{[\"prod-eu\" :ctr/status] {:complete? true :expires-at T}}`) coverage maps."
  ([world] (epistemic-views world {}))
  ([world {:keys [now entity-coverages scope-coverages coverages] :or {now 1000}}]
   (let [db (d/db (:conn world))
         base-opts (cond-> {:now now}
                     (seq coverages) (assoc :coverages coverages)
                     (seq entity-coverages) (assoc :entity-coverages entity-coverages))]
     {:running (epi/materialize db q-running-containers
                                (cond-> (assoc base-opts :scope-pos 3)
                                  (seq scope-coverages) (assoc :scope-coverages scope-coverages)))
      :stopped (epi/materialize db q-stopped-containers
                                (cond-> (assoc base-opts :scope-pos 2)
                                  (seq scope-coverages) (assoc :scope-coverages scope-coverages)))})))

(defn speculate-multiworld
  "Run `datom.world/speculate` across Podman's Epistemic DBSP views with support for:
     - `:advance-time-ms`  zero-write clock fast-forward (TTL & probe expiry)
     - `:coverage-faults`  chaos injection on `:attr`, `:entity`, or `:scope` (host socket outage)
     - `:tx-data`          speculative container mutations
     - `:outbox-rules`     preview blocked destructive Podman side-effects
     - `:peers`            multi-host `$mesh` Podman farm status (partitioned -> :unknown)
     - `:principal-diff`   optional `{:a :sre-admin :pred-a fn :b :coding-agent :pred-b fn}`"
  [world {:keys [views now label tx-data advance-time-ms coverage-faults outbox-rules peers principal-diff]
          :or {now 1000}}]
  (let [db (d/db (:conn world))
        vmap (or views (epistemic-views world {:now now}))
        default-rules (or outbox-rules
                          [{:id :restart-stopped
                            :view-id :stopped
                            :on :added
                            :effect "podman-restart"
                            :describe (fn [[_ nm host]] (str "Would execute `podman restart " nm "` on " host))}])
        wctx {:db db
              :views vmap
              :now now
              :outbox-rules default-rules
              :code-meta {:running {:file "packages/rig/src/podman.ec" :line 526 :fn "q-running-containers"
                                    :proof-status :proved :heap-bound-bytes 128 :incremental? true}
                          :stopped {:file "packages/rig/src/podman.ec" :line 533 :fn "q-stopped-containers"
                                    :proof-status :proved :heap-bound-bytes 128 :incremental? true}}}
        spec (cond-> {:label (or label "Podman multi-world speculation")}
               (seq tx-data) (assoc :tx-data tx-data)
               (int? advance-time-ms) (assoc :advance-time-ms advance-time-ms)
               (map? coverage-faults) (assoc :coverage-faults coverage-faults))
        blast (dworld/speculate wctx spec)
        mesh-db (when (seq peers) (mworld/cluster-world {:peers peers :tenants []}))
        pdiff (when principal-diff
                (dworld/diff-principals (:running vmap)
                                        (:a principal-diff) (:pred-a principal-diff)
                                        (:b principal-diff) (:pred-b principal-diff)))]
    {:blast blast
     :mesh-db mesh-db
     :principal-diff pdiff
     :frozen-test (dworld/freeze-as-test blast {:ns "rig.podman.frozen-epistemic-test"})}))

(defn open-agent-world
  "Create a combined Podman + `rig.mesh.agent` Datom world capable of minting
   proof-carrying reactive container beliefs and auto-cancelling stale plans."
  ([] (open-agent-world {}))
  ([{:keys [dir limits] :or {limits {:memory (* 2 1024 1024 1024)}}}]
   (let [combined-schema (let [seen (atom #{})]
                           (reduce (fn [acc attr]
                                     (if (contains? @seen (:db/ident attr))
                                       acc
                                       (do (swap! seen conj (:db/ident attr)) (conj acc attr))))
                                   []
                                   (concat schema magent/schema)))
         conn (if dir
                (d/connect-with (durable/open dir) combined-schema)
                (d/connect combined-schema))]
     (when-not (d/entity (d/db conn) [:net/name "podman"])
       (d/transact! conn [{:db/id -1 :net/name "podman" :net/internal? false}]))
     {:conn conn :dir dir :limits limits :reach (atom nil) :reach-basis (atom 0) :events (atom [])})))

(defn certify-running-container
  "Mint a tamper-evident, TTL-bound `datom.change.dbsp.certified` belief certificate
   for running container row `[eid name img host]` at `now`."
  [eview row now]
  (cert/certify eview row now))

(defn commit-certified-action!
  "Commit a durable container action plan ONLY if `belief-cert` independently verifies
   against `(d/db (:conn world))` at `now` (fails closed on `:unknown`, expiry, or retraction)."
  [world agent-id command-id belief-cert action-spec now]
  (magent/commit-belief-step! (:conn world) agent-id command-id belief-cert action-spec {:now now}))

(defn reconcile-agent-actions!
  "Re-verify all active container agent plans at `now`; automatically transition ONLY
   invalidated/expired plans to `:needs-replan` and cancel their pending outbox obligations."
  [world now]
  (magent/reconcile-beliefs! (:conn world) {:now now}))

(defn dangerous-mount? [src]
  (let [s (str src)]
    (or (= s "/")
        (str/starts-with? s "/etc")
        (str/starts-with? s "/var/run")
        (str/includes? s "podman.sock")
        (str/includes? s "docker.sock"))))

(defn speculate-create
  "O(Δ) zero-side-effect dry-run via `datom/with` BEFORE calling Podman.
   Checks port clashes, host memory budget, missing networks, and security lint."
  [world {:keys [name image memory privileged? ports networks mounts]}]
  (let [ports-v (vec (keep (fn [p] (if (map? p) (:host p) (when (int? p) p))) (or ports [])))
        nets-v (vec (if (seq networks) networks ["podman"]))
        mnt-v (vec (map (fn [m] (if (map? m) (:source m) (str m))) (or mounts [])))
        tx-op (cond-> {:db/id -1
                       :ctr/name (str (or name "speculative"))
                       :ctr/image (str (or image ""))
                       :ctr/status :running
                       :ctr/memory (or memory 0)
                       :ctr/privileged? (boolean privileged?)}
                (seq ports-v) (assoc :ctr/host-port ports-v)
                (seq nets-v)  (assoc :ctr/network nets-v)
                (seq mnt-v)   (assoc :ctr/mount-src mnt-v))
        rep (d/with (:conn world) [tx-op])
        sb-db (:db-after rep)
        port-clashes (vec (for [[p na nb] (d/q '[:find ?p ?na ?nb
                                                 :where [?a :ctr/status :running]
                                                        [?b :ctr/status :running]
                                                        [?a :ctr/host-port ?p]
                                                        [?b :ctr/host-port ?p]
                                                        [?a :ctr/name ?na]
                                                        [?b :ctr/name ?nb]
                                                        [(< ?a ?b)]]
                                               sb-db)]
                            {:problem :port-clash :port p :containers [na nb]}))
        total-mem (or (ffirst (d/q '[:find (sum ?m) :with ?e
                                     :where [?e :ctr/status :running]
                                            [?e :ctr/memory ?m]]
                                   sb-db))
                      0)
        mem-limit (get-in world [:limits :memory])
        mem-over (when (and mem-limit (> total-mem mem-limit))
                   [{:problem :memory-over :projected-bytes total-mem :limit-bytes mem-limit}])
        sec (vec (concat
                  (when privileged? [{:problem :privileged-container :severity :high}])
                  (for [m mnt-v :when (dangerous-mount? m)]
                    {:problem :dangerous-host-mount :source m :severity :critical})))
        problems (vec (concat port-clashes mem-over sec))]
    {:safe? (empty? problems)
     :problems problems
     :projected-memory-bytes total-mem}))

(defn blast-radius
  "Transitive downstream dependents of `cname` from the live DBSP reachability state."
  [world cname]
  (let [db (d/db (:conn world))
        rst @(:reach world)
        deps (vec (sort (keep (fn [[from to]] (when (= to cname) from))
                              (or (:rows rst) #{}))))
        affected-set (into #{cname} deps)
        all-ports (d/q '[:find ?nm ?p :where [?e :ctr/name ?nm] [?e :ctr/host-port ?p]] db)
        ports (vec (sort (keep (fn [[nm p]] (when (contains? affected-set nm) p)) all-ports)))]
    {:target cname
     :dependents deps
     :affected-count (count deps)
     :exposed-ports-impacted ports}))

(defn- container-timeline [db cname]
  (when-let [ent (d/entity db [:ctr/name cname])]
    (mapv (fn [ch] {:t (:t ch) :status (:value ch)})
          (filter :added (d/changes db (:db/id ent) :ctr/status)))))

(defn- fleet-rows-for-proof [world]
  (let [db (d/db (:conn world))
        rows (d/q '[:find ?nm ?st ?priv ?host
                    :where [?e :ctr/name ?nm]
                           [?e :ctr/status ?st]
                           [?e :ctr/privileged? ?priv]
                           [?e :ctr/host ?host]]
                  db)
        p-rows (d/q '[:find ?nm ?p :where [?e :ctr/name ?nm] [?e :ctr/host-port ?p]] db)
        n-rows (d/q '[:find ?nm ?net :where [?e :ctr/name ?nm] [?e :ctr/network ?net]] db)
        m-rows (d/q '[:find ?nm ?m :where [?e :ctr/name ?nm] [?e :ctr/mount-src ?m]] db)
        by-k (fn [rs] (reduce (fn [acc [k v]] (update acc k (fnil conj []) v)) {} rs))
        pm (by-k p-rows) nm-m (by-k n-rows) mm (by-k m-rows)]
    (->> rows
         (map (fn [[nm st priv host]]
                {:name nm
                 :status st
                 :host host
                 :privileged? priv
                 :public? (boolean (seq (get pm nm)))
                 :vault? (boolean (or (str/includes? (str/lower-case nm) "vault")
                                      (str/includes? (str/lower-case nm) "secret")))
                 :networks (vec (sort (get nm-m nm ["podman"])))
                 :socket-mount? (boolean (some dangerous-mount? (get mm nm [])))}))
         (sort-by :name)
         vec)))

(defn- container-epistemic-status [world cname opts]
  (let [views (or (:views opts) (epistemic-views world (select-keys opts [:now :entity-coverages :scope-coverages :coverages])))
        rv (:running views)
        pres (first (filter #(= cname (second %)) (:present-rows rv)))
        unk-entry (first (filter #(= cname (second (key %))) (:unknown-rows rv)))]
    (cond
      pres {:state :present :row pres :reasons [] :badge "Observed & fresh"}
      unk-entry (let [info (val unk-entry)
                      reasons (vec (or (:reasons info) []))]
                  {:state :unknown
                   :row (key unk-entry)
                   :reasons reasons
                   :badge (if (seq reasons)
                            (str/join "; " (map epi/reason->badge reasons))
                            (epi/reason->badge :unknown))})
      :else {:state :absent-complete :row nil :reasons [] :badge "Stopped / not running"})))

(defn datafy-container
  "Full 4-axis Moldable Datafiable / Navigable container handle.
   Nav edges:
     - Structural:  :networks, :mounts, :ports, :host, :env
     - Causal:      :blast-radius, :dependents
     - Bitemporal:  [:as-of tx], :timeline
     - Epistemic:   :epistemic, :cert, :eject-rig, :eject-ecvm, :eject-realm
   Advertises closed-vocabulary `:podman/actions` and `:ec.inspect/views`."
  ([world cname] (datafy-container world cname {}))
  ([world cname opts]
   (let [db (d/db (:conn world))
         ent (d/entity db [:ctr/name cname])
         pulled (when ent (d/pull db '[*] (:db/id ent)))
         br (blast-radius world cname)
         ep (container-epistemic-status world cname opts)
         status (:ctr/status pulled)
         actions (cond-> [[:eject! cname :ecvm]
                          [:eject! cname :realm]
                          [:eject! cname :proc]]
                   (= status :running) (into [[:stop! cname] [:certify! cname]])
                   (not= status :running) (conj [:start! cname]))
         data {:datom.inspect/kind :podman/container
               :name cname
               :id (:ctr/id pulled)
               :image (:ctr/image pulled)
               :host (or (:ctr/host pulled) "local")
               :status status
               :epistemic (:state ep)
               :epistemic-badge (:badge ep)
               :memory (:ctr/memory pulled)
               :privileged? (:ctr/privileged? pulled)
               :ports (vec (or (:ctr/host-port pulled) []))
               :networks (vec (or (:ctr/network pulled) []))
               :mounts (vec (or (:ctr/mount-src pulled) []))
               :depends-on (vec (or (:ctr/depends-on pulled) []))
               :blast-radius br
               :podman/actions actions}
         nav-fn (fn [_coll k v]
                  (cond
                    (= k :blast-radius) br
                    (= k :dependents) (:dependents br)
                    (= k :epistemic) ep
                    (= k :timeline) (container-timeline db cname)
                    (= k :cert) (when (= :present (:state ep))
                                  (let [views (or (:views opts) (epistemic-views world opts))]
                                    (cert/certify (:running views) (:row ep) (or (:now opts) 1000))))
                    (= k :eject-rig) (when pulled (eject->rig-entry pulled :podman))
                    (= k :eject-ecvm) (when pulled (eject->ecvm-spec pulled))
                    (= k :eject-realm) (when pulled (eject->realm-spec pulled))
                    (and (vector? k) (= :as-of (first k)))
                    (let [db-t (d/as-of db (second k))
                          e-t (d/entity db-t [:ctr/name cname])]
                      (when e-t (d/pull db-t '[*] (:db/id e-t))))
                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :blast-radius :epistemic :timeline :actions :eject]
        :ec.inspect/view
        (fn [vw _vopts]
          (case vw
            :blast-radius br
            :epistemic ep
            :timeline {:name cname :timeline (container-timeline db cname)}
            :actions {:name cname :actions actions}
            :eject {:rig (when pulled (eject->rig-entry pulled :podman))
                    :ecvm (when pulled (eject->ecvm-spec pulled))
                    :realm (when pulled (eject->realm-spec pulled))}
            (assoc data :hiccup [:stack {:gap 4 :pad 8}
                                 [:text {:type :title} (str "Container: " cname)]
                                 [:text {:type :mono} (str (:image data) " @ " (:host data) " (" (name (or status :unknown)) ")")]
                                 [:text {:type :caption} (str "Epistemic: " (:badge ep) " · Blast radius: " (:affected-count br) " dependents")]])))}))))

(defn datafy-world
  "Root Moldable Datafiable / Navigable hub for an entire Podman world (parallel to
   `rig.mesh.inspect/datafy-mesh`).

   Nav edges:
     :containers        -> vector of `datafy-container` handles
     [:container name]  -> `(datafy-container world name opts)`
     :epistemic         -> materialized three-valued Epistemic DBSP views
     :mesh              -> `$mesh` multi-host Podman farm virtual Datalog DB
     :isolation-proof   -> live Z3 5.1.0 multi-hop isolation verdict
     [:speculate spec]  -> live `speculate-multiworld` result
     [:as-of tx]        -> bitemporal `d/as-of` Datom DB
     :db                -> `datom.inspect/datafy-value` over current Datom DB"
  ([world] (datafy-world world {}))
  ([world opts]
   (let [db (d/db (:conn world))
         names (vec (sort (map first (d/q '[:find ?nm :where [?e :ctr/name ?nm]] db))))
         basis (d/basis-t db)
         now (or (:now opts) 1000)
         actions [[:prove-isolation!]
                  [:reconcile-agent-actions! now]]
         data {:datom.inspect/kind :podman/world
               :basis-t basis
               :container-count (count names)
               :containers names
               :limits (:limits world)
               :peers (or (:peers opts) [])
               :podman/actions actions}
         nav-fn (fn [_coll k v]
                  (cond
                    (= k :containers) (mapv #(datafy-container world % opts) names)
                    (and (vector? k) (= :container (first k))) (datafy-container world (second k) opts)
                    (= k :epistemic) (or (:views opts) (epistemic-views world opts))
                    (= k :mesh) (mworld/cluster-world {:peers (or (:peers opts) []) :tenants []})
                    (= k :isolation-proof) (prove-isolation (fleet-rows-for-proof world) "datafy")
                    (and (vector? k) (= :speculate (first k))) (speculate-multiworld world (merge opts (second k)))
                    (and (vector? k) (= :as-of (first k))) (dinspect/datafy-value (d/as-of db (second k)) opts)
                    (= k :db) (dinspect/datafy-value db opts)
                    :else v))]
     (with-meta data
       {'clojure.core.protocols/datafy (fn [_] data)
        'clojure.core.protocols/nav nav-fn
        :ec.inspect/views [:summary :fleet :epistemic :security :actions]
        :ec.inspect/view
        (fn [vw _vopts]
          (case vw
            :fleet {:containers (mapv #(datafy/datafy (datafy-container world % opts)) names)}
            :epistemic (let [ev (or (:views opts) (epistemic-views world opts))]
                         {:running {:present (count (get-in ev [:running :present-rows]))
                                    :unknown (count (get-in ev [:running :unknown-rows]))}
                          :stopped {:present (count (get-in ev [:stopped :present-rows]))
                                    :unknown (count (get-in ev [:stopped :unknown-rows]))}})
            :security (prove-isolation (fleet-rows-for-proof world) "view")
            :actions {:actions actions}
            (assoc data :hiccup [:stack {:gap 4 :pad 8}
                                 [:text {:type :title} (str "Podman World (basis-t=" basis ")")]
                                 [:text {:type :mono} (str (count names) " containers: " (str/join ", " names))]])))}))))

(defn nav-path
  "Walk a 4-axis `clojure.datafy/nav` path starting from `root` (e.g. `datafy-world`)."
  [root path]
  (reduce (fn [cur seg]
            (let [d (datafy/datafy cur)
                  v (when (map? d) (get d seg))]
              (datafy/nav cur seg v)))
          root
          path))

(defn dispatch-action!
  "Execute a closed-vocabulary declarative `:podman/action` vector against `world`:
     `[:stop! cname]`
     `[:start! cname]`
     `[:remove! cname]`
     `[:eject! cname :ecvm|:realm|:podman|:proc|:value]`
     `[:prove-isolation!]`
     `[:certify! cname]`
     `[:reconcile-agent-actions! now]`
     `[:sync-ps! ps-json]`"
  ([world action] (dispatch-action! world action {}))
  ([world action opts]
   (when-not (and (vector? action) (keyword? (first action)))
     (throw (ex-info "Invalid declarative podman action (must be vector starting with keyword)"
                     {:kind :invalid-action :action action})))
   (let [op (first action)]
     (case op
       :stop!
       (let [cname (second action)]
         (record-status! world cname :exited)
         {:ok true :action action :result {:name cname :status :exited}})

       :start!
       (let [cname (second action)]
         (record-status! world cname :running)
         {:ok true :action action :result {:name cname :status :running}})

       :remove!
       (let [cname (second action)]
         (record-status! world cname :removed)
         {:ok true :action action :result {:name cname :status :removed}})

       :eject!
       (let [[_ cname target] action
             db (d/db (:conn world))
             ent (d/entity db [:ctr/name cname])
             pulled (when ent (d/pull db '[*] (:db/id ent)))]
         (if-not pulled
           {:ok false :action action :error (str "Container not found: " cname)}
           {:ok true :action action
            :result (case target
                      :ecvm  (eject->ecvm-spec pulled)
                      :realm (eject->realm-spec pulled)
                      :proc  (eject->rig-entry pulled :proc)
                      :value (eject->rig-entry pulled :value)
                      (eject->rig-entry pulled :podman))}))

       :prove-isolation!
       {:ok true :action action :result (prove-isolation (fleet-rows-for-proof world) "action")}

       :certify!
       (let [cname (second action)
             now (or (:now opts) 1000)
             views (or (:views opts) (epistemic-views world opts))
             row (first (filter #(= cname (second %)) (get-in views [:running :present-rows])))]
         (if-not row
           {:ok false :action action :error (str "Cannot certify: " cname " is not :present")}
           {:ok true :action action :result (cert/certify (:running views) row now)}))

       :reconcile-agent-actions!
       (let [now (or (second action) (:now opts) 1000)]
         {:ok true :action action :result (reconcile-agent-actions! world now)})

       :sync-ps!
       {:ok true :action action :result (sync-ps-json! world (second action))}

       {:ok false :action action :error (str "Unknown podman action: " op)}))))

;; ---------------------------------------------------------------------------
;; 4. Offline-Attenuable Biscuit Capability Gate (`auth`)
;; ---------------------------------------------------------------------------

(defn- pred [nm & terms] {:name nm :terms (vec terms)})

(defn- image-repo-prefix [image]
  (let [parts (str/split (str (or image "")) #"/")]
    (if (>= (count parts) 2)
      (str (nth parts 0) "/" (nth parts 1))
      (str (or image "")))))

(defn mint-ops-token
  "Mint a root operator Biscuit token granting container rights for `allowed-repo`."
  [root-kp allowed-repo]
  (auth/issue root-kp
              [["org" "enchant"]
               ["right" "container" "create"]
               ["right" "container" "run"]
               ["right" "container" "start"]
               ["right" "container" "stop"]
               ["right" "container" "ps"]
               ["right" "container" "logs"]
               ["right" "container" "attach"]
               ["allowed_repo" allowed-repo]]))

(defn attenuate-for-agent
  "Offline-attenuate a token for an AI agent / CI worker: TTL + non-privileged + no host mount."
  [token expiry-unix]
  (auth/attenuate
   token
   {:facts [["actor" "agent"]]
    :checks [(auth/ttl-check "t" {:date expiry-unix})
             (auth/check [{:body [["privileged" "false"]]}])
             (auth/check [{:body [["host_mount" "false"]]}])]}))

(defn authorize-spec
  "Authorize a container action `{:op \"create\"|\"run\"|\"ps\" :image ... :privileged? ... :mounts [...]}`
   against a Biscuit `token` under `root-pub` at `now-unix`."
  [root-pub token {:keys [op image privileged? mounts]} now-unix]
  (let [op-s (str (or op ""))
        priv-s (if privileged? "true" "false")
        mnt-s (if (some (fn [m] (dangerous-mount? (if (map? m) (:source m) m))) (or mounts []))
                "true" "false")
        repo (image-repo-prefix image)
        facts (cond-> [["time" {:date now-unix}]
                       ["op" op-s]
                       ["privileged" priv-s]
                       ["host_mount" mnt-s]]
                (seq (str image)) (conj ["req_repo" repo]))
        policies (if (or (= op-s "run") (= op-s "create"))
                   [(auth/deny [(pred "privileged" "true")])
                    (auth/deny [(pred "host_mount" "true")])
                    (auth/allow [(pred "right" "container" op-s)
                                 (pred "allowed_repo" {:var "r"})
                                 (pred "req_repo" {:var "r"})])]
                   [(auth/allow [(pred "right" "container" {:var "op"})
                                 (pred "op" {:var "op"})])])
        ctx (auth/context {:facts facts :policies policies})]
    (auth/authorize root-pub token ctx)))

;; ---------------------------------------------------------------------------
;; 5. Plane B: Pure-Enchant `podman.sock` Unix-Socket HTTP/1.1 + Hijack Proxy
;; ---------------------------------------------------------------------------

(defn- unwrap-ok [res label]
  (if (and (tuple? res) (= :ok (elem res 0)))
    (elem res 1)
    (throw (ex-info (str "rig.podman socket error (" label "): " (pr-str res)) {:result res}))))

(defn- header-get [headers k]
  (get headers (str/lower-case (str k))))

(defn- parse-http-message
  "Parse raw HTTP/1.1 request or response bytes into `{:start-line :headers :body :raw}`."
  [raw]
  (let [sep (str/index-of raw "\r\n\r\n")]
    (when sep
      (let [head (subs raw 0 sep)
            body (subs raw (+ sep 4))
            lines (str/split head #"\r\n")
            start-line (first lines)
            headers (reduce (fn [m line]
                              (let [ci (str/index-of line ":")]
                                (if ci
                                  (assoc m (str/lower-case (str/trim (subs line 0 ci)))
                                           (str/trim (subs line (inc ci))))
                                  m)))
                            {}
                            (rest lines))]
        {:start-line start-line
         :headers headers
         :body body
         :head-len (+ sep 4)
         :raw raw}))))

(defn- read-http-frame
  "Read one complete HTTP/1.1 request or response (headers + full Content-Length body)
   from a `:raw` Unix socket."
  [sock timeout-ms]
  (loop [buf "" rounds 0]
    (if (> rounds 200)
      (parse-http-message buf)
      (let [parsed (parse-http-message buf)
            cl (when parsed (parse-int (or (header-get (:headers parsed) "content-length") "0")))]
        (if (and parsed (>= (count (:body parsed)) (or cl 0)))
          parsed
          (let [r (try (ec.io.net/recv sock 0 timeout-ms) (catch _ nil))]
            (if (and (tuple? r) (= :ok (elem r 0)) (string? (elem r 1)) (pos? (count (elem r 1))))
              (recur (str buf (elem r 1)) (inc rounds))
              (parse-http-message buf))))))))

(defn- parse-request-line [line]
  (let [parts (str/split (str line) #" ")
        method (nth parts 0 "")
        target (nth parts 1 "/")
        q-idx (str/index-of target "?")
        path (if q-idx (subs target 0 q-idx) target)
        query-str (if q-idx (subs target (inc q-idx)) "")
        query (if (seq query-str)
                (reduce (fn [m pair]
                          (let [[k v] (str/split pair #"=" 2)]
                            (assoc m k (or v ""))))
                        {} (str/split query-str #"&"))
                {})]
    {:method method :target target :path path :query query :version (nth parts 2 "HTTP/1.1")}))

(defn- http-json-response [status reason payload]
  (let [body (str (ec.data.json/encode payload) "\n")]
    (str "HTTP/1.1 " status " " reason "\r\n"
         "Content-Type: application/json\r\n"
         "Content-Length: " (count body) "\r\n"
         "Connection: close\r\n\r\n"
         body)))

(defn- extract-create-spec
  "Normalize Docker Engine / Libpod `POST /containers/create` JSON body into a canonical spec."
  [req-line body-str]
  (let [j (try (ec.data.json/decode body-str) (catch _ {}))
        hc (or (get j "HostConfig") {})
        binds (or (get hc "Binds") [])
        pb (or (get hc "PortBindings") {})
        ports (vec (keep (fn [[_ bindings]]
                           (when (and (sequential? bindings) (seq bindings))
                             (parse-int (get (first bindings) "HostPort"))))
                         pb))
        mounts (mapv (fn [b] (parse-volume-spec (str b))) binds)
        net-mode (get hc "NetworkMode")
        nets (if (and (string? net-mode) (seq net-mode)) [net-mode] ["podman"])
        labels (or (get j "Labels") {})
        dep-str (get labels "enchant.depends-on")
        deps (if (and (string? dep-str) (seq dep-str))
               (vec (remove str/blank? (str/split dep-str #",")))
               [])]
    {:op "create"
     :name (or (get (:query req-line) "name") (get j "name") (get j "Name") "unnamed")
     :image (or (get j "Image") (get j "image") "")
     :memory (or (get hc "Memory") 0)
     :privileged? (boolean (get hc "Privileged"))
     :ports ports
     :networks nets
     :mounts mounts
     :depends-on deps}))

(defn- container-create-path? [method path]
  (and (= method "POST")
       (or (str/ends-with? path "/containers/create")
           (= path "/containers/create"))))

(defn- container-action-path
  "Match `/.../containers/{id}/(start|stop|kill)` or `DELETE /.../containers/{id}`."
  [method path]
  (let [parts (vec (remove str/blank? (str/split path #"/")))
        idx (first (keep-indexed (fn [i seg] (when (= seg "containers") i)) parts))]
    (when (and (int? idx) (< (inc idx) (count parts)))
      (let [cid (nth parts (inc idx))
            act (when (< (+ idx 2) (count parts)) (nth parts (+ idx 2)))]
        (cond
          (and (= method "POST") (= act "start")) {:op :start :id cid}
          (and (= method "POST") (or (= act "stop") (= act "kill"))) {:op :stop :id cid}
          (and (= method "DELETE") (nil? act)) {:op :remove :id cid}
          :else nil)))))

(defn- splice-hijack!
  "Bidirectionally splice raw bytes between client and upstream Unix sockets
   after HTTP `101 Switching Protocols` (`Upgrade: tcp`) hijack."
  [cli-sock up-sock done-atom]
  (let [pump (fn [src dst]
               (try
                 (loop []
                   (when-not @done-atom
                     (let [r (try (ec.io.net/recv src 0 300) (catch _ nil))]
                       (cond
                         (and (tuple? r) (= :ok (elem r 0)) (string? (elem r 1)) (pos? (count (elem r 1))))
                         (do (ec.io.net/send dst (elem r 1))
                             (recur))
                         (and (tuple? r) (= :error (elem r 0)) (= :timeout (elem r 1)))
                         (recur)
                         :else
                         (reset! done-atom true)))))
                 (catch _ (reset! done-atom true))))
        f1 (spawn (fn [] (pump cli-sock up-sock)))]
    (pump up-sock cli-sock)
    (reset! done-atom true)
    f1))

(defn- http-op-for-auth [method path create? upgrade?]
  (cond
    create? "create"
    upgrade? "attach"
    :else
    (if-let [act (container-action-path method path)]
      (name (:op act))
      (if (= method "GET") "ps" "run"))))

(defn- handle-proxy-conn!
  [cli-sock {:keys [upstream-sock world root-pub token-fn now-fn strict-speculate? stats]}]
  (try
    (when-let [req (read-http-frame cli-sock 5000)]
      (let [rline (parse-request-line (:start-line req))
            method (:method rline)
            path (:path rline)
            upgrade? (some? (header-get (:headers req) "upgrade"))
            create? (container-create-path? method path)
            spec (when create? (extract-create-spec rline (:body req)))
            ;; 1. Biscuit capability gate (when root-pub + token configured)
            tok (when token-fn (token-fn req))
            auth-verdict (when (and root-pub tok)
                           (authorize-spec root-pub tok
                                           (or spec {:op (http-op-for-auth method path create? upgrade?)})
                                           (if now-fn (now-fn) (ec.core.time/system-time :second))))
            ;; 2. Speculative Datom dry-run BEFORE touching upstream podman.sock!
            spec-check (when (and world create? strict-speculate?)
                         (speculate-create world spec))]
        (swap! stats update :requests inc)
        (cond
          (and auth-verdict (not= :allow (:verdict auth-verdict)))
          (do
            (swap! stats update :blocked-auth inc)
            (ec.io.net/send cli-sock
              (http-json-response 403 "Forbidden"
                {:error "blocked by Enchant Biscuit capability gate"
                 :reason (name (or (:reason auth-verdict) :denied))
                 :path path})))

          (and spec-check (not (:safe? spec-check)))
          (do
            (swap! stats update :blocked-speculate inc)
            (ec.io.net/send cli-sock
              (http-json-response 409 "Conflict"
                {:error "blocked by Enchant speculative Datom dry-run"
                 :problems (:problems spec-check)
                 :projected_memory_bytes (:projected-memory-bytes spec-check)})))

          :else
          (let [up-sock (unwrap-ok (ec.io.net/connect-unix upstream-sock :raw) "connect-upstream")]
            (try
              (ec.io.net/send up-sock (:raw req))
              (if upgrade?
                ;; Read 101 Switching Protocols header & splice raw streams bidirectionally!
                (let [r-init (ec.io.net/recv up-sock 0 5000)]
                  (when (and (tuple? r-init) (= :ok (elem r-init 0)))
                    (swap! stats update :hijacks inc)
                    (ec.io.net/send cli-sock (elem r-init 1))
                    (splice-hijack! cli-sock up-sock (atom false))))
                ;; Standard HTTP/1.1 request/response with linearizable Datom commit BEFORE reply!
                (when-let [resp (read-http-frame up-sock 5000)]
                  (let [status-code (parse-int (nth (str/split (:start-line resp) #" ") 1 "500"))]
                    (when (and world (int? status-code) (< status-code 300))
                      (cond
                        create?
                        (let [rj (try (ec.data.json/decode (:body resp)) (catch _ {}))
                              cid (or (get rj "Id") (:name spec))]
                          (record-container! world (assoc spec :id cid :status :created)))

                        :else
                        (when-let [act (container-action-path method path)]
                          (case (:op act)
                            :start  (record-status! world (:id act) :running)
                            :stop   (record-status! world (:id act) :exited)
                            :remove (record-status! world (:id act) :removed)
                            nil)))))
                  (ec.io.net/send cli-sock (:raw resp))))
              (finally
                (try (ec.io.net/close up-sock) (catch _ nil))))))))
    (catch e
      (try
        (ec.io.net/send cli-sock (http-json-response 502 "Bad Gateway" {:error (str e)}))
        (catch _ nil)))
    (finally
      (try (ec.io.net/close cli-sock) (catch _ nil)))))

(defn start-socket-proxy!
  "Start a live Pure-Enchant `podman.sock` Unix-socket HTTP/1.1 + hijack proxy on
   `listen-sock` forwarding to `upstream-sock`.

   opts:
     :listen-sock       path for Enchant proxy Unix socket (e.g. /tmp/enchant-podman.sock)
     :upstream-sock     path for real (or mock) Podman Unix socket
     :world             optional `rig.podman/open-world` Datom mirror
     :root-pub          optional Biscuit root public key
     :token-fn          optional `(fn [http-req] biscuit-token)`
     :now-fn            optional `(fn [] unix-seconds)`
     :strict-speculate? when true, rejects port clashes & memory overruns with HTTP 409"
  [{:keys [listen-sock upstream-sock] :as opts}]
  (when (ec.io.files/exists? listen-sock)
    (ec.io.files/rm listen-sock))
  (let [srv (unwrap-ok (ec.io.net/listen-unix listen-sock :raw) "listen-proxy")
        stop? (atom false)
        stats (atom {:requests 0 :blocked-auth 0 :blocked-speculate 0 :hijacks 0})
        opts2 (assoc opts :stats stats)
        fiber (spawn
               (fn []
                 (try
                   (loop []
                     (when-not @stop?
                       (let [acc (try (ec.io.net/accept srv) (catch _ nil))
                             conn (when (and (tuple? acc) (= :ok (elem acc 0))) (elem acc 1))]
                         (when conn
                           (if @stop?
                             (try (ec.io.net/close conn) (catch _ nil))
                             (spawn (fn [] (handle-proxy-conn! conn opts2)))))
                         (when-not @stop?
                           (recur)))))
                   (finally
                     (try (ec.io.net/close srv) (catch _ nil))))))]
    {:listen-sock listen-sock
     :upstream-sock upstream-sock
     :server srv
     :stop? stop?
     :stats stats
     :fiber fiber}))

(defn stop-socket-proxy!
  "Cleanly stop a running Pure-Enchant `podman.sock` proxy and remove its socket file."
  [h]
  (reset! (:stop? h) true)
  ;; Poke accept loop once so the listener fiber wakes and exits promptly
  (try
    (let [c (ec.io.net/connect-unix (:listen-sock h) :raw)]
      (when (and (tuple? c) (= :ok (elem c 0)))
        (ec.io.net/close (elem c 1))))
    (catch _ nil))
  (try (ec.io.net/close (:server h)) (catch _ nil))
  (ec.system.process/sleep 20)
  (when (ec.io.files/exists? (:listen-sock h))
    (try (ec.io.files/rm (:listen-sock h)) (catch _ nil)))
  :ok)

(defn unix-http-request
  "Send one HTTP/1.1 request over a Unix socket in Pure Enchant and return
   `{:status int :headers {...} :body string :start-line string}`."
  ([sock-path method path] (unix-http-request sock-path method path nil {}))
  ([sock-path method path body-str headers]
   (let [sock (unwrap-ok (ec.io.net/connect-unix sock-path :raw) "client-connect")]
     (try
       (let [b (or body-str "")
             hdr-lines (concat
                        [(str method " " path " HTTP/1.1")
                         "Host: localhost"
                         (str "Content-Length: " (count b))]
                        (map (fn [[k v]] (str k ": " v)) headers))
             raw-req (str (str/join "\r\n" hdr-lines) "\r\n\r\n" b)]
         (ec.io.net/send sock raw-req)
         (let [resp (read-http-frame sock 5000)
               code (when resp (parse-int (nth (str/split (:start-line resp) #" ") 1 "0")))]
           (assoc resp :status code)))
       (finally
         (try (ec.io.net/close sock) (catch _ nil)))))))
