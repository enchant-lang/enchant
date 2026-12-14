;; One artifact producer for SDK library units. Reuse is bound to the inputs
;; the constructor read, not the inventory of the containing SDK/workspace.
(ns unit-store (:require [build-log :as blog] [build-inputs :as inputs]
                        [build-execution :as execution]))

(defn- measure [timings stage run]
  (let [started (ec.core.time/monotonic-time :microsecond)]
    (try (run)
      (finally (swap! timings update stage (fn [elapsed]
        (+ (or elapsed 0) (- (ec.core.time/monotonic-time :microsecond) started))))))))

(defn- hex [bytes] (Base/encode16 bytes (list (tuple :case :lower))))
(defn- digest [text] (hex (crypto/hash :sha256 text)))
(defn- read-index [directory]
  (when (and directory (File/regular? (Path/join directory "unit-index.json")))
    (when (> (:size (File/stat! (Path/join directory "unit-index.json"))) 33554432)
      (throw (ex-info "Unit reuse index exceeds its bound" {})))
    (Jason/decode! (File/read! (Path/join directory "unit-index.json")))))

(defn- relative-input [input root]
  (let [sdk (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root))
        file (BeamLisp.AOT/physical_sdk_path (:file input))
        scope (if (String/starts_with? file (str root "/")) "root" "sdk")
        base (if (= scope "root") root sdk)]
    (when-not (String/starts_with? file (str base "/"))
      (throw (ex-info "Unit read outside its immutable source roots" {:file file})))
    {"namespace" (:namespace input) "scope" scope
     "file" (Path/relative_to file base) "sha256" (digest (:source input))}))

(defn- inputs-current? [inputs root selected]
  (and (seq inputs)
    (every? (fn [input]
      (let [namespace (get input "namespace")
            path (or (get selected namespace) (BeamLisp.Loader/source_path namespace))
            base (if (= "root" (get input "scope")) root
                     (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root)))
            current (when path (BeamLisp.AOT/physical_sdk_path path))]
        (and current (File/regular? current)
             (= (get input "file") (Path/relative_to current base))
             (= (get input "sha256") (digest (BeamLisp.Loader/read_source current)))))) inputs)))

(defn- verify-inputs! [verified inputs namespace]
  (let [actual (into {} (map (fn [row] [(:namespace row) (hex (:sha256 row))])
                            (get-in verified [:manifest :inputs])))
        expected (into {} (map (fn [row] [(get row "namespace") (get row "sha256")]) inputs))]
    (when-not (and (= namespace (get-in verified [:manifest :namespace]))
                   (= actual expected) (contains? actual namespace))
      (throw (ex-info "Unit reuse inputs disagree with verified artifact" {:namespace namespace})))))

;; Restored units by reference (N4a). A restored unit was fully verified
;; (manifest, every byte, every BEAM's module name) when it was emitted, and
;; its manifest names each module by sha256. Restoring it checks what can have
;; changed since: the manifest's identity and compiler key, the directory's
;; exact membership, and that every member is a bounded regular file (no
;; symlink). Its bytes are not re-read here: the manifest digests become the
;; entry's `:digests`, and `build/assemble-outputs!` hashes every shipped byte
;; against exactly those before the image proof, so each byte is hashed once
;; per SDK, at the boundary that ships it. The files are hard-linked, not
;; copied. Every call goes through prim_file: the file server serializes
;; behind one dirty-IO scheduler, and `AOT/physical_sdk_path` publishes a
;; persistent term per new directory, which is where a full `verify_unit` of
;; 668 freshly extracted unit directories went (17.7 s of 40 s in gate 19b).
(defn- lstat [path]
  (let [r (prim_file/read_link_info path)]
    (when (= :ok (elem r 0)) (elem r 1))))

(defn- refuse-restored! [reason directory]
  (throw (ex-info "Restored unit failed digest verification"
           {:kind :restored-unit-changed :reason reason :directory directory})))

(defn- restored-unit
  "Check one previously produced unit for restoration by reference. Answers
   `{:manifest m :refs [[module file sha256] ...]}`: references, not bytes."
  [directory]
  (let [dir (lstat directory)
        _ (when-not (and dir (= :directory (elem dir 2))) (refuse-restored! :not-a-directory directory))
        manifest-file (Path/join directory "artifact-unit.term")
        info (lstat manifest-file)
        _ (when-not (and info (= :regular (elem info 2)) (<= (elem info 1) 1048576))
            (refuse-restored! :manifest directory))
        encoded (elem (prim_file/read_file manifest-file) 1)
        _ (when-not (and (ec.core.types/binary? encoded) (>= (ec.str/byte-size encoded) 2)
                         (not= 80 (binary/at encoded 1)))
            (refuse-restored! :manifest directory))
        manifest (BeamLisp.CompilerData/decode_closed_etf! encoded
                   {:max-nodes 16384 :max-bytes 1048576 :max-depth 64})
        rows (:modules manifest)
        _ (when-not (and (= 1 (:version manifest)) (ec.core.types/binary? (:namespace manifest))
                         (= (BeamLisp.AOTCache/compiler_key) (:compiler-key manifest))
                         (ec.core.types/list? rows) (<= 1 (count rows) 256))
            (refuse-restored! :manifest directory))
        names (mapv (fn [row]
                (let [name (:module row)]
                  (when-not (and (ec.core.types/binary? name) (<= 1 (ec.str/byte-size name) 512)
                                 (= name (Path/basename name)) (not (contains? #{"." ".."} name))
                                 (not (String/contains? name "\\"))
                                 (not (String/contains? name (ec.data.bytes/from-iolist (list 0))))
                                 (ec.core.types/binary? (:sha256 row)) (= 32 (ec.str/byte-size (:sha256 row))))
                    (refuse-restored! :manifest directory))
                  name)) rows)
        listed (prim_file/list_dir directory)
        expected (sort (cons "artifact-unit.term" (map #(str % ".beam") names)))]
    (when-not (and (= names (distinct names)) (= :ok (elem listed 0))
                   (= expected (sort (map #(if (ec.core.types/binary? %) % (ec.data.bytes/from-iolist %)) (elem listed 1)))))
      (refuse-restored! :membership directory))
    {:manifest manifest
     :refs (first (reduce (fn [[acc remaining] row]
             (let [file (Path/join directory (str (:module row) ".beam"))
                   info (lstat file)
                   size (when info (elem info 1))]
               (when-not (and info (= :regular (elem info 2)) (<= size (min remaining 33554432)))
                 (refuse-restored! :member directory))
               [(conj acc [(ec.data.codec/string-to-atom (:module row) :utf8) file (:sha256 row)])
                (- remaining size)]))
             [[] 268435456] rows))}))

(defn- read-only-inode!
  "Clear every write bit of `path`'s inode. True when the inode is read-only.
   Through prim_file, like the rest of restoration (see `lstat`)."
  [path]
  (let [info (prim_file/read_file_info path)
        mode (when (= :ok (elem info 0)) (elem (elem info 1) 7))]
    (boolean (and (ec.core.types/integer? mode)
                  (or (= 0 (ec.core.numbers/bit-and mode 146))   ; no 0o222 bit
                      (= :ok (prim_file/write_file_info path
                               (ec.core.collections.tuple/replace-at-1 1
                                 (ec.core.collections.tuple/replace-at-1 8 (ec.core.collections.tuple/filled 14 :undefined)
                                   (ec.core.numbers/bit-and mode (ec.core.numbers/bit-not 146)))
                                 :file_info))))))))

(defn link-or-copy!
  "A hard link to an immutable verified file, or a copy where links cannot go.
   A link shares the store file's inode, so a write in place would change the
   store. The shared inode is made read-only before the link is used: such a
   write then fails with `eacces` and never reaches the store. Where the
   inode's mode cannot be changed (a file this user does not own), copy.
   Every writer of a linked path unlinks first."
  [source destination]
  (if (= :ok (prim_file/make_link source destination))
    (when-not (read-only-inode! destination)
      (prim_file/delete destination)
      (File/cp! source destination))
    (File/cp! source destination)))

(defn- link-unit!
  "Place a verified unit at `directory` by reference to its files."
  [source directory files]
  (when (lstat directory) (File/rm_rf! directory))
  (when-not (= :ok (prim_file/make_dir directory)) (File/mkdir_p! directory))
  (doseq [name files] (link-or-copy! (Path/join source name) (Path/join directory name))))

;; ── The library runtime identity (N4c) ──────────────────────────────────────
;;
;; A library unit's bytes are a function of its captured inputs, the compiler
;; key and the CODE its compile executes on the floor (macros, the reader, Env,
;; the data structures). The exact runtime image key hashes every floor BEAM's
;; bytes, and a pinned host BEAM carries `-bl_source_hash`, the digest of its
;; Source text, so a comment in `priv/host/delay.bl` rotates it although no
;; executed instruction changed. `floor-code-digest` is the floor module with
;; exactly that attribute value removed: every other chunk (code, atoms,
;; literals, imports, exports, funs, lines, every other attribute) is kept, so
;; two floors with the same library runtime key execute identical code and
;; differ at most in the provenance labels of their pinned host modules.
;;
;; The labels stay observable. Which reads matter (audited 2026-11-24):
;;  * Labels of boot units and codegen hosts are digests of sources the
;;    compiler key already hashes, so reading them (the seed metadata and SDK
;;    binding rows for core/rt, `module_info(:md5)` of AOT) cannot differ
;;    between two floors with one compiler key.
;;  * Floor manifest reads in `priv/host/aot.bl` (seed proofs, the constructor
;;    kernel manifest, memo keys) are denial checks that pass on both floors
;;    alike; their digests are not emitted. A first compile in a VM makes ~70
;;    of them, later compiles none: they are memoized per VM.
;;  * The whole-floor keys are emitted: contextual class module names hash
;;    `AOT/runtime_image_key` (`packages/compiler/lib/expand.ec` link-class), computed per
;;    call. Each fresh compile counts calls to the whole-floor identity
;;    functions (`floor-identity-reads`); a unit that made one, or has no
;;    record of it, is reused only on the exact runtime it was compiled on.
;; Evidence: in batch 23's delay.bl-comment SDK every one of 668 units was
;; compiled fresh on the edited floor; 500 equal the previous SDK's bytes and
;; 168 differ only in `bl_source_hash`, which those restored units carried
;; stale from an older closure (their unit-key and inputs do not cover it).

(defn floor-code-digest
  "A floor BEAM's digest without its `bl_source_hash` attribute value."
  [bytes]
  (let [chunks (beam_lib/all_chunks bytes)
        attr (ec.data.bytes/to-list "Attr")]
    (when-not (= :ok (elem chunks 0))
      (throw (ex-info "Runtime floor member is not a BEAM" {:kind :floor-member})))
    (digest (ec.data.bytes/term-encode
              (mapv (fn [chunk]
                      (let [id (elem chunk 0) data (elem chunk 1)]
                        (if (= id attr)
                          [id (to-list (remove #(and (ec.core.types/tuple? %) (= 2 (ec.core.collections.tuple/size %))
                                                     (= :bl_source_hash (elem % 0)))
                                               (ec.data.bytes/term-decode data)))]
                          [id data])))
                    (elem chunks 2))
              (list :deterministic)))))

(defn library-runtime-key
  "The runtime identity a library unit's reuse depends on, or nil when the
   floor cannot be read and verified (reuse then needs the exact runtime key).
   The same tuple as `BeamLisp.AOT/runtime_image_key`, with each floor
   member's byte digest replaced by its `floor-code-digest`. Every member's
   bytes are verified against the floor manifest by `AOT/runtime_floor!`."
  []
  (try
    (let [manifest (BeamLisp.Bootstrap/manifest)
          floor (BeamLisp.AOT/runtime_floor!)
          members (sort (map (fn [entry] (let [beam (elem entry 0)]
                                           [(str (Atom/to_string (elem beam 0)) ".beam")
                                            (floor-code-digest (elem beam 1))]))
                             (:prepared floor)))]
      (when-not (= (sort (keys (Map/get manifest "modules"))) (map first members))
        (throw (ex-info "Runtime floor members disagree with the manifest" {})))
      (digest (ec.data.bytes/term-encode
                (tuple :library_runtime_v1 (Map/get manifest "otp") (Map/get manifest "elixir")
                       (ec.system/info :version) (ec.system/info :system_architecture)
                       (ec.system/info :nif_version) (BeamLisp.LazyMemo/runtime_identity!)
                       members)
                (list :deterministic))))
    (catch _ nil)))

(defn- floor-identity-entries
  "The functions that answer an identity of the whole floor, its bytes and
   labels included: the exact runtime image key (direct and from a manifest),
   the verified floor capture, and the packaged keys."
  []
  [[:Elixir.BeamLisp.AOT :runtime_image_key 0] [:Elixir.BeamLisp.AOT :runtime_image_key_for 1]
   [:Elixir.BeamLisp.AOT :runtime_floor! 0] [:Elixir.BeamLisp.Bootstrap :packaged_keys! 0]])

(defn floor-identity-watch
  "Arm call counting on every floor identity entry point. Answers a watch, or
   nil when any entry point cannot be counted (then nothing is witnessed)."
  []
  (try
    (let [entries (floor-identity-entries)]
      (doseq [[module _ _] entries] (code/ensure_loaded module))
      (when (every? (fn [[module function arity]]
                      (pos? (erlang/trace_pattern (tuple module function arity) true (list :local :call_count))))
                    entries)
        {:entries entries}))
    (catch _ nil)))

(defn- floor-identity-count [watch]
  (reduce (fn [total [module function arity]]
            (let [r (erlang/trace_info (tuple module function arity) :call_count)]
              (if (ec.core.types/integer? (elem r 1)) (+ total (elem r 1))
                (throw (ex-info "Floor identity watch was disarmed" {:kind :floor-watch})))))
          0 (:entries watch)))

(defn floor-identity-reads
  "Run `thunk`, answering [result reads?]. `reads?` is true unless the armed
   watch shows that no whole-floor identity function was called, by any process,
   while it ran: a missing or disarmed watch counts as a read."
  [watch thunk]
  (let [before (when watch (try (floor-identity-count watch) (catch _ nil)))
        result (thunk)
        after (when before (try (floor-identity-count watch) (catch _ nil)))]
    [result (not (and before after (= before after)))]))

(defn floor-identity-unwatch! [watch]
  (when watch
    (doseq [[module function arity] (:entries watch)]
      (erlang/trace_pattern (tuple module function arity) false (list :local :call_count)))))

(defn reusable-index
  "The previous unit index's units when its compiler key matches and its
   runtime is the exact current runtime or the same library runtime, with
   `:exact?` saying which. Nil otherwise. A version 1 index has no record of
   its units' floor identity reads, so it is not reused: the first version 2
   store compiles every unit once."
  [candidate key runtime library]
  (when (and (ec.core.types/map? candidate) (= key (get candidate "compiler")))
    (let [exact? (and (= 2 (get candidate "version")) (= runtime (get candidate "runtime")))
          code? (and (= 2 (get candidate "version")) (string? library)
                     (= library (get candidate "library-runtime")))]
      (when (or exact? code?)
        {:units (get candidate "units") :exact? exact?}))))

(defn- unit-runtime-current?
  "A unit compiled with reads of the floor's exact identity, or without a
   record of them, is current only on the exact runtime it was compiled on."
  [prior exact?]
  (or exact? (= false (get prior "floor-identity"))))

(defn artifact-key [prepared]
 (digest (ec.data.bytes/term-encode
           {:namespace (:namespace prepared) :world (:world prepared) :phase-world (:phase-world prepared)
            :producer (System/get_env "BL_COMPILER_EMITTER_CONTEXT")
            :erts (ec.system/info :version) :native (BeamLisp.LazyMemo/runtime_identity!)
            :host-spec (:host-spec prepared)} (list :deterministic))))

(defn- check-prepared! [prepared]
 ;; Generation P boots the previous committed compiler foundation. Its public
 ;; compile_unit already owns these same exact Source/compiler checks. Until
 ;; the new validator exists, use that producer without publishing its bytes.
 ;; B/C and ordinary new-SDK reuse take the cheap factored validator instead.
 (if (ec.core.functions/exported? :Elixir.BeamLisp.AOT :check_prepared_unit! 1)
  (BeamLisp.AOT/check_prepared_unit! prepared)
  (do (BeamLisp.AOT/compile_unit prepared) prepared)))

(defn artifact!
  "Retain one complete compiler artifact. The current constructor owns the
   world and exact host target; a cache only supplies verified emitted bytes.
   Runtime/SDK admission remains separate from this compilation cache."
  [prepared directory previous]
  (check-prepared! prepared)
  (let [key (artifact-key prepared)
        prior (when previous (Path/join previous key))
        out (Path/join directory key)
        reusable (and prior (File/regular? (Path/join prior "artifact-unit.term")))
        expected (into {} (map (fn [input] [(:namespace input) (hex (:digest input))])
                              (vals (:inputs prepared))))
        verified (if reusable (BeamLisp.AOT/verify_unit prior)
                     (do (File/mkdir_p! directory)
                         (BeamLisp.AOT/emit_unit prepared out)
                         (BeamLisp.AOT/verify_unit out)))
        actual (into {} (map (fn [input] [(:namespace input) (hex (:sha256 input))])
                            (get-in verified [:manifest :inputs])))]
    (when-not (and (= (:namespace prepared) (get-in verified [:manifest :namespace]))
                   (= expected actual))
      (throw (ex-info "Compiler artifact cache inputs disagree" {:namespace (:namespace prepared)})))
    (when reusable
      (File/mkdir_p! directory)
      (File/cp_r! prior out))
    (check-prepared! prepared)
    {:verified verified :compiled (not reusable) :key key}))


(defn- target-selection [prepared target]
 (when-not (and (ec.core.types/map? target)
                (= #{:identity :emit! :verify!} (set (keys target)))
                (ec.core.types/map? (:identity target))
                (fn? (:emit! target)) (fn? (:verify! target)))
  (throw (ex-info "Invalid compiler target adapter" {:kind :invalid-artifact-target})))
 ;; Identity is bounded plain compiler data. A target's implementation and ABI
 ;; belong here, never an opaque callback identity or a supplied purity token.
 (BeamLisp.CompilerData/check_first_order! (:identity target)
  {:max-nodes 65536 :max-bytes 1048576 :max-depth 64})
 {:version 1 :kind :target-artifact-selection :namespace (:namespace prepared)
  :compiler-key (:compiler-key prepared) :world (:world prepared)
  :phase-world (:phase-world prepared) :target (:identity target)
  :plans-sha256 (digest (ec.data.bytes/term-encode (:plans prepared) (list :deterministic)))
  :inputs (mapv (fn [[namespace input]]
            {:namespace namespace :file (:file input) :selection (:selection input)
             :content-kind (get input :content-kind :source)
             :source-sha256 (digest (:source input))})
           (sort-by first (:inputs prepared)))})

(defn- target-verified! [prepared target directory selection]
 (BeamLisp.AOT/check_prepared_unit! prepared)
 (let [verified ((:verify! target) directory selection)]
  (BeamLisp.AOT/check_prepared_unit! prepared)
  (when-not (and (ec.core.types/map? verified)
                 (= selection (get-in verified [:manifest :selection])))
   (throw (ex-info "Compiler target artifact selection disagrees"
            {:kind :artifact-target-selection :namespace (:namespace prepared)})))
  verified))

(defn artifact-target!
 "Reuse the existing unit store for one explicit target's complete product.
  Fixed adapter callbacks emit/verify physical products; they never decide
  Source/compiler/world freshness. Every hit validates current prepared inputs.
  Identity and actual plans are keyed; successful completion is written last."
 [prepared directory previous target]
 (BeamLisp.AOT/check_prepared_unit! prepared)
 (let [selection (target-selection prepared target)
       key (digest (ec.data.bytes/term-encode
             ["bl-compiler-target-unit-1" (artifact-key prepared) selection] (list :deterministic)))
       out (Path/join directory key)
       prior (when previous (Path/join previous key))
       marker-name "target-artifact.term"
       marker (ec.data.bytes/term-encode {:version 1 :selection selection} (list :deterministic))
       local? (File/regular? (Path/join out marker-name))
       reusable (cond local? out
                  (and prior (File/regular? (Path/join prior marker-name))) prior
                  :else nil)]
  (if reusable
   (do
    ;; Compare exact owned bytes without decoding executable or external data.
    (let [file (File/open! (Path/join reusable marker-name) (list :read :binary))
          observed (try (IO/binread file (+ 1 (ec.str/byte-size marker)))
                     (finally (File/close file)))]
     (when-not (= marker observed)
      (throw (ex-info "Compiler target completion record changed" {:kind :artifact-target-selection}))))
    (let [verified (target-verified! prepared target reusable selection)
          copied? (not= (Path/expand reusable) (Path/expand out))
          verified (if copied?
                     (do
                      (when (File/exists? out)
                       (throw (ex-info "Compiler target output is not empty" {:kind :artifact-target-output-not-empty})))
                      (File/mkdir_p! directory)
                      ;; This call owns only its exclusively created destination.
                      (File/mkdir! out)
                      (try
                       (File/cp_r! reusable out)
                       (let [copied (target-verified! prepared target out selection)]
                        (BeamLisp.AOT/check_prepared_unit! prepared)
                        copied)
                       (catch error
                        (File/rm_rf! out)
                        (throw error)))) verified)]
     (when-not copied? (BeamLisp.AOT/check_prepared_unit! prepared))
     {:verified verified :compiled false :key key :selection selection}))
   (do
    (File/mkdir_p! directory)
    ;; Exclusive creation supplies cleanup custody; an unknown existing
    ;; partial directory is never adopted or silently overwritten.
    (File/mkdir! out)
    (try
     ((:emit! target) prepared out selection)
     (BeamLisp.AOT/check_prepared_unit! prepared)
     (let [verified (target-verified! prepared target out selection)]
      (File/write! (Path/join out marker-name) marker)
      (BeamLisp.AOT/check_prepared_unit! prepared)
      {:verified verified :compiled true :key key :selection selection})
     (catch error
      (File/rm_rf! out)
      (throw error)))))))

(defn- compiler-record-path [directory namespace target]
 (Path/join directory (str (digest (ec.data.bytes/term-encode [namespace target] (list :deterministic))) ".json")))

(defn record-compiler-unit! [prepared captured directory phase]
 (let [root (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root))
       row {"version" 1 "key" (:key captured) "namespace" (:namespace prepared)
            "compiler" (:compiler-key prepared) "phase" phase
            "producer" (System/get_env "BL_COMPILER_EMITTER_CONTEXT")
            "erts" (ec.data.bytes/from-iolist (ec.system/info :version))
            "native" (BeamLisp.LazyMemo/runtime_identity!)
            "target" (digest (ec.data.bytes/term-encode (:host-spec prepared) (list :deterministic)))
            "compiled" (:compiled captured)
            "world" (hex (get-in prepared [:world :id]))
            "phase-world" (hex (get-in prepared [:phase-world :id]))
            "inputs" (Enum/map (vals (:inputs prepared)) (fn [input] (relative-input input root)))}]
  (File/write! (compiler-record-path directory (:namespace prepared) (get row "target")) (Jason/encode! row))))

(defn restore-compiler-unit!
 "Reuse a previously captured constructor input set before lowering Source.
  Phase provider bytes and exact target/source resolution remain live checks.
  A planning stage may supply only unchanged units from the qualified floor."
 [selection directory previous phase planning? baseline]
 (when previous
  (let [namespace (elem (:namespace selection) 1)
        target (digest (ec.data.bytes/term-encode (:host-spec selection) (list :deterministic)))
        selected-path (compiler-record-path previous namespace target)
        ;; Initial unit stores addressed input records by namespace. Their
        ;; recorded target still has to match before this migration can reuse.
        path (if (File/regular? selected-path) selected-path
                 (Path/join previous (str (digest namespace) ".json")))
        row (when (and (File/regular? path) (<= (:size (File/stat! path)) 1048576))
              (Jason/decode! (File/read! path)))
        key (get row "key")
        root (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root))
        selected {namespace (:file selection)}
        reusable (and (= 1 (get row "version")) (= namespace (get row "namespace"))
                    (= (BeamLisp.AOTCache/current_compiler_key) (get row "compiler"))
                    (= phase (get row "phase"))
                    (= (System/get_env "BL_COMPILER_EMITTER_CONTEXT") (get row "producer"))
                    (= (ec.data.bytes/from-iolist (ec.system/info :version)) (get row "erts"))
                    (= (BeamLisp.LazyMemo/runtime_identity!) (get row "native"))
                    (= target (get row "target"))
                    (or (not planning?) (= false (get row "compiled")))
                    (string? key) (Regex/match? (Regex/compile! "^[0-9a-f]{64}$") key)
                    (inputs-current? (get row "inputs") root selected))]
   (when reusable
    (let [source (Path/join previous key)
          verified (BeamLisp.AOT/verify_unit source)
          _ (verify-inputs! verified (get row "inputs") namespace)
          host (:host-spec selection)
          members (get-in verified [:manifest :modules])
          target? (or (nil? host)
                    (and (= 1 (count members))
                         (= (Atom/to_string (:module host)) (:module (first members)))))
          ;; Planning metadata cannot turn this generation's new code into
          ;; independent reproduction. Match every byte to the OLD floor.
          old? (or (not planning?)
                 (and baseline
                   (= (get baseline "compiler_key") (BeamLisp.AOTCache/current_compiler_key))
                   (= (get baseline "abi_prefix_sha256")
                      (digest (first (String/split (File/read! (Path/join root "build/seed.bl"))
                                      ";; Artifact production owns preparation"))))
                   (every? (fn [[module bytes]]
                     (= (digest bytes) (get-in baseline ["modules" (str (Atom/to_string module) ".beam")])))
                     (:beams verified))))]
     (when (and old? target?)
      (File/mkdir_p! directory)
      (File/cp_r! source (Path/join directory key))
      (let [inputs (into {} (map (fn [input]
                      (let [name (get input "namespace")
                            file (or (get selected name) (BeamLisp.Loader/source_path name))]
                       [name {:namespace name :file (BeamLisp.AOT/physical_sdk_path file)
                              :digest (Base/decode16! (String/upcase (get input "sha256")))}]))
                      (get row "inputs")))
            _ (File/write! (compiler-record-path directory namespace target)
                 (Jason/encode! (assoc row "compiled" false)))]
       {:beams (:beams verified) :inputs inputs :compiled false
        :receipt {:namespace namespace :target (:host-spec selection)
                  :world (Base/decode16! (String/upcase (get row "world")))
                  :phase-world (Base/decode16! (String/upcase (get row "phase-world")))
                  :modules (get-in verified [:manifest :modules])}})))))))

(defn- produce-watched! [opts watch]
  (let [started (ec.core.time/monotonic-time :microsecond) timings (atom {})
        out (:out opts) root (BeamLisp.AOT/physical_sdk_path (:root opts))
        sdk (BeamLisp.AOT/physical_sdk_path (BeamLisp.Tiers/priv_root))
        _ (when-not (and root (= root sdk))
            (throw (ex-info "SDK unit production requires the actual SDK source root" {})))
        paths (vec (:sources opts))
        selected (into {} (map (fn [path]
                     [(BeamLisp.Loader/declared_ns (BeamLisp.Loader/read_source path)) path]) paths))
        _ (when-not (and (= (count selected) (count paths))
                         (every? (fn [namespace] (and (string? namespace)
                                    (Regex/match? (Regex/compile! "^[A-Za-z_][A-Za-z0-9_.-]*$") namespace))) (keys selected)))
            (throw (ex-info "SDK unit selection contains duplicate or invalid namespaces" {})))
        key (BeamLisp.AOTCache/compiler_key)
        runtime (hex (BeamLisp.AOT/runtime_image_key))
        library (measure timings :library-runtime (fn [] (library-runtime-key)))
        previous (or (:previous opts) (System/get_env "BL_PREVIOUS_UNIT_STORE") out)
        candidate (read-index previous)
        reusable-old (reusable-index candidate key runtime library)
        old (:units reusable-old)
        exact? (:exact? reusable-old)
        _ (when-not (every? #(and (string? %) (Regex/match?
                                 (Regex/compile! "^[A-Za-z_][A-Za-z0-9_.-]*$") %)) (keys old))
            (throw (ex-info "Unit reuse index has an invalid namespace" {})))
        _ (File/mkdir_p! (Path/join out ".units"))
        width (min 4 (or (:jobs opts) 1))
        receipts (mapcat #(get % "inputs") (keep #(get old %) (keys selected)))
        snapshot (measure timings :input-snapshot (fn [] (inputs/capture root selected receipts)))
        ;; Compiler workspaces and Env mutation remain on this single owner.
        ;; Only verified immutable restoration crosses the task boundary.
        plans
        (BeamLisp.AOT/with_source_snapshot
          (fn [] (mapv (fn [path]
            (let [namespace (BeamLisp.Loader/declared_ns (BeamLisp.Loader/read_source path))
                  unit-key (measure timings :unit-keys (fn [] (BeamLisp.AOTCache/key_for_source path)))
                  prior (get old namespace)
                  directory (Path/join (Path/join out ".units") namespace)
                  reusable (and (not (:force? opts)) prior (= unit-key (get prior "key"))
                                (unit-runtime-current? prior exact?)
                                (measure timings :reuse-inputs
                                  (fn [] (inputs/current? snapshot (get prior "inputs")))))
                  prepared
                  (when-not reusable
                    (let [workspace (BeamLisp.AOT/open_workspace
                            {:version 2 :phase-imports (list 'core 'sugar) :roots (list root)
                             :sources (list {:namespace (symbol namespace) :file path})} {})]
                      (try
                        (let [[prepared reads?]
                              (floor-identity-reads watch (fn []
                                (let [prepared (BeamLisp.AOT/prepare_unit workspace (symbol namespace))]
                                  (File/rm_rf! directory)
                                  (BeamLisp.AOT/emit_unit prepared directory)
                                  prepared)))
                              actual (to-list (sort-by #(get % "namespace")
                                        (map #(relative-input % root) (vals (:inputs prepared)))))
                              verified (BeamLisp.AOT/verify_unit directory)]
                          (verify-inputs! verified actual namespace)
                          {:verified verified :inputs actual :floor-identity reads?})
                        (finally (BeamLisp.AOT/close_workspace! workspace)))))]
              {:path path :namespace namespace :key unit-key :prior prior :directory directory
               :prepared prepared :reusable reusable
               :hash (measure timings :closure-hash (fn [] (BeamLisp.AOT/ns_closure_hash namespace)))})) paths)))
        result
        (execution/reduce! width
          (fn [plan]
            (if (:reusable plan)
              (let [namespace (:namespace plan)
                    source (Path/join (Path/join previous ".units") namespace)
                    verified (measure timings :verify-restored (fn [] (restored-unit source)))
                    actual (get (:prior plan) "inputs")]
                (verify-inputs! verified actual namespace)
                (when (not= source (:directory plan))
                  (measure timings :copy-restored
                    (fn [] (link-unit! source (:directory plan)
                             (cons "artifact-unit.term"
                                   (map (fn [[module _ _]] (str (Atom/to_string module) ".beam")) (:refs verified)))))))
                (assoc plan :verified verified :inputs actual :compiled? false))
              (merge plan (:prepared plan) {:compiled? true})))
          (fn [acc _ plan]
            (let [verified (:verified plan) actual (:inputs plan) namespace (:namespace plan)
                  ;; A compiled unit carries its bytes; a restored one carries
                  ;; [module file sha256] references to verified files.
                  refs (:refs verified)
                  flat (fn [module] (Path/join out (str (Atom/to_string module) ".beam")))
                  same? (and (not (:compiled? plan)) (= previous out)
                         (if refs
                           (every? (fn [[module _ sha]]
                             (let [read (prim_file/read_file (flat module))]
                               (and (= :ok (elem read 0)) (= sha (crypto/hash :sha256 (elem read 1)))))) refs)
                           (every? (fn [[module bytes]]
                             (= (tuple :ok bytes) (File/read (flat module)))) (:beams verified))))
                  modules (vec (map first (or refs (:beams verified))))
                  _ (doseq [module modules]
                      (when-let [owner (get-in acc [:module-owners module])]
                        (throw (ex-info "Two SDK units own the same output module"
                                        {:module module :owners [owner namespace]}))))
                  ;; Unlink first: a flat file may be a link to a verified unit
                  ;; file, which an in-place write would change for both.
                  _ (measure timings :write-flat (fn []
                      (if refs
                        (when-not same?
                          (doseq [[module file _] refs]
                            (prim_file/delete (flat module))
                            (link-or-copy! (Path/join (:directory plan) (Path/basename file)) (flat module))))
                        (doseq [[module bytes] (:beams verified)]
                          (prim_file/delete (flat module))
                          (File/write! (flat module) bytes)))))
                  digests (measure timings :output-digests (fn []
                            (vec (sort-by first
                              (if refs
                                (map (fn [[module _ sha]] [(Atom/to_string module) (hex sha)]) refs)
                                (map (fn [[module bytes]] [(Atom/to_string module) (digest bytes)])
                                     (:beams verified)))))))
                  entry {:hash (:hash plan) :key (:key plan) :modules modules :digests digests
                         :preparation-key (digest (Jason/encode! actual))}]
              (when-let [log (:log opts)]
                (when-not same? (log (str (if (:compiled? plan) "compile " "restore ") namespace))))
              (-> acc
                (update (if (:compiled? plan) :compiled :cached) + (if same? 0 1))
                (update :built + (if same? 0 1))
                (update :module-owners merge (into {} (map (fn [module] [module namespace]) modules)))
                (assoc-in [:manifest (:path plan)] entry)
                (assoc-in [:units namespace] {"file" (Path/relative_to (:path plan) root)
                                              "key" (:key plan) "inputs" actual
                                              ;; A restored unit's record carries over.
                                              "floor-identity" (if (:compiled? plan) (:floor-identity plan)
                                                                 (get (:prior plan) "floor-identity"))}))))
          {:built 0 :compiled 0 :cached 0 :errors [] :manifest {} :units {} :module-owners {} :ex-built 0
           :lock-wait-us 0 :native {:built 0 :cached 0 :artifacts [] :errors []}} plans)
        final-receipts (mapcat #(get % "inputs") (vals (:units result)))
        final-snapshot
        (measure timings :final-inputs (fn []
          (let [fresh (inputs/capture root selected final-receipts)]
            (doseq [[namespace row] (:units result)]
              (when-not (inputs/current? fresh (get row "inputs"))
                (throw (ex-info "Unit inputs changed during production" {:namespace namespace}))))
            fresh)))]
    ;; Full production owns removal. No old beam can survive outside the new
    ;; manifest; partial/scoped production preserves its explicit predecessor.
    (doseq [namespace (keys old)]
      (when-not (contains? (:units result) namespace)
        (let [directory (Path/join (Path/join out ".units") namespace)]
          (when (File/dir? directory)
            (doseq [[module _] (:beams (BeamLisp.AOT/verify_unit directory))]
              (File/rm (Path/join out (str (Atom/to_string module) ".beam")))))
          (File/rm_rf! directory))))
    ;; Unit-store files are written by unlinking first: a store path may be
    ;; a hard link to another store's file.
    (prim_file/delete (Path/join out "unit-index.json"))
    (File/write! (Path/join out "unit-index.json")
      (Jason/encode! {"version" 2 "compiler" key "runtime" runtime "library-runtime" library
                      "units" (:units result)}))
    (when-let [manifest (:manifest opts)] (File/write! manifest (ec.data.bytes/term-encode (:manifest result))))
    (when-let [log (:log-path opts)]
      (blog/write! log (blog/facts-of (blog/state-of-manifest (:manifest result)))))
    (println (str "SDK-UNIT-PHASES " (Jason/encode!
      {:elapsed-us (- (ec.core.time/monotonic-time :microsecond) started)
       :phases-us @timings :compiled (:compiled result) :cached (:cached result) :jobs width
       :reuse (cond (nil? reusable-old) "none" exact? "exact-runtime" :else "library-runtime")
       :floor-identity-reads (count (filter #(not= false (get % "floor-identity")) (vals (:units result))))
       :input-reads {:initial (:reads snapshot) :final (:reads final-snapshot)
                     :references (count final-receipts)}})))
    (dissoc result :units :module-owners)))

(defn produce!
  "Produce complete units under the caller's output custody. Prior products
   are data: verification and source re-resolution precede every restoration.
   Fresh compiles run under the floor identity watch, disarmed on every exit."
  [opts]
  (when-not (contains? #{nil :full} (:scope opts))
    (throw (ex-info "SDK unit production requires its complete source selection" {})))
  (let [watch (floor-identity-watch)]
    (try (produce-watched! opts watch)
      (finally (floor-identity-unwatch! watch)))))
