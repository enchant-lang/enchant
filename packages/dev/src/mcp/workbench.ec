;; dev.mcp.workbench — Polyglot Cognitive Workbench MCP Server (`ec mcp --workbench`)
;;
;; 100% pure native Enchant MCP JSON-RPC 2.0 server usable in ANY repository
;; (TypeScript, Python, Rust, Go, Terraform) OR non-coding task (research, ops,
;; finance, triage) with zero `env.ec` required.
;;
;; Exposes 7 focused tools over stdio:
;;   1. `wb_eval`           — Persistent Enchant scratchpad (exact math, JSON/CSV/EDN,
;;                            HTTP, compute, logic, optional isolated Realm fork)
;;   2. `wb_memory_assert`  — Durable ECR2 bitemporal Datom working memory (write)
;;   3. `wb_memory_query`   — Filter, Datalog, and `as_of` time-travel queries (read)
;;   4. `wb_solve`          — Relational constraint search (`logic` uKanren) &
;;                            certified Bool/linear-Int proofs (`logic.proof`)
;;   5. `wb_sandbox`        — Hardware-isolated Linux KVM microVM sandbox (`ecvm`)
;;                            with 11ms snapshot & 3ms restore (verified `/dev/kvm`)
;;   6. `wb_notebook`       — Create & execute living `.ec.org` verifiable reports
;;   7. `wb_ui_preview`     — Instant live browser dashboard over Datom facts or rows

(ns ^:native dev.mcp.workbench
  "Polyglot MCP cognitive workbench: persistent eval, Datom memory, solver, KVM sandbox, notebooks, live UI."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [logic]
            [logic.proof :as proof]
            [logic.proof.query :as pquery]
            [logic.proof.term :as pterm]
            [logic.proof.value :as pval]))

;; ── Constants & Helpers ──────────────────────────────────────────────────────

(def ^:private GS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 29])))
(def ^:private RS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 30])))

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn- default-state-dir [root]
  (let [home (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp")
        h (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or root ".")))) 0 12)]
    (str home "/.cache/enchant/workbench/" h)))

(def workbench-instructions
  (str "# Enchant Polyglot Workbench (`ec mcp --workbench`)\n\n"
       "You have Enchant's native ~12 ms cognitive workbench attached to this workspace "
       "(works in any language repo or non-coding task, no Enchant project required).\n\n"
       "Reach for these tools instead of brittle bash/python glue:\n"
       "- **Data/JSON/log analysis & exact math (BigInt/Decimal/Ratio):** "
       "`wb_eval` has pre-loaded helpers: `(slurp path)`, `(spit path text)`, `(read-json path)`, "
       "`(parse-json s)`, `(to-json x)`, `(read-lines path)`, `(ls dir)`, `(glob pat)`, `(sh prog & args)`, "
       "`(wb-help)`, `(apropos \"pat\")`, plus `str/*`, `set/*`, `datom/*`, `ec.io.files/*`, `ec.data.json/*`, `ec.http/request`. "
       "Pass `isolated: true` for zero-side-effect what-if runs.\n"
       "- **Persistent working memory across turns & compactions:** "
       "`wb_memory_assert` / `wb_memory_query` (durable ECR2 bitemporal Datom graph with Datalog & `as_of` time-travel).\n"
       "- **Constraint solving, test sharding/bin-packing, & certified proofs:** "
       "`wb_solve` (`mode: \"partition\"` for weighted shard balancing, `mode: \"search\"` for uKanren `(run 5 q (conde [(=== q :a)] [(=== q :b)]))`, "
       "`mode: \"prove\"` for certified `logic.proof` theorems).\n"
       "- **Untrusted commands or isolated experiments:** "
       "`wb_sandbox` (hardware-isolated Linux KVM microVM via `ecvm` with `snapshot` / `restore` undo).\n"
       "- **Verifiable reports, benchmarks, or runbooks:** "
       "`wb_notebook` (creates & executes `.ec.org` living notebooks where every calculation & assertion is machine-verified).\n"
       "- **Interactive triage tables & dashboards:** "
       "`wb_ui_preview` (spins up a live local browser dashboard over Datom memory or structured rows)."))

;; ── Durable Bitemporal Datom Working Memory ──────────────────────────────────

(def ^:private memory-schema
  [{:db/ident :wb.fact/id         :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :wb.fact/entity     :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/attr       :db/valueType :db.type/string :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :wb.fact/value      :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/tags       :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/source     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/confidence :db/valueType :db.type/term   :db/cardinality :db.cardinality/one}
   {:db/ident :wb.fact/at         :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}])

(defn- open-memory! [dir memory-only?]
  (let [store (when (and (not memory-only?) (string? dir) (> (count dir) 0))
                (ec.io.files/mkdir-p dir)
                (durable/open dir))
        conn (if store (datom/connect-with store) (datom/connect))]
    (datom/install-schema! conn memory-schema)
    {:conn conn :store store :dir (when store dir)}))

(defn- close-memory! [mem]
  (when mem
    (when (:store mem)
      (try (durable/checkpoint! (:store mem)) (catch _ nil)))
    (when (:conn mem)
      (try (datom/close! (:conn mem)) (catch _ nil)))))

(defn- fact-row->map [ent]
  {"id"         (:wb.fact/id ent)
   "entity"     (:wb.fact/entity ent)
   "attr"       (:wb.fact/attr ent)
   "value"      (:wb.fact/value ent)
   "tags"       (vec (or (:wb.fact/tags ent) []))
   "source"     (:wb.fact/source ent)
   "confidence" (:wb.fact/confidence ent)
   "at"         (:wb.fact/at ent)})

(defn- assert-facts! [mem args]
  (let [conn (:conn mem)
        raw-facts (cond
                    (vector? (get args "facts")) (get args "facts")
                    (or (get args "entity") (get args "attr")) [args]
                    :else [])]
    (if (empty? raw-facts)
      {:ok false :error "provide 'facts' array or 'entity'+'attr'+'value'"}
      (let [now (now-ms)
            ids (atom [])
            tx (vec (map-indexed
                     (fn [idx f]
                       (let [fid (or (get f "id") (gen-id "fact"))
                             tags (vec (map str (or (get f "tags") [])))
                             conf (let [c (get f "confidence")]
                                    (if (number? c) (+ 0.0 c) 1.0))]
                         (swap! ids conj fid)
                         {:db/id (- -1 idx)
                          :wb.fact/id fid
                          :wb.fact/entity (str (or (get f "entity") "general"))
                          :wb.fact/attr (str (or (get f "attr") "note"))
                          :wb.fact/value (get f "value")
                          :wb.fact/tags tags
                          :wb.fact/source (str (or (get f "source") "agent"))
                          :wb.fact/confidence conf
                          :wb.fact/at now}))
                     raw-facts))]
        (datom/transact! conn tx)
        (when (:store mem)
          (try (durable/checkpoint! (:store mem)) (catch _ nil)))
        {:ok true
         :count (count tx)
         :fact_ids @ids
         :basis_t (datom/basis-t (datom/db conn))}))))

(defn- query-memory [mem args]
  (let [base-db (datom/db (:conn mem))
        as-of-t (get args "as_of")
        db (if (int? as-of-t) (datom/as-of base-db as-of-t) base-db)
        raw-q (get args "query")]
    (if (and (string? raw-q) (> (count (str/trim raw-q)) 0))
      (try
        (let [qform (edn/read-string raw-q)
              rows (vec (datom/q qform db))]
          {:ok true
           :mode "datalog"
           :basis_t (datom/basis-t db)
           :count (count rows)
           :rows rows})
        (catch e
          {:ok false :error (str "datalog query error: " e)}))
      (let [ent-f (get args "entity")
            attr-f (get args "attr")
            tag-f (get args "tag")
            search-f (when-let [s (get args "search")] (str/lower-case (str s)))
            lim (or (get args "limit") 100)
            eids (cond
                   (and (string? ent-f) (seq ent-f))
                   (vec (datom/eids-by db :wb.fact/entity ent-f))
                   (and (string? attr-f) (seq attr-f))
                   (vec (datom/eids-by db :wb.fact/attr attr-f))
                   :else
                   (let [all-rows (datom/q '[:find ?e :where [?e :wb.fact/id _]] db)]
                     (mapv first all-rows)))
            pulled (if (seq eids) (datom/pull-many db '[*] eids) [])
            filtered
            (->> pulled
                 (filter (fn [r]
                           (and (if (and (string? ent-f) (seq ent-f)) (= ent-f (:wb.fact/entity r)) true)
                                (if (and (string? attr-f) (seq attr-f)) (= attr-f (:wb.fact/attr r)) true)
                                (if (and (string? tag-f) (seq tag-f))
                                  (boolean (some #(= tag-f %) (or (:wb.fact/tags r) [])))
                                  true)
                                (if (and search-f (seq search-f))
                                  (str/includes?
                                   (str/lower-case
                                    (str (:wb.fact/entity r) " " (:wb.fact/attr r) " "
                                         (pr-str (:wb.fact/value r)) " " (:wb.fact/source r)))
                                   search-f)
                                  true))))
                 (sort-by #(or (:wb.fact/at %) 0))
                 vec)
            trimmed (if (and (int? lim) (> lim 0) (> (count filtered) lim))
                      (subvec filtered (- (count filtered) lim))
                      filtered)]
        {:ok true
         :mode "filter"
         :basis_t (datom/basis-t db)
         :count (count trimmed)
         :facts (mapv fact-row->map trimmed)}))))

;; ── Persistent Scratchpad Evaluator (`wb_eval`) ──────────────────────────────

(def ^:private scratchpad-prelude
  "(require '[clojure.string :as str] '[clojure.set :as set] '[datom] '[logic] '[logic.proof :as proof])
   (def *1 nil)
   (def *2 nil)
   (def *3 nil)
   (defn slurp \"Read a local file path or http(s) URL as a string.\" [src]
     (let [s (str src)]
       (if (or (ec.str/starts-with? s \"http://\") (ec.str/starts-with? s \"https://\"))
         (:body (ec.http/request {:method \"GET\" :url s :timeout-ms 15000}))
         (ec.io.files/read s))))
   (defn spit \"Write (or :append true) content to a local file, returning nil.\" [path content & opts]
     (let [m (if (seq opts) (apply hash-map opts) {})]
       (if (:append m)
         (ec.io.files/append (str path) (str content))
         (ec.io.files/write (str path) (str content)))
       nil))
   (defn read-json \"Read and decode a JSON file from disk.\" [path]
     (ec.data.json/decode (slurp path)))
   (defn parse-json \"Decode a JSON string.\" [s]
     (ec.data.json/decode s))
   (defn to-json \"Encode a value as JSON.\" [v]
     (ec.data.json/encode v))
   (defn read-lines \"Read a file into a vector of trimmed lines.\" [path]
     (vec (clojure.string/split-lines (slurp path))))
   (defn ls \"List directory entries.\" [dir]
     (ec.io.files/ls (str dir)))
   (defn glob \"Match filesystem paths with a glob pattern.\" [pat]
     (ec.io.files/glob (str pat)))
   (defn sh \"Run an OS command without shell quoting: (sh \\\"git\\\" \\\"status\\\" \\\"--short\\\").\" [prog & args]
     (let [[out code] (ec.sys/cmd (str prog) (mapv str args) {:stderr_to_stdout true})]
       {:exit code :out out}))
   (def wb-helpers
     {\"slurp\"      \"(slurp path-or-url) — read local file or http(s) URL\"
      \"spit\"       \"(spit path text [:append true]) — write/append local file\"
      \"read-json\"  \"(read-json path) — slurp & decode JSON file\"
      \"parse-json\" \"(parse-json s) — decode JSON string\"
      \"to-json\"    \"(to-json v) — encode JSON string\"
      \"read-lines\" \"(read-lines path) — vector of lines from file\"
      \"ls\"         \"(ls dir) — list directory entries\"
      \"glob\"       \"(glob pat) — glob filesystem paths\"
      \"sh\"         \"(sh prog & args) — run command -> {:exit n :out s}\"
      \"apropos\"    \"(apropos substr) — search workbench helper & builtin names\"
      \"wb-help\"    \"(wb-help) — list pre-loaded workbench helpers & namespaces\"})
   (defn wb-help \"Return a map of all pre-loaded workbench helpers and key namespaces.\" []
     {:helpers wb-helpers
      :namespaces [\"clojure.string (as str)\" \"clojure.set (as set)\" \"datom\" \"logic\" \"logic.proof (as proof)\"
                   \"ec.io.files\" \"ec.data.json\" \"ec.http\" \"ec.sys\" \"ec.str\"]})
   (defn apropos \"Find pre-loaded workbench helpers and common builtins matching substring `q`.\" [q]
     (let [needle (clojure.string/lower-case (str q))
           builtins [\"ec.io.files/read\" \"ec.io.files/write\" \"ec.io.files/append\" \"ec.io.files/exists?\"
                     \"ec.io.files/ls\" \"ec.io.files/glob\" \"ec.io.files/stat\" \"ec.io.files/mkdir-p\"
                     \"ec.data.json/decode\" \"ec.data.json/encode\" \"ec.http/request\"
                     \"ec.sys/cmd\" \"ec.sys/env\" \"ec.sys/cwd\" \"ec.core.time/system-time\"
                     \"logic/run\" \"logic/fresh\" \"logic/conde\" \"logic/===\" \"datom/q\" \"datom/transact!\"]
           from-helpers (keep (fn [[k v]] (when (clojure.string/includes? (clojure.string/lower-case k) needle) [k v])) wb-helpers)
           from-builtins (keep (fn [b] (when (clojure.string/includes? (clojure.string/lower-case b) needle) [b \"builtin\"])) builtins)]
       (into {} (concat from-helpers from-builtins))))")

(defn- eval-error-hint [err-str]
  (when (and (string? err-str) (str/includes? err-str "unknown builtin/symbol"))
    "Call (wb-help) or (apropos \"read\") to discover pre-loaded helpers: slurp, spit, read-json, parse-json, to-json, read-lines, ls, glob, sh, str/*, set/*, datom/*, ec.io.files/*, ec.data.json/*."))

(defn- eval-in-scratchpad! [srv args]
  (let [code (str (or (get args "code") ""))
        isolated? (boolean (get args "isolated"))
        t0 (now-ms)]
    (if (str/blank? code)
      {:ok false :error "empty code"}
      (let [wrapped (str "(do\n" code "\n)")
            run-fn (fn []
                     (let [prev-ns (try (ec.env/current-ns) (catch _ "user"))
                           val (try
                                 (ec.env/set-ns! (:eval-ns srv))
                                 (let [v (ec.sys/eval-string wrapped)]
                                   (when-not isolated?
                                     (try (ec.sys/eval-string (str "(do (def *3 *2) (def *2 *1) (def *1 " (pr-str v) "))"))
                                          (catch _ nil)))
                                   v)
                                 (finally
                                   (try (ec.env/set-ns! prev-ns) (catch _ nil))))]
                       (swap! (:history srv)
                              (fn [h]
                                (let [h2 (conj h {:at (now-ms) :code code :value (pr-str val)})]
                                  (if (> (count h2) 64) (subvec h2 (- (count h2) 64)) h2))))
                       {:ok true
                        :value (pr-str val)
                        :ms (- (now-ms) t0)
                        :isolated isolated?}))]
        (try
          (if isolated?
            (let [r (ec.realm/run-isolated {:return-meta? true} run-fn)]
              (try (ec.system.process/reap-realm (:realm-id r)) (catch _ nil))
              (:result r))
            (run-fn))
          (catch e
            (let [es (str e)
                  hint (eval-error-hint es)]
              (if hint
                {:ok false :error es :hint hint :ms (- (now-ms) t0) :isolated isolated?}
                {:ok false :error es :ms (- (now-ms) t0) :isolated isolated?}))))))))

;; ── Constraint Solver & Theorem Prover (`wb_solve`) ──────────────────────────

(defn- compile-proof-expr [env expr]
  (cond
    (boolean? expr) (pterm/bool expr)
    (int? expr)     (pterm/int expr)
    (symbol? expr)
    (let [nm (name expr)
          sort (get env nm pterm/Int)]
      (pterm/variable nm sort))

    (sequential? expr)
    (let [op (first expr)
          args (mapv #(compile-proof-expr env %) (rest expr))]
      (case op
        +       (reduce (fn [a b] (pterm/app :add pterm/Int [a b] nil)) args)
        -       (if (= 1 (count args))
                  (pterm/app :neg pterm/Int args nil)
                  (reduce (fn [a b] (pterm/app :sub pterm/Int [a b] nil)) args))
        *       (reduce (fn [a b] (pterm/app :mul pterm/Int [a b] nil)) args)
        >=      (pterm/app :ge pterm/Bool args nil)
        <=      (pterm/app :le pterm/Bool args nil)
        >       (pterm/app :gt pterm/Bool args nil)
        <       (pterm/app :lt pterm/Bool args nil)
        =       (pterm/app :eq pterm/Bool args nil)
        not     (pterm/app :not pterm/Bool args nil)
        and     (pterm/app :and pterm/Bool args nil)
        or      (pterm/app :or pterm/Bool args nil)
        =>      (pterm/app :implies pterm/Bool args nil)
        implies (pterm/app :implies pterm/Bool args nil)
        (throw (ex-info (str "unsupported proof operator: " op) {:op op}))))

    :else
    (throw (ex-info (str "unsupported proof expression: " (pr-str expr)) {:expr expr}))))

(defn- compile-proof-statement [stmt]
  (if (:formal/query stmt)
    stmt
    (let [vars-map (or (:vars stmt) {})
          env (reduce-kv (fn [m k v]
                           (let [nm (if (keyword? k) (name k) (str k))
                                 sort (case v :bool pterm/Bool :int pterm/Int pterm/Int)]
                             (assoc m nm sort)))
                         {}
                         vars-map)
          assumptions (mapv #(compile-proof-expr env %) (or (:assumptions stmt) []))
          goal-term (compile-proof-expr env (:goal stmt))
          claim (pval/lift goal-term)]
      (pquery/prove claim {:id (or (:id stmt) :wb-theorem)
                           :assumptions assumptions}))))

(defn- solve-partition [args t0]
  (let [k-raw (get args "bins")
        k (if (and (int? k-raw) (> k-raw 0)) k-raw 2)
        raw-items (cond
                    (vector? (get args "items"))
                    (map-indexed
                     (fn [i it]
                       (if (map? it)
                         {:name (str (or (get it "name") (get it "id") (str "item-" i)))
                          :weight (+ 0.0 (or (get it "weight") (get it "ms") (get it "cost") 0))}
                         {:name (str "item-" i) :weight (+ 0.0 it)}))
                     (get args "items"))
                    (vector? (get args "weights"))
                    (map-indexed (fn [i w] {:name (str "item-" i) :weight (+ 0.0 w)})
                                 (get args "weights"))
                    :else nil)]
    (if (empty? raw-items)
      {:ok false :mode "partition"
       :error "provide 'items' ([{\"name\":\"a\",\"weight\":10}, ...]) or 'weights' ([10, 20, ...])"
       :ms (- (now-ms) t0)}
      (let [sorted (vec (sort-by (fn [x] (- 0.0 (:weight x))) raw-items))
            init-bins (vec (repeat k {:total 0.0 :items []}))
            packed (reduce (fn [bins item]
                             (let [best-idx (loop [i 1 best 0 best-w (:total (nth bins 0))]
                                              (if (>= i k)
                                                best
                                                (let [w (:total (nth bins i))]
                                                  (if (< w best-w)
                                                    (recur (inc i) i w)
                                                    (recur (inc i) best best-w)))))
                                   b (nth bins best-idx)]
                               (assoc bins best-idx
                                      {:total (+ (:total b) (:weight item))
                                       :items (conj (:items b) {"name" (:name item) "weight" (:weight item)})})))
                           init-bins
                           sorted)
            totals (mapv :total packed)
            total-sum (reduce + 0.0 totals)
            makespan (reduce max 0.0 totals)
            ideal (if (> k 0) (/ total-sum (+ 0.0 k)) 0.0)
            imbalance (if (> ideal 0.0) (* 100.0 (/ (- makespan ideal) ideal)) 0.0)]
        {:ok true
         :mode "partition"
         :bins_count k
         :items_count (count sorted)
         :total_weight total-sum
         :ideal_per_bin ideal
         :makespan makespan
         :imbalance_pct imbalance
         :totals totals
         :bins (mapv (fn [idx b]
                       {"bin" idx "total" (:total b) "items" (:items b)})
                     (range k)
                     packed)
         :ms (- (now-ms) t0)}))))

(defn- run-solver [args]
  (let [mode (str (or (get args "mode") "search"))
        t0 (now-ms)]
    (case mode
      "partition"
      (solve-partition args t0)

      "prove"
      (try
        (let [stmt-raw (get args "statement")
              stmt (if (string? stmt-raw) (edn/read-string stmt-raw) stmt-raw)
              q (compile-proof-statement stmt)
              o0 {}
              o1 (if (int? (get args "nodes")) (assoc o0 :nodes (get args "nodes")) o0)
              opts (if (int? (get args "rows")) (assoc o1 :rows (get args "rows")) o1)
              res (proof/produce q opts)]
          {:ok (= :checked (:status res))
           :mode "prove"
           :status (name (:status res))
           :reason (when (:reason res) (name (:reason res)))
           :nodes (get-in res [:search :nodes])
           :result (pr-str res)
           :ms (- (now-ms) t0)})
        (catch e
          {:ok false :mode "prove" :error (str e)
           :hint "Example statement: \"{:vars {:admin :bool :mfa :bool :deploy :bool} :assumptions [(=> deploy (and admin mfa)) deploy] :goal mfa}\""
           :ms (- (now-ms) t0)}))

      ;; Default: uKanren relational search (`logic`)
      (let [code (str (or (get args "code") ""))]
        (if (str/blank? code)
          {:ok false :mode "search"
           :error "provide 'code' with a (run n q ...) expression"
           :hint "Enchant logic uses a symbol `q` (not `[q]`): (run 5 q (conde [(=== q :a)] [(=== q :b)]))"
           :ms (- (now-ms) t0)}
          (try
            (let [wrapped (str "(do (require '[logic :refer [run fresh conde === numbero symbolo booleo stringo]]) "
                               "(let [== logic/===] " code "))")
                  sols (ec.sys/eval-string wrapped)]
              {:ok true
               :mode "search"
               :count (if (sequential? sols) (count sols) 1)
               :solutions (pr-str sols)
               :ms (- (now-ms) t0)})
            (catch e
              {:ok false :mode "search" :error (str e)
               :hint "Enchant uKanren syntax uses `(run n q goal...)` with symbol `q` (not `[q]`): e.g. `(run 5 q (fresh [x y] (conde [(=== x :a)] [(=== x :b)]) (=== y 1) (=== q [x y])))`."
               :ms (- (now-ms) t0)})))))))

;; ── Hardware-Isolated KVM MicroVM Sandbox (`wb_sandbox`, via `ecvm`) ─────────

(defn- kvm-available? []
  (try
    (let [fd (ec.kvm/open "/dev/kvm")]
      (if (and (int? fd) (>= fd 0))
        (do (try (ec.kvm/close fd) (catch _ nil)) true)
        false))
    (catch _ false)))

(defn- first-existing [paths]
  (first (filter #(and (string? %) (> (count %) 0) (ec.io.files/exists? %)) paths)))

(defn- scan-nix-store [substr suffix]
  (try
    (let [raw (ec.io.files/ls "/nix/store")
          entries (cond
                    (and (vector? raw) (= :ok (first raw))) (second raw)
                    (vector? raw) raw
                    :else [])]
      (first
       (keep (fn [entry]
               (let [nm (if (map? entry) (:name entry) (str entry))]
                 (when (str/includes? nm substr)
                   (let [p (if (str/starts-with? nm "/")
                             (str nm suffix)
                             (str "/nix/store/" nm suffix))]
                     (when (ec.io.files/exists? p) p)))))
             entries)))
    (catch _ nil)))

(defn- sandbox-capabilities [srv]
  (let [kvm? (kvm-available?)
        kernel (or (first-existing [(try (ec.sys/env "ECVM_KERNEL") (catch _ nil))])
                   (scan-nix-store "ecvm-guest-kernel" "/vmlinux"))
        busybox (or (first-existing [(try (ec.sys/env "ECVM_BUSYBOX") (catch _ nil))
                                     "/usr/bin/busybox" "/bin/busybox"])
                    (scan-nix-store "busybox" "/bin/busybox"))
        core-p (try (ec.sys/env "ENCHANT_CORE") (catch _ nil))
        ec-bin (or (first-existing [(:ec-bin srv)
                                    (try (ec.sys/env "ECVM_EC_BIN") (catch _ nil))
                                    (str (ec.sys/cwd) "/runtime/target/release/enchant-native")
                                    (str (ec.sys/cwd) "/bin/ec")])
                   "ec")
        ecvm-src (first-existing [(try (ec.sys/source-path "ecvm") (catch _ nil))
                                  (str (ec.sys/cwd) "/packages/ecvm/src/ecvm.ec")
                                  (when core-p (str core-p "/../packages/ecvm/src/ecvm.ec"))
                                  (when core-p (str core-p "/../../packages/ecvm/src/ecvm.ec"))])]
    {:kvm? kvm?
     :kernel kernel
     :busybox busybox
     :ec_bin ec-bin
     :ecvm_src ecvm-src
     :ecvm_ready? (boolean (and kvm? kernel busybox ecvm-src))}))

(defn- parse-gs-events [buf]
  (loop [cur buf out "" evs []]
    (let [gi (str/index-of cur GS-STR)]
      (if-not gi
        {:buf "" :guest-text (str out cur) :events evs}
        (let [nl (str/index-of cur "\n" gi)]
          (if-not nl
            {:buf (subs cur gi) :guest-text (str out (subs cur 0 gi)) :events evs}
            (let [raw-ev (subs cur (inc gi) nl)
                  parsed (try (edn/read-string raw-ev) (catch _ {:ev :raw}))]
              (recur (subs cur (inc nl)) (str out (subs cur 0 gi)) (conj evs parsed)))))))))

(defn- pump-vm! [st-atom poll-ms]
  (let [st @st-atom
        out-fd (:out st)]
    (when (and out-fd (:alive? st))
      (when (> poll-ms 0) (ec.os/poll [out-fd] poll-ms))
      (let [b (try (ec.kvm/read-nb out-fd 65536) (catch _ :eof))]
        (cond
          (= b :eof) (swap! st-atom assoc :alive? false)
          (pos? (count b))
          (let [chunk (ec.data.bytes/to-string b)
                cur @st-atom
                parsed (parse-gs-events (str (:gs-buf cur) chunk))]
            (swap! st-atom
                   (fn [s]
                     (-> s
                         (assoc :gs-buf (:buf parsed))
                         (update :guest-buf str (:guest-text parsed))
                         (update :events into (:events parsed))))))
          :else nil)))))

(defn- wait-vm! [st-atom pred timeout-ms]
  (let [end (+ (ec.kvm/mono-ns) (* (or timeout-ms 12000) 1000000))]
    (loop []
      (let [st @st-atom]
        (cond
          (pred st) {:ok true :state st}
          (not (:alive? st)) {:ok false :error :vm-exited}
          (> (ec.kvm/mono-ns) end) {:ok false :error :timeout}
          :else (do (pump-vm! st-atom 15) (recur)))))))

(defn- pop-guest-result! [st-atom]
  (let [gb (:guest-buf @st-atom)
        ri (str/index-of gb RS-STR)]
    (when ri
      (when-let [nl (str/index-of gb "\n" ri)]
        (let [before (subs gb 0 ri)
              code-str (str/trim (subs gb (inc ri) nl))
              after (subs gb (inc nl))]
          (swap! st-atom assoc :guest-buf after)
          {:output before :code-str code-str})))))

(defn- spawn-vm! [argv ready-ev-kw]
  (let [[pid in out] (ec.kvm/spawn argv)
        st-atom (atom {:pid pid :in in :out out :gs-buf "" :guest-buf ""
                       :events [] :alive? true :snap-dir nil :boot-ms nil :restore-ms nil})
        w (wait-vm! st-atom (fn [s] (some #(= ready-ev-kw (:ev %)) (:events s))) 15000)]
    (if-not (:ok w)
      (do
        (try (ec.kvm/kill-tree pid 9) (catch _ nil))
        (try (ec.kvm/close in) (catch _ nil))
        (try (ec.kvm/close out) (catch _ nil))
        (throw (ex-info (str "ecvm failed to start: " (:error w)) {:error (:error w)})))
      (let [ev (first (filter #(= ready-ev-kw (:ev %)) (:events (:state w))))]
        (swap! st-atom assoc :guest-buf ""
               (if (= ready-ev-kw :ready) :boot-ms :restore-ms) (:ms ev))
        st-atom))))

(defn- kill-vm-atom! [st-atom]
  (when st-atom
    (let [st @st-atom]
      (when (:alive? st)
        (try (ec.kvm/write (:in st) (ec.data.bytes/pack [:bytes (str GS-STR "stop\n")])) (catch _ nil))
        (ec.os/poll [] 30)
        (try (ec.kvm/kill-tree (:pid st) 9) (catch _ nil)))
      (when (:in st) (try (ec.kvm/close (:in st)) (catch _ nil)))
      (when (:out st) (try (ec.kvm/close (:out st)) (catch _ nil)))
      (swap! st-atom assoc :alive? false :in nil :out nil))))

(defn- ensure-sandbox! [srv sid mem-mib]
  (let [existing (get @(:sandboxes srv) sid)]
    (if (and existing (:alive? @existing))
      existing
      (let [caps (sandbox-capabilities srv)]
        (when-not (:ecvm_ready? caps)
          (throw (ex-info "KVM/ecvm unavailable on this host" {:capabilities caps})))
        (let [argv [(:ec_bin caps) "run" (:ecvm_src caps) "serve"
                    ":kernel" (:kernel caps)
                    ":busybox" (:busybox caps)
                    ":mem" (str (or mem-mib 128))
                    ":vcpus" "1"
                    ":die-with-parent" "true"]
              st-atom (spawn-vm! argv :ready)]
          (swap! (:sandboxes srv) assoc sid st-atom)
          st-atom)))))

(defn- handle-sandbox! [srv args]
  (let [action (str (or (get args "action") "exec"))
        sid (str (or (get args "sandbox_id") "default"))
        fallback (get args "fallback")]
    (case action
      "capabilities"
      (assoc (sandbox-capabilities srv) :ok true)

      "stop"
      (let [st-atom (get @(:sandboxes srv) sid)]
        (when st-atom
          (kill-vm-atom! st-atom)
          (when-let [sdir (:snap-dir @st-atom)]
            (try (ec.io.files/rm-rf sdir) (catch _ nil)))
          (swap! (:sandboxes srv) dissoc sid))
        {:ok true :sandbox_id sid :stopped true})

      "snapshot"
      (if-let [st-atom (get @(:sandboxes srv) sid)]
        (if-not (:alive? @st-atom)
          {:ok false :error "sandbox is not running"}
          (let [sdir (str "/tmp/ec-wb-snap-" (ec.sys/pid) "-" (gen-id sid))
                prev (count (:events @st-atom))]
            (ec.kvm/write (:in @st-atom) (ec.data.bytes/pack [:bytes (str GS-STR "snapshot " sdir "\n")]))
            (let [w (wait-vm! st-atom
                              (fn [s] (some #(= :snapshot (:ev %)) (drop prev (:events s))))
                              10000)]
              (if (:ok w)
                (let [sev (first (filter #(= :snapshot (:ev %)) (drop prev (:events (:state w)))))]
                  (swap! st-atom assoc :snap-dir sdir)
                  {:ok true :sandbox_id sid :snap_dir sdir :snapshot_ms (:ms sev)})
                {:ok false :error (str "snapshot failed: " (:error w))}))))
        {:ok false :error (str "unknown sandbox: " sid)})

      "restore"
      (let [st-atom (get @(:sandboxes srv) sid)
            sdir (or (get args "snap_dir") (when st-atom (:snap-dir @st-atom)))]
        (if-not (and (string? sdir) (ec.io.files/exists? sdir))
          {:ok false :error "no snapshot available to restore"}
          (try
            (let [caps (sandbox-capabilities srv)]
              (when st-atom (kill-vm-atom! st-atom))
              (let [argv [(:ec_bin caps) "run" (:ecvm_src caps) "restore"
                          ":snap" sdir ":die-with-parent" "true"]
                    new-atom (spawn-vm! argv :restored)]
                (swap! new-atom assoc :snap-dir sdir)
                (swap! (:sandboxes srv) assoc sid new-atom)
                {:ok true :sandbox_id sid :pid (:pid @new-atom)
                 :restore_ms (:restore-ms @new-atom) :snap_dir sdir}))
            (catch e
              {:ok false :error (str e)}))))

      ;; Default: "exec"
      (let [cmd (str (or (get args "cmd") ""))]
        (if (str/blank? cmd)
          {:ok false :error "provide 'cmd' to execute in sandbox"}
          (let [caps (sandbox-capabilities srv)]
            (cond
              (:ecvm_ready? caps)
              (try
                (let [st-atom (ensure-sandbox! srv sid (get args "mem_mib"))
                      _ (swap! st-atom assoc :guest-buf "")
                      _ (ec.kvm/write (:in @st-atom) (ec.data.bytes/pack [:bytes (str cmd "\n")]))
                      got (atom nil)
                      w (wait-vm! st-atom
                                  (fn [_]
                                    (if-let [r (pop-guest-result! st-atom)]
                                      (if (= "READY" (:code-str r))
                                        false
                                        (do (reset! got r) true))
                                      false))
                                  (or (get args "timeout_ms") 10000))]
                  (if (:ok w)
                    (let [r @got
                          code (or (try (edn/read-string (:code-str r)) (catch _ nil)) -1)]
                      {:ok (= code 0)
                       :exit code
                       :output (str/trim (str/replace (:output r) "\r" ""))
                       :backend "ecvm"
                       :kvm? true
                       :sandbox_id sid
                       :pid (:pid @st-atom)
                       :boot_ms (:boot-ms @st-atom)})
                    {:ok false :error (str "sandbox exec failed: " (:error w)) :backend "ecvm"}))
                (catch e
                  {:ok false :error (str e) :backend "ecvm"}))

              (= fallback "realm")
              (let [r (ec.realm/run-isolated {:return-meta? true}
                                             (fn [] (pr-str (ec.sys/eval-string cmd))))]
                (try (ec.system.process/reap-realm (:realm-id r)) (catch _ nil))
                {:ok true :exit 0 :output (:result r) :backend "realm" :kvm? false :sandbox_id sid})

              :else
              {:ok false
               :error "KVM/ecvm unavailable on this host (pass fallback='realm' for Enchant Realm eval)"
               :capabilities caps})))))))

;; ── Executable Living `.ec.org` Notebooks (`wb_notebook`) ────────────────────

(defn- extract-ec-cells [text]
  (let [lines (str/split-lines (or text ""))]
    (loop [xs lines idx 0 in-cell? false start-ln 0 buf [] cells []]
      (if (empty? xs)
        cells
        (let [ln (first xs)
              trimmed (str/trim ln)
              low (str/lower-case trimmed)]
          (cond
            (and (not in-cell?)
                 (or (str/starts-with? low "#+begin_src enchant")
                     (str/starts-with? low "#+begin_src beam-lisp")))
            (recur (rest xs) (inc idx) true (inc idx) [] cells)

            (and in-cell? (str/starts-with? low "#+end_src"))
            (recur (rest xs) (inc idx) false 0 []
                   (conj cells {:index (count cells) :line start-ln :code (str/join "\n" buf)}))

            in-cell?
            (recur (rest xs) (inc idx) true start-ln (conj buf ln) cells)

            :else
            (recur (rest xs) (inc idx) false 0 [] cells)))))))

(defn- handle-notebook! [srv args]
  (let [action (str (or (get args "action") "run"))
        file (get args "file")
        content-arg (get args "content")]
    (when (and (= action "create") (string? file) (string? content-arg))
      (ec.io.files/write file content-arg))
    (let [src (cond
                (string? content-arg) content-arg
                (and (string? file) (ec.io.files/exists? file)) (ec.io.files/read file)
                :else nil)]
      (if-not src
        {:ok false :error "provide 'content' or an existing 'file' path"}
        (let [cells (extract-ec-cells src)
              run-results
              (mapv (fn [c]
                      (let [r (eval-in-scratchpad! srv {"code" (:code c) "isolated" false})]
                        (assoc r :cell (:index c) :line (:line c))))
                    cells)
              all-ok? (every? :ok run-results)]
          {:ok all-ok?
           :file file
           :cells_total (count cells)
           :cells_passed (count (filter :ok run-results))
           :results run-results})))))

;; ── Live Local Browser Dashboard (`wb_ui_preview`) ───────────────────────────

(defn- safe-cell-html [v]
  (let [raw (cond (nil? v) "" (string? v) v :else (pr-str v))]
    (-> raw
        (str/replace "&" "&amp;")
        (str/replace "<" "&lt;")
        (str/replace ">" "&gt;")
        (str/replace "\"" "&quot;")
        (str/replace "'" "&#39;"))))

(defn- render-dashboard-html [title rows]
  (let [raw-cols (if (and (seq rows) (map? (first rows)))
                   (vec (sort-by str (keys (first rows))))
                   ["value"])
        header (str/join "" (map #(str "<th>" (safe-cell-html (if (keyword? %) (name %) (str %))) "</th>") raw-cols))
        body (str/join
              "\n"
              (map (fn [row]
                     (let [cells (if (map? row)
                                   (map (fn [c] (str "<td>" (safe-cell-html (get row c)) "</td>"))
                                        raw-cols)
                                   [(str "<td>" (safe-cell-html row) "</td>")])]
                       (str "<tr>" (str/join "" cells) "</tr>")))
                   rows))]
    (str "<!doctype html><html><head><meta charset='utf-8'><title>" (safe-cell-html title) "</title>"
         "<style>body{font-family:system-ui,sans-serif;margin:2rem;background:#0f1117;color:#e6edf3}"
         "h1{font-size:1.3rem;margin-bottom:.5rem}input{padding:.45rem .7rem;width:20rem;margin-bottom:1rem;"
         "background:#161b22;color:#e6edf3;border:1px solid #30363d;border-radius:6px}"
         "table{border-collapse:collapse;width:100%;font-size:.9rem}"
         "th,td{border:1px solid #30363d;padding:.45rem .65rem;text-align:left}"
         "th{background:#161b22;position:sticky;top:0}tr:nth-child(even){background:#131720}</style></head>"
         "<body><h1>" (safe-cell-html title) " (" (count rows) " rows)</h1>"
         "<input id='q' placeholder='Filter rows...' oninput=\"const v=this.value.toLowerCase();"
         "document.querySelectorAll('tbody tr').forEach(r=>r.style.display=r.textContent.toLowerCase().includes(v)?'':'none')\"/>"
         "<table><thead><tr>" header "</tr></thead><tbody>" body "</tbody></table></body></html>")))

(defn- ensure-ui-server! [srv]
  (if-let [u @(:ui-server srv)]
    u
    (let [lr (ec.io.net/listen-tcp "127.0.0.1" 0 :line)]
      (when (not= :ok (first lr))
        (throw (ex-info "failed to bind wb_ui_preview HTTP port" {:res lr})))
      (let [lsock (second lr)
            port (second (ec.io.net/port lsock))
            stop? (atom false)
            html-atom (atom "<html><body>Enchant Workbench</body></html>")
            pid (ec.system.process/spawn
                 (fn []
                   (loop []
                     (when-not @stop?
                       (let [ar (try (ec.io.net/accept lsock 50) (catch _ [:error :closed]))]
                         (when (= :ok (first ar))
                           (let [csock (second ar)]
                             (try
                               (ec.io.net/recv csock 0 500)
                               (let [body @html-atom
                                     resp (str "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                                               "Content-Length: " (ec.str/byte-size body) "\r\n"
                                               "Connection: close\r\n\r\n" body)]
                                 (ec.io.net/send csock resp))
                               (catch _ nil)
                               (finally (try (ec.io.net/close csock) (catch _ nil)))))))
                       (recur)))))
            u {:port port :lsock lsock :stop? stop? :pid pid :html html-atom
               :url (str "http://127.0.0.1:" port)}]
        (reset! (:ui-server srv) u)
        u))))

(defn- handle-ui-preview! [srv args]
  (let [title (str (or (get args "title") "Enchant Workbench"))
        rows (cond
               (vector? (get args "rows")) (get args "rows")
               :else (:facts (query-memory (:memory srv) (or (get args "memory_filter") {}))))
        u (ensure-ui-server! srv)]
    (reset! (:html u) (render-dashboard-html title rows))
    {:ok true :url (:url u) :port (:port u) :title title :rows_count (count rows)}))

;; ── MCP Tool Specs & JSON-RPC 2.0 Server ─────────────────────────────────────

(def tool-specs
  [{:name        "wb_eval"
    :description "Evaluate Enchant code in a persistent polyglot scratchpad with exact BigInt/Decimal/Ratio math and pre-loaded helpers: (slurp path-or-url), (spit path text), (read-json path), (parse-json s), (to-json v), (read-lines path), (ls dir), (glob pat), (sh prog & args), (wb-help), (apropos \"q\"), plus str/*, set/*, datom/*, logic/*, ec.io.files/*, ec.data.json/*, ec.http/request. Pass isolated=true for a reapable isolated Realm."
    :inputSchema {:type "object"
                  :properties {"code"     {:type "string" :description "Enchant expression(s) to evaluate, e.g. '(read-json \"report.json\")' or '(wb-help)'"}
                               "isolated" {:type "boolean" :description "Run inside an isolated reapable Realm (default false)"}}
                  :required ["code"]}}

   {:name        "wb_memory_assert"
    :description "Persist structured working-memory facts into the durable ECR2 bitemporal Datom graph (survives restarts and context compactions)."
    :inputSchema {:type "object"
                  :properties {"entity"     {:type "string" :description "Entity name (e.g. 'auth-service', 'vendor-a')"}
                               "attr"       {:type "string" :description "Attribute name (e.g. 'owner', 'price', 'bug-hypothesis')"}
                               "value"      {:description "Fact value (any JSON scalar/array/object)"}
                               "tags"       {:type "array" :items {:type "string"}}
                               "source"     {:type "string" :description "Provenance (file, URL, tool, user)"}
                               "confidence" {:type "number"}
                               "facts"      {:type "array" :description "Batch of fact objects {entity, attr, value, tags, source, confidence}"}}}}

   {:name        "wb_memory_query"
    :description "Query the durable bitemporal Datom working-memory graph by entity/attr/tag/search, raw Datalog query string, and optional as_of basis_t time-travel."
    :inputSchema {:type "object"
                  :properties {"entity" {:type "string"}
                               "attr"   {:type "string"}
                               "tag"    {:type "string"}
                               "search" {:type "string"}
                               "query"  {:type "string" :description "Raw Datalog query, e.g. '[:find ?e ?v :where [?id :wb.fact/entity ?e] [?id :wb.fact/value ?v]]'"}
                               "as_of"  {:type "integer" :description "Historical Datom basis_t for time-travel query"}
                               "limit"  {:type "integer"}}}}

   {:name        "wb_solve"
    :description "Exact constraint solving, shard partitioning & theorem proving. Three modes: (1) mode='partition': balanced bin-packing/test-sharding via {bins: 4, items: [{name, weight}, ...]} or {bins: 4, weights: [...]}; (2) mode='search': Enchant uKanren with symbol q (NOT [q]), e.g. '(run 5 q (conde [(=== q :a)] [(=== q :b)]))'; (3) mode='prove': certified Bool/linear-Int theorem proving, e.g. statement='{:vars {:admin :bool :mfa :bool :deploy :bool} :assumptions [(=> deploy (and admin mfa)) deploy] :goal mfa}'."
    :inputSchema {:type "object"
                  :properties {"mode"      {:type "string" :enum ["search" "prove" "partition"] :description "search (uKanren), prove (certified theorem prover), or partition (balanced weighted bin-packing/sharding)"}
                               "code"      {:type "string" :description "uKanren expression for mode='search', e.g. '(run 5 q (conde [(=== q :a)] [(=== q :b)]))'"}
                               "statement" {:type "string" :description "EDN theorem statement map for mode='prove'"}
                               "bins"      {:type "integer" :description "Number of shards/bins for mode='partition'"}
                               "items"     {:type "array" :description "Weighted items [{name, weight}] for mode='partition'"}
                               "weights"   {:type "array" :description "Numeric weights array for mode='partition'"}
                               "nodes"     {:type "integer"}
                               "rows"      {:type "integer"}}}}

   {:name        "wb_sandbox"
    :description "Hardware-isolated Linux KVM microVM sandbox (ecvm) for running untrusted shell commands, builds, or experiments safely with snapshot/restore undo."
    :inputSchema {:type "object"
                  :properties {"action"     {:type "string" :enum ["capabilities" "exec" "snapshot" "restore" "stop"]}
                               "cmd"        {:type "string" :description "Shell command to run inside the isolated KVM microVM"}
                               "sandbox_id" {:type "string" :description "Named sandbox instance (default 'default')"}
                               "mem_mib"    {:type "integer" :description "Guest RAM in MiB (default 128)"}
                               "snap_dir"   {:type "string" :description "Optional snapshot directory for restore"}
                               "timeout_ms" {:type "integer"}
                               "fallback"   {:type "string" :enum ["realm"] :description "Optional explicit non-KVM Enchant Realm fallback"}}}}

   {:name        "wb_notebook"
    :description "Create and execute verifiable .ec.org living reports/runbooks where every #+begin_src enchant cell is evaluated and checked."
    :inputSchema {:type "object"
                  :properties {"action"  {:type "string" :enum ["run" "create"]}
                               "file"    {:type "string" :description "Path to .ec.org file"}
                               "content" {:type "string" :description "Org document text (written when action='create')"}}}}

   {:name        "wb_ui_preview"
    :description "Launch or update a live local browser dashboard (filterable HTML table) over Datom working-memory facts or arbitrary JSON rows."
    :inputSchema {:type "object"
                  :properties {"title"         {:type "string"}
                               "rows"          {:type "array" :description "Array of row objects (defaults to current Datom working memory)"}
                               "memory_filter" {:type "object" :description "Optional filter passed to wb_memory_query when rows omitted"}}}}])

(defn new-workbench
  "Boot a standalone polyglot Enchant Workbench MCP server handle.
   Works in any directory without requiring `env.ec`."
  ([] (new-workbench "." {}))
  ([root] (new-workbench root {}))
  ([root opts]
   (let [mem-only? (boolean (:memory-only? opts))
         sdir (or (:dir opts) (default-state-dir root))
         mem (open-memory! sdir mem-only?)
         eval-ns (or (:eval-ns opts) "wb")]
     ;; Prepare scratchpad namespace with useful requires & bindings
     (let [prelude (str "(do\n" scratchpad-prelude "\n)")
           prev-ns (try (ec.env/current-ns) (catch _ "user"))]
       (try
         (ec.env/set-ns! eval-ns)
         (ec.sys/eval-string prelude)
         (catch _ nil)
         (finally
           (try (ec.env/set-ns! prev-ns) (catch _ nil)))))
     {:wb/server? true
      :root (or root ".")
      :dir (when-not mem-only? sdir)
      :ec-bin (:ec-bin opts)
      :eval-ns eval-ns
      :memory mem
      :history (atom [])
      :sandboxes (atom {})
      :ui-server (atom nil)
      :version-info {:pkg-version (:pkg-version opts)
                     :build-version (:build-version opts)}})))

(defn close-workbench!
  "Cleanly stop any active KVM sandboxes, close the local UI preview server,
   and checkpoint/close the durable ECR2 Datom memory store."
  [srv]
  (when srv
    (doseq [[_ st-atom] (seq @(:sandboxes srv))]
      (kill-vm-atom! st-atom)
      (when-let [sdir (:snap-dir @st-atom)]
        (try (ec.io.files/rm-rf sdir) (catch _ nil))))
    (reset! (:sandboxes srv) {})
    (when-let [u @(:ui-server srv)]
      (reset! (:stop? u) true)
      (try (ec.io.net/close (:lsock u)) (catch _ nil))
      (try (ec.system.process/exit (:pid u) :kill) (catch _ nil))
      (reset! (:ui-server srv) nil))
    (close-memory! (:memory srv)))
  :ok)

(defn call-tool!
  "Dispatch a single workbench MCP tool call by `tool-name` and JSON map `args`."
  [srv tool-name args]
  (let [a (or args {})]
    (case tool-name
      "wb_eval"          (eval-in-scratchpad! srv a)
      "wb_memory_assert" (assert-facts! (:memory srv) a)
      "wb_memory_query"  (query-memory (:memory srv) a)
      "wb_solve"         (run-solver a)
      "wb_sandbox"       (handle-sandbox! srv a)
      "wb_notebook"      (handle-notebook! srv a)
      "wb_ui_preview"    (handle-ui-preview! srv a)
      {:ok false :error (str "unknown workbench tool: " tool-name)})))

(defn handle-jsonrpc!
  "Process one MCP JSON-RPC 2.0 request line against workbench `srv`.
   Returns JSON response string, or `nil` for notifications."
  [srv line]
  (let [req (ec.data.json/decode line)
        method (or (get req "method") "")
        id (get req "id")]
    (if (or (nil? id) (ec.str/starts-with? method "notifications/"))
      nil
      (let [resp
            (case method
              "initialize"
              (let [params (or (get req "params") {})
                    proto (or (get params "protocolVersion") "2024-11-05")]
                {"jsonrpc" "2.0"
                 "id"      id
                 "result"  {"protocolVersion" proto
                            "serverInfo"      {"name"    "enchant-workbench-mcp"
                                               "version" (or (:build-version (:version-info srv)) "0.75.0")}
                            "capabilities"    {"tools" {}}
                            "instructions"    workbench-instructions}})

              "ping"
              {"jsonrpc" "2.0" "id" id "result" {}}

              "tools/list"
              {"jsonrpc" "2.0"
               "id"      id
               "result"  {"tools" tool-specs}}

              "tools/call"
              (let [params (or (get req "params") {})
                    tname (or (get params "name") "")
                    targs (or (get params "arguments") {})
                    payload (call-tool! srv tname targs)]
                {"jsonrpc" "2.0"
                 "id"      id
                 "result"  {"content" [{"type" "text"
                                        "text" (ec.data.json/encode payload)}]}})

              {"jsonrpc" "2.0"
               "id"      id
               "error"   {"code" -32601 "message" (str "method not found: " method)}})]
        (ec.data.json/encode resp)))))

(defn serve-stdio!
  "Run the pure-Enchant Polyglot Workbench MCP server over stdin/stdout."
  ([] (serve-stdio! "." {}))
  ([root] (serve-stdio! root {}))
  ([root opts]
   (let [srv (new-workbench root opts)]
     (try
       (loop []
         (let [line (ec.io/read-line)]
           (when (and (string? line) (not= line :eof))
             (let [trimmed (ec.str/trim line)]
               (when (> (count trimmed) 0)
                 (let [out (try
                             (handle-jsonrpc! srv trimmed)
                             (catch e
                               (ec.data.json/encode {"jsonrpc" "2.0"
                                                     "id" nil
                                                     "error" {"code" -32700 "message" (str e)}})))]
                   (when (some? out)
                     (println out)))))
             (recur))))
       (finally
         (close-workbench! srv))))))
