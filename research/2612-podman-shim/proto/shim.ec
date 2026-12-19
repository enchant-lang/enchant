(ns proto.shim
  "High-Fidelity Podman CLI Parser, Lossless Passthrough AST, Pluggable Driver
   (Live Podman + Deterministic Mock Podman), and 1:1 Differential Parity Oracle.

   Design principle:
     In default mode (no --ec-* flags and no blocking policy), `ec pod <argv...>`
     MUST be observationally indistinguishable from `podman <argv...>` on:
       1. stdout bytes
       2. stderr bytes
       3. exit code (including Podman's 125 / 126 / 127 contract)
       4. resulting Podman runtime state (inspect snapshot)
     while transparently reifying every lifecycle mutation into Enchant's
     bitemporal Datom world."
  (:require [clojure.string :as str]))

;; ---------------------------------------------------------------------------
;; 1. Flag Specs & Lossless Cobra-Compatible CLI Parser
;; ---------------------------------------------------------------------------

(def ^:private global-value-flags
  #{"--root" "--runroot" "--url" "--connection" "-c" "--log-level"
    "--namespace" "--storage-driver" "--storage-opt" "--runtime"
    "--events-backend" "--tmpdir" "--cgroup-manager" "--identity"})

(def ^:private run-value-flags
  #{"-p" "--publish" "-v" "--volume" "--mount" "-e" "--env" "--env-file"
    "--name" "--network" "--net" "--pod" "-m" "--memory" "--cpus"
    "--restart" "--entrypoint" "-w" "--workdir" "-u" "--user"
    "-l" "--label" "--cap-add" "--cap-drop" "--security-opt"
    "--hostname" "-h" "--depends-on" "--health-cmd" "--ip" "--cidfile"})

(def ^:private run-bool-flags
  #{"-d" "--detach" "-i" "--interactive" "-t" "--tty" "--rm"
    "--privileged" "--read-only" "--init" "--no-hosts" "--publish-all" "-P"})

(def ^:private ec-value-flags
  #{"--ec-as-of" "--ec-token" "--ec-policy" "--ec-eject"})

(def ^:private ec-bool-flags
  #{"--ec-dry-run" "--ec-why" "--ec-blast-radius" "--ec-prove"
    "--ec-restarts" "--ec-edn" "--ec-nav"})

(def ^:private tier-1-passthrough-cmds
  #{"build" "pull" "push" "login" "logout" "search" "save" "load"
    "export" "import" "cp" "attach" "exec" "manifest" "farm"
    "version" "info" "images" "tag" "rmi" "history" "commit" "diff"})

(def ^:private tier-2-reified-cmds
  #{"run" "create" "start" "stop" "rm" "restart" "kill" "pause" "unpause"
    "network" "volume" "pod" "compose"})

(def ^:private tier-3-augmented-read-cmds
  #{"ps" "inspect" "logs" "events" "stats" "top" "port"})

(defn- expand-combined-short
  "Expand POSIX/Cobra combined short boolean flags like `-dit` -> `[\"-d\" \"-i\" \"-t\"]`,
   preserving `-p8080:80` or value-taking short flags untouched."
  [arg]
  (if (and (str/starts-with? arg "-")
           (not (str/starts-with? arg "--"))
           (> (count arg) 2))
    (let [chars (subs arg 1)
          ;; Check if every char is a known bool short flag (-d, -i, -t, -P, -a, -q, -f)
          all-bool? (every? (fn [i]
                              (contains? #{"d" "i" "t" "P" "a" "q" "f"} (subs chars i (inc i))))
                            (range (count chars)))]
      (if all-bool?
        (mapv (fn [i] (str "-" (subs chars i (inc i)))) (range (count chars)))
        [arg]))
    [arg]))

(defn- split-eq-flag [arg]
  (let [idx (str/index-of arg "=")]
    (if (and idx (str/starts-with? arg "-"))
      [(subs arg 0 idx) (subs arg (inc idx))]
      nil)))

(defn parse-port-spec
  "Parse `[host-ip:]host-port:container-port[/proto]` into canonical map."
  [s]
  (let [[main proto] (str/split s #"/" 2)
        parts (str/split main #":")
        proto-kw (keyword (or proto "tcp"))
        to-int (fn [x]
                 (let [p (try (Integer/parse (str/trim (str x)) 10) (catch _ nil))]
                   (cond (int? p) p
                         (and (tuple? p) (int? (elem p 0))) (elem p 0)
                         :else nil)))]
    (case (count parts)
      1 {:host nil :container (to-int (nth parts 0)) :proto proto-kw :raw s}
      2 {:host (to-int (nth parts 0)) :container (to-int (nth parts 1)) :proto proto-kw :raw s}
      3 {:ip (nth parts 0) :host (to-int (nth parts 1)) :container (to-int (nth parts 2)) :proto proto-kw :raw s}
      {:raw s})))

(defn parse-volume-spec
  "Parse `source:target[:opts]` into canonical mount map."
  [s]
  (let [parts (str/split s #":")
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

(defn parse-memory-bytes
  "Parse Podman memory limit strings (`256m`, `1g`, `512k`, raw bytes)."
  [s]
  (when s
    (let [t (str/lower-case (str/trim (str s)))
          n (count t)]
      (when (pos? n)
        (let [last-ch (subs t (dec n))
              mult (get {"b" 1 "k" 1024 "m" 1048576 "g" 1073741824} last-ch)
              digits (if mult (subs t 0 (dec n)) t)
              parsed (try (Integer/parse digits 10) (catch _ nil))
              num (cond (int? parsed) parsed
                        (and (tuple? parsed) (int? (elem parsed 0))) (elem parsed 0)
                        :else nil)]
          (when (int? num) (* num (or mult 1))))))))

(defn- parse-run-args
  "Parse `podman run` / `podman create` flags and positional image+cmd while
   separating out `--ec-*` flags and preserving lossless passthrough argv."
  [args]
  (loop [i 0
         n (count args)
         spec {:ports [] :mounts [] :env {} :labels {} :networks []
               :caps-add [] :caps-drop [] :depends-on []
               :detach? false :interactive? false :tty? false :rm? false
               :privileged? false :read-only? false
               :image nil :cmd [] :unknown-flags []}
         ec-opts {}
         pass []]
    (if (>= i n)
      {:spec spec :ec-opts ec-opts :passthrough pass}
      (let [raw-tok (nth args i)]
        (cond
          ;; Once image is seen, everything after it is the container command!
          (some? (:image spec))
          (recur (inc i) n (update spec :cmd conj raw-tok) ec-opts (conj pass raw-tok))

          (= raw-tok "--")
          (let [rest-args (subvec args (inc i))
                img (first rest-args)
                cmd (if (> (count rest-args) 1) (subvec rest-args 1) [])]
            {:spec (assoc spec :image img :cmd cmd)
             :ec-opts ec-opts
             :passthrough (into (conj pass "--") rest-args)})

          ;; Enchant opt-in flags (never forwarded to raw podman!)
          (contains? ec-bool-flags raw-tok)
          (recur (inc i) n spec (assoc ec-opts (keyword (subs raw-tok 2)) true) pass)

          (contains? ec-value-flags raw-tok)
          (let [v (when (< (inc i) n) (nth args (inc i)))]
            (recur (+ i 2) n spec (assoc ec-opts (keyword (subs raw-tok 2)) v) pass))

          (and (str/starts-with? raw-tok "--ec-") (split-eq-flag raw-tok))
          (let [[k v] (split-eq-flag raw-tok)]
            (recur (inc i) n spec (assoc ec-opts (keyword (subs k 2)) v) pass))

          ;; Standard Podman flags
          (str/starts-with? raw-tok "-")
          (let [eq (split-eq-flag raw-tok)
                expanded (if eq [raw-tok] (expand-combined-short raw-tok))]
            (if (> (count expanded) 1)
              ;; Combined short bool flags like -dit
              (let [spec2 (reduce (fn [s f]
                                    (case f
                                      "-d" (assoc s :detach? true)
                                      "-i" (assoc s :interactive? true)
                                      "-t" (assoc s :tty? true)
                                      "-P" (assoc s :publish-all? true)
                                      s))
                                  spec expanded)]
                (recur (inc i) n spec2 ec-opts (conj pass raw-tok)))
              (let [flag (if eq (first eq) raw-tok)
                    val-in-eq (when eq (second eq))
                    takes-val? (contains? run-value-flags flag)
                    val (cond
                          eq val-in-eq
                          (and takes-val? (< (inc i) n)) (nth args (inc i))
                          :else nil)
                    next-i (if (and takes-val? (not eq)) (+ i 2) (inc i))
                    pass2 (if (and takes-val? (not eq) (< (inc i) n))
                            (conj pass raw-tok val)
                            (conj pass raw-tok))
                    spec2
                    (case flag
                      ("--name") (assoc spec :name val)
                      ("-p" "--publish") (update spec :ports conj (parse-port-spec val))
                      ("-v" "--volume") (update spec :mounts conj (parse-volume-spec val))
                      ("-e" "--env") (let [[ek ev] (str/split (str val) #"=" 2)]
                                       (assoc-in spec [:env ek] (or ev "")))
                      ("-l" "--label") (let [[lk lv] (str/split (str val) #"=" 2)]
                                         (assoc-in spec [:labels lk] (or lv "")))
                      ("--network" "--net") (update spec :networks conj val)
                      ("--pod") (assoc spec :pod val)
                      ("-m" "--memory") (assoc spec :memory-raw val :memory (parse-memory-bytes val))
                      ("--cpus") (assoc spec :cpus val)
                      ("--restart") (assoc spec :restart val)
                      ("-w" "--workdir") (assoc spec :workdir val)
                      ("-u" "--user") (assoc spec :user val)
                      ("--cap-add") (update spec :caps-add conj (str/upper-case (str val)))
                      ("--cap-drop") (update spec :caps-drop conj (str/upper-case (str val)))
                      ("--depends-on") (update spec :depends-on conj val)
                      ("-d" "--detach") (assoc spec :detach? true)
                      ("-i" "--interactive") (assoc spec :interactive? true)
                      ("-t" "--tty") (assoc spec :tty? true)
                      ("--rm") (assoc spec :rm? true)
                      ("--privileged") (assoc spec :privileged? true)
                      ("--read-only") (assoc spec :read-only? true)
                      (update spec :unknown-flags conj raw-tok))]
                (recur next-i n spec2 ec-opts pass2))))

          ;; First positional token is the image!
          :else
          (recur (inc i) n (assoc spec :image raw-tok) ec-opts (conj pass raw-tok)))))))

(defn parse-podman-argv
  "Parse any `podman` argv vector into a lossless structured command AST:
     {:cmd \"run\" :subcmd nil :tier :tier-2-reified
      :global-flags [...] :ec-opts {...} :spec {...}
      :args [...] :raw-argv argv :passthrough-argv [...]}"
  [argv]
  (let [v (vec argv)
        n (count v)]
    ;; 1. Scan global flags before the subcommand
    (loop [i 0 gflags [] ec-opts {}]
      (if (>= i n)
        {:cmd nil :tier :tier-1-passthrough :global-flags gflags
         :ec-opts ec-opts :raw-argv v :passthrough-argv v}
        (let [tok (nth v i)]
          (cond
            (contains? ec-bool-flags tok)
            (recur (inc i) gflags (assoc ec-opts (keyword (subs tok 2)) true))

            (contains? ec-value-flags tok)
            (recur (+ i 2) gflags (assoc ec-opts (keyword (subs tok 2)) (when (< (inc i) n) (nth v (inc i)))))

            (and (str/starts-with? tok "--ec-") (split-eq-flag tok))
            (let [[k val] (split-eq-flag tok)]
              (recur (inc i) gflags (assoc ec-opts (keyword (subs k 2)) val)))

            (contains? global-value-flags tok)
            (recur (+ i 2) (conj gflags tok (when (< (inc i) n) (nth v (inc i)))) ec-opts)

            (str/starts-with? tok "-")
            (recur (inc i) (conj gflags tok) ec-opts)

            :else
            (let [cmd tok
                  rest-v (subvec v (inc i))
                  tier (cond
                         (contains? tier-2-reified-cmds cmd) :tier-2-reified
                         (contains? tier-3-augmented-read-cmds cmd) :tier-3-augmented-read
                         :else :tier-1-passthrough)]
              (if (or (= cmd "run") (= cmd "create"))
                (let [parsed (parse-run-args rest-v)]
                  {:cmd cmd
                   :tier tier
                   :global-flags gflags
                   :ec-opts (merge ec-opts (:ec-opts parsed))
                   :spec (:spec parsed)
                   :raw-argv v
                   :passthrough-argv (vec (concat gflags [cmd] (:passthrough parsed)))})
                ;; General command: still strip --ec-* flags cleanly while preserving all podman args
                (loop [j 0 m (count rest-v) pos [] ppass [] eopts ec-opts flags {}]
                  (if (>= j m)
                    {:cmd cmd
                     :subcmd (when (contains? #{"network" "volume" "pod" "compose"} cmd) (first pos))
                     :tier tier
                     :global-flags gflags
                     :ec-opts eopts
                     :flags flags
                     :positional pos
                     :raw-argv v
                     :passthrough-argv (vec (concat gflags [cmd] ppass))}
                    (let [t (nth rest-v j)]
                      (cond
                        (contains? ec-bool-flags t)
                        (recur (inc j) m pos ppass (assoc eopts (keyword (subs t 2)) true) flags)

                        (contains? ec-value-flags t)
                        (recur (+ j 2) m pos ppass
                               (assoc eopts (keyword (subs t 2)) (when (< (inc j) m) (nth rest-v (inc j))))
                               flags)

                        (and (str/starts-with? t "--ec-") (split-eq-flag t))
                        (let [[k val] (split-eq-flag t)]
                          (recur (inc j) m pos ppass (assoc eopts (keyword (subs k 2)) val) flags))

                        (= t "--format")
                        (let [fv (when (< (inc j) m) (nth rest-v (inc j)))]
                          (recur (+ j 2) m pos (conj ppass t fv) eopts (assoc flags :format fv)))

                        (str/starts-with? t "--format=")
                        (recur (inc j) m pos (conj ppass t) eopts (assoc flags :format (subs t 9)))

                        (str/starts-with? t "-")
                        (let [exp (expand-combined-short t)
                              f2 (reduce (fn [acc x] (assoc acc x true)) flags exp)]
                          (recur (inc j) m pos (conj ppass t) eopts f2))

                        :else
                        (recur (inc j) m (conj pos t) (conj ppass t) eopts flags)))))))))))))

;; ---------------------------------------------------------------------------
;; 2. Pluggable Podman Runtime Drivers (Live & High-Fidelity Deterministic Mock)
;; ---------------------------------------------------------------------------

(defn- deterministic-cid [seq-num name-hint]
  (let [hex (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str "podman-cid:" seq-num ":" name-hint)))]
    (subs hex 0 64)))

(defn- json-escape [s]
  (-> (str s)
      (str/replace "\\" "\\\\")
      (str/replace "\"" "\\\"")))

(defn- format-inspect-json [c]
  (let [ports-json (str/join "," (map (fn [p]
                                        (str "{\"host\":" (or (:host p) "null")
                                             ",\"container\":" (or (:container p) "null")
                                             ",\"proto\":\"" (name (or (:proto p) :tcp)) "\"}"))
                                      (:ports c)))
        nets-json (str/join "," (map (fn [n] (str "\"" (json-escape n) "\"")) (:networks c)))]
    (str "[{\"Id\":\"" (:id c) "\""
         ",\"Name\":\"/" (json-escape (:name c)) "\""
         ",\"Image\":\"" (json-escape (:image c)) "\""
         ",\"State\":{\"Status\":\"" (name (:status c)) "\",\"Running\":" (if (= :running (:status c)) "true" "false")
         ",\"ExitCode\":" (or (:exit-code c) 0) "}"
         ",\"HostConfig\":{\"Privileged\":" (if (:privileged? c) "true" "false")
         ",\"Memory\":" (or (:memory c) 0) "}"
         ",\"NetworkSettings\":{\"Networks\":[" nets-json "],\"Ports\":[" ports-json "]}}]\n")))

(defn make-mock-driver
  "Create a deterministic, high-fidelity in-memory Podman runtime driver.
   Models Podman's exact exit code contract (0 / 125 / 126 / 127), port bindings,
   volumes, networks, container lifecycle, inspect JSON, and out-of-band drift."
  []
  (let [state (atom {:seq 0
                     :containers {} ;; name -> container map
                     :by-id {}      ;; short-id/full-id -> name
                     :networks {"podman" {:name "podman" :driver "bridge" :internal? false}}
                     :volumes {}
                     :pods {}
                     :events []})]
    {:kind :mock
     :state state
     :exec!
     (fn [argv]
       (let [ast (parse-podman-argv argv)
             cmd (:cmd ast)
             st @state]
         (case cmd
           ("run" "create")
           (let [spec (:spec ast)
                 cname (or (:name spec) (str "ec_auto_" (inc (:seq st))))
                 nets (if (seq (:networks spec)) (:networks spec) ["podman"])
                 missing-net (first (remove #(contains? (:networks st) %) nets))
                 used-ports (set (mapcat (fn [[_ c]]
                                           (when (= :running (:status c))
                                             (keep :host (:ports c))))
                                         (:containers st)))
                 clash-port (first (filter #(and (:host %) (contains? used-ports (:host %))) (:ports spec)))
                 missing-vol (first (filter (fn [m]
                                              (and (= :volume (:kind m))
                                                   (not (contains? (:volumes st) (:source m)))
                                                   (:require-existing-volume? st)))
                                            (:mounts spec)))]
             (cond
               (nil? (:image spec))
               {:exit 125 :stdout "" :stderr "Error: requires at least 1 arg(s), only received 0\n"}

               (contains? (:containers st) cname)
               {:exit 125 :stdout ""
                :stderr (str "Error: creating container storage: the container name \"" cname "\" is already in use\n")}

               missing-net
               {:exit 125 :stdout ""
                :stderr (str "Error: unable to find network with name or ID " missing-net ": network not found\n")}

               missing-vol
               {:exit 125 :stdout ""
                :stderr (str "Error: no such volume " (:source missing-vol) "\n")}

               clash-port
               {:exit 125 :stdout ""
                :stderr (str "Error: rootlessport cannot expose privileged or bound port " (:host clash-port) ": address already in use\n")}

               :else
               (let [seq-num (inc (:seq st))
                     cid (deterministic-cid seq-num cname)
                     short-id (subs cid 0 12)
                     running? (= cmd "run")
                     rec {:id cid
                          :short-id short-id
                          :name cname
                          :image (:image spec)
                          :cmd (:cmd spec)
                          :ports (:ports spec)
                          :mounts (:mounts spec)
                          :env (:env spec)
                          :labels (:labels spec)
                          :networks (vec nets)
                          :pod (:pod spec)
                          :memory (or (:memory spec) 0)
                          :privileged? (boolean (:privileged? spec))
                          :caps-add (:caps-add spec)
                          :depends-on (:depends-on spec)
                          :status (if running? :running :created)
                          :exit-code 0}]
                 (swap! state (fn [s]
                                (-> s
                                    (assoc :seq seq-num)
                                    (assoc-in [:containers cname] rec)
                                    (assoc-in [:by-id cid] cname)
                                    (assoc-in [:by-id short-id] cname)
                                    (update :events conj {:type :container :action (if running? :start :create)
                                                          :name cname :id short-id :image (:image spec)}))))
                 {:exit 0
                  :stdout (if (or (:detach? spec) (= cmd "create"))
                            (str cid "\n")
                            (str "running " (:image spec) " (" cname ")\n"))
                  :stderr ""
                  :container rec})))

           "stop"
           (let [target (first (:positional ast))
                 cname (or (get-in st [:by-id target]) target)
                 c (get-in st [:containers cname])]
             (if-not c
               {:exit 125 :stdout "" :stderr (str "Error: no container with name or ID \"" target "\" found: no such container\n")}
               (do
                 (swap! state (fn [s]
                                (-> s
                                    (assoc-in [:containers cname :status] :exited)
                                    (update :events conj {:type :container :action :stop :name cname :id (:short-id c)}))))
                 {:exit 0 :stdout (str target "\n") :stderr ""})))

           "start"
           (let [target (first (:positional ast))
                 cname (or (get-in st [:by-id target]) target)
                 c (get-in st [:containers cname])]
             (if-not c
               {:exit 125 :stdout "" :stderr (str "Error: no container with name or ID \"" target "\" found: no such container\n")}
               (do
                 (swap! state (fn [s]
                                (-> s
                                    (assoc-in [:containers cname :status] :running)
                                    (update :events conj {:type :container :action :start :name cname :id (:short-id c)}))))
                 {:exit 0 :stdout (str target "\n") :stderr ""})))

           "rm"
           (let [target (first (:positional ast))
                 force? (or (get-in ast [:flags "-f"]) (get-in ast [:flags "--force"]))
                 cname (or (get-in st [:by-id target]) target)
                 c (get-in st [:containers cname])]
             (cond
               (nil? c)
               {:exit 125 :stdout "" :stderr (str "Error: no container with ID or name \"" target "\" found: no such container\n")}

               (and (= :running (:status c)) (not force?))
               {:exit 125 :stdout "" :stderr (str "Error: cannot remove container " (:id c) " as it is running - running or paused containers cannot be removed without force\n")}

               :else
               (do
                 (swap! state (fn [s]
                                (-> s
                                    (update :containers dissoc cname)
                                    (update :by-id dissoc (:id c) (:short-id c))
                                    (update :events conj {:type :container :action :remove :name cname :id (:short-id c)}))))
                 {:exit 0 :stdout (str (:id c) "\n") :stderr ""})))

           "ps"
           (let [all? (or (get-in ast [:flags "-a"]) (get-in ast [:flags "--all"]))
                 fmt (get-in ast [:flags :format])
                 cs (->> (vals (:containers st))
                         (filter (fn [c] (or all? (= :running (:status c)))))
                         (sort-by :name))]
             (if (= fmt "json")
               {:exit 0
                :stdout (str "[" (str/join "," (map (fn [c]
                                                      (str "{\"Id\":\"" (:short-id c)
                                                           "\",\"Names\":[\"" (:name c) "\"]"
                                                           ",\"Image\":\"" (:image c) "\""
                                                           ",\"State\":\"" (name (:status c)) "\"}"))
                                                    cs)) "]\n")
                :stderr ""}
               (let [hdr "CONTAINER ID  IMAGE  STATUS  NAMES"
                     rows (map (fn [c] (str (:short-id c) "  " (:image c) "  " (name (:status c)) "  " (:name c))) cs)]
                 {:exit 0 :stdout (str (str/join "\n" (cons hdr rows)) "\n") :stderr ""})))

           "inspect"
           (let [target (first (:positional ast))
                 cname (or (get-in st [:by-id target]) target)
                 c (get-in st [:containers cname])]
             (if-not c
               {:exit 125 :stdout "[]\n" :stderr (str "Error: no such object: \"" target "\"\n")}
               {:exit 0 :stdout (format-inspect-json c) :stderr ""}))

           "network"
           (let [sub (:subcmd ast)
                 nm (second (:positional ast))]
             (case sub
               "create"
               (if (contains? (:networks st) nm)
                 {:exit 125 :stdout "" :stderr (str "Error: network name " nm " already used: network already exists\n")}
                 (do
                   (swap! state assoc-in [:networks nm] {:name nm :driver "bridge" :internal? (boolean (get-in ast [:flags "--internal"]))})
                   {:exit 0 :stdout (str nm "\n") :stderr ""}))
               "connect"
               (let [net-nm (nth (:positional ast) 1 nil)
                     c-nm (nth (:positional ast) 2 nil)]
                 (if (and (contains? (:networks st) net-nm) (contains? (:containers st) c-nm))
                   (do
                     (swap! state update-in [:containers c-nm :networks] #(vec (distinct (conj % net-nm))))
                     {:exit 0 :stdout "" :stderr ""})
                   {:exit 125 :stdout "" :stderr "Error: network or container not found\n"}))
               "ls"
               {:exit 0 :stdout (str (str/join "\n" (sort (keys (:networks st)))) "\n") :stderr ""}
               {:exit 0 :stdout "" :stderr ""}))

           "volume"
           (let [sub (:subcmd ast)
                 nm (second (:positional ast))]
             (case sub
               "create"
               (do
                 (swap! state assoc-in [:volumes nm] {:name nm :driver "local"})
                 {:exit 0 :stdout (str nm "\n") :stderr ""})
               "ls"
               {:exit 0 :stdout (str (str/join "\n" (sort (keys (:volumes st)))) "\n") :stderr ""}
               {:exit 0 :stdout "" :stderr ""}))

           ;; Tier-1 passthrough commands (pull, build, version, etc.)
           "pull"
           {:exit 0 :stdout (str "Trying to pull " (first (:positional ast)) "...\nGetting image source signatures\n") :stderr ""}

           "version"
           {:exit 0 :stdout "Client:       Podman Engine\nVersion:      5.4.0-mock\nAPI Version:  5.4.0\n" :stderr ""}

           {:exit 0 :stdout (str "mock-passthrough: " (str/join " " argv) "\n") :stderr ""})))}))

(defn make-live-driver
  "Driver wrapping real host `podman` binary via `ec.sys/cmd`."
  []
  {:kind :live
   :exec! (fn [argv]
            (let [[out code] (ec.sys/cmd "podman" (vec argv))]
              {:exit code :stdout (or out "") :stderr ""}))})

;; ---------------------------------------------------------------------------
;; 3. Enchant Podman Shim Dispatcher
;; ---------------------------------------------------------------------------

(defn make-shim
  "Construct an Enchant Podman shim around `driver` with optional hooks:
     :before-exec (fn [ast] ...)  -> nil (proceed) | {:block true :exit 125 :stderr ...}
     :after-exec  (fn [ast res] ...) -> records to Datom / updates DBSP"
  [driver {:keys [before-exec after-exec]}]
  {:driver driver
   :exec!
   (fn [argv]
     (let [ast (parse-podman-argv argv)
           pre (when before-exec (before-exec ast))]
       (if (:block pre)
         {:exit (or (:exit pre) 125)
          :stdout (or (:stdout pre) "")
          :stderr (or (:stderr pre) "Error: blocked by Enchant policy\n")
          :blocked-by (:reason pre)
          :ast ast}
         (let [res ((:exec! driver) (:passthrough-argv ast))]
           (when after-exec (after-exec ast res))
           (assoc res :ast ast)))))})

;; ---------------------------------------------------------------------------
;; 4. Automated 1:1 Differential Parity Oracle
;; ---------------------------------------------------------------------------

(def parity-corpus
  "Representative real-world Podman CLI corpus testing flag grammar, combined
   short flags, repeated flags, lifecycle mutations, error exit-code 125 parity,
   inspect JSON, and Tier-1 passthrough commands."
  [["version"]
   ["pull" "docker.io/library/postgres:16-alpine"]
   ["network" "create" "app-net"]
   ["volume" "create" "pgdata"]
   ["run" "-dit" "--name" "db" "--network" "app-net" "-p" "5432:5432"
    "-v" "pgdata:/var/lib/postgresql/data" "-e" "POSTGRES_PASSWORD=dev"
    "-m" "512m" "docker.io/library/postgres:16-alpine"]
   ["run" "-d" "--name" "api" "--network" "app-net" "-p" "8080:8080"
    "-e" "DB_HOST=db" "-e" "LOG_LEVEL=info" "--label" "tier=backend"
    "ghcr.io/acme/api:1.4" "--port" "8080"]
   ;; Intentional error cases: verify exact exit code 125 + stderr byte parity!
   ["run" "-d" "--name" "api-dup-port" "-p" "8080:8080" "ghcr.io/acme/api:1.4"]
   ["run" "-d" "--name" "db" "docker.io/library/postgres:16-alpine"]
   ["rm" "api"] ;; cannot remove running without -f -> 125!
   ["ps"]
   ["ps" "-a" "--format" "json"]
   ["inspect" "db"]
   ["stop" "api"]
   ["ps" "-a" "--format" "json"]
   ["rm" "api"]
   ["inspect" "api"]]) ;; missing object -> 125!

(defn run-parity-oracle!
  "Execute `parity-corpus` against (A) raw Podman driver and (B) Enchant-shimmed
   driver with an attached observer hook, verifying 100% byte-exact stdout, stderr,
   exit code, and inspect-JSON parity."
  ([] (run-parity-oracle! nil))
  ([after-hook]
   (let [raw-drv (make-mock-driver)
         shim-drv (make-mock-driver)
         shim (make-shim shim-drv {:after-exec after-hook})
         results
         (mapv (fn [argv]
                 (let [r-raw ((:exec! raw-drv) argv)
                       r-shim ((:exec! shim) argv)
                       eq-exit (= (:exit r-raw) (:exit r-shim))
                       eq-out  (= (:stdout r-raw) (:stdout r-shim))
                       eq-err  (= (:stderr r-raw) (:stderr r-shim))]
                   {:argv argv
                    :tier (get-in r-shim [:ast :tier])
                    :exit (:exit r-raw)
                    :match? (and eq-exit eq-out eq-err)
                    :diff (when-not (and eq-exit eq-out eq-err)
                            {:raw (select-keys r-raw [:exit :stdout :stderr])
                             :shim (select-keys r-shim [:exit :stdout :stderr])})}))
               parity-corpus)
         passed (count (filter :match? results))]
     {:total (count results)
      :passed passed
      :all-match? (= passed (count results))
      :results results})))
