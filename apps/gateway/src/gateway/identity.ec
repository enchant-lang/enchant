;; ec/api/identity.ec — who is asking: the kernel first, then the realm.
;;
;; A principal is a uid (kernel: SO_PEERCRED on Unix sockets, the
;; /proc/net/tcp owner on loopback TCP) plus the ids of the program behind
;; it, most specific first:
;;
;;   realm:<tenant>@<entry>   stated by an enchant-native runtime about the
;;                            program it is running (ec.broker/rpc adds it; Enchant
;;                            code cannot replace it)
;;   script:<abs path>        the file an interpreter runs, from /proc
;;   exe:<abs path>           the executable
;;   unit:<name.service>      the systemd service (work serve, user units)
;;
;; A peer of another uid gets those ids prefixed with `uid<N>:` — a shared
;; binary is one program per user. Across uids the broker cannot read a
;; caller's /proc/<pid>/exe or cwd without CAP_SYS_PTRACE; it then knows the
;; caller by absolute script paths, its unit and its uid.
;;
;; A realm statement is accepted only from an enchant-native process, and
;; only names a tenant of that process. It is as strong as the realm's own
;; isolation: a tenant allowed raw sockets (`:net` capability) could forge a
;; sibling's statement, so a realm host that runs untrusted tenants denies
;; them `:net` and leaves them `integrations.gateway.client` as their only way out.
(ns ^:native gateway.identity
  (:require [clojure.string :as str]))

(defn- proc-link [pid what]
  (let [r (ec.io.files/read-link (str "/proc/" pid "/" what))]
    (when (and (vector? r) (= :ok (first r))) (second r))))

(defn- argv-of [pid]
  (let [raw (try (str (ec.io.files/read (str "/proc/" pid "/cmdline"))) (catch e ""))]
    (vec (remove empty? (str/split raw "\u0000")))))

(defn- basename [p] (let [i (str/last-index-of p "/")] (if i (subs p (inc i)) p)))

(defn interpreter-exe?
  "Whether `exe` runs other programs (so granting it grants all of them)."
  [exe]
  (let [b (basename (or exe ""))]
    (or (contains? #{"enchant-native" "ec" "bl" "beam.smp" "node" "bash" "sh" "ruby" "perl" "deno" "bun"} b)
        (str/starts-with? b "python"))))

(defn- enchant? [exe argv]
  (or (= "enchant-native" (basename (or exe "")))
      (= "enchant-native" (basename (or (first argv) "")))))

(defn- absolute [cwd p]
  (cond (str/starts-with? p "/") (ec.io.files/expand-path p)
        cwd (ec.io.files/expand-path (str cwd "/" p))
        :else nil))

(defn- script-of
  "For an interpreter, the first argument that names an existing file."
  [exe argv cwd]
  (when (or (interpreter-exe? exe) (and (nil? exe) (interpreter-exe? (first argv))))
    (some (fn [a]
            (when-not (str/starts-with? a "-")
              (let [p (absolute cwd a)]
                (when (and p (ec.io.files/file? p)) p))))
          (rest argv))))

(defn- unit-of [pid]
  (let [raw (try (str (ec.io.files/read (str "/proc/" pid "/cgroup"))) (catch e ""))
        path (some (fn [l] (when (str/starts-with? l "0::") (subs l 3))) (str/split-lines raw))
        seg (when path (basename (str/trim path)))]
    (when (and seg (str/ends-with? seg ".service") (not (str/starts-with? seg "user@")))
      seg)))

(defn- realm-id
  "A realm statement → its id, when it may be believed for this process."
  [realm exe argv script]
  (when (and (map? realm) (string? (:entry realm)) (enchant? exe argv))
    (let [tenant (str (or (:tenant realm) "main"))
          entry (:entry realm)]
      ;; A single-program process may only state the script /proc shows.
      (when (or (not= tenant "main") (nil? script) (= entry script))
        (str "realm:" tenant "@" entry)))))

(defn identify
  "Everything the broker may say about a peer. `peer` is {:uid :pid?};
   `realm` is the runtime's statement, if any."
  ([peer] (identify peer nil))
  ([peer realm]
   (let [pid (:pid peer)
         exe (when pid (proc-link pid "exe"))
         cwd (when pid (proc-link pid "cwd"))
         argv (if pid (argv-of pid) [])
         script (when pid (script-of exe argv cwd))
         unit (when pid (unit-of pid))
         rid (when pid (realm-id realm exe argv script))
         ids (vec (concat (when rid [rid])
                          (when script [(str "script:" script)])
                          (when exe [(str "exe:" exe)])
                          (when unit [(str "unit:" unit)])))]
     {:uid (:uid peer) :pid pid :exe exe :script script :unit unit :realm rid
      :ids ids :program (first ids) :interpreter (interpreter-exe? exe)})))

(defn scoped
  "Ids of a peer of another uid carry that uid."
  [ident own-uid]
  (if (= (:uid ident) own-uid)
    ident
    (let [ids (mapv #(str "uid" (:uid ident) ":" %) (:ids ident))]
      (assoc ident :ids ids :program (first ids)))))
