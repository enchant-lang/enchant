(ns proto.security
  "Cryptographic Capability Gate (`auth` Biscuit tokens) + Homoiconic Formal
   Isolation Proofs & Inverse Container Placement (`smt` + live Z3 5.1.0).

   Shows two things raw Podman cannot do on its own:
     1. Replace ambient rootless-socket god-mode with offline-attenuable Ed25519
        Biscuit tokens scoped to image prefixes, non-privileged execution,
        zero host-socket mounts, and cryptographic TTLs.
     2. Mathematically PROVE (UNSAT) that no multi-hop network/privilege escalation
        path reaches a secrets vault — or synthesize the exact attack witness (SAT)
        — AND solve optimal anti-affinity container placement via Z3."
  (:require [auth :as auth]
            [clojure.string :as str]
            [proto.shim :as shim]
            [smt :as smt]))

(defn now-us [] (ec.core.time/monotonic-time :microsecond))

;; ---------------------------------------------------------------------------
;; 1. Biscuit Capability Gate for Podman Commands
;; ---------------------------------------------------------------------------

(defn- image-repo-prefix [image]
  (let [s (str (or image ""))
        parts (str/split s #"/")]
    (if (>= (count parts) 2)
      (str (nth parts 0) "/" (nth parts 1))
      s)))

(defn- dangerous-host-mount? [mounts]
  (boolean
   (some (fn [m]
           (and (= :bind (:kind m))
                (or (= "/" (:source m))
                    (str/starts-with? (:source m) "/etc")
                    (str/starts-with? (:source m) "/var/run")
                    (str/includes? (:source m) "podman.sock")
                    (str/includes? (:source m) "docker.sock"))))
         mounts)))

(defn mint-ops-token
  "Mint a root operator Biscuit token granting container lifecycle rights for `allowed-repo`."
  [root-kp allowed-repo]
  (auth/issue root-kp
              [["org" "acme"]
               ["right" "container" "run"]
               ["right" "container" "ps"]
               ["right" "container" "logs"]
               ["right" "container" "stop"]
               ["allowed_repo" allowed-repo]]))

(defn attenuate-for-agent
  "Offline-attenuate an operator token for an autonomous AI agent or CI runner:
     - Cryptographic TTL (`time($t), $t < expiry-unix`)
     - Must NOT request `--privileged`
     - Must NOT bind-mount sensitive host paths or sockets"
  [token expiry-unix]
  (auth/attenuate
   token
   {:facts [["actor" "coding-agent"]]
    :checks [(auth/ttl-check "t" {:date expiry-unix})
             (auth/check [{:body [["privileged" "false"]]}])
             (auth/check [{:body [["host_mount" "false"]]}])]}))

(defn- pred [nm & terms]
  {:name nm :terms (vec terms)})

(defn authorize-podman-argv
  "Authorize a parsed Podman CLI command against a Biscuit `token` under `root-pub`
   at timestamp `now-unix`. Pure, deterministic, offline Datalog evaluation."
  [root-pub token argv now-unix]
  (let [t0 (now-us)
        ast (shim/parse-podman-argv argv)
        cmd (or (:cmd ast) "")
        spec (:spec ast)
        priv-str (if (:privileged? spec) "true" "false")
        mount-str (if (dangerous-host-mount? (:mounts spec)) "true" "false")
        repo (if spec (image-repo-prefix (:image spec)) "none")
        facts (cond-> [["time" {:date now-unix}]
                       ["op" cmd]
                       ["privileged" priv-str]
                       ["host_mount" mount-str]]
                spec (conj ["req_repo" repo]))
        policies (if (or (= cmd "run") (= cmd "create"))
                   [(auth/deny [(pred "privileged" "true")])
                    (auth/deny [(pred "host_mount" "true")])
                    (auth/allow [(pred "right" "container" "run")
                                 (pred "allowed_repo" {:var "r"})
                                 (pred "req_repo" {:var "r"})])]
                   [(auth/allow [(pred "right" "container" {:var "op"})
                                 (pred "op" {:var "op"})])])
        ctx (auth/context {:facts facts :policies policies})
        verdict (auth/authorize root-pub token ctx)
        t1 (now-us)]
    (assoc verdict :cmd cmd :repo repo :latency-us (- t1 t0))))

;; ---------------------------------------------------------------------------
;; 2. Live Z3 Runner (with graceful fallback)
;; ---------------------------------------------------------------------------

(defn run-z3
  "Invoke local Z3 solver on homoiconic SMT-LIB text.
   Returns `{:available? true :status :sat|:unsat :raw ... :latency-us ...}`."
  [smt-text tag]
  (let [t0 (now-us)
        tmp (str "/tmp/enchant_podman_" tag ".smt2")]
    (ec.io.files/write tmp smt-text)
    (let [res (try
                (ec.sys/cmd "z3" [tmp])
                (catch _
                  (try
                    (ec.sys/cmd "/home/othman/.nix-profile/bin/z3" [tmp])
                    (catch _ nil))))
          t1 (now-us)]
      (if (and (vector? res) (>= (count res) 2) (string? (nth res 0)))
        (let [out (str/trim (nth res 0))
              first-line (first (str/split-lines out))]
          (if (or (= first-line "sat") (= first-line "unsat"))
            {:available? true
             :status (if (= first-line "sat") :sat :unsat)
             :raw out
             :latency-us (- t1 t0)}
            {:available? false :raw out :latency-us (- t1 t0)}))
        {:available? false :latency-us (- t1 t0)}))))

;; ---------------------------------------------------------------------------
;; 3. Homoiconic Z3 SMT Proof: Container Network & Privilege Isolation
;; ---------------------------------------------------------------------------

(defn- shares-network? [a b]
  (boolean (some (set (:networks a)) (:networks b))))

(defn encode-isolation-smt
  "Encode multi-hop lateral-movement & host-escape reachability over a container
   fleet as pure Enchant SMT-LIB forms (`QF_LIA`).

   Each container i has reachability vars `reach_t_i` (Bool) for hop t = 0..max-hops:
     - t=0: `reach_0_i` is true iff container i is internet-exposed (publishes host port).
     - t+1: container j is reachable at hop t+1 if:
         (a) already reachable at hop t, OR
         (b) shares a Podman network with some container i reachable at hop t, OR
         (c) some reachable container i has host-escape capability (`--privileged`
             or mounts `podman.sock` / `docker.sock`), compromising the whole host!
   Property checked: Exists hop `max-hops` where any `:vault?` container is reachable!
     - `:unsat` => MATHEMATICALLY PROVEN ISOLATED across all multi-hop paths!
     - `:sat`   => Attack path exists; Z3 model + BFS reconstructs the exact witness!"
  [containers max-hops]
  (let [n (count containers)
        decls (mapcat (fn [t]
                        (map (fn [i]
                               (smt/declare-const (smt/sym 'reach_ t "_" i) 'Bool))
                             (range n)))
                      (range (inc max-hops)))
        init (mapv (fn [i]
                     (let [c (nth containers i)]
                       (smt/assert (list '= (smt/sym 'reach_ 0 "_" i) (boolean (:public? c))))))
                   (range n))
        steps (mapcat
               (fn [t]
                 (map (fn [j]
                        (let [cj (nth containers j)
                              prev-j (smt/sym 'reach_ t "_" j)
                              next-j (smt/sym 'reach_ (inc t) "_" j)
                              ;; Containers i that can reach j in 1 hop
                              predecessors
                              (keep (fn [i]
                                      (when (not= i j)
                                        (let [ci (nth containers i)]
                                          (when (or (shares-network? ci cj)
                                                    (:privileged? ci)
                                                    (:socket-mount? ci))
                                            (smt/sym 'reach_ t "_" i)))))
                                    (range n))
                              rhs (if (seq predecessors)
                                    (apply list 'or prev-j predecessors)
                                    prev-j)]
                          (smt/assert (list '= next-j rhs))))
                      (range n)))
               (range max-hops))
        vault-idxs (keep-indexed (fn [i c] (when (:vault? c) i)) containers)
        bad (if (seq vault-idxs)
              (smt/assert (apply list 'or (map (fn [i] (smt/sym 'reach_ max-hops "_" i)) vault-idxs)))
              (smt/assert 'false))]
    (vec (concat [(list 'set-logic 'QF_LIA)]
                 decls
                 init
                 steps
                 [bad
                  '(check-sat)
                  '(get-model)]))))

(defn- bfs-attack-witness
  "Reconstruct the shortest concrete lateral-movement path from any `:public?`
   container to any `:vault?` container for human-readable diagnostics."
  [containers]
  (let [by-name (into {} (map (fn [c] [(:name c) c]) containers))
        starts (mapv :name (filter :public? containers))
        targets (set (map :name (filter :vault? containers)))
        neighbors (fn [nm]
                    (let [ci (get by-name nm)]
                      (keep (fn [cj]
                              (when (and (not= nm (:name cj))
                                         (or (shares-network? ci cj)
                                             (:privileged? ci)
                                             (:socket-mount? ci)))
                                {:to (:name cj)
                                 :via (cond
                                        (:socket-mount? ci) :host-socket-escape
                                        (:privileged? ci) :privileged-escape
                                        :else (first (filter (set (:networks ci)) (:networks cj))))}))
                            containers)))]
    (loop [q (mapv (fn [s] {:at s :path [s] :vias []}) starts)
           seen (set starts)]
      (if (empty? q)
        nil
        (let [cur (first q)
              rest-q (subvec q 1)]
          (if (contains? targets (:at cur))
            {:path (:path cur) :hops (:vias cur)}
            (let [nxts (remove #(contains? seen (:to %)) (neighbors (:at cur)))
                  enq (mapv (fn [e]
                              {:at (:to e)
                               :path (conj (:path cur) (:to e))
                               :vias (conj (:vias cur) (:via e))})
                            nxts)]
              (recur (into rest-q enq) (into seen (map :to nxts))))))))))

(defn prove-isolation
  "Run formal SMT isolation proof over `containers` (with live Z3 5.1.0!)."
  [containers max-hops tag]
  (let [forms (encode-isolation-smt containers max-hops)
        text (smt/script forms)
        z3 (run-z3 text tag)
        witness (bfs-attack-witness containers)
        verdict (if (:available? z3) (:status z3) (if witness :sat :unsat))]
    {:verdict verdict
     :isolated? (= :unsat verdict)
     :witness witness
     :smt-form-count (count forms)
     :z3 z3}))

;; ---------------------------------------------------------------------------
;; 4. Inverse Placement Synthesis (`QF_LIA` in Z3)
;; ---------------------------------------------------------------------------

(defn encode-placement-smt
  "Given containers with `:memory-mb`, host count `num-hosts`, per-host memory cap
   `host-cap-mb`, `:anti-affinity` pairs `[[i j] ...]`, and `:colocate` pairs `[[i j] ...]`,
   encode placement synthesis as pure Enchant QF_LIA SMT forms."
  [{:keys [containers num-hosts host-cap-mb anti-affinity colocate]}]
  (let [n (count containers)
        decls (mapv (fn [i] (smt/declare-const (smt/sym 'host_ i) 'Int)) (range n))
        bounds (mapv (fn [i]
                       (smt/assert (list 'and
                                         (list '>= (smt/sym 'host_ i) 0)
                                         (list '< (smt/sym 'host_ i) num-hosts))))
                     (range n))
        cap-constraints
        (mapv (fn [h]
                (let [terms (map (fn [i]
                                   (list 'ite (list '= (smt/sym 'host_ i) h)
                                         (:memory-mb (nth containers i))
                                         0))
                                 (range n))]
                  (smt/assert (list '<= (apply list '+ terms) host-cap-mb))))
              (range num-hosts))
        anti (mapv (fn [[i j]]
                     (smt/assert (list 'distinct (smt/sym 'host_ i) (smt/sym 'host_ j))))
                   anti-affinity)
        coloc (mapv (fn [[i j]]
                      (smt/assert (list '= (smt/sym 'host_ i) (smt/sym 'host_ j))))
                    colocate)]
    (vec (concat [(list 'set-logic 'QF_LIA)]
                 decls bounds cap-constraints anti coloc
                 ['(check-sat)
                  '(get-model)]))))

(defn- parse-z3-host-assignments [raw containers]
  (let [lines (str/split-lines (or raw ""))]
    (reduce (fn [acc idx]
              (let [sym-name (str "host_" idx)
                    hit (some (fn [line-idx]
                                (let [l (nth lines line-idx)]
                                  (when (str/includes? l (str "(define-fun " sym-name " "))
                                    (let [val-line (if (< (inc line-idx) (count lines))
                                                     (str/trim (nth lines (inc line-idx)))
                                                     "")
                                          cleaned (str/replace val-line #"[^0-9]" "")
                                          parsed (try (Integer/parse cleaned 10) (catch _ nil))]
                                      (cond (int? parsed) parsed
                                            (and (tuple? parsed) (int? (elem parsed 0))) (elem parsed 0)
                                            :else nil)))))
                              (range (count lines)))]
                (if (int? hit)
                  (assoc acc (:name (nth containers idx)) hit)
                  acc)))
            {}
            (range (count containers)))))

(defn synthesize-placement
  "Synthesize a mathematically verified multi-host container placement via Z3."
  [spec]
  (let [forms (encode-placement-smt spec)
        text (smt/script forms)
        z3 (run-z3 text "placement")
        assignment (when (= :sat (:status z3))
                     (parse-z3-host-assignments (:raw z3) (:containers spec)))]
    {:feasible? (= :sat (:status z3))
     :assignment assignment
     :smt-form-count (count forms)
     :z3 z3}))
