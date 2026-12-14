; build/release.bl — THE RELEASE IS A VALUE; this is where the value comes from,
; and (below) how it becomes a `.rel` that `systools` accepts.
;
; A Mix release is a tree assembled by a 700-line Elixir module that reads the
; project, the dependency graph, the OTP installation and a pile of templates.
; The drop needs the same tree, so the first thing to get right is WHAT GOES IN
; IT — as data, derivable from the running VM, so the assembly stage (the rest
; of this wave) never has to ask Mix anything.
;
; The value:
;
;   {:name "bl" :vsn "0.1.0"
;    :erts {:vsn "17.0.1" :dir "/usr/lib/erlang"}
;    :apps [{:app :kernel :vsn "10.0.1" :dir "/usr/lib/erlang/lib/kernel-10.0.1"} …]}
;
; Derivation rules, each of which an assembled tree depends on:
;
;   * the APP SET is the transitive `:applications` closure of the root app —
;     exactly what a release boots, and what `:systools` will insist on: a
;     missing app is a script error, an extra one is a permanent app that must
;     start. `:kernel` and `:stdlib` come along because every app applies them.
;   * an app's DIR is `:code.lib_dir/1`, which answers for OTP apps and for
;     `_build/<env>/lib/<app>` dependencies alike — the VM already has the whole
;     closure on its code path, so no dependency file is read here.
;   * VERSIONS are the `.app` files' own, because that is what `systools`
;     compares against the `.rel`.
;
; `rel-text` writes the classic `Name.rel` term:
;
;   {release, {"bl", "0.1.0"}, {erts, "17.0.1"}, [{kernel, "10.0.1", permanent}, …]}.
;
; `write-rel!` puts it where `systools` looks when it is told `:path` — the
; release's own directory — and that term is written through Erlang's own
; printer (`~p`), so what comes out is Erlang syntax, not this project's.
(ns release)

(defn text
  "A charlist or binary as a binary. `:erlang` answers with charlists; bl
   strings are binaries; `~w` wants one shape for both.

   Public because the driver tier shares it: `selfbuild` reads a root out of
   `:code` the same way, and a second copy of a four-line coercion is a second
   place for it to drift."
  [x]
  (cond
    (string? x) x
    (ec.core.types/list? x) (ec.data.bytes/from-iolist x)
    :else (str x)))

(defn spec-of
  "`key` from an application's spec, LOADING it first when it is not loaded.

   This is the difference between a dev VM and a drop, and it is not cosmetic:
   inside a drop the app dirs are on the code path but NOTHING is loaded, and
   `Application.spec/2` answers nil for an app that is not loaded. Asking without
   this made a self-build see a closure of one app, copy two of the thirty-nine,
   and then fail boot-scripting with `{:undefined_applications, …}` — measured,
   twice, before it was written down. Loading is not starting: an app on the code
   path that is never booted behaves exactly as before."
  [app key]
  (or (Application/spec app key)
      (do (ec.core.functions/apply :application :load (list app))
          (Application/spec app key))))

(defn- vsn-of
  "An application's version, from the three places that can answer, in the order
   that prefers the app's own declaration: the loaded spec, the spec after
   loading, and — for a tool app resolved from the ERTS root, where nothing is
   loadable — the directory NAME."
  [app dir]
  (or (spec-of app :vsn)
      (second (String/split (Path/basename dir) "-"))))

(defn app-info
  "`{:app :vsn :dir}` for one application, or nil when the VM cannot see it.
   `nil` is the honest answer for an app that is not loaded and not on the code
   path: the closure below drops it, and `systools` will say so if it mattered.

   A TOOL app (see `tool-apps`) is on no code path at all in a dev VM — measured:
   `:code.lib_dir(:sasl)` answers `{:error, :bad_name}` — so it is resolved from
   the ERTS root's own `lib/`, which is where `ensure-systools!` looks too."
  [app]
  (let [on-path (ec.core.functions/apply :code :lib_dir (list app))]
    (cond
      (ec.core.types/list? on-path)
      (let [dir (text on-path)]
        {:app app :vsn (text (vsn-of app dir)) :dir dir})

      :else
      (let [root (Path/join (erts-root) "lib")
            hits (if (File/dir? root) (Path/wildcard (Path/join root (str (name app) "-*"))) [])]
        (if (empty? hits)
          nil
          (let [dir (first (sort hits))]
            {:app app :vsn (text (vsn-of app dir)) :dir dir}))))))

(defn erts-root
  "The ERTS install root — `<root>/erts-<vsn>` lives under it, and so does the
   `lib/` a tool app is resolved from."
  []
  (text (ec.core.functions/apply :code :root_dir (list))))

(defn app-closure
  "Every application the root app needs, transitively, in `:applications`
   order — the set a release must carry. Sorted inside each depth step, so the
   result is deterministic for a given VM."
  [root]
  (loop [seen (set [root]) frontier [root] out [root]]
    (if (empty? frontier)
      out
      (let [next (vec (sort (distinct
                              (vec (remove (fn [a] (contains? seen a))
                                           (vec (mapcat (fn [a] (or (spec-of a :applications) []))
                                                        frontier)))))))]
        (recur (into seen next) next (into out next))))))

(defn value
  "The release value for `root`, deriving everything the assembly stage needs
   from the RUNNING VM.

   `opts` (optional) carries an explicit OPTIONAL declaration — currently
   `{:optional #{:z3}}`, the source saying the pinned solver may be omitted, so
   assembly distinguishes an intentional omission from a silent one. The default
   (no declaration) is required, which is what a full drop needs."
  ([root] (value root nil))
  ([root opts]
   (let [apps (vec (keep app-info (distinct (concat (app-closure root) (tool-apps)))))
         erts-vsn (text (ec.system/info :version))
         base {:name (text root)
               :vsn (text (or (Application/spec root :vsn) "0.1.0"))
               :erts {:vsn erts-vsn
                      :dir (text (ec.core.functions/apply :code :root_dir (list)))}
               :apps apps}]
     (if (some? (:optional opts))
       (assoc base :optional (:optional opts))
       base))))

(defn mandatory-apps
  "The apps a `.rel` may NOT mark `none`. `systools` answers
   `{:mandatory_app, :kernel, :none}` when one is (observed), and the reason is
   plain: a release that does not start `kernel` starts nothing at all.
   Everything else in `start_clean` is CARRIED — on the code path, not started —
   which is the whole point of a clean boot."
  []
  (set [:kernel :stdlib :elixir]))

(defn tool-apps
  "Apps the ASSEMBLY stage itself needs at BUILD time, carried in the release and
   never started.

   `:sasl` holds `:systools`, which generates the boot script, so a release that
   must be able to re-assemble ITSELF has to carry it: without it a self-build
   inside a drop dies with `no sasl under <root>` and no boot script is possible —
   found by running one, not by reading. Listed `none` in the `.rel` (on the code
   path, not started), which is the difference between carrying a tool and
   booting it.

   `:tools` holds `tprof`/`eprof`/`fprof`: `bl.profile` loads it on demand to
   profile a running program. Without it a drop could not be profiled at all
   (an operator had to splice in the host OTP's tools ebin by hand)."
  []
  [:sasl :tools])

(defn app-permanent-set
  "Every app in the value, as the permanent set: a release's own boot starts
   all of them — except the assembly TOOLS, which are carried and not started."
  [v]
  (set (map (fn [a] (:app a))
            (remove (fn [a] (contains? (set (tool-apps)) (:app a))) (:apps v)))))

(defn- rel-term
  "The `.rel` term as an Erlang tuple tree.

   Two shapes here are not free choices, both taken from the release mix built
   for this project (`releases/<vsn>/<name>.rel` in a shipped drop):

   * the app entries are 3-tuples carrying a TYPE — `permanent` for an app in
     `permanent`, `none` for one that is carried but not started (`iex` is
     mix's example) — which is what `systools` reads to decide what to boot;
   * strings are CHARLISTS, because the writer is `~p` — `~w` prints a binary
     as `<<98,101,…>>`, which `erl` will not read as a release name. `~p` of a
     charlist prints `\"bl\"`, and of an atom prints it bare: Erlang syntax,
     which is the syntax a `.rel` is written in.

   The app list must be a REAL list: a lazy seq would print as a closure and
   `systools` would reject the file."
  [v name permanent]
  (ec.core.collections.tuple/from-list
    (list :release
          (ec.core.collections.tuple/from-list (list (String/to_charlist name)
                                      (String/to_charlist (:vsn v))))
          (ec.core.collections.tuple/from-list (list :erts (String/to_charlist (:vsn (:erts v)))))
          (Enum/to_list (map (fn [a]
                               (ec.core.collections.tuple/from-list
                                 (list (:app a) (String/to_charlist (:vsn a))
                                       (if (contains? permanent (:app a)) :permanent :none))))
                             (:apps v))))))

(defn rel-text
  "The `<name>.rel` text for a value: the release's own name, every app
   `permanent` (mix writes it that way, and a release's apps are meant to
   start)."
  [v]
  (rel-text-for v (:name v) (app-permanent-set v)))

(defn rel-text-for
  "`rel-text` with the name and the PERMANENT SET chosen.

   An app not in the set is written `none`: carried on the code path, never
   started. That is the whole difference between the release's boot script and
   `start_clean` — the same app set, only the mandatory apps permanent — which
   is what mix's `start_clean.script` is (measured: it names every app in the
   release) and how `bl eval` reaches the release's own code without booting
   it."
  [v name permanent]
  (ec.data.bytes/from-iolist
    (ec.core.functions/apply :io_lib :format (list "~p.~n" (list (rel-term v name permanent))))))

(defn rel-file
  "The `.rel` path: `releases/<vsn>/<name>.rel` under the tree."
  [out name vsn]
  (Path/join (Path/join (Path/join out "releases") vsn) (str name ".rel")))

(defn write-rel!
  "Write the `.rel` and answer its path."
  [v out]
  (let [path (rel-file out (:name v) (:vsn v))]
    (File/mkdir_p! (Path/dirname path))
    (File/write! path (rel-text v))
    path))

(defn write-rel-for!
  "Write a `.rel` under a chosen NAME (`start_clean` next to the release's own)
   and answer its path."
  [v name permanent out]
  (let [path (rel-file out name (:vsn v))]
    (File/mkdir_p! (Path/dirname path))
    (File/write! path (rel-text-for v name permanent))
    path))

; ── assembly ────────────────────────────────────────────────────────────────
;
; The tree, in the order that makes each step checkable, and the reason for
; each order-of-operations (both learned from the release mix built for this
; project — see `research/selfbuild/README.ec.org`):
;
;   apps + ERTS first, because `systools` validates the `.rel` against the
;   DIRECTORY it is given (`:path`): a missing app dir is an error, not a
;   warning. Then the `.rel`, then the boot scripts, then the pieces a script
;   cannot generate (the Elixir CLI wrappers, the templates, the launcher).
;
; Why the rewrite sits between `make_script` and `script2boot`: the boot file is
; COMPILED from the script text, so a `$ROOT` left in the script is a `$ROOT`
; compiled into the boot file — the paths must be right before the second step,
; not after it.

(defn- copy-app!
  "One app's `ebin` (and `priv`, when it has one) into `<lib>/<app>-<vsn>/`.
   Nothing else: `include`, `src` and `test` are development surface, and a
   release that carried them would carry the project's history into production.

   `priv/.spell` is dropped: it is editor/agent state, not the application (the
   shipped drop carries it, which is one of the two packaging defects W0 found)."
  [app lib-dir]
  (let [dest (Path/join lib-dir (str (str (:app app)) "-" (:vsn app)))]
    (File/mkdir_p! dest)
    (File/cp_r! (Path/join (:dir app) "ebin") (Path/join dest "ebin")
                (list (ec.core.collections.tuple/from-list (list :dereference_symlinks true))))
    ; `dereference_symlinks: true` is not fastidiousness: Mix makes
    ; `_build/<env>/lib/<app>/priv` a RELATIVE SYMLINK (`../../../../priv`), so a
    ; release copied with links intact ships a priv pointing at nothing — the
    ; language's own `.bl` sources missing from the drop that exists to carry
    ; them. Found by the packer walking a release tree and failing to read the
    ; very directory this function had just written.
    (when (File/exists? (Path/join (:dir app) "priv"))
      (File/cp_r! (Path/join (:dir app) "priv") (Path/join dest "priv")
                  (list (ec.core.collections.tuple/from-list (list :dereference_symlinks true))))
      (when (File/exists? (Path/join dest "priv/.spell"))
        (File/rm_rf! (Path/join dest "priv/.spell"))))
    dest))

(defn- make-boot-script!
  "`systools.make_script/2` → `$ROOT/lib` → `$RELEASE_LIB` → `script2boot/1`.

   `systools` is told the copied apps' actual ebin directories, before the
   producer code path. A parent lib directory does not select its children's
   app resources: the producer's same-named app can otherwise win. `script2boot` is given the
   extension-less STEM — it appends `.boot` itself. The rewrite is global
   because the launcher passes `--boot-var RELEASE_LIB \"$ROOT/lib\"`: both
   spellings resolve to the same directory, and one rewrite covers the OTP apps
   and the dependencies alike."
  [out vsn name]
  (let [rel-dir (Path/join (Path/join out "releases") vsn)
        lib-dir (Path/join out "lib")
        script (Path/join rel-dir (str name ".script"))
        paths (cons (String/to_charlist rel-dir)
                (Enum/map (Path/wildcard (Path/join lib-dir "*/ebin"))
                  (fn [path] (String/to_charlist path))))
        r (ec.core.functions/apply :systools :make_script
                        (list (String/to_charlist name)
                              (list (ec.core.collections.tuple/from-list
                                      (list :path paths))
                                    (ec.core.collections.tuple/from-list (list :outdir (String/to_charlist rel-dir)))
                                    :silent)))]
    (if (= :error (ec.core.collections.tuple/element-at-1 1 r))
      {:ok? false :reason (pr-str (ec.core.collections.tuple/element-at-1 3 r))}
      (do
        (File/write! script (String/replace (File/read! script) "$ROOT/lib" "$RELEASE_LIB"))
        (let [boot (ec.core.functions/apply :systools :script2boot (list (String/to_charlist (Path/join rel-dir name))))]
          {:ok? (= :ok boot)
           :warnings (count (ec.core.collections.tuple/element-at-1 3 r))
           :reason (if (= :ok boot) nil (pr-str boot))})))))

(defn- write-templates!
  "The four files a release carries that are configuration, not code. They are
   deliberately minimal: `vm.args` must NOT set the cookie or the node name
   (the launcher passes `--cookie`), and `sys.config` is the logger handler
   mix's own template emits, so a release logs to stderr the way a mix release
   does."
  [rel-dir]
  (File/write! (Path/join rel-dir "sys.config")
               "%% coding: utf-8\n%% RUNTIME_CONFIG=false\n[{logger,[{default_handler,[{config,#{type=>standard_error}}]}]}].\n")
  (File/write! (Path/join rel-dir "vm.args")
               (str "## Flags for the VM. -mode/-name/-sname/-setcookie are set by the\n"
                    "## launcher (--cookie, --erl \"-mode embedded\"), so do not set them here.\n"
                    "## +Q 65536\n"))
  (File/write! (Path/join rel-dir "remote.vm.args")
               (str "## Flags for a remote shell.\n"
                    "## -hidden is set by the launcher; distribution flags are not.\n"))
  (File/write! (Path/join rel-dir "env.sh")
               (str "#!/bin/sh\n\n"
                    "# Sourced by the launcher before it runs the release. Set\n"
                    "# RELEASE_* overrides here (RELEASE_DISTRIBUTION, RELEASE_NODE,\n"
                    "# RELEASE_MODE, RELEASE_TMP, ...).\n"
                    "#\n"
                    "# This packaged image is identified by the\n"
                    "# launcher: that is what makes `reload` treat a mutating\n"
                    "# reload here as prod, needing BEAM_LISP_RELOAD=1 to opt in.\n")))

(defn- host-elixir-bin
  "The HOST install's `bin`: the `elixir` app lives at `lib/elixir`, so its
   wrappers are two levels up."
  []
  (Path/expand (Path/join (Path/join (text (ec.core.functions/apply :code :lib_dir (list :elixir))) "../..") "bin")))

(defn- elixir-cli-src
  "The directory holding the `elixir`/`iex` wrappers for the new release.

   Inside a drop the answer is the RUNNING release's own `releases/<vsn>/`: a
   release root has `releases/start_erl.data`, and `erts-root` is exactly that
   root when the VM is a release (`code:root_dir()` answers the payload) and the
   ERTS install when it is a dev VM, where there is no `releases/` and the
   wrappers come from the host install instead.

   An earlier version derived this from `BL_BIN` by taking two dirnames — wrong,
   and measured wrong: `BL_BIN` is the COMPOUND's path, so the derived root was
   `/`, no wrappers were found, the copied tree had no `releases/<vsn>/elixir`,
   and the new drop died on `bin/bl` line 15. Asking the runtime cannot be
   wrong about where the runtime is."
  []
  (let [root (erts-root)
        data (Path/join (Path/join root "releases") "start_erl.data")
        parts (if (File/exists? data) (String/split (String/trim (File/read! data)) " ") [])
        vsn (if (= 2 (count parts)) (second parts) nil)
        own (if (some? vsn) (Path/join (Path/join root "releases") vsn) nil)]
    (if (and (some? own) (File/exists? (Path/join own "elixir")))
      own
      (host-elixir-bin))))

(defn- patch-elixir-cli
  "The two substitutions mix makes when it copies Elixir's own wrappers into a
   release — both measured against `releases/<vsn>/elixir` in a shipped drop:
   point `ERTS_BIN` at the release's `erts-<vsn>/bin` (in a release the wrapper
   is two levels deeper than in an install), and drop the `-elixir_root`/`-pa`
   pair, because in a release the code path comes from the boot script."
  [text erts-vsn]
  (-> text
      (String/replace "ERTS_BIN=\"$ERTS_BIN\"" (str "ERTS_BIN=\"$SCRIPT_PATH\"/../../erts-" erts-vsn "/bin/"))
      (String/replace " -elixir_root \"$SCRIPT_PATH\"/../lib -pa \"$SCRIPT_PATH\"/../lib/elixir/ebin" "")))

(defn- write-elixir-cli! [rel-dir erts-vsn]
  (let [src (elixir-cli-src)]
    (doseq [f ["elixir" "iex"]]
      (let [from (Path/join src f)]
        (when (File/exists? from)
          (let [to (Path/join rel-dir f)]
            (File/write! to (patch-elixir-cli (File/read! from) erts-vsn))
            (File/chmod! to 493)))))))   ; 0755

(defn- launch-lines
  "The launcher, line by line: `eval` boots `start_clean` (so the release's
   code is on the path but nothing is started) and `start` boots the release
   itself. Both pass `--boot-var RELEASE_LIB`, which is what the rewritten
   `$RELEASE_LIB` paths in the boot script resolve against."
  [drop?]
  ["#!/bin/sh"
   "# A release launcher: enough to run this release, and nothing that guesses."
   "set -e"
   (if drop?
     "export BEAM_LISP_IMAGE=drop"
     "export BEAM_LISP_IMAGE=release")
   "export BL_ENV=\"${BL_ENV:-production}\""
   "SELF=$(cd \"$(dirname \"$0\")\" && pwd -P)/$(basename \"$0\")"
   "ROOT=$(CDPATH='' cd \"$(dirname \"$SELF\")/..\" && pwd -P)"
   "VS=$(cut -d' ' -f2 \"$ROOT/releases/start_erl.data\")"
   "REL=\"$ROOT/releases/$VS\""
   "COOKIE=$(cat \"$ROOT/releases/COOKIE\")"
   "command=${1:-}"
   "[ $# -gt 0 ] && shift"
   "case \"$command\" in"
   "  eval)"
   "    [ -n \"$1\" ] || { echo \"ERROR: eval expects an expression\" >&2; exit 1; }"
   "    expression=\"$1\"; shift"
   "    exec \"$REL/elixir\" --cookie \"$COOKIE\" --erl-config \"$REL/sys\" \\"
   "      --boot \"$REL/start_clean\" --boot-var RELEASE_LIB \"$ROOT/lib\" \\"
   "      --vm-args \"$REL/vm.args\" --eval \"$expression\" -- \"$@\""
   "    ;;"
   "  start)"
   "    exec \"$REL/elixir\" --cookie \"$COOKIE\" --erl-config \"$REL/sys\" \\"
   "      --erl \"-mode embedded\" --boot \"$REL/NAME\" --boot-var RELEASE_LIB \"$ROOT/lib\" \\"
   "      --vm-args \"$REL/vm.args\" --no-halt"
   "    ;;"
   "  version) echo \"NAME $VS\" ;;"
   "  *)"
   "    echo \"Usage: $(basename \"$0\") COMMAND [ARGS]\" >&2"
   "    echo '  eval \"EXPR\"  evaluate an expression (nothing is started)' >&2"
   "    echo '  start        boot the release and keep running' >&2"
   "    echo '  version      print the release name and version' >&2"
   "    exit 2"
   "    ;;"
   "esac"])

(defn- write-launcher! [out name drop?]
  (let [path (Path/join (Path/join out "bin") "bl")
        body (String/replace (join "\n" (launch-lines drop?)) "NAME" name)]
    (File/write! path (str body "\n"))
    (File/chmod! path 493)
    path))

(defn- cookie!
  "A cookie for the release: the RUNNING release's cookie when there is one, else
   a fresh random one, else a fixed string (crypto answers in practice — a release
   that cannot start because a cookie could not be invented would be a poor
   trade).

   Inheriting is what makes a self-build reproducible, and it is also the honest
   answer to what a rebuild IS: the same deployment, rebuilt. Measured before it
   was written down — two generations differed in exactly ONE file,
   `releases/COOKIE`, because each invented its own; with the difference down to
   one file the fixpoint had nowhere left to hide."
  []
  (let [ours (Path/join (Path/join (erts-root) "releases") "COOKIE")]
    (cond
      (File/exists? ours) (String/trim (File/read! ours))
      :else (try
              (Base/encode16 (ec.core.functions/apply :crypto :strong_rand_bytes (list 32)))
              (catch _ "bl-local-cookie")))))

(defn- ensure-systools!
  "`:systools` lives in OTP's `sasl`, and a `start_clean` VM does not put
   `lib/sasl-*/ebin` on the code path — Elixir boots through kernel/stdlib/elixir
   plus the project's own paths, and `sasl` is nobody's dependency here.

   But `sasl` is a BUILD tool for this stage: it turns a `.rel` into a boot
   script. So the ebin is added from the ERTS root we are already copying from,
   and the answer is either nil (fine) or a sentence explaining why no boot
   script can be generated — reported, never raised, because the caller is what
   knows whether a tree was required."
  [erts-dir]
  (if (Code/ensure_loaded? :systools)
    nil
    (let [dir (first (sort (Path/wildcard (Path/join (Path/join erts-dir "lib") "sasl-*/ebin"))))]
      (if (nil? dir)
        (str "no sasl under " erts-dir " — `:systools` cannot be loaded, so no boot script")
        (do
          (Code/append_path dir)
          (if (Code/ensure_loaded? :systools)
            nil
            (str "`systools` is not loadable from " dir)))))))

; ── solver preflight ───────────────────────────────────────────────────────
;
; The assembly copies the owning app's `priv` wholesale, and the pinned solver
; lives at `priv/z3` — GITIGNORED, so a tree that never ran `bl install z3`
; assembled "successfully" and shipped without the solver. This is that defect's
; voice: one check, run before a byte is written, shared by `release/assemble`
; and (through it) `selfbuild` — never duplicated.

(defn- z3-asset-call
  "Invoke `name` in the `z3-asset` namespace at the POINT OF USE.

   The pin, the platform executable rule and the payload layout are `z3-asset`'s
   to own, so this file must ask it rather than re-derive them. It cannot
   `:require` it, though: `z3-asset` needs `hex`, and `hex` needs `release`, so a
   static edge here would close a load cycle. `Loader/ensure_loaded` +
   `Env/fetch!` takes the dependency where it is USED — assembly time — by which
   point every side of that triangle is loaded."
  [name args]
  (BeamLisp.Loader/ensure_loaded "z3-asset")
  (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "z3-asset" name) args))

(defn- solver-app
  "The app in `v` whose `priv` carries the pinned solver payload, or nil when the
   release does not carry it at all — an unrelated release, whose assembly must
   not suddenly demand a solver. `z3-asset/owner-app` is the ONE ownership rule."
  [v]
  (let [owner (z3-asset-call "owner-app" (list))]
    (first (filter (fn [a] (= owner (:app a))) (:apps v)))))

(defn- solver-optional?
  "Whether the source EXPLICITLY declares the solver optional. A declaration is
   `[:z3]` (or `#{:z3}`) under `:optional`, on the release value or in
   `assemble`'s opts — either is the same statement, and it is what distinguishes
   an INTENTIONAL omission from the silent one a default full drop may not make."
  [v opts]
  (let [decl (or (:optional opts) (:optional v) [])]
    (pos? (count (filter (fn [x] (= :z3 x)) (vec decl))))))

(defn check-solver
  "Preflight the solver payload `v` must carry, WITHOUT fetching or consulting
   the PATH (see `z3-asset/preflight`).

   → `{:ok? bool :required bool :checked bool :path p :errors [msg …]}`

   `:checked` is false when `v` carries no solver-owning app: an unrelated
   release, for which no solver is demanded. `:required` is false when the source
   explicitly declared the solver optional; then an ABSENT payload is an
   intentional omission that passes, while a PRESENT but broken payload is still
   refused — a half-installed solver is never shippable. Failures carry the
   remedy and the ACTUAL source path, so the reason names the tree to fix."
  ([v] (check-solver v nil))
  ([v opts]
   (let [app (solver-app v)]
     (if (nil? app)
       {:ok? true :required false :checked false :errors []}
       (let [optional (solver-optional? v opts)
             priv (Path/join (:dir app) "priv")
             r (z3-asset-call "preflight" (list priv))]
         (cond
           (:ok? r)
           {:ok? true :required (not optional) :checked true :path (:path r) :errors []}

           (and optional (not (:present r)))
           {:ok? true :required false :checked true :path (:path r)
            :note (str "the solver payload at " (:path r) " is omitted by declaration")
            :errors []}

           :else
           {:ok? false :required true :checked true :path (:path r) :remedy (:remedy r)
            :errors [(str "release refused: " (:why r)
                          " — remedy: " (:remedy r)
                          " (source app " (:app app) " at " (:dir app) ")")]}))))))

(defn write-default-boot!
  "Give bundled erl its conventional default boot. Child tools such as a host
   elixir find this erl on the release PATH but do not pass our launcher's
   --boot/--boot-var options. Carry the same clean app paths without starting
   application code, using Erlang's built-in ROOT variable for relocation."
  [out vsn]
  (let [clean (Path/join (Path/join (Path/join out "releases") vsn) "start_clean.script")
        stem (Path/join (Path/join out "bin") "start")]
    (File/mkdir_p! (Path/dirname stem))
    (File/write! (str stem ".script")
      (String/replace (File/read! clean) "$RELEASE_LIB" "$ROOT/lib"))
    (let [result (ec.core.functions/apply :systools :script2boot (list (String/to_charlist stem)))]
      {:ok? (= :ok result) :reason (when (not= :ok result) (pr-str result))})))

(defn- assemble-tree
  "Assemble the tree for `v` at `out`; `assemble` has already passed the solver
   preflight. Returns
   `{:ok? bool :out :apps n :warnings n :errors [msg …]}`.

   Order, and why: the apps and ERTS land FIRST because `systools` validates the
   `.rel` against the directory it is handed — a missing app is an error there,
   not a warning; then the `.rel`s, then the boot scripts, then what a script
   cannot generate (the Elixir wrappers, the templates, the launcher, the
   cookie)."
  [v out drop?]
  (let [name (:name v) vsn (:vsn v) erts-vsn (:vsn (:erts v))
        releases-dir (Path/join out "releases")
        rel-dir (Path/join releases-dir vsn)
        lib-dir (Path/join out "lib")]
    (File/mkdir_p! (Path/join out "bin"))
    (File/mkdir_p! rel-dir)
    (File/mkdir_p! lib-dir)
    (doseq [a (:apps v)] (copy-app! a lib-dir))
    ; ERTS: only `bin` — that is what an OTP install's `erts-<vsn>/` holds, and
    ; what the patched Elixir wrapper execs (`"$SCRIPT_PATH"/../../erts-<vsn>/bin/`).
    ; The parent must exist: `cp_r` creates the destination, not its parents.
    (let [erts-dest (Path/join out (str "erts-" erts-vsn))]
      (File/mkdir_p! erts-dest)
      (File/cp_r! (Path/join (Path/join (:dir (:erts v)) (str "erts-" erts-vsn)) "bin")
                  (Path/join erts-dest "bin")))
    (write-rel! v out)
    (write-rel-for! v "start_clean" (mandatory-apps) out)
    (let [prep (ensure-systools! (:dir (:erts v)))]
      (if (some? prep)
        ; No boot script is possible: report it before anything half-assembled
        ; is presented as a tree.
        {:ok? false :out out :apps 0 :warnings 0 :errors [prep]}
        (let [start (make-boot-script! out vsn name)
              clean (make-boot-script! out vsn "start_clean")
              default-boot (when (:ok? clean) (write-default-boot! out vsn))
              errors (vec (remove nil? [(when-not (:ok? start) (str name ": " (:reason start)))
                                        (when-not (:ok? clean) (str "start_clean: " (:reason clean)))
                                        (when (and (:ok? clean) (not (:ok? default-boot)))
                                          (str "default boot: " (:reason default-boot)))]))]
          (if (pos? (count errors))
            {:ok? false :out out :apps 0 :warnings 0 :errors errors}
            (do
              (write-templates! rel-dir)
              (write-elixir-cli! rel-dir erts-vsn)
              (File/write! (Path/join releases-dir "start_erl.data") (str erts-vsn " " vsn))
              (File/write! (Path/join releases-dir "COOKIE") (cookie!))
              (write-launcher! out name drop?)
              {:ok? true :out out :apps (count (:apps v))
               :warnings (+ (:warnings start) (:warnings clean)) :errors []})))))))

(defn assemble
  "Assemble the tree for `v` at `out`, once the pinned solver payload the release
   must carry has passed PREFLIGHT.

   That check is the voice of a packaging defect: the assembly copies the owning
   app's `priv` wholesale, and `priv/z3` is gitignored, so a tree that had never
   run `bl install z3` assembled \"successfully\" and shipped without the solver.
   The preflight runs BEFORE a byte is written, so a refused assembly leaves no
   half-tree — and it is the SAME check `bl self-build` gets by calling this
   function, never a second one.

   `opts` (optional): `{:optional #{:z3}}` declares the solver optional, so an
   ABSENT payload is an intentional omission; a present but broken payload is
   still refused. The default is required — a full drop may not silently omit the
   solver. Returns the shape `assemble-tree` always did."
  ([v out] (assemble v out nil))
  ([v out opts]
   (let [check (check-solver v opts)]
     (if (:ok? check)
       (assemble-tree v out (:drop? opts))
       {:ok? false :out out :apps 0 :warnings 0 :errors (:errors check)}))))

; Compiled programs use the same release assembler, with a runtime app resource
; instead of the Source application's compiler-starting callback. Nothing here
; grants SDK admission or turns the runtime image into a compiler SDK.
(defn- runtime-call [namespace function args]
  (BeamLisp.Loader/ensure_loaded namespace)
  (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! namespace function) args))

(defn- runtime-name! [value]
  (when-not (symbol? value)
    (throw (ex-info "Runtime entry names must be quoted symbols" {:kind :runtime-release-name})))
  (let [s (str value) chars (String/to_charlist s)]
    (when-not (and (<= 1 (count chars) 64)
                  (Enum/all? chars (fn [c] (or (<= 97 c 122) (<= 48 c 57) (= c 95) (= c 45)))))
      (throw (ex-info "Invalid runtime entry name" {:kind :runtime-release-name :name s})))
    s))

(defn- write-runtime-sdk-support! [app]
  ;; Keep the actual selected inventory unchanged. This is a byte projection,
  ;; not an invented SDK certificate or a source-compiling receiver fallback.
  ;; Conservative complete payload retention precedes any future minimization.
  (let [input (BeamLisp.AOT/sdk_inventory_input) root (elem input 0) inventory (elem input 1)
        target (Path/join app "ebin")]
    (when-not inventory
      (throw (ex-info "Runtime execution support requires the selected SDK inventory"
               {:kind :runtime-support-sdk-unavailable})))
    (let [rows (BeamLisp.AOT/decode_sdk_inventory! inventory)]
      (doseq [[identity row] rows]
        (let [bytes (BeamLisp.AOT/sdk_cache_read_bounded!
                      (BeamLisp.AOT/sdk_image_artifact_path root identity) 33554432)
              destination (Path/join target (str identity ".beam"))]
          (when-not (= (:sha256 row) (crypto/hash :sha256 bytes))
            (throw (ex-info "Selected runtime SDK support bytes changed"
                     {:kind :runtime-support-sdk-changed :module identity})))
          (when (and (File/exists? destination) (not= bytes (File/read! destination)))
            (throw (ex-info "SDK support conflicts with the actual runtime floor"
                     {:kind :runtime-support-floor-conflict :module identity})))
          (File/write! destination bytes)))
      (File/write! (Path/join app "priv/sdk-code.term") inventory)
      (when-not (= input (BeamLisp.AOT/sdk_inventory_input))
        (throw (ex-info "Runtime SDK support selection changed during capture"
                 {:kind :runtime-support-sdk-changed}))))))

(defn- write-runtime-app! [app floor manifest]
  (let [ebin (Path/join app "ebin") seed (Path/join app "priv/bootstrap/seed")
        original (get manifest "app")
        original-bytes (BeamLisp.AOT/sdk_cache_read_bounded!
                         (Path/join (BeamLisp.Bootstrap/seed_dir) "beam_lisp.app") 1048576)
        actual (Base/encode16 (crypto/hash :sha256 original-bytes) (list (tuple :case :lower)))]
    (when-not (and (= "beam_lisp.app" (get original "file")) (= actual (get original "sha256")))
      (throw (ex-info "Runtime floor app changed" {:kind :runtime-release-floor-app})))
    (File/mkdir_p! ebin) (File/mkdir_p! seed)
    (doseq [pair (:prepared floor)]
      (let [beam (elem pair 0) name (str (Atom/to_string (elem beam 0)) ".beam")]
        (File/write! (Path/join ebin name) (elem beam 1))
        (File/write! (Path/join seed name) (elem beam 1))))
    (File/write! (Path/join seed "beam_lisp.app") original-bytes)
    (File/write! (Path/join seed "manifest.term")
      (ec.data.bytes/from-iolist (io_lib/format "~p.~n" (list manifest))))
    (File/write! (Path/join ebin "beam_lisp.app")
      (ec.data.bytes/from-iolist
        (io_lib/format "~p.~n"
          (list (tuple :application :beam_lisp
            (list (tuple :description (String/to_charlist "Compiled beam-lisp runtime"))
                  (tuple :vsn (String/to_charlist "0.1.0"))
                  (tuple :modules (Enum/map (:prepared floor) (fn [pair] (elem (elem pair 0) 0))))
                  (tuple :registered (list))
                  (tuple :applications (list :kernel :stdlib :elixir :crypto))))))))
    (File/mkdir_p! (Path/join app "priv/native"))
    (File/write! (Path/join app "priv/native/lazy_memo.so")
      (BeamLisp.AOT/sdk_cache_read_bounded!
        (Path/join (BeamLisp.Tiers/priv_root) "runtime/extensions/lazy_memo.so") 33554432))
    (write-runtime-sdk-support! app)))

(defn- runtime-release-value [app]
  (let [deps (distinct (concat (app-closure :elixir) (app-closure :crypto) (tool-apps)))]
    {:name "beam_lisp" :vsn "0.1.0"
     :erts {:vsn (text (ec.system/info :version)) :dir (erts-root)}
     :apps (into [{:app :beam_lisp :vsn "0.1.0" :dir app}] (map app-info deps))
     :optional #{:z3}}))

(defn- verify-runtime-tree! [tree expected]
  ;; A fixed native probe, not a program entry or Source compiler invocation.
  ;; Boot the COPIED native product: the producer's already-loaded identity
  ;; cannot attest the file currently at its library pathname.
  (let [probe (str "{:ok, _} = Application.ensure_all_started(:crypto); "
                   "floor = BeamLisp.AOT.runtime_floor!(); "
                   "IO.puts(Base.encode16(floor.identity, case: :lower))")
        result (System/cmd (Path/join tree "bin/bl") (list "eval" probe)
                 (list (tuple :cd tree) (tuple :stderr_to_stdout true)
                       (tuple :env (list (tuple "BL_ROOT" nil) (tuple "BL_SEED_DIR" nil)
                                         (tuple "BL_BOOTSTRAP_SEED" nil)))))
        wanted (Base/encode16 expected (list (tuple :case :lower)))]
    (when-not (and (= 0 (elem result 1)) (= wanted (String/trim (elem result 0))))
      (throw (ex-info "Copied runtime does not match the selected program target"
               {:kind :runtime-release-target-changed :output (String/slice (elem result 0) 0 4096)})))
    :ok))

(defn- write-runtime-launcher! [tree entry]
  (let [path (Path/join tree "bin/run")]
    (File/write! path
      (str "#!/bin/sh\nset -eu\n"
           "ROOT=$(CDPATH='' cd \"$(dirname \"$0\")/..\" && pwd -P)\n"
           "export BL_RUNTIME_PROGRAM=\"$ROOT/programs/" entry "\"\n"
           "exec \"$ROOT/bin/bl\" eval '"
           "value = BeamLisp.run_runtime_artifact(System.fetch_env!(\"BL_RUNTIME_PROGRAM\"), System.argv()); IO.puts(BeamLisp.Ns.Rt.print_readably(value))"
           "' \"$@\"\n"))
    (File/chmod! path 493)))

(defn assemble-runtime!
  "Assemble verified contextual packages with bundled ERTS and no Source or
   phase payload. Quoted symbols select named programs and the default entry.
   Reuses the release assembler and workspace claim. Output must be absent.
   Run build commands under a process-tree memory/time cap, as for self-build."
  ([directory output] (assemble-runtime! {'main directory} 'main output))
  ([programs entry output]
   (when-not (and (map? programs) (<= 1 (count programs) 32) (contains? programs entry))
     (throw (ex-info "Invalid runtime release programs" {:kind :runtime-release-programs})))
   (let [entry-name (runtime-name! entry)
         names (Enum/sort (Enum/map (Map/keys programs) (fn [key] (runtime-name! key))))
         output (Path/expand output (BeamLisp/cwd))]
     (when-not (= (tuple :error :enoent) (File/lstat output))
       (throw (ex-info "Runtime release output exists" {:kind :runtime-release-output-exists :output output})))
     (let [floor (BeamLisp.AOT/runtime_floor!) manifest (BeamLisp.Bootstrap/manifest)
           acquired (runtime-call "claim" "acquire!" (list output "compiled runtime release"))]
       (when-not (:ok? acquired)
         (throw (ex-info "Runtime release workspace held" {:kind :build-workspace-held :held (:held acquired)})))
       (try
         (when-not (= (list ".claim") (File/ls! output))
           (throw (ex-info "Runtime release output exists" {:kind :runtime-release-output-exists :output output})))
         (let [stage (Path/join output (str ".runtime-stage-" (ec.system/unique-id (list :positive))))]
           (File/mkdir! stage)
           (try
             (let [app (Path/join stage "beam_lisp-0.1.0") tree (Path/join stage "tree")]
               (write-runtime-app! app floor manifest)
               (let [built (assemble (runtime-release-value app) tree)]
                 (when-not (:ok? built)
                   (throw (ex-info (str "Runtime release assembly failed: " (pr-str (:errors built)))
                            {:kind :runtime-release-assembly :errors (:errors built)}))))
               (doseq [key (Map/keys programs)]
                 (let [name (runtime-name! key) destination (Path/join tree (str "programs/" name))]
                   (File/mkdir_p! (Path/dirname destination))
                   (runtime-call "compile.world" "package-runtime!" (list (get programs key) destination))
                   (let [unit (BeamLisp.AOT/capture_runtime_unit destination)
                         members (BeamLisp.AOT/contextual_unit_members! unit)]
                     (when-not (= (:identity floor) (get-in members [:metadata :runtime-image]))
                       (throw (ex-info "Program selects a different runtime" {:kind :runtime-release-target-changed :program key}))))))
               ;; Projection uses claim anchors outside individual packages.
               ;; Build custody stays in the producer stage, not the product.
               (File/rm_rf! (Path/join tree "programs/.bl"))
               (verify-runtime-tree! tree (:identity floor))
               (write-runtime-launcher! tree entry-name)
               (doseq [name (File/ls! tree)] (File/rename! (Path/join tree name) (Path/join output name)))
               (let [receipt {:version 1 :kind :compiled-runtime-release :out output
                              :entry entry :programs names :runtime-image (:identity floor)
                              :source-free true :bundled-erts true :sdk-image true
                              :runtime-support :selected-compiled-sdk :native-admission false}]
                 (File/write! (Path/join output "runtime-image.term")
                   (ec.data.bytes/from-iolist (io_lib/format "~p.~n" (list receipt))))
                 (assoc receipt :ok? true)))
             (finally (File/rm_rf! stage))))
         (finally
           (runtime-call "claim" "release!" (list output))
           ;; Remove only an empty, newly-created output after refusal. A
           ;; partial publication or another writer's files are preserved.
           (File/rmdir output)))))))
