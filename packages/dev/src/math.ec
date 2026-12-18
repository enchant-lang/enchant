(ns ^:native dev.math
  "Ergonomic REPL & MCP facade for Enchant's Living Mathematical Realm.

   Gives every Enchant developer and AI agent one-line access to:
     • E-Graph AST superoptimization + algebraic proof witnesses (`optimize`, `certify!`)
     • Lean-4 kernel translation validation of E-Graph compiler passes (`validate-pass`)
     • Autonomous closed-loop theorem proving over Multiverse + E-Graph + Live Retrieval (`prove!`)
     • O(Δ) Certified DBSP incremental edits & tamper-evident SHA-256 receipts (`edit!`, `verify-cert`)
     • Bit-exact O(Δ) mathematical time-travel (`rewind!`, `fast-forward!`, `time-diff`)
     • Multi-peer SHA-256 distributed proof receipt mesh (`verify-mesh!`)"
  (:require [compiler.egraph :as ceg]
            [compiler.egraph.packs :as packs]
            [compiler.optimize :as opt]
            [dev.verify.affine :as affine]
            [logic.math.realm :as realm]
            [logic.math.synthesis :as synth]
            [logic.math.verify :as mver]))

(def ^:private active-realm (atom nil))

(defn current
  "Return the active REPL Living Mathematical Realm (auto-booting an empty one if needed)."
  []
  (or @active-realm
      (let [r (realm/open)]
        (reset! active-realm r)
        r)))

(defn open!
  "Open (or reopen) the active Living Mathematical Realm, optionally preloaded
   from a Lean 4 NDJSON `export-path`."
  ([] (open! nil {}))
  ([export-path] (open! export-path {}))
  ([export-path opts]
   (let [r (realm/open export-path opts)]
     (reset! active-realm r)
     (realm/status r))))

(defn status
  "Return live status telemetry for the active Living Mathematical Realm."
  []
  (realm/status (current)))

(defn describe
  "Return a human-readable summary of the active Living Mathematical Realm."
  []
  (realm/describe (current)))

(defn optimize
  "Superoptimize an Enchant AST `form` via E-Graph equality saturation and
   return `{:before :after :changed? :cost-before :cost-after :proof :stats}`."
  ([form] (opt/optimize-form-with-proof form))
  ([form opts] (opt/optimize-form-with-proof form opts)))

(defn certify!
  "Superoptimize `form` named `fn-name` and seal it with a tamper-evident
   SHA-256 Datom certificate inside the active Living Mathematical Realm."
  ([fn-name form] (realm/certify-enchant! (current) fn-name form))
  ([fn-name form opts] (realm/certify-enchant! (current) fn-name form opts)))

(defn validate-pass
  "Translation-validate the E-Graph superoptimizer (`compiler.optimize/saturate-form-in`)
   on live pure-integer Enchant function `namespace/fn-name` via Enchant's Lean-4 kernel."
  ([namespace fn-name] (validate-pass namespace fn-name {}))
  ([namespace fn-name opts]
   (affine/validate-pass namespace fn-name
                         (merge {:pass-fn opt/saturate-form-in
                                 :pass-name "compiler.optimize/saturate-form-in"}
                                opts))))

(defn prove!
  "Run the closed-loop autonomous prover on `goal-name` / `goal-type` inside the
   active Living Mathematical Realm."
  ([goal-name goal-type] (realm/prove! (current) goal-name goal-type {}))
  ([goal-name goal-type opts] (realm/prove! (current) goal-name goal-type opts)))

(defn retrieve
  "Hybrid Datalog + live transactional vector premise retrieval."
  ([goal-term] (realm/retrieve (current) goal-term 5 {}))
  ([goal-term k] (realm/retrieve (current) goal-term k {}))
  ([goal-term k filters] (realm/retrieve (current) goal-term k filters)))

(defn handle-mcp-op!
  "Structured MCP tool handler for `enchant_math` (used by `dev.mcp.server`).
   Actions: `open`, `status`, `optimize-form`, `certify-enchant`, `verify-enchant-cert`,
   `validate-pass`, `prove`, `retrieve`, `edit`, `verify-cert`, `rewind`,
   `fast-forward`, `mesh`, `freeze`."
  [realm-atom args]
  (let [a (or args {})
        act (str (or (get a "action") "status"))
        ensure-r! (fn []
                    (or @realm-atom
                        (let [r (realm/open)]
                          (reset! realm-atom r)
                          r)))]
    (try
      (case act
        "open"
        (let [ep (get a "export_path")
              nm (or (get a "name") "mcp-living-math-realm")
              r (realm/open ep {:name nm})]
          (reset! realm-atom r)
          {:ok true :status (realm/status r) :summary (realm/describe r)})

        "status"
        (let [r (ensure-r!)]
          {:ok true :status (realm/status r) :summary (realm/describe r)})

        "freeze"
        (let [r (ensure-r!)]
          {:ok true :frozen (realm/freeze! r)})

        "optimize-form"
        (let [code (str (or (get a "code") ""))
              form (ec.edn/read-string code)
              pack-kw (when-let [p (get a "pack")] (keyword p))
              res (if pack-kw
                    (ceg/superoptimize form {:rules (packs/pack pack-kw)})
                    (packs/auto-optimize form))]
          {:ok          true
           :before      (pr-str (:before res))
           :after       (pr-str (:after res))
           :changed     (:changed? res)
           :strategy    (:strategy res)
           :cost_before (:cost-before res)
           :cost_after  (:cost-after res)
           :proof       (:proof res)
           :stats       (:stats res)})

        "equiv-forms"
        (let [lhs (ec.edn/read-string (str (or (get a "lhs") "")))
              rhs (ec.edn/read-string (str (or (get a "rhs") "")))
              pack-kw (if-let [p (get a "pack")] (keyword p) :int)
              res (ceg/equiv-forms? lhs rhs {:rules (packs/pack pack-kw)})]
          {:ok true :equiv (:equiv? res) :minimal (pr-str (:minimal res))
           :proof (:proof res) :stats (:stats res)})

        "certify-ifc"
        (let [r (ensure-r!)
              form (ec.edn/read-string (str (or (get a "code") "")))
              labels (ec.edn/read-string (str (or (get a "var_labels") "{}")))
              sink (keyword (or (get a "max_sink") "public"))
              res (mver/certify-ifc-transform! r {:name (str (or (get a "name") "mcp.ifc"))
                                                  :form form
                                                  :rank-map {:public 0 :internal 1 :secret 2}
                                                  :var-labels labels
                                                  :max-sink-label sink})]
          {:ok true :result res})

        "certify-enchant"
        (let [r (ensure-r!)
              nm (str (or (get a "name") "anonymous"))
              code (str (or (get a "code") ""))
              form (ec.edn/read-string code)
              res (realm/certify-enchant! r nm form)]
          {:ok                 true
           :name               (:name res)
           :before             (pr-str (:before res))
           :after              (pr-str (:after res))
           :changed            (:changed? res)
           :cost_before        (:cost-before res)
           :cost_after         (:cost-after res)
           :cost_reduction_pct (:cost-reduction-pct res)
           :proof              (:proof res)
           :cert               (:cert res)})

        "verify-enchant-cert"
        (let [r (ensure-r!)
              cert-raw (get a "cert")
              cert (if (string? cert-raw) (ec.edn/read-string cert-raw) cert-raw)]
          {:ok true :verification (realm/verify-enchant-cert r cert)})

        "validate-pass"
        (let [ns-s (str (or (get a "ns") ""))
              fn-s (str (or (get a "fn") ""))]
          {:ok true :validation (validate-pass ns-s fn-s)})

        "prove"
        (let [r (ensure-r!)
              nm (str (or (get a "name") "User.goal"))
              goal (ec.edn/read-string (str (or (get a "goal") "[:sort :zero]")))
              ev-s (get a "evidence")
              ev (when (and (string? ev-s) (seq ev-s)) (ec.edn/read-string ev-s))
              res (realm/prove! r nm goal (if (some? ev) {:evidence ev} {}))]
          {:ok true :result res})

        "retrieve"
        (let [r (ensure-r!)
              goal (ec.edn/read-string (str (or (get a "goal") "[:sort :zero]")))
              k (or (get a "k") 5)
              head (get a "head")
              kind (when-let [ks (get a "kind")] (keyword ks))
              filters (cond-> {}
                        head (assoc :head head)
                        kind (assoc :kind kind))]
          {:ok true :hits (realm/retrieve r goal k filters)})

        "edit"
        (let [r (ensure-r!)
              decl (str (or (get a "decl") ""))
              edit-opts (cond-> {}
                          (get a "new_body_hash") (assoc :new-body-hash (get a "new_body_hash"))
                          (get a "new_type_hash") (assoc :new-type-hash (get a "new_type_hash")))]
          {:ok true :edit (realm/edit! r decl edit-opts)})

        "rewind"
        (let [r (ensure-r!)
              tx (get a "tx")]
          {:ok true :time_travel (realm/rewind! r tx)})

        "fast-forward"
        (let [r (ensure-r!)
              tx (get a "tx")]
          {:ok true :time_travel (realm/fast-forward! r tx)})

        "mesh"
        (let [r (ensure-r!)
              ep (str (or (get a "export_path") (:export-path r) ""))
              peers (if-let [ps (get a "peers")] (mapv keyword ps) [:peer-a :peer-b :peer-c :peer-d])]
          {:ok true :mesh (realm/verify-mesh! r ep peers)})

        {:ok false :error (str "unknown enchant_math action: " act)})
      (catch Exception e
        {:ok false :error (str e)}))))
