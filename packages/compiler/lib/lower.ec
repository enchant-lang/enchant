; boot/lower.bl — bl-ANF → Core Erlang → .beam: THE backend.
;
; Graduated from packages/compiler/seed/core.bl to the boot tier in PLAN-086 E1: this is the
; lowering compiler.bl's output flows through, so it lives where the toolchain
; can reach it.
;
; cerl, compile:forms, code:load_binary, core_pp are all public OTP APIs,
; reached through plain erlang/-style interop. No Elixir compiler is on this
; path.

(ns lower (:require [anf :as anf] [lower-core :as core-ir]))

;; Compiler-owned collections are finite and never introduce LazySeq handles.
(defn- map
  ([f xs] (BeamLisp.CompilerData/eager_map f xs))
  ([f xs ys] (BeamLisp.CompilerData/eager_map f xs ys)))
(defn- mapcat [f xs] (BeamLisp.CompilerData/eager_mapcat f xs))
(defn- concat [& xs] (BeamLisp.CompilerData/eager_concat xs))
(defn- distinct [xs] (BeamLisp.CompilerData/eager_distinct xs))
(defn- sort-by [f xs] (BeamLisp.CompilerData/eager_sort_by f xs))
(defn- group-by [f xs] (BeamLisp.CompilerData/eager_group_by f xs))
(defn- range
  ([stop] (BeamLisp.CompilerData/eager_range stop))
  ([start stop] (BeamLisp.CompilerData/eager_range start stop)))

;; ── tiny cerl surface ───────────────────────────────────────────────────────────────────

(defn lit [v] (cerl/abstract v))
(defn catom [a] (cerl/c_atom a))
(defn cvar [name] (cerl/c_var name))
(defn ccall [m f args] (core-ir/call m f args))
(defn capply [f args] (core-ir/apply f args))
(defn cfun [vars body] (cerl/c_fun (to-list vars) body))
(defn cfun-anno
  "cfun plus the [function: {name arity}] annotation v3_core stamps on every
   fun. A MODULE-LEVEL fun that (transitively) contains a raw_raise primop
   must carry it — without it the primop degrades to a returned :badarg
   (nested funs are unaffected). Mirror of what erlc's core output shows."
  [fname arity vars body]
  (cerl/set_ann (cfun vars body) (list (tuple :function (tuple fname arity)))))
(defn craise
  "Re-raise the caught exception, preserving class, reason and stacktrace.

   A plain `erlang:raise/3` call does NOT work from Core Erlang: from_core
   starts after v3_core (the pass that rewrites raise/3), and the call quietly
   RETURNS :badarg instead of raising — every error escaping an evaluated form
   surfaced as the atom :badarg. v3_core emits `primop raw_raise(class,
   reason, stack)`; emit exactly that (plus the enclosing-fun annotation, see
   cfun-anno)."
  [cls rsn stk]
  (cerl/c_primop (catom :raw_raise) (to-list (list cls rsn stk))))
(defn cbuild-stacktrace
  "The FRAME LIST out of a catch clause's raw stack value.

   v3_core rewrites every `catch C:R:S` clause so the user's `S` reads
   `primop build_stacktrace(Raw)`, while the raw evar keeps the internal form.
   This lowerer emits Core Erlang itself and starts from `from_core` — the
   stage AFTER v3_core — so NOTHING ever performed that rewrite, and a handler
   read the RAW value instead: a `{Tag, Value, Info}` triple, never a frame
   list. Every error therefore arrived with no location, and the raw triple was
   misread as a `{Class, _, Frames}` wrapper whose 'frames' were an empty list.

   `stk` must STAY raw for `craise`'s `raw_raise` primop, which takes the raw
   form (a frame list there SEGFAULTS the VM). So the two are bound together
   under two names: `__STACKTRACE__` is the frame list — what Elixir's own
   `__STACKTRACE__` holds — and `__STACKTRACE_RAW__` is the raw."
  [stk]
  (cerl/c_primop (catom :build_stacktrace) (to-list (list stk))))
(defn clet [v arg body] (cerl/c_let (list v) arg body))
(defn cseq [a b] (cerl/c_seq a b))
(defn ccase [arg clauses] (cerl/c_case arg (to-list clauses)))
(defn cclause
  ([pats body] (cerl/c_clause (to-list pats) body))
  ([pats guard body] (cerl/c_clause (to-list pats) guard body)))
(defn ctuple [es] (cerl/c_tuple (to-list es)))
(defn cmap [pairs] (cerl/c_map (to-list pairs)))
(defn cpair [k v] (cerl/c_map_pair k v))

; Per-process state uses literal atom keys, not value defs. lower-core owns
; the fresh counter; this namespace owns current-module state. A `(def k …)`
; would intern a var that their state operations
; reach through `Env.fetch!` at runtime — and when core-defvar-anf runs from a
; throwaway eval env (the backend switch's path, core_switch_test) that var is
; not interned there, so the fetch raised `undefined var: lower/…-key`.
; A literal atom is baked into the body module and needs no var lookup.

(defn reset-fresh!
  "Reset THIS PROCESS's fresh-name counter to 0. Called once per COMPILATION
   UNIT (each module build) so the fresh var names — hence the emitted beam's
   bytes — are a function of that unit's source alone, never of what else built
   earlier OR CONCURRENTLY in the VM.

   The counter is per-process (process dictionary), exactly like
   BeamLisp.Compiler.reset_fresh!/0 and packages/compiler/src/compiler.ec's `reset-fresh!`.
   A shared ref would be a reproducibility HAZARD: the AOT build compiles
   namespaces in PARALLEL worker processes (build.bl `pmap-ordered` →
   `spawn_link`), and two workers racing one global counter would interleave
   fresh numbers and emit non-reproducible beams — the exact leak class
   aot_reproducible_test pins (serial ≡ parallel ≡ post-perturbation). Per
   process, each worker's sequence is a function of its own source alone."
  []
  (core-ir/reset-fresh!))

(defn fresh [prefix]
  (core-ir/fresh prefix))

(defn- set-current-module! [m] (ec.system.process/pdict-put :bl_core_current_module m) m)

;; ── bl-ANF → cerl (PLAN-079 S-C) ────────────────────────────────────────────────────
;;
;; The lowering for the backend-neutral IR. The compiler resolves every symbol
;; and expands every macro before emitting ANF, so this table is a direct
;; op→constructor map.

(declare lower-anf)

(defn- literal-pattern [value]
 ;; from_core begins AFTER v3_core's binary-pattern normalization. A binary
 ;; c_literal is valid as an expression but crashes beam_core_to_ssa in patterns.
 ;; Emit exact byte segments; OTP can coalesce these into match-string ops.
 (if (ec.core.types/binary? value)
  (cerl/c_binary
   (to-list (map (fn [byte]
                   (cerl/c_bitstr (lit byte) (lit 8) (lit 1)
                                 (lit :integer) (lit (list :unsigned :big))))
                 (ec.data.bytes/to-list value))))
  (lit value)))

(defn lower-anf-pattern [p]
  (let [op (:pop p)]
    (cond
      (= op :pvar) (if (= "_" (:name p)) (fresh "_") (cvar (ec.data.codec/string-to-atom (:name p))))
      (= op :plit) (literal-pattern (:val p))
      (= op :pnil) (cerl/c_nil)
      (= op :ptuple) (ctuple (map (fn [value] (lower-anf-pattern value)) (:elems p)))
      (= op :pcons) (cerl/c_cons (lower-anf-pattern (:head p)) (lower-anf-pattern (:tail p)))
      (= op :palias) (cerl/c_alias (lower-anf-pattern (:a p)) (lower-anf-pattern (:b p)))
      (= op :pmap)
        ;; pmap keys are ANF nodes (validated as executable nodes by anf/validate-module!)
        (cerl/c_map_pattern
          (to-list (map (fn [kv] (cerl/c_map_pair_exact (lower-anf (first kv)) (lower-anf-pattern (second kv))))
                        (:pairs p))))
      (= op :pstruct)
        ;; pstruct field keys are literal atoms (validated as literal-data? by anf/validate-module!)
        (cerl/c_map_pattern
          (cons (cerl/c_map_pair_exact (catom :__struct__) (catom (:mod p)))
                (to-list (map (fn [kv] (cerl/c_map_pair_exact (lit (first kv)) (lower-anf-pattern (second kv))))
                              (:fields p)))))
      :else (throw (ex-info "lower-anf-pattern: unknown pop" {:pop op :pat p})))))

(defn lower-anf-clauses
  "bl-ANF clauses ({:pats :guard :body}) → cerl clauses over the SAME arity."
  [clauses]
  (map (fn [cl]
         (let [pats (to-list (map (fn [value] (lower-anf-pattern value)) (:pats cl)))]
           (if (nil? (:guard cl))
             (cclause pats (lower-anf (:body cl)))
             (cclause pats (lower-anf (:guard cl)) (lower-anf (:body cl))))))
       clauses))

(defn lower-anf-fn
  "A bl-ANF :fn → Core fun. One clause of plain-var params lowers to a direct
   fun; otherwise a fun over fresh params whose body cases on their tuple."
  [n]
  (let [clauses (:clauses n)
        cl0 (first clauses)
        arity (count (:pats cl0))
        simple? (some? (BeamLisp.CompilerData/simple_function_clause n))]
    (if simple?
      (cfun (to-list (map (fn [p] (cvar (ec.data.codec/string-to-atom (:name p)))) (:pats cl0)))
            (lower-anf (:body cl0)))
      (let [params (to-list (map (fn [_] (fresh "A")) (range arity)))
            lowered (lower-anf-clauses clauses)
            tupled (map (fn [cl] (cerl/c_clause (list (ctuple (cerl/clause_pats cl)))
                                                (cerl/clause_guard cl)
                                                (cerl/clause_body cl)))
                        lowered)]
        ;; Core's inferred failure changes between if_clause/case_clause as
        ;; patterns optimize. A language fn owns function_clause explicitly.
        (let [failure (anno-cerl n (ccall :erlang :error (list (lit :function_clause))))
              fallback (cclause (list (fresh "unmatched_function")) failure)]
         (cfun params (ccase (ctuple params) (concat tupled (list fallback)))))))))

(defn lower-anf-try
  [n]
  (let [body (lower-anf (:body n))
        v (fresh "V") cls (fresh "Class") rsn (fresh "Reason") stk (fresh "Stack")
        catch-clauses (:catch n)
        handler (ccase (cerl/c_values (list cls rsn))
                       (to-list (concat (lower-anf-clauses catch-clauses)
                               (list (cclause (list (fresh "_") (fresh "_"))
                                              (craise cls rsn stk))))))
        stack-bindings (BeamLisp.CompilerData/catch_stack_bindings)
        handler* (clet (cvar (ec.data.codec/string-to-atom (:frames stack-bindings))) (cbuild-stacktrace stk)
                   (clet (cvar (ec.data.codec/string-to-atom (:raw stack-bindings))) stk handler))
        after (:after n)
        caught (if (empty? catch-clauses) body
                 (cerl/c_try body (list v) v (list cls rsn stk) handler*))
        c2 (fresh "Class") r2 (fresh "Reason") s2 (fresh "Stack") v2 (fresh "V")]
    (if (nil? after)
      caught
      (cerl/c_try caught (list v2) (cseq (lower-anf after) v2)
                  (list c2 r2 s2)
                  (cseq (lower-anf after) (craise c2 r2 s2))))))

(defn anf-if->case
  "Lower a truthy `if` to a Core `case`, given the ALREADY-lowered cerl test,
   then, and else. Elixir truthiness: only `false` and `nil` are falsey.

   `then` and `else` each appear ONCE. The naive encoding — a `false` clause and
   a `nil` clause both yielding `else`, plus a catch-all `then` — lowered `else`
   TWICE, and because a `cond` nests one `if` inside another's else, the else
   subtree at depth k was re-lowered 2^k times: O(2^N) in the branch count. A
   15-branch `cond` (datom.codec/encode-value) took 45s+ and blocked the whole
   Core AOT build. A single guarded clause — `X when X =:= false or X =:= nil`
   → else — collapses the two falsey patterns into one, so each branch is
   lowered once and the cost is linear. `erlang:or/2` (the strict boolean BIF,
   not `orelse`) is guard-legal in Core Erlang; `=:=` is exact equality."
  [ctest cthen celse]
  (let [x (fresh "If")
        guard (ccall :erlang :or
                     (list (ccall :erlang (ec.data.codec/string-to-atom "=:=") (list x (catom false)))
                           (ccall :erlang (ec.data.codec/string-to-atom "=:=") (list x (catom nil)))))]
    (ccase ctest
           (list (cclause (list x) guard celse)
                 (cclause (list (fresh "_")) cthen)))))

(defn- anno-cerl
  "Attach a node's source position (:ann {:line :file}) to the cerl term it
   lowered to — a bare integer line plus {file, name}, v3_core's own spelling.
   This is what makes a runtime error's stack frame name the .bl file and
   line (wave20); the BEAM's line table is built from these annotations."
  [n c]
  (let [a (:ann n)]
    (if (and (map? a)
             (ec.core.types/integer? (maps/get :line a 0))
             (pos? (maps/get :line a 0)))
      (let [f (maps/get :file a nil)
            adds (if (or (nil? f) (and (ec.core.types/binary? f) (ec.core.compare/= 0 (ec.str/byte-size f))))
                   (list (maps/get :line a))
                   (list (maps/get :line a) (tuple :file f)))]
        (cerl/set_ann c (to-list (concat (cerl/get_ann c) adds))))
      c)))

(defn- loop-self? [node name]
  (and (ec.core.compare/= :var (:op node)) (ec.core.compare/= name (:name node))))

(defn- loop-backedge? [node name]
  (let [knot (:fn node)]
    (and (ec.core.compare/= :apply (:op node)) (ec.core.compare/= :apply (:op knot))
         (loop-self? (:fn knot) name)
         (ec.core.compare/= 1 (ec.core.collections.seq/count (:args knot)))
         (loop-self? (ec.core.collections.seq/first (:args knot)) name))))

(declare loop-control)
(defn- loop-control-list [nodes name arity last-tail? fuel]
  (loop [nodes nodes remaining fuel]
    (if (ec.core.compare/= nodes (list)) remaining
      (let [rest (ec.core.collections.seq/rest nodes)
            left (loop-control (ec.core.collections.seq/first nodes) name arity (and last-tail? (ec.core.compare/= rest (list))) remaining)]
        (when left (recur rest left))))))

(defn- loop-control
  "Refuse any reference to self outside an exact tail call through its knot.
   A bounded walk over the canonical grammar also considers lexical closures
   and executable pattern keys."
  [node name arity tail? fuel]
  (when (ec.core.compare/> fuel 0)
    (let [op (:op node) left (ec.core.numbers/- fuel 1)]
      (cond
        (ec.core.compare/= :var op) (when-not (loop-self? node name) left)
        (lists/member op '(:lit :global :binding :enil)) left
        (and (ec.core.compare/= :apply op) (loop-backedge? node name))
          (when (and tail? (ec.core.compare/= arity (ec.core.collections.seq/count (:args node))))
            (loop-control-list (:args node) name arity false left))
        (and (ec.core.compare/= :let op) (ec.core.compare/= name (:name node))) nil
        (and tail? (ec.core.compare/= :let op))
          (when-let [rest (loop-control (:init node) name arity false left)]
            (loop-control (:body node) name arity true rest))
        (and tail? (ec.core.compare/= :if op))
          (when-let [rest (loop-control (:test node) name arity false left)]
            (when-let [rest (loop-control (:then node) name arity true rest)]
              (loop-control (:else node) name arity true rest)))
        (and tail? (ec.core.compare/= :do op))
          (loop-control-list (:stmts node) name arity true left)
        :else (loop-control-list (anf/executable-children node) name arity false left)))))

(defn- local-loop [node]
  (let [scaffold (:fn node)]
    (when (ec.core.compare/= :let (:op scaffold))
      (let [shape (BeamLisp.CompilerData/self_application_parts scaffold)
            clause (BeamLisp.CompilerData/simple_function_clause (:inner shape))
            self (:name scaffold)
            arity (ec.core.collections.seq/count (:args node))]
        (when (and clause (<= 1 arity 8) (ec.core.compare/= arity (ec.core.collections.seq/count (:pats clause))))
          (let [names (map (fn [p] (:name p)) (:pats clause))]
            (when (and (ec.core.compare/= arity (ec.core.collections.seq/count (lists/usort names)))
                       (not (lists/member self names))
                       (some? (loop-control (:body clause) self arity true 192)))
              {:self self :params names :body (:body clause) :arity arity})))))))

(defn- local-loop-call [node target]
  (let [call (capply target (map (fn [arg] (lower-anf arg)) (:args node)))
        annotations (cerl/get_ann (anno-cerl node call))]
    (if (empty? annotations) call (core-ir/annotate-call call annotations))))

(declare local-loop-tail)
(defn- local-loop-do [nodes self target]
  (let [rest (ec.core.collections.seq/rest nodes)]
    (if (ec.core.compare/= rest (list))
      (local-loop-tail (ec.core.collections.seq/first nodes) self target)
      (cseq (lower-anf (ec.core.collections.seq/first nodes)) (local-loop-do rest self target)))))

(defn- local-loop-tail [node self target]
  (case (:op node)
    :let (anno-cerl node
           (clet (cvar (ec.data.codec/string-to-atom (:name node))) (lower-anf (:init node))
                 (local-loop-tail (:body node) self target)))
    :if (anno-cerl node
          (anf-if->case (lower-anf (:test node))
                       (local-loop-tail (:then node) self target)
                       (local-loop-tail (:else node) self target)))
    :do (anno-cerl node (local-loop-do (:stmts node) self target))
    :apply (if (loop-backedge? node self) (local-loop-call node target) (lower-anf node))
    (lower-anf node)))

(defn- lower-local-loop [node loop-plan]
  (let [target (cerl/c_fname (cerl/var_name (fresh "loop")) (:arity loop-plan))
        args (map (fn [name] (cvar (ec.data.codec/string-to-atom name))) (:params loop-plan))
        body (local-loop-tail (:body loop-plan) (:self loop-plan) target)]
    (cerl/c_letrec (list (tuple target (cfun args body))) (local-loop-call node target))))

(defn- lower-anf-node
  [n]
  (let [op (:op n)]
    (cond
      (= op :lit) (lit (:val n))
      (= op :var) (cvar (ec.data.codec/string-to-atom (:name n)))
      (= op :binding)
        (throw (ex-info "Selected binding requires unit linkage before native emission"
                       {:kind :unlinked-contextual-binding :reference (:reference n)}))
      (= op :global) (ccall :Elixir.BeamLisp.Env (if (= :exact (:lookup n)) :fetch_exact! :fetch!) (list (lit (:ns n)) (lit (:name n))))
      (= op :remote)
        (let [m (:mod n) f (:fun n) as (to-list (:args n))]
          ;; Public raise takes a built frame list. The raw_raise primop takes
          ;; the compiler's internal catch value and must never receive that
          ;; list. Invoke the public BIF dynamically; Core compilation begins
          ;; after v3_core's ordinary erlang:raise rewrite.
          (if (and (= m :erlang) (= f :raise) (= 3 (count as)))
            (if (= :raw (:stack-format n))
              (cerl/c_primop (catom :raw_raise) (to-list (map (fn [value] (lower-anf value)) as)))
              (ccall :erlang :apply
                (list (catom :erlang) (catom :raise)
                  (reduce (fn [tail arg] (cerl/c_cons (lower-anf arg) tail))
                          (cerl/c_nil) (reverse as)))))
            (ccall m f (to-list (map (fn [value] (lower-anf value)) as)))))
      (= op :invoke)
        (let [callee (fresh "callable") arguments (fresh "arguments")]
          (clet callee (lower-anf (:callee n))
            (clet arguments (lower-anf (:arguments n))
              (ccall :Elixir.BeamLisp.Ns.Rt :invoke (list callee arguments)))))
      (= op :apply) (if-let [plan (local-loop n)]
                      (lower-local-loop n plan)
                      (capply (lower-anf (:fn n)) (to-list (map (fn [value] (lower-anf value)) (:args n)))))
      (= op :let) (clet (cvar (ec.data.codec/string-to-atom (:name n))) (lower-anf (:init n)) (lower-anf (:body n)))
      (= op :if) (anf-if->case (lower-anf (:test n)) (lower-anf (:then n)) (lower-anf (:else n)))
      (= op :do) (reduce (fn [acc s] (cseq acc (lower-anf s)))
                         (lower-anf (first (:stmts n)))
                         (rest (:stmts n)))
      (= op :case)
        (let [subject (fresh "case_subject")
              failure (anno-cerl n (ccall :erlang :error (list (ctuple (list (lit :case_clause) subject)))))
              fallback (cclause (list (fresh "unmatched_case")) failure)]
         (clet subject (lower-anf (:subj n))
          (ccase subject (concat (lower-anf-clauses (:clauses n)) (list fallback)))))
      (= op :fn) (lower-anf-fn n)
      (= op :try) (lower-anf-try n)
      (= op :recv)
        (let [cls (lower-anf-clauses (:clauses n))]
          (if (nil? (:timeout n))
            (cerl/c_receive (to-list cls))
            (cerl/c_receive (to-list cls) (lower-anf (:timeout n)) (lower-anf (:after n)))))
      (= op :tuple) (ctuple (map (fn [value] (lower-anf value)) (:elems n)))
      (= op :map) (cmap (map (fn [kv] (cpair (lower-anf (first kv)) (lower-anf (second kv)))) (:pairs n)))
      (= op :enil) (cerl/c_nil)
      (= op :cons)
        ;; Core's cons operands must be values: embedding effectful trees can
        ;; evaluate the tail first. Make source head-before-tail order explicit.
        (let [head (fresh "head") tail (fresh "tail")]
          (clet head (lower-anf (:head n))
            (clet tail (lower-anf (:tail n)) (cerl/c_cons head tail))))
      (= op :arith)
        ; the int/decimal dispatch, born HERE — the one place the scaffold
        ; exists. The canonical tier carries the arithmetic abstract
        ; (:fun/:bif over two operands); emission materialises the inline
        ; fast path: the raw BIF unless an operand is a map (a decimal is a
        ; struct), in which case the tower is called. Int/float keep the
        ; BIF's speed AND its frames; only a struct operand pays for the
        ; dispatch. Both calls carry the node's own position, so a runtime
        ; error's frame is the user's line — anno-cerl on the calls, not on
        ; the lets, which lowering leaves positionless as before.
        (let [a (fresh "na") b (fresh "nb")
              is-map (fn [v] (ccall :erlang :is_map (list v)))
              call (fn [m f] (anno-cerl n (ccall m f (list a b))))]
          (clet a (lower-anf (first (:args n)))
            (clet b (lower-anf (second (:args n)))
              (anf-if->case (anf-if->case (is-map a) (lit true) (is-map b))
                            (call :Elixir.BeamLisp.Num (:fun n))
                            (call :erlang (:bif n))))))
      (= op :struct)
        ;; %Mod{…} → the SAME struct value the Elixir backend builds, INCLUDING
        ;; every default field. Build it via Mod:'__struct__'/1 with the written
        ;; fields as a [{key, value}] list — it applies them over the defaults.
        ;; Expression field keys and values are ANF nodes, unlike pstruct keys.
        (ccall (:mod n) :__struct__
               (list (reduce (fn [acc kv]
                               (cerl/c_cons (ctuple (list (lower-anf (first kv))
                                                          (lower-anf (second kv))))
                                            acc))
                             (cerl/c_nil)
                             (reverse (to-list (:fields n))))))
      :else (throw (ex-info "lower-anf: unknown op" {:op op :node n})))))

;; ── module wrapper ─────────────────────────────────────────────────────────────

(defn lower-anf
  "bl-ANF node (anf vocabulary) → cerl, with the node's source position
   stamped onto the cerl term (see anno-cerl)."
  [n]
  (let [tree (anno-cerl n (lower-anf-node n))]
   (if (and (contains? #{:remote :apply :invoke :global :struct} (:op n))
            (seq (cerl/get_ann tree)))
    (core-ir/annotate-call tree (cerl/get_ann tree)) tree)))

(defn module-info-defs [mname]
  (let [k (cvar :K)]
    (list (tuple (cerl/c_fname :module_info 0)
                 (cfun (list) (ccall :erlang :get_module_info (list (catom mname)))))
          (tuple (cerl/c_fname :module_info 1)
                 (cfun (list k) (ccall :erlang :get_module_info (list (catom mname) k)))))))

(defn module->core
  "Optimize and lower one canonical ANF descriptor through the shared API.
   :enabled? false keeps the reference emission path for differential tests."
  ([descriptor] (module->core descriptor {}))
  ([descriptor opts]
  (let [m (BeamLisp.Optimize/module descriptor opts) mname (:name m)]
    (set-current-module! mname)
    (reset-fresh!)
    (let [groups (sort-by (fn [[[f n] _]] [(ec.data.codec/atom-to-string f) n])
                          (to-list (group-by (fn [cl] [(:fname cl) (count (:params cl))]) (:clauses m))))
          funs (to-list
                 (map (fn [[[f n] clauses]]
                        (let [params (to-list (map (fn [_] (fresh "P")) (range n)))
                              lowered (to-list (map (fn [cl]
                                (let [pats (to-list (map (fn [value] (lower-anf-pattern value)) (:params cl)))]
                                  (if (nil? (:guard cl))
                                    (cclause (list (ctuple pats)) (lower-anf (:body cl)))
                                    (cclause (list (ctuple pats)) (lower-anf (:guard cl)) (lower-anf (:body cl)))))) clauses))
                              fail (cclause (list (fresh "_")) (ccall :erlang :error (list (catom :function_clause))))]
                          (tuple (cerl/c_fname f n)
                                 (cfun-anno f n params (ccase (ctuple params) (concat lowered (list fail))))))) groups))
          infos (module-info-defs mname) defs (to-list (concat funs infos))
          exports (sort-by (fn [x] [(ec.data.codec/atom-to-string (first x)) (second x)]) (:exports m))
          cexports (to-list (concat (map (fn [[f n]] (cerl/c_fname f n)) exports)
                                    (list (cerl/c_fname :module_info 0) (cerl/c_fname :module_info 1))))
          attrs (sort-by (fn [[k _]] (ec.data.codec/atom-to-string k)) (:attrs m))
          cattrs (to-list (map (fn [[k v]] (tuple (catom k) (lit v))) attrs))]
      (cerl/c_module (catom mname) cexports cattrs defs)))))

; ── the effectful edge: compile a cerl module and load it ────────────────────
(defn load-module!
  [m]
  (let [res (compile/forms m (list :from_core :binary :return))]
    (when (not= :ok (elem res 0)) (throw (ex-info "ce1: compile failed" {:res res})))
    (code/load_binary (elem res 1) (ec.data.bytes/to-list (str (elem res 1) ".core")) (elem res 2))
    (elem res 1)))

;; ── S-D.aot: Core → .beam on disk ───────────────────────────────────────────────
;;
;; The AOT edge: compile a module built by the Core backend to a .beam BINARY
;; and persist it, so a namespace's code can be loaded in a fresh VM with no
;; Elixir compiler present. reset-fresh! per module keeps the bytes
;; reproducible (a rebuild of the same source yields the same beam).

(defn- canonical-beam
  "Re-encode the term chunks (`Attr`, `CInf`) DETERMINISTICALLY and keep a floor
   beam's source ROOT-RELATIVE.

   OTP writes those chunks with plain `term_to_binary`, which lays a large map
   out in hash order, so one attribute VALUE gave different BYTES in two VMs. It
   also writes `{source, absname(File)}`, resolving a relative path against the
   compiling VM's cwd. Neither changes code, literals or the module md5; fixing
   both makes a beam's bytes a function of its source and compiler."
  [beam file]
  (let [relative (and (ec.core.types/binary? file) (pos? (ec.str/byte-size file))
                      (not= "/" (ec.str/binary-part file 0 1)))
        chunks (map (fn [c]
                      (let [id (ec.data.bytes/from-iolist (elem c 0))]
                        (cond
                          (= id "Attr")
                            (tuple (elem c 0) (ec.data.bytes/term-encode (ec.data.bytes/term-decode (elem c 1)) (list :deterministic)))
                          (= id "CInf")
                            (let [info (ec.data.bytes/term-decode (elem c 1))
                                  info2 (if relative
                                          (map (fn [kv] (if (= :source (elem kv 0)) (tuple :source (ec.data.bytes/to-list file)) kv)) info)
                                          info)]
                              (tuple (elem c 0) (ec.data.bytes/term-encode (to-list info2) (list :deterministic))))
                          :else c)))
                    (elem (beam_lib/all_chunks beam) 2))]
    (elem (beam_lib/build_module (to-list chunks)) 1)))

(defn module->beam
  "Compile Core and preserve its source attribution in the beam's compile-info."
  ([m] (module->beam m nil))
  ([m file]
   (let [options (if (nil? file)
                   (list :from_core :binary :return)
                   (list :from_core :binary :return
                         (tuple :source (if (ec.core.types/binary? file) (ec.data.bytes/to-list file) file))))
         res (compile/forms m options)]
     (when (not= :ok (elem res 0))
       (throw (ex-info "lower: from_core compile failed" {:res res})))
     (tuple (elem res 1) (canonical-beam (elem res 2) file)))))

(defn descriptor->beam
  "Compile a canonical ANF module descriptor to {module-name, beam-binary}."
  ([descriptor] (descriptor->beam descriptor {}))
  ([descriptor opts]
   (module->beam (module->core descriptor opts) (get-in descriptor [:ann :file]))))

(defn reload-descriptor!
  "Validate and compile a canonical descriptor before replacing its module.

   The old module remains installed when validation or compilation fails. A
   successful load must identify exactly the descriptor's module."
  [descriptor]
  (let [pair (descriptor->beam descriptor)
        expected (elem pair 0)]
    ;; Publish without deleting the currently installed generation. The common
    ;; Env fence serializes retirement/leases and refuses unsafe replacement.
    (BeamLisp.Env/publish_binaries! (list pair) (str expected ".beam"))
    expected))

(defn write-beam!
  "Write a compiled beam binary to <dir>/<module>.beam. Returns the path.

   Published atomically (sibling temp + rename), like every other write in
   the tree, because the path is READ while it is written: another `bl` run
   may be loading it, and a cache hit has hardlinked this path to the AOT
   cache's own inode (AOTCache/link_beams). An in-place write therefore
   rewrote the CACHE under whoever was reading it — measured as a compiler
   crash inside a file nobody had touched (BUG-083) — and it changed the
   entry's bytes, so the entry's own digest stopped matching and every
   rebuild of a cached namespace destroyed the cache it had just come from.
   A rename swaps the NAME, leaving the cached inode intact, and a reader
   sees the old beam or the new one, never half of either."
  [dir module beam]
  (let [path (str dir "/" (ec.data.codec/atom-to-string module) ".beam")
        tmp (str path ".tmp-" (ec.system/unique-id (list :positive)))]
    (File/mkdir_p! dir)
    (File/write! tmp beam)
    (File/rename! tmp path)
    path))

(defn closure-free?
  "True when loaded eval module `m` holds nothing a value could point back into:
   its only functions are run/0 and module_info. A closure (a macro fn, a defn's
   value) is a `fun` over a LOCAL function of its module, so any lambda or
   letrec makes this false. It reads the loaded module itself, not the ANF, so
   it cannot disagree with what the compiler emitted."
  [m]
  (BeamLisp.Env/eval_module_closure_free? m))

(defn release-eval-module!
 "Retire closure-free eval code through the existing native lease/publication
  fence. Closure-producing modules and code with other live users stay loaded."
 [m] (BeamLisp.Env/release_eval_module! m))

(defn eval-anf-record
  "`eval-anf`, and also hand back the compiled beam bytes: `{:value v :beam b}`.
   The retention rule is eval-anf's own (a closure-producing module stays
   loaded; everything else is released when run/0 returns). A caller that
   caches the bytes can replay the form without compiling it, through
   `run-eval-beam`."
  [mname node]
  (let [desc (anf/module mname
               (list {:op :defn-clause :fname :run :params (list) :guard nil :body node :ann {}})
               (list [:run 0])
               (list))
        pair (descriptor->beam desc)
        expected (elem pair 0)
        beam (elem pair 1)
        filename (ec.data.bytes/to-list (str expected ".beam"))
        result (code/load_binary expected filename beam)]
    (when (not= result (tuple :module expected))
      (throw (ex-info "lower/eval-anf: load failed" {:module expected :result result})))
    (let [v (ec.core.functions/apply expected :run (list))]
      (release-eval-module! expected)
      {:value v :beam beam})))

(defn- installed-beam?
  "Whether `mname` is loaded with exactly these bytes. A retained module (a
   closure-producing form) is still loaded when a cached form is replayed, and
   loading identical bytes would churn the code server for nothing."
  [mname beam]
  (and (ec.core.functions/loaded? mname)
       (let [parsed (beam_lib/md5 beam)]
         (and (ec.core.types/tuple? parsed) (ec.core.compare/equivalent? :ok (elem parsed 0))
              (ec.core.compare/equivalent? (elem (elem parsed 1) 1)
                         (ec.core.functions/apply mname :module_info (list :md5)))))))

(defn replay-retained-limit
  "How many replayed eval modules stay loaded at once, VM-wide."
  []
  64)

(defn replay-retained
  "The replayed eval modules this VM keeps loaded: `{:order (oldest … newest)
   :beams #{module → beam}}`. A persistent_term, read without copying on every
   replay and written only when a new module joins."
  []
  (persistent_term/get :bl_replay_retained {:order (list) :beams {}}))

(defn- retain-replay-module!
  "Keep `mname` (loaded from `beam`) loaded for later replays. Past
   `replay-retained-limit` the oldest leaves the table and goes through
   eval-anf's own retirement, so the code a replay keeps is bounded however
   many files a VM has run. Serialized: two first replays must not drop each
   other's entry, which would leave a module loaded that nothing releases."
  [mname beam]
  (ec.core.functions/apply :global :trans
    (list (tuple :bl_replay_retained (ec.system.process/self))
          (fn []
            (let [table (replay-retained)
                  beams (:beams table)]
              (when-not (maps/is_key mname beams)
                (let [order (ec.core.collections.seq/append (:order table) (list mname))
                      excess (ec.core.numbers/- (ec.core.collections.seq/count order) (replay-retained-limit))
                      gone (if (ec.core.compare/> excess 0) (lists/sublist order excess) (list))
                      kept (if (ec.core.compare/> excess 0) (lists/nthtail excess order) order)]
                  (persistent_term/put :bl_replay_retained
                    {:order kept :beams (maps/put mname beam (maps/without gone beams))})
                  (lists/foreach (fn [m] (release-eval-module! m)) gone))))))))

(defn run-eval-beam
  "Run a form from its compiled bytes, without compiling: load (unless the
   identical module is already loaded), then run/0. Returns run/0's value.

   A replayed module STAYS loaded (F2): a run cache replays the same modules
   request after request, and loading and retiring one per form per request
   was the largest part of an unchanged `bl run` in a warm VM (3.8 ms of the
   VM handler, research/checked-tiles/evidence/warm-floor-f1.json). Its
   lifetime is `retain-replay-module!`'s table, bounded VM-wide; a module that
   left it, or that something else retired, is loaded again here."
  [mname beam]
  (let [known (maps/get mname (:beams (replay-retained)) nil)]
    (when-not (and (ec.core.compare/= known beam) (ec.core.functions/loaded? mname))
      (when-not (installed-beam? mname beam)
        (let [filename (ec.data.bytes/to-list (str mname ".beam"))
              result (code/load_binary mname filename beam)]
          (when (not= result (tuple :module mname))
            (throw (ex-info "lower/run-eval-beam: load failed" {:module mname :result result})))))
      (retain-replay-module! mname beam)))
  (ec.core.functions/apply mname :run (list)))

(defn eval-anf
  "Evaluate a bl-ANF node by wrapping it as the body of run/0 in a canonical
   module descriptor, compiling via descriptor->beam, loading, and running.

   A module that could have produced a closure (a macro fn, a defn's value) is
   RETAINED: the value lives in it, and BEAM code is not reclaimed by term
   garbage collection. Every other module — the (def x 1), (println …), (ns …)
   forms that make up nearly all of a REPL or server session — is unloaded as
   soon as run/0 RETURNS, so a long-lived VM's code area is bounded by what it
   can still call, not by how many forms it ever evaluated. A run/0 that raises
   keeps its module: the raw stacktrace still points into that code.

   Raises if {:module expected} is not the load result — a mismatched module
   name indicates a compiler or descriptor construction bug."
  [mname node]
  (:value (eval-anf-record mname node)))
