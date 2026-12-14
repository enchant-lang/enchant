; Managed build/run prepares Nix application products. The compiler contract
; below belongs to produce!, used inside the trusted Nix compiler/SDK workers.
; build/build.bl — the AOT build, as a program.
;
; What `mix compile.beam_lisp` and `bl build` do, in the language, so the
; build is one thing: plan the sources (build-plan), skip what is fresh (the
; FACTS in build-log), compile the rest wave by wave in parallel, fetch from or
; store to the shared cache, append a fact per source. The Elixir Mix task is a
; shell around `run` — it parses flags, finds the compile path, and returns
; the shape Mix wants. It decides nothing.
;
; ── Contract ────────────────────────────────────────────────────────────────
;
;   (produce! {:sources [paths]              every source: .bl, .bl.md, .bl.org
;         :exclude [paths]               sources this run must NEVER compile:
;                                        entry programs whose top-level forms
;                                        run on load. A path is a FILE (exact)
;                                        or a DIRECTORY (everything beneath
;                                        it); nil = no exclusion. See
;                                        "Source selection" below.
;         :scope :full | :scoped         is :sources the WHOLE inventory?
;                                       (default :full; see "What a run OWNS")
;         :out "dir"                     where beams go
;         :manifest "path"               the manifest file (default <out>/compile.beam_lisp)
;         :log-path "path"               the fact log (default build.log beside the manifest)
;         :ex {:root "lib"               compile a project's Elixir sources too
;              :exclude ["dev" "mix"]}     (RELATIVE TO :root); nil = skip the stage
;         :force? bool                   rebuild everything
;         :sdk-artifacts? bool           prepare verified SDK units without
;                                       publishing targets or running their initializers;
;                                       requires the actual SDK :root
;         :jobs n                        parallel width per wave
;         :log (fn [msg])                progress lines (nil = silent)})
;   → {:built n :errors [msg …] :manifest {path → entry}}
;
; ── What a run OWNS ─────────────────────────────────────────────────────────
;
; `:sources` means one of two things, and the difference is DESTRUCTIVE.
;
; FULL (`:scope :full`, the default): the list is the tree's WHOLE source
; inventory, so a path the log still records and the list does not name has
; genuinely left the build — a deleted file — and the run drops its facts and
; deletes its beams. This is what `bl build` and `mix compile.beam_lisp` mean,
; and it is the only way a removed source ever leaves the manifest.
;
; SCOPED (`:scope :scoped`): the list is a SUBSET the caller is rebuilding —
; the boot-tier self-heal compiles `runtime/bootstrap/` and its std prelude into the
; ebin the whole tree shares, and hands over nothing else. For it, "not
; supplied" cannot be told apart from "deleted", so the run prunes NOTHING:
; every record and beam the log holds that the list does not name is left
; exactly as it was found. Dropping the records while leaving the beams (or the
; reverse) would make the log and the ebin disagree — a log that has forgotten
; a module whose beam still loads.
;
; The substrate stage is not scoped by this: it walks `:ex`'s own root, so the
; walk IS that root's inventory and a `.ex` file it no longer sees is a deleted
; file. Scoping is a statement about `:sources`, never about a tree walk.
;
; What scoped gives up, said plainly: a scoped run cannot notice a source that
; left ITS OWN scope, because absence from a subset is not evidence. A deleted
; boot source's record and beam therefore outlive it until an authoritative
; full run — `bl build` — prunes them. That is the honest price of not being
; allowed to read "not supplied" as "deleted", and it is bounded: the boot
; tier's verdict is provenance on `Tiers/boot_namespaces`, so an orphan beam
; is never mistaken for a current one.
;
; An unrecognised `:scope` is not a licence to destroy: it is reported in
; `:errors` and answered as scoped. A typo must not delete a build.
;
; ── Where the build's memory lives ──────────────────────────────────────────
;
; The LOG is the build's memory: one APPENDED fact per source (see
; `build-log`), replayed on the next run. The manifest —
; `{path → {:hash key :key tier-key :modules [mod …]}}`, the document Mix
; reads — is a PROJECTION of that log, written at the end of the run. `key` is
; the plan's per-source freshness key (interface-keyed, see build-plan);
; `tier-key` is `BeamLisp.AOTCache.key_for_source/1` for that source: the
; codegen key for codegen and ordinary sources, the driver key for the build
; driver. A source is FRESH iff the log records it under both keys and every
; module's beam is on disk.
;
; Facts are appended as each wave lands, so an interrupted build resumes from
; the last complete fact rather than from a document that was never written —
; and the log can answer questions the manifest never could (what is stale,
; what an edit impacts, how much of the plan is covered: see the queries in
; `build-log`). A build directory that predates the log is read through
; `build-log/state-of-manifest` once, so migrating costs no rebuild.
;
; Why keys and not mtimes: mtime is scrambled by checkout, worktrees and
; tar; the key is a function of the bytes. Why the manifest stores the
; plan's key (not the file's content hash): it is the same key the beam is
; stamped with and the runtime drift gate recomputes, so a dependent whose
; required interface changed is rebuilt here, not rejected at boot.
;
; ── Concurrency ─────────────────────────────────────────────────────────────
;
; A wave's sources depend only on earlier waves, so a wave compiles in
; parallel: one process per source, all interning into the `:global` Env.
; What an emitter mutates is keyed by its own namespace, so two sources in
; one wave never touch the same rows; `*ns*` is per-process. Results fold
; through one publisher in plan order while preparation refills on completion.
; A bounded ready window applies backpressure behind a slow earlier source.
; Dependency waves, toolchain barriers and initializer effects retain order.
;
; ── Failure ─────────────────────────────────────────────────────────────────
;
; One source failing does not stop the wave or the build: its error is
; collected, its manifest entry left as it was, and later waves proceed
; (a dependent of a failed source will fail loudly on its own). The caller
; decides what an error list means (Mix: `{:error, …}`; `bl build`: exit 1).

(ns build
  (:require [build-plan :as plan]
            [build-log :as blog]
            [build-execution :as execution]
            [substrate :as sub]
            [drop :as d]
            [store :as st]
            [sdk-source-selection :as selection]
            [claim :as c]))

; ── manifest ─────────────────────────────────────────────────────────────────

(defn namespace-sources
  "BEAM namespace units under a tier root. Native JavaScript declarations stay
   as source for their target. Source fragments are evaluated by
   their caller in its chosen namespace; compiling them as `user` would give
   unrelated fragments the same physical output modules."
  [root]
  (Enum/filter (BeamLisp.Tiers/sources root)
    (fn [path] (selection/beam-source? (BeamLisp.Loader/read_source path) path))))

(defn assemble-outputs!
  "Copy complete verified producer units into a disposable release tree.
   Verify the bytes being copied against the completed build facts; do not
   load modules, run initializers, or rewrite the persistent originals."
  [manifest outputs destination]
  (File/mkdir_p! destination)
  (doseq [[source entry] manifest]
    (let [hashes (into {} (:digests entry))
          names (blog/module-names (:modules entry))]
      (when-not (= (count names) (count hashes))
        (throw (ex-info "Incomplete persistent unit hashes" {:source source})))
      (doseq [name names]
        (let [file (str name ".beam")
              bytes (File/read! (Path/join outputs file))
              digest (String/downcase (binary/encode_hex (crypto/hash :sha256 bytes)))]
          (when-not (= digest (get hashes name))
            (throw (ex-info "Persistent unit changed before assembly" {:source source :module name})))
          ;; Unlink first: never write through a link into a unit store.
          (prim_file/delete (Path/join destination file))
          (File/write! (Path/join destination file) bytes)))))
  (count manifest))

(defn write-precompiled-index!
  "Index complete compiled units by their compiler and source keys. Names are
   data; runtime restoration verifies each selected BEAM before cache adoption."
  [manifest ebin destination]
  (let [entries (into {} (map (fn [[_ record]]
                   (let [names (mapv (fn [mod] (if (string? mod) mod (Atom/to_string mod))) (:modules record))
                         hashes (into {} (map (fn [name]
                                  [name (crypto/hash :sha256 (File/read! (Path/join ebin (str name ".beam"))))]) names))]
                     [(tuple (:key record) (:hash record)) {:modules (to-list names) :digests hashes}])) manifest))
        temporary (str destination ".writing-" (System/unique_integer (list :positive)))]
    (try
      (File/write! temporary (ec.data.bytes/term-encode {:version 1 :entries entries} (list :deterministic)))
      (File/rename! temporary destination)
      (finally (File/rm temporary)))
    (count entries)))

(defn relocate-unit-sources!
  "Make shipped BEAM source hints relative to the application root. Preserve
   executable identity and replace files atomically, including cache hardlinks."
  [manifest root ebin]
  (doseq [[source record] manifest]
    (let [relative (str "priv/" (Path/relative_to source root))]
      (doseq [module (:modules record)]
        (let [path (Path/join ebin (str (Atom/to_string module) ".beam"))
              bytes (File/read! path)
              parsed (beam_lib/all_chunks bytes)
              _ (when-not (= :ok (elem parsed 0)) (throw (ex-info "Invalid compiled unit" {:path path})))
              chunks (map (fn [[name data]]
                            (tuple name
                              (if (= name (String/to_charlist "CInf"))
                                (ec.data.bytes/term-encode
                                  (Keyword/put (ec.data.bytes/term-decode data (list :safe)) :source
                                    (String/to_charlist relative)) (list :deterministic))
                                data))) (elem parsed 2))
              rebuilt (beam_lib/build_module (to-list chunks))
              _ (when-not (and (= :ok (elem rebuilt 0))
                               (= (beam_lib/md5 bytes) (beam_lib/md5 (elem rebuilt 1))))
                  (throw (ex-info "Source relocation changed executable code" {:path path})))
              temporary (str path ".source-" (System/unique_integer (list :positive)))]
          (try (File/write! temporary (elem rebuilt 1))
               (File/rename! temporary path)
               (finally (File/rm temporary)))))))
  :ok)

(defn manifest-path [out] (Path/join out "compile.beam_lisp"))

(defn- entry?
  "A well-formed manifest entry: two hash strings and a realised list of
   module atoms. Anything else — an older schema, a serialised thunk — is
   treated as absent, so the source simply rebuilds."
  [e]
  (and (map? e)
       (string? (:hash e)) (string? (:key e))
       (let [mods (:modules e)]
         (and (or (vector? mods) (ec.core.types/list? mods))
              (every? (fn [m] (ec.core.types/atom? m)) mods)))))

(defn read-manifest
  "The manifest at `path`, or {} when absent/unreadable. Malformed entries
   are dropped, never trusted: the manifest is on-disk input.

   The build no longer READS this to decide freshness — the log does that —
   so this is reached twice: by the one-time migration of a build directory
   written before the log existed, and by `clean` when there is no log."
  [path]
  (let [r (File/read path)]
    (if (= :ok (ec.core.collections.tuple/element-at-1 1 r))
      (let [bin (ec.core.collections.tuple/element-at-1 2 r)
            t (if (= bin "") {} (try (ec.data.bytes/term-decode bin) (catch _ {})))]
        (if (map? t)
          (reduce (fn [m k] (let [e (get t k)] (if (and (string? k) (entry? e)) (assoc m k e) m)))
                  {} (keys t))
          {}))
      {})))

(defn write-manifest
  "Persist `m` — the LOG'S PROJECTION, the document Mix reads. Module lists
   are realised to vectors first: a lazy seq would serialise as a closure
   over a process that no longer exists."
  [path m]
  (File/mkdir_p! (Path/dirname path))
  ;; Atomic, like every other publish in the tree: another `bl` run in this same
  ;; checkout READS this file while we write it, and a half-written manifest is a
  ;; build plan nobody can parse. Sibling temp + rename, so a reader sees the old
  ;; manifest or the new one.
  (let [tmp (str path ".tmp-" (ec.core.functions/apply :os :getpid (list)))]
    (File/write! tmp (ec.data.bytes/term-encode
                       (reduce (fn [acc k] (assoc acc k (update (get m k) :modules vec))) {} (keys m))))
    (File/rename! tmp path)))

(defn- delete-beam
  "Remove a module's beam. `mod` is an atom from the compiler or a name from
   the log; `build-log/beam-path` takes both, so the build and the log cannot
   disagree about where a beam lives."
  [out mod]
  (let [p (blog/beam-path out mod)] (when (File/exists? p) (File/rm p))))

; ── one source ───────────────────────────────────────────────────────────────

(defn- retry-after-settle
  "`thunk`, retried once after a short settle when it raises. An editor that
   writes in place (truncate, then write) leaves a window where a concurrent
   build reads a TRUNCATED file — a real parse error on bytes that are about
   to be replaced. One retry after 150ms turns that race into a correct read;
   a genuinely unbalanced file still fails, twice as slowly but honestly.

   `Process/sleep`, not `Thread/sleep`: there is no `Thread` module (measured —
   `Code.ensure_loaded(Thread)` is `{:error, :nofile}`), so the retry itself raised
   `Thread.sleep/1 is undefined` and MASKED the original error. That is the whole of
   FUP-055: the AOT blocker was this catch reporting itself instead of the
   unbalanced source it was called for."
  [thunk]
  (try (thunk)
       (catch _e
         ; A settle that cannot settle must not REPLACE the error it was
         ; retrying: the first failure is the one that names the file, and
         ; losing it turns one broken source into a mystery in the build.
         (try (Process/sleep 150) (catch _e2 nil))
         (thunk))))

(defn- build-one-unfenced
  [path key tkey closure-key out log prepared syntax?]
  (when log (log (str "  " path)))
  (let [result (try
                 (if (:preparation-error prepared)
                  [:error (str "beam-lisp AOT: " path ": " (:preparation-error prepared))]
                 (if prepared
                   [:ok (vec (BeamLisp.AOTCache/restore_prepared prepared out))]
                   (let [mods (retry-after-settle
                               (fn [] (BeamLisp.AOT/compile_file path
                                        (list (tuple :output_dir out) (tuple :mark_loaded? true)))))]
                     [:ok (vec (Enum/map (Enum/to_list mods) (fn [m] (elem m 0))))])))
                 (catch e [:error (str "beam-lisp AOT: " path ": " (ex-message e))]))]
    {:path path :key key :tkey tkey :closure-key closure-key
     :cached? (and (some? prepared) (not (:new-artifact? prepared))) :result result
     :replay? (or syntax? (and (= :ok (first result))
                         (BeamLisp.AOTCache/output_replay_complete? (to-list (second result)) out)))}))

(defn- prepare-one [path key tkey cache-key closure-key out log]
  (let [syntax? (or (toolchain-source? path (BeamLisp.Tiers/priv_root))
                    (BeamLisp.Loader/replayable_source? (BeamLisp.Loader/read_source path)))
        candidate (when cache-key (BeamLisp.AOTCache/prepare_fetch cache-key closure-key key))
        cached (when (and candidate (or syntax? (BeamLisp.AOTCache/prepared_replay_complete? candidate))) candidate)]
    {:path path :key key :tkey tkey :closure-key closure-key :out out :log log
     :prepared cached :syntax? syntax?}))

(defn- publish-one [input]
  (let [run (fn [] (build-one-unfenced (:path input) (:key input) (:tkey input)
                    (:closure-key input) (:out input) (:log input) (:prepared input) (:syntax? input)))
        waiting (ec.core.time/monotonic-time :microsecond)]
    (global/trans (tuple :bl_build_unit_publication (ec.system.process/self))
      (fn [] (assoc (run) :lock-wait-us (- (ec.core.time/monotonic-time :microsecond) waiting)))
      (list (ec.system/node)))))

; ── parallel wave ────────────────────────────────────────────────────────────

(defn- pmap-ordered
  "Shared bounded tasks, preserving result order for serial publication."
  [n f xs]
  (execution/map! n f xs))

; ── structural toolchain barrier ───────────────────────────────────────────────

(defn toolchain-source?
  ([path] (BeamLisp.Tiers/toolchain_source? path))
  ([path root] (BeamLisp.Tiers/toolchain_source? path root)))

(defn partition-plan
  "Split a plan into the serial TOOLCHAIN prefix and the parallel ordinary waves.

   Toolchain = codegen (`runtime/bootstrap/`) plus the build driver (`packages/dev/bootstrap/`):
   the compiler and the program scheduling it must both be sound before
   anything else builds."
  ([p] (partition-plan p (BeamLisp.Tiers/priv_root)))
  ([p root]
  (let [tc0 (vec (filter (fn [n] (toolchain-source? (:path n) root)) (:order p)))
        ; THE RUNTIME FIRST. Every other toolchain source's COMPILED code calls
        ; it (the compiler lowers `first`, destructuring, `apply`, literals… to
        ; `BeamLisp.Ns.Rt`), and the toolchain builds serially, each source
        ; compiled by the VM the previous ones left. Built in path order, rt came
        ; after reader.bl — so the whole tier was compiled and macro-expanded
        ; against the FLOOR's runtime, and a runtime fix could never reach its
        ; own build (measured: a fixed `list*` still broke core.bl's macros
        ; until a second rebuild). rt requires nothing, so moving it to the
        ; front violates no dependency.
        runtime? (fn [n] (and (= "rt.bl" (Path/basename (:path n)))
                              (BeamLisp.Tiers/boot_source? (:path n) root)))
        tc (vec (concat (filter runtime? tc0) (remove runtime? tc0)))
        tc-paths (set (map :path tc))
        errors (vec (apply concat
                      (map (fn [n]
                             (map (fn [dep] (str "beam-lisp AOT: toolchain source " (:path n) " requires ordinary source " dep))
                                  (filter (fn [dep] (not (contains? tc-paths dep)))
                                          (get (:deps p) (:path n) [])))) tc)))
        ordinary-waves (vec (filter (fn [w] (not (empty? w)))
                               (map (fn [w] (vec (filter (fn [n] (not (contains? tc-paths (:path n)))) w)))
                                    (:waves p))))]
    {:toolchain tc :ordinary-waves ordinary-waves :errors errors})))

;; The toolchain barrier: an error IN A TOOLCHAIN SOURCE (codegen under
;; `runtime/bootstrap/`, or the driver under `packages/dev/bootstrap/`) — or a toolchain source
;; requiring an ordinary one — means the compiler or the program scheduling it
;; is not sound, so the build stops. An error in an ORDINARY source — a typo in b.bl — is a
;; report, not a barrier: a (needing nothing) still builds, c (needing b)
;; fails on its require and is reported too. Gating on ANY error (as the
;; barrier first shipped) turned one unreadable file into "nothing built".
;; `index-of` answers nil for "absent", and `(>= nil 0)` is TRUE under the
;; total ordering `>=` implements — so the old `(>= (index-of msg path) 0)`
;; called every message a boot error, and one ordinary source failing closed
;; the whole build (the barrier 1baaab4 meant to narrow never was). Ask for
;; a number before comparing.
(defn- toolchain-error? [msg toolchain-paths]
  (some (fn [path] (and (string? msg) (number? (index-of msg path)))) toolchain-paths))

(defn continue-after-toolchain?
  "Proceed to the ordinary waves? Yes unless a TOOLCHAIN source failed."
  [st]
  (not (some (fn [e] (toolchain-error? e (:toolchain-paths st))) (:errors st))))

(defn- result-fact
  "The fact a finished source writes: what it is fresh under, or why it is not."
  [r out]
  (let [[tag payload] (:result r) path (:path r)]
    (if (= tag :ok)
      (blog/built-fact path (:key r) (:tkey r) payload (:cached? r)
                       (blog/artifact-digests out payload) (:preparation-key r))
      (blog/failed-fact path payload))))

(defn- fold-results
  "Append this wave's facts, then fold them into the state.

   The log is written AS each source lands, so an interrupted build keeps every
   completed source — and both effects come from the ONE fact list, so what the
   log records and what the state believes cannot drift."
  [st results out log-path]
  (let [facts (vec (map (fn [r] (result-fact r out)) results))]
    (blog/append! log-path facts)
    (reduce (fn [st r]
      (let [[tag payload] (:result r) path (:path r)
            old (get-in (:state st) [:sources path :modules] [])
            ; what the source produces NOW — a failure produces nothing, so
            ; every beam it had is removed below
            names (set (if (= tag :ok) (blog/module-names payload) []))]
        (doseq [mod (remove (fn [m] (contains? names m)) (blog/module-names old))]
          (delete-beam out mod))
        (if (= tag :ok)
          (do (when (and (:closure-key r) (:replay? r) (not (:cached? r)))
                ; Host cache ABI takes an Erlang list. A BL vector is not
                ; Enumerable there; store's best-effort catch hid the mismatch.
                (BeamLisp.AOTCache/store (:tkey r) (:closure-key r) out (to-list payload) (:key r)))
              (-> st
                  (assoc :built (inc (:built st)))
                  (update (if (:cached? r) :cached :compiled) inc)))
          (assoc st :errors (conj (vec (:errors st)) payload)))))
      (assoc st :state (blog/apply-facts (:state st) facts)
                :lock-wait-us (+ (or (:lock-wait-us st) 0) (reduce + 0 (map :lock-wait-us results))))
      results)))

(defn- source-key
  "The tier key a source's beam is stamped with: codegen for `runtime/bootstrap/` and
   for every ordinary namespace, the driver key for `packages/dev/bootstrap/`. The manifest
   and the runtime gate both route through `AOTCache/key_for_source`, so a
   beam's stamp and the judgement of it cannot disagree.

   `root` is the priv the source belongs to — the running one normally, a staged
   copy when a self-build stages its sources."
  [root path]
  (if (nil? root)
    (BeamLisp.AOTCache/key_for_source path)
    (BeamLisp.AOTCache/key_for_source path root)))

(defn- namespace-output-fresh?
  "A log receipt is insufficient when a recorded library facade was stamped
   from a different source. Action-only namespaces emit no facade; the log's
   complete module set decides which artifacts exist, not the header alone."
  [node key compiler-key out modules]
  (let [n (:ns node)]
    (if (and n (= :library (BeamLisp.Tiers/tier_of_ns n)))
      (let [facade (Atom/to_string (BeamLisp.Emit/module_for n))]
        (if (some (fn [mod] (= facade mod)) modules)
          (BeamLisp.AOTCache/beam_provenance_matches?
            (Path/join out (str facade ".beam")) compiler-key key)
          true))
      true)))

(defn- build-wave [wave jobs st p todo? cache? hashes out log-path log root]
  (let [state (:state st)
        paths (vec (map :path (filter (fn [n] (todo? state (:path n))) wave)))]
    (execution/ordered-reduce! (min 128 (max 1 jobs))
      (fn [path]
        (let [tkey (source-key root path)]
          (prepare-one path (get (:key p) path) tkey (when cache? tkey)
                       (when cache? (get (:key p) path)) out log)))
      (fn [current _ prepared]
        ;; Keep initializer Env state scoped to its own task and shared effects
        ;; serialized. Preparation continues while this one publication drains.
        (fold-results current (pmap-ordered 1 publish-one [prepared]) out log-path))
      st paths)))

(defn- build-ordinary [waves jobs st p todo? cache? hashes out log-path log root]
  (reduce (fn [s w] (build-wave w jobs s p todo? cache? hashes out log-path log root)) st waves))

(defn- build-substrate
  "The ELIXIR SUBSTRATE stage (`substrate`): compile the project's `.ex`
   sources that the log cannot vouch for, BEFORE any `.bl` wave — a `.bl`
   source may call into the substrate, and its facts belong to the same run.

   Its errors are a REPORT, not a barrier: an Elixir file that will not compile
   does not make the `.bl` compiler unsound, and the caller decides what an
   error list means. `(nil? ex)` skips the stage entirely (a consumer that
   ships only `.bl`)."
  [st ex out log-path log]
  (if (nil? ex)
    st
    (let [srcs (sub/sources (:root ex) (or (:exclude ex) []))
          ; What the tree HAS, against what the log still records. A recorded
          ; path the tree no longer has is a deleted source, and its beams must
          ; leave `out` with it: the compiler writes beams for the files it is
          ; handed and never for the ones it is not, so nothing else removes
          ; them. Without this the substrate is the one stage that never drops
          ; anything, and an artifact assembled from `out` carries modules
          ; whose source is gone.
          keep (set srcs)
          gone (vec (remove (fn [p] (contains? keep p)) (keys (:ex (:state st)))))
          gone-beams (vec (map (fn [p] (get-in (:state st) [:ex p :modules] [])) gone))
          st* (if (pos? (count gone))
                (assoc st :state (blog/apply-facts (:state st)
                                                   (mapv blog/dropped-fact gone)))
                st)
          _ (doseq [mods gone-beams] (doseq [mod (or mods [])] (delete-beam out mod)))
          todo (sub/stale (:state st*) srcs out)]
      (if (empty? todo)
        (assoc st* :ex-built 0)
        (let [r (sub/compile! todo out)
              facts (:facts r)]
          (when log (log (str "beam-lisp substrate: building " (count todo) " source(s)")))
          (blog/append! log-path facts)
          (assoc st*
                 :state (blog/apply-facts (:state st*) facts)
                 :errors (vec (concat (:errors st*) (:errors r)))
                 :ex-built (:compiled r)))))))

(defn- build-toolchain [nodes st p todo? cache? hashes out log-path log root]
  (loop [xs (seq nodes) st st]
    (if (or (nil? xs) (not (continue-after-toolchain? st))) st
      (recur (seq (rest xs)) (build-wave [(first xs)] 1 st p todo? cache? hashes out log-path log root)))))

; ── the native stage ────────────────────────────────────────────────────────
;
; Crates live under `runtime/extensions/<crate>/`; the artefact a build must place is
; `priv/native/<crate>.so` — no `lib` prefix, and the `.so` suffix on every
; platform, because that is the path `BeamLisp.Native` hands `erlang/load_nif`.
; Two things make this a stage rather than a shell-out:
;
;   the KEY IS CONTENT   `(crate source digest, cargo version)`, so the same
;                        inputs name the same artefact and a build either finds
;                        it or makes it;
;   the TARGET IS CLAIMED  cargo is run with a target dir under the store, and a
;                        claim means two builds never run cargo over the same
;                        target dir. That is the lock cargo would otherwise hold
;                        on a shared target, replaced by a claim that says who
;                        has it (see `claim`).
;
; The inputs are the ones the Mix task used before this existed
; (`src/**/*.rs`, `Cargo.toml`, `Cargo.lock`, `.cargo/config.toml`) — read off
; that task rather than invented, because a staleness key that disagrees with the
; artefact is worse than no cache at all.

(defn- dep-lock?
  "Whether `path` is a lock that CONSTRAINS something: one that names a package
   other than the crate itself. A lock holding only the crate is a function of
   `Cargo.toml` and carries nothing the manifest does not."
  [path]
  (and (File/regular? path)
       (let [text (d/read-slice path 0 (d/file-size path))]
         (and (some? text) (>= (count (split text "[[package]]")) 3)))))

(defn native-decl-files
  "The files whose contents decide a crate's artefact: its sources and manifest,
   plus a lock only when the lock constrains something.

   `Cargo.lock` sat in this set unconditionally and that was MEASURED to be a bug:
   cargo WRITES the lock when it is missing, so the first build hashed a set
   without it and every run after hashed a set with it — two key directories under
   the store and an unchanged crate rebuilt on the next run (`:built 1 :cached 0`,
   observed). Dropping a lock that names only the crate loses nothing, because
   such a lock's content is a function of the manifest; a lock naming other
   packages is a real declaration, is checked in, and cargo leaves a consistent
   lock alone. All five crates in `runtime/extensions/` ship locks of 15-275 packages, so
   nothing is lost there — and a fresh crate with no dependencies now keys to the
   same value before and after its first build."
  [crate-dir]
  (let [globbed (mapcat (fn [g] (Path/wildcard (Path/join crate-dir g)))
                        ["src/**/*.rs"])
        fixed   (filter (fn [f] (File/regular? f))
                        [(Path/join crate-dir "Cargo.toml")
                         (Path/join crate-dir ".cargo/config.toml")])
        lock    (Path/join crate-dir "Cargo.lock")]
    (sort (concat globbed fixed (if (dep-lock? lock) [lock] [])))))

(defn- cargo-version
  "The toolchain's version, as it names itself. Read from `cargo --version`,
   which reports the rustc it drives along with itself."
  []
  (let [out (ec.core.functions/apply :os :cmd (list (ec.data.bytes/to-list "cargo --version")))]
    (String/trim (if (ec.core.types/binary? out) out (ec.data.bytes/from-iolist out)))))

(defn native-key
  "The content key of a crate: its declared inputs' digests in sorted path order,
   plus the cargo version. Version-qualified because a different compiler is a
   different artefact.

   The qualifier was a LITERAL `\"cargo\"` — this docstring named the toolchain
   and the code hashed the word. So the key was not version-qualified at all, and
   a native built by one toolchain stayed valid under the next: the store would
   hand back an artefact its own producer no longer matches, which is the one
   thing the key exists to prevent. A different compiler is a different artefact;
   now the key says which one made it."
  [crate-dir]
  (let [files (vec (native-decl-files crate-dir))
        parts (map (fn [f] (str (Path/relative_to f crate-dir) ":"
                                (d/sha256-hex-of f 0 (d/file-size f))))
                   files)]
    (subs (d/sha256-hex (str (join "\n" parts) "\n" (cargo-version))) 0 32)))

(defn native-root
  "Where built natives live: content-addressed, beside the library store — and
   derived FROM the store rather than repeating its `XDG_CACHE_HOME`/`HOME`
   fallback. The first version read `XDG_CACHE_HOME` directly, which is nil in a
   bare test VM, and `Path/join` answered with a chardata error."
  []
  (Path/join (Path/dirname (st/root)) "native"))

(defn nif-artifact-name
  "The name a crate's cdylib is installed under. The LOADER's half of this
   contract is `vm.native/artifact-name`.

   The two COULD share one definition — the barrier only rejects a toolchain
   source requiring an ordinary one, and `ordinary → toolchain` is never
   checked — and they deliberately do not. `vm.native` is runtime substrate
   that every native-backed library declares through; `packages/dev/bootstrap/` is the
   driver that produces it. Pointing the runtime at its own producer is the
   mirror of what the barrier already forbids, and it would take the loader
   down in any drop that trims the driver.

   So there is one spelling per layer, and AGREEMENT IS ENFORCED BY A GATE:
   `tests/bl/native_test.bl` asserts this answers what `vm.native/artifact-name`
   answers. Change one without the other and the suite goes red — the opposite
   of BUG-070, where the two disagreed in silence and `bl build` installed a
   file the loader never asks for."
  [crate]
  (str crate ".so"))

(defn- cdylib-names
  "cargo's cdylib filenames for `crate`, for every platform erl_ddll runs on.
   ONE spelling: the search (`cdylib-in`) and a failure report both read it, so
   the report can never name a file the search would not have accepted."
  [crate]
  [(str "lib" crate ".so") (str "lib" crate ".dylib") (str crate ".dll")])

(defn- cdylib-in
  "The cdylib cargo wrote for `crate` under `dir`, or nil."
  [dir crate]
  (first (filter (fn [p] (File/exists? p))
                 (map (fn [n] (Path/join dir n)) (cdylib-names crate)))))

(defn cargo-verdict
  "What a finished `cargo build` MEANS: `{:ok path}` or `{:error message}`. Pure
   in the run's `exit` and `output`, the `release-dir` cargo was told to write
   into, the `invocation` it was run from, and — through `cdylib-in` — the
   filesystem.

   It exists so the question is asked in ONE place, and asks all four. The first
   version asked the filesystem only: `:os.cmd` threw away cargo's exit status
   and its stderr, so a crate that failed to COMPILE was reported as one that
   compiled but produced no artefact — the wrong diagnosis, naming neither the
   invocation nor cargo's own words, with the missing `.so` then surfacing at
   LOAD time, far from the build that failed to make it (FUP-100). A non-zero
   exit is an error even when an artefact IS present: a stale artefact from an
   earlier run under the same key is not this run's output.

   Public because the cases that matter most — a zero exit with nothing on disk,
   a non-zero exit — are cheaper to construct than to provoke from a real cargo."
  [crate release-dir exit output invocation]
  (let [built (cdylib-in release-dir crate)
        expected (join " or " (map (fn [n] (Path/join release-dir n)) (cdylib-names crate)))]
    (cond
      (and (= 0 exit) (some? built))
      {:ok built}

      (not= 0 exit)
      {:error (str "native: cargo FAILED for " crate " — exit " exit "\n"
                   "  invocation: " invocation "\n"
                   "  expected:   " expected "\n"
                   "  cargo said: " (String/trim (str output)))}

      :else
      {:error (str "native: cargo exited 0 for " crate " but produced no cdylib\n"
                   "  invocation: " invocation "\n"
                   "  expected:   " expected)})))

(defn- artifact-custody [dest] (c/artifact-scope dest))

(defn- install-artifact!
  "Publish under destination custody, replacing the inode atomically so mapped
   NIF code keeps its old bytes. Identical bytes retain their inode. A unique
   sibling temporary is removed on failure; rename errors must reach the caller."
  [src dest]
  (c/with-writer! (artifact-custody dest) "native artifact publication"
    (fn []
      (File/mkdir_p! (Path/dirname dest))
      (if (and (File/regular? dest)
               (= (d/file-size src) (d/file-size dest))
               (= (d/sha256-hex-of src 0 (d/file-size src))
                  (d/sha256-hex-of dest 0 (d/file-size dest))))
        dest
        (let [tmp (str dest ".tmp-" (c/owner-pid) "-" (ec.system/unique-id (list :positive)))]
          (try
            (File/cp! src tmp)
            (File/rename! tmp dest)
            dest
            (finally (File/rm tmp))))))))

(defn- native-one-nix [acc request root log]
  (let [crate (:crate request)
        destination (Path/join (Path/join root "priv/native") (nif-artifact-name crate))]
    (try
      (BeamLisp.Loader/ensure_loaded "artifact")
      (let [product (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch_exact! "artifact" "resolve-native!")
                      (list (assoc request :platform (:platform (BeamLisp.Ns.Rt/invoke
                                                   (BeamLisp.Env/fetch_exact! "artifact" "framework-context") (list))))))
            library (:library product)
            cached (c/with-writer! (artifact-custody destination) "immutable native selection"
          (fn []
            (File/mkdir_p! (Path/dirname destination))
            (if (= (tuple :ok library) (File/read_link destination))
              true
              (let [temporary (str destination ".nix-" (c/owner-pid) "-" (ec.system/unique-id (list :positive)))]
              (try
                (File/ln_s! library temporary)
                (File/rename! temporary destination)
                false
                (finally (File/rm temporary)))))))]
        (when log (log (str "beam-lisp native: " crate " -> " library)))
        (assoc acc (if cached :cached :built) (inc (get acc (if cached :cached :built)))
                   :artifacts (conj (:artifacts acc) destination)))
      (catch error
        (assoc acc :errors (conj (:errors acc) (str "native: " crate " Nix preparation failed: " (ex-message error)
                                                        (when-let [detail (:detail (ex-data error))] (str "\n" detail)))))))))

(defn- native-one [acc request root log]
  (if (= "nix" (or (ec.core.functions/apply :Elixir.System :get_env (list "BL_NATIVE_PROVIDER")) "nix"))
    (native-one-nix acc request root log)
    (assoc acc :errors (conj (:errors acc) "Native production requires Nix; local providers are unsupported"))))

(defn- project-native-declarations [root]
  (if (File/regular? (Path/join (Path/expand root) "env.bl"))
    (do
      (BeamLisp.Loader/ensure_loaded "bl.env")
      (let [project (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch_exact! "bl.env" "project") (list root))]
        (when (seq (:errors project))
          (throw (ex-info "Invalid project native configuration" {:errors (:errors project)})))
        (get-in project [:build :native])))
    nil))

(defn- discover-native! [root declarations]
  ;; The build driver cannot statically depend on an ordinary library. Resolve
  ;; the shared declaration parser when native preparation is actually needed.
  (BeamLisp.Loader/ensure_loaded "bl.native-declarations")
  (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch_exact! "bl.native-declarations" "discover!")
    (list root declarations)))

(defn build-native-crate
  "Prepare one declared publication alias through the normal Nix producer."
  [root crate log]
  (when (or (not (string? crate)) (= "" crate) (contains? #{"." ".."} crate)
            (not= crate (Path/basename crate)) (= :absolute (Path/type crate)))
    (throw (ex-info "Native crate must be one directory name" {:kind :native-crate-scope :crate crate})))
  (let [root (Path/expand root)
        request (first (filter (fn [request] (= crate (:crate request)))
                         (discover-native! root (project-native-declarations root))))]
    (when-not request
      (throw (ex-info "Native crate declaration is absent" {:kind :native-crate-missing :crate crate})))
    (native-one {:built 0 :cached 0 :artifacts [] :errors []} request root log)))

(defn build-native
  "Prepare declared native products and atomically select priv/native/<crate>.so.
   Explicit declarations can be passed by sealed application workers."
  ([root log] (build-native root log (project-native-declarations root)))
  ([root log declarations]
   (let [root (Path/expand root)
         requests (discover-native! root declarations)]
     (loop [remaining requests
            acc {:built 0 :cached 0 :artifacts [] :errors []}]
       (if (empty? remaining)
         acc
         (recur (rest remaining) (native-one acc (first remaining) root log)))))))

; ── source selection: what a run is allowed to compile ──────────────────────
;
; A project may declare `:exclude` — sources this build must NEVER compile:
; ENTRY programs whose top-level forms bind listeners, open ports or touch
; devices when they load (FUP-015). Selection happens against `:sources` BEFORE
; the source graph is read, planned or compiled, so an excluded source is never
; parsed into a node, never evaluated by the compiler and never emits a beam.
;
; An entry names a FILE (matched exactly) or a DIRECTORY (every source BENEATH
; it). The directory test is on the path SEPARATOR, so `src/foo` excludes
; `src/foo/…` and never `src/foobar`. Paths are absolute by the time they get
; here: `bl.env` resolves `:build :exclude` against the PROJECT root, so
; selection never reads the ambient cwd.

(defn- without-trailing-sep
  "`p` without a trailing `/`; a bare `/` is left alone."
  [p]
  (if (and (> (count p) 1) (String/ends_with? p "/"))
    (String/slice p 0 (- (count p) 1))
    p))

(defn path-excluded?
  "Does `source` fall under one of `excludes`? An entry matches `source`
   EXACTLY, or as a directory prefix closed by `/` — so `src/foo` never
   matches `src/foobar`."
  [source excludes]
  (some (fn [e]
          ; An EMPTY entry must not match every path (`starts_with? s "/"`
          ; would, for absolute sources). Absence is the way to say nothing.
          (if (empty? e)
            false
            (let [e (without-trailing-sep e)]
              (or (= source e)
                  (String/starts_with? source (str e "/"))))))
        excludes))

(defn select-sources
  "The sources a run may compile: `sources` minus everything `excludes` names.
   An empty exclusion returns the sources unchanged, so a build that declares
   none behaves exactly as it did before exclusion existed."
  [sources excludes]
  (vec (remove (fn [p] (path-excluded? p excludes)) sources)))

(defn- excluded-namespaces
  "The namespace each excluded source declares, read (never evaluated) through
   the same plan reader the build uses. A malformed excluded file contributes
   nothing: it cannot be a resolved dependency."
  [excluded]
  (vec (filter (fn [n] (some? n))
               (map (fn [p]
                      (try (:ns (plan/node-from p (BeamLisp.Loader/read_source p)))
                           (catch _e nil)))
                    excluded))))

(defn- excluded-require-errors
  "Included `nodes` that require an excluded namespace. The compiler LOADS a
   required namespace while building its requirer — eagerly for a bare
   `:require`, on first macro use otherwise — which would evaluate the excluded
   entry against the very rule that excluded it. Refuse instead, naming the
   edge and the remedy."
  [nodes excluded-ns]
  (vec (mapcat (fn [node]
                 (map (fn [r]
                        (str "beam-lisp AOT: " (:path node) " requires " r
                             ", which is excluded from this build;"
                             " an excluded source is never evaluated —"
                             " remove the require or the exclusion"))
                      (filter (fn [r] (contains? excluded-ns r)) (:reqs node))))
               nodes)))

(defn- run_unclaimed
  "One build. `opts` is the contract at the top of this file; `:scope` decides
   whether `:sources` is the whole inventory (`:full`, the default — what it
   does not name is pruned) or a subset this run owns (`:scoped` — nothing is
   pruned, see \"What a run OWNS\"). An unreadable scope is reported and
   answered as scoped."
  [opts]
  (let [excl (vec (or (:exclude opts) []))
        ; WHAT THIS RUN COMPILES. The project's exclusions are applied to the
        ; INVENTORY first: an excluded path is not read, not planned, not
        ; compiled — and, because it is absent from `keep` below, a source the
        ; log recorded before it was excluded is PRUNED with its beams. Entry
        ; programs never run during AOT and never linger as an old generation.
        all-sources (vec (:sources opts))
        excluded (vec (filter (fn [p] (path-excluded? p excl)) all-sources))
        sources (select-sources all-sources excl)
        ; An exclusion that leaves NOTHING to build is a contradiction, not a
        ; clean run: report it, and do NOT prune — a `:full` run would read
        ; every recorded source as deleted and wipe the manifest.
        all-excluded? (and (not (empty? all-sources)) (not (empty? excl)) (empty? sources))
        out (:out opts)
        _ (File/mkdir_p! out)
        _ (code/add_patha (String/to_charlist out))
        force? (= true (:force? opts))
        ; WHAT THIS RUN OWNS. `:full` is the default because it is what every
        ; existing caller means; only an explicit `:scoped` — or a scope we
        ; cannot read, which is reported and answered conservatively — turns
        ; pruning off. A typo must not delete a build.
        scope (:scope opts)
        [prune? scope-errors] (cond
                                (or (nil? scope) (= :full scope)) [true []]
                                (= :scoped scope) [false []]
                                :else [false [(str "beam-lisp AOT: unknown :scope " scope
                                                  " (want :full or :scoped); nothing was pruned")]])
        root (:root opts)
        jobs (or (:jobs opts) (ec.system/info :schedulers_online)) log (:log opts)
        mpath (or (:manifest opts) (manifest-path out))
        lpath (or (:log-path opts) (blog/path-for mpath))
        run-id (str (ec.core.time/system-time :millisecond))
        started (blog/run-fact run-id (ec.core.time/system-time :millisecond))
        cache? (and (BeamLisp.AOTCache/enabled?) (not force?))
        ; THE LOG IS THE MEMORY. A build directory written before the log
        ; existed is read from its manifest ONCE — the migration — so adopting
        ; the log costs no rebuild; after that the manifest is only written.
        logged (blog/replay (blog/read-facts lpath))
        state0 (if (pos? (count (:sources logged))) logged
                   (blog/state-of-manifest (read-manifest mpath)))
        read-results (map (fn [path]
                            (try (retry-after-settle
                                   (fn [] (let [content (BeamLisp.Loader/read_source path)
                                                node (plan/memo-node path content)]
                                            (if (:javascript? node)
                                              [:javascript path]
                                              [:ok node]))))
                                 (catch e [:error (str "beam-lisp AOT: " path ": " (ex-message e))]))) sources)
        javascript-paths (set (map second (filter (fn [r] (= :javascript (first r))) read-results)))
        read-errors (vec (map second (filter (fn [r] (= :error (first r))) read-results)))
        ; Ownership is the supplied inventory; provenance covers the LIVE
        ; require closure, including SDK or separately built dependencies.
        ; Match compile_file's load-path context and emitter key. A malformed
        ; dependency remains a normal compile error below, not a planning crash.
        p (let [owned (plan/plan (map second (filter (fn [r] (and (= :ok (first r)) (some? (second r)))) read-results)))]
            (assoc owned :key
              (BeamLisp.AOT/with_source_snapshot
                (fn [] (reduce (fn [keys node]
                        (let [ns (:ns node) path (:path node)]
                          (if ns
                            (assoc keys path
                              (or (try
                                    (BeamLisp.Loader/with_load_path (Path/dirname path)
                                      (fn [] (BeamLisp.AOT/ns_closure_hash ns path)))
                                    (catch _ nil))
                                  (get keys path)))
                            keys)))
                      (:key owned) (:order owned))))))
        ; AN EXCLUDED SOURCE MUST NOT BE REACHED THROUGH A REQUIRE. The
        ; compiler loads a required namespace while building its requirer,
        ; which would EVALUATE the entry this exclusion exists to keep out of
        ; the build. Learn the excluded namespaces by READING their headers
        ; (never evaluating them), then refuse every included source that
        ; requires one and keep that source out of the build entirely.
        excl-ns (set (excluded-namespaces excluded))
        refuse-errors (excluded-require-errors (:order p) excl-ns)
        ; Transitive: a source whose require-CLOSURE reaches an excluded ns
        ; would load it through its dependency chain, so it is refused too.
        refused (set (map (fn [node] (:path node))
                          (filter (fn [node]
                                    (let [ns (:ns node)
                                          members (if (nil? ns) (:reqs node)
                                                      (get (:closure p) ns []))]
                                      (some (fn [r] (contains? excl-ns r)) members)))
                                  (:order p))))
        ; A require cycle has no satisfying order, and a cold AOT load of one
        ; is BUG-064's silent cross-process deadlock — so it is a named,
        ; fatal error HERE, at build time, not a hang in somebody's drop.
        ; The plan itself stays total (the drift gate plans live images
        ; through key-for); the DRIVER is the one that refuses.
        cyc-errors (vec (map (fn [cyc]
                               (str "beam-lisp AOT: require cycle: " (Enum/join cyc " -> ")
                                    " — no load order satisfies it; break one edge"
                                    " (resolve that namespace by name at the point of use)"))
                             (:cycles p)))
        part (partition-plan p (or root (BeamLisp.Tiers/priv_root))) hashes (into {} (map (fn [n] [(:path n) (:hash n)]) (:order p)))
        ; A refused source is never compiled, even under `:force?` — force
        ; rebuilds, it does not run entry programs the project excluded.
        nodes-by-path (into {} (map (fn [n] [(:path n) n]) (:order p)))
        todo? (fn [state path] (and (not (contains? refused path))
                                    (or force?
                                        (not (blog/fresh? state path (get (:key p) path) (source-key root path) out))
                                        (not (namespace-output-fresh? (get nodes-by-path path)
                                               (get (:key p) path) (source-key root path) out
                                               (:modules (get (:sources state) path)))))))
        ;; Verify each completed unit once per planning snapshot. Wave dispatch
        ;; must not reread/hash every artifact a second time.
        work (set (map :path (filter (fn [n] (todo? state0 (:path n))) (:order p))))
        todo? (fn [_state path] (contains? work path))
        total (count work)]
    (when (and log (pos? total)) (log (str "beam-lisp AOT: building " total " source(s)")))
    ; the run fact goes down BEFORE the first source, and into the state with
    ; it: a build killed mid-wave leaves a log that says a run started and how
    ; far it got, and the run that finishes writes itself into the compaction
    (blog/append! lpath [started])
    (let [tc-paths (set (map :path (:toolchain part)))
          initial {:state (blog/apply-facts state0 [started]) :built 0 :compiled 0 :cached 0 :lock-wait-us 0 :toolchain-paths tc-paths
                   :errors (vec (concat read-errors cyc-errors (:errors part) scope-errors refuse-errors
                                        (if all-excluded?
                                          ["beam-lisp AOT: :exclude left no sources to build; check :build :exclude"]
                                          [])))}
          ; toolchain sources build only from a clean slate: a barrier error (a
          ; toolchain source requiring an ordinary one) or an unreadable
          ; toolchain source means the compiler or its driver is unsound, so
          ; nothing further is attempted
          ; THE SUBSTRATE FIRST: it may be what a .bl source calls, and its
          ; facts are this run's facts
          with-ex (build-substrate initial (:ex opts) out lpath log)
          built (if (and (empty? cyc-errors) (continue-after-toolchain? with-ex))
                  (build-toolchain (:toolchain part) with-ex p todo? cache? hashes out lpath log root) with-ex)
          final (if (and (empty? cyc-errors) (continue-after-toolchain? built))
                  (build-ordinary (:ordinary-waves part) jobs built p todo? cache? hashes out lpath log root) built)
          keep (set sources)
          st0 (:state final)
          ; SCOPED runs prune nothing (see "What a run OWNS"): a source the
          ; caller did not hand over is not evidence that its file is gone.
          ; The DROP FACTS and the beam deletions come from this one list, so
          ; the log, the manifest and the ebin cannot disagree about a source.
          gone (vec (filter (fn [path]
                              (or (contains? javascript-paths path)
                                  (and prune? (not all-excluded?) (not (contains? keep path)))))
                            (keys (:sources st0))))
          ; the beams to remove are read BEFORE the drop facts land
          gone-beams (vec (map (fn [path] (get-in st0 [:sources path :modules] [])) gone))
          st (if (pos? (count gone))
               (blog/apply-facts st0 (mapv blog/dropped-fact gone))
               st0)
          st (assoc st :ended {:id run-id :built (:built final) :errors (count (:errors final))})
          projection (blog/manifest st)
          ; A source path may move while retaining its physical module names.
          ; Drop old source facts, but never delete a newly published owner's
          ; files. Deletion authority is the remaining module inventory.
          retained-modules (set (mapcat (fn [[_ entry]] (blog/module-names (:modules entry))) projection))]
      (doseq [mods gone-beams]
        (doseq [mod mods]
          (when-not (contains? retained-modules mod) (delete-beam out mod))))
      ; ONE compacted log and its projection, written together at the END.
      ; Everything before this line was appended as it happened; this is the
      ; point where the log stops being history and becomes the current state.
      (blog/write! lpath (blog/facts-of st))
      (write-manifest mpath projection)
      (let [nat (if (:native opts) (if (contains? opts :native-declarations)
                                         (build-native (or (:root opts) ".") log (:native-declarations opts))
                                         (build-native (or (:root opts) ".") log))
                                  {:built 0 :cached 0 :artifacts [] :errors []})]
        {:built (:built final) :compiled (:compiled final) :cached (:cached final)
         :lock-wait-us (:lock-wait-us final)
         :errors (vec (concat (:errors final) (:errors nat)))
         :manifest projection
         :plan p
         :ex-built (:ex-built with-ex)
         :native nat}))))

(defn produce!
  "One output workspace, one writer, including its fact log and pruning.
   The CLI may already own this process's claim. Direct SDK/API producers use
   the same kernel exclusion rather than relying on a VM-local publication lock."
  [opts]
  (when-not (contains? #{nil false true} (:sdk-artifacts? opts))
    (throw (ex-info "SDK artifact selection must be boolean" {:kind :sdk-artifact-profile})))
  (let [out (:out opts) ours (c/owned? out)
        acquired (if ours {:ok? true} (c/acquire! out "build producer"))]
    (if-not (:ok? acquired)
      {:built 0 :compiled 0 :cached 0 :lock-wait-us 0 :manifest {} :ex-built 0
       :native {:built 0 :cached 0 :artifacts [] :errors []}
       :errors [(str "build output held by " (pr-str (:held acquired)))]}
      (try
       (if (:world opts)
        (try
         (when (or (:ex opts) (:native opts) (seq (:sources opts)) (seq (:exclude opts)))
          (throw (ex-info "World builds require their manifest's complete selection"
                   {:kind :world-build-combined-options})))
         (BeamLisp.Loader/ensure_loaded "compile.world")
         (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "compile.world" "build!")
           (list (:world opts) out (:force? opts)))
         (catch error
          {:built 0 :compiled 0 :cached 0 :lock-wait-us 0 :manifest {} :ex-built 0
           :native {:built 0 :cached 0 :artifacts [] :errors []}
           :errors [(str "World build refused: " (ex-message error))]}))
        (if (:sdk-artifacts? opts)
          (do (BeamLisp.Loader/ensure_loaded "unit-store")
              (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "unit-store" "produce!")
                (list (assoc opts :sources (select-sources (:sources opts) (:exclude opts))))))
          (run_unclaimed opts)))
       (finally (when-not ours (c/release! out)))))))

(defn run
  "Managed application production uses Nix. The separate internal producer
   entry retains compatibility with bootstrap floors that call build/run."
  [options]
  (BeamLisp.Loader/ensure_loaded "artifact")
  (let [context ((BeamLisp.Env/fetch! "artifact" "framework-context"))]
    (if (= "1" (:producer context))
      (produce! options)
      (do
        (BeamLisp.Loader/ensure_loaded "application-product")
        ((BeamLisp.Env/fetch! "application-product" "build!") options)))))

(defn- clean_unclaimed [out mpath]
  (let [lpath (blog/path-for mpath)
        logged (blog/replay (blog/read-facts lpath))
        st (if (pos? (count (:sources logged))) logged (blog/state-of-manifest (read-manifest mpath)))]
    (doseq [path (keys (:sources st))]
      (doseq [mod (get-in st [:sources path :modules] [])] (delete-beam out mod)))
    ; BOTH files are this build's state. Removing the manifest and leaving the
    ; log would leave a log claiming beams that no longer exist.
    (when (File/exists? mpath) (File/rm mpath))
    (when (File/exists? lpath) (File/rm lpath))
    :ok))

(defn clean [out mpath]
  (let [ours (c/owned? out)
        acquired (if ours {:ok? true} (c/acquire! out "build clean"))]
    (when-not (:ok? acquired)
      (throw (ex-info "Build workspace is in use" {:kind :build-workspace-held :held (:held acquired)})))
    (try (clean_unclaimed out mpath) (finally (when-not ours (c/release! out))))))
