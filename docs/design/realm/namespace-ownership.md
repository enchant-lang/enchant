# Who owns a namespace

A namespace name is a claim on a BEAM module name. Two projects in one VM that define the same name would replace each other's code, so every namespace has exactly one **home**, decided in one place (the loader's `namespace-home`).

| home | what it is | module | who may define it |
|---|---|---|---|
| `:tier` | std, lib, boot, compat, build: the platform | `BeamLisp.Ns.<Ns>`, loaded once per VM | the build only |
| `:realm` | a project file no tier owns | `BeamLisp.Ns.R<key>.<Ns>` | that project |
| `:shadow` | a project file that replaces a tier namespace, for this realm only | `BeamLisp.Ns.R<key>.<Ns>` | that project, **if `env.bl` declares it, or a `-p` / `:paths` directory of the realm defines it** |
| `:shared` | a project file declared shared with a content hash | `BeamLisp.Ns.S<hash>.<Ns>` | every project declaring that hash |
| `:refuse` | a project file whose name a tier owns, undeclared | none | nobody: a named load error |

## Declaring it

```clojure
{:realm  "pulse"                               ; optional alias for people
 :shadow ["datom.query.plan" "proc.server"]    ; local improvements of library namespaces
 :uses   {"lib.common" {:path "../common"
                        :hash "sha256:…"}}}    ; shared code, by content
```

- **Shadowing is allowed, within the realm.** It exists so a project can carry an improved library until the improvement merges into main; the diff between the shadow and the library *is* the change to merge. Other realms, the gateway and the console keep the library's version, and library namespaces already linked to the original keep calling it.
- **A `-p` or `:paths` directory is a declaration.** The same argv means the same code cold and in a realm. Cold, such a directory is first on the search path, so a library namespace it defines replaces the platform's. In a realm, the namespaces the directory defines that a library tier (lib, compat) also ships are the realm's shadows, as if listed in `:shadow`: recorded when the directory joins the realm's path (`Env/add_search_path` → `Loader/note_path_shadows!`, for env.bl `:paths` when a command binds the project and for every `-p`), compiled as `R<key>`, seen by that realm only, even when the VM already runs the platform's copy (`Loader/loaded_for?`: a shadow is loaded only when the realm loaded its own; a deferred `:require` of one loads at once, so the compiler never resolves its names against the platform's copy).
- **A shadow is whole.** A realm that already runs the platform's copy of a namespace (`{:realm_tier ns}`, written the first time the realm resolves it to the VM's copy) refuses a directory that would shadow it, naming both files (`-p REFUSED`): code the realm already compiled calls the platform's. Give the realm the directory from its first command, or use another realm.
- **The runtime's own namespaces are never shadowed by a directory.** A directory's copy of a boot, build or std namespace (std unless declared in `:shadow`) is recorded as refused; requiring it from the realm is a named `LOAD REFUSED` listing every such file on the realm's path.
- **An undeclared shadow is refused**, naming the namespace, the file, the library's owner and the line to add. This keeps a stray file in the working directory, or a `priv/std` left on `BEAM_LISP_PATH`, from silently replacing platform code (FUP-152).
- **Shared code is declared with its hash.** The hash is of the dependency's source closure. Two projects with the same hash share one module; two with different hashes get two modules and cannot clash. A shared namespace may require only tier or shared namespaces, so it cannot reach into one realm's private code.

## When the home is decided, and by whom

The home follows the **declaration**, not the name and not the caller that happened
to trigger a load:

- **A realm env is made by one constructor**, `vm.core/realm-env` (`spawn-vm`, and so
  `vm.manager/open`/`ensure`, go through it). It records the realm's key, its
  declaration and its `:uses` paths in the env before any code runs. A spec without a
  `:key` gets one derived from its id and root; there is no keyless realm.
- **A namespace declared in a keyed env is the realm's** the first time it is declared:
  `BeamLisp.Env/declare_ns` (an `(ns …)` form, `in-ns`, a deferred `:require`) calls
  `BeamLisp.Loader/claim_namespace`, which writes `{:realm_local ns} → R<key>` in the env
  that declares it, beside its definitions (as `do_load` does). This covers code the loader never `do_load`s: the entry file of
  `bl run FILE` / `bl serve FILE`, a REPL's `(ns …)`, an `eval`. A tier-owned name stays
  the platform's (`{:realm_tier ns}`) unless declared `:shadow`; a `:uses` name is left to
  `do_load`, which checks its hash first.
- **`-p` / `:paths` directories are realm-owned.** A library directory that is not a
  tier is project code: two realms that put the same directory on their path each
  compile it into their own `R<key>` modules (and each has its own module-level state).
  Sharing one copy is only by `:uses` with a content hash.
- **Members of ONE realm share its search path, so a namespace has one file there.**
  Every command in a realm runs in the realm's env: their `-p` directories join one
  search path and a realm namespace compiles into one `R<key>` module. A directory is
  one directory however it is spelled (`Env/add_search_path` compares real paths: a
  symlinked kit and the checkout it points to are one entry). When two members' `-p`
  directories hold DIFFERENT files for one namespace, the realm refuses — the second
  member's `-p` if the namespace is already loaded (`Loader/search_path_conflict!`),
  else the load (`realm_source_unique!`) — naming both files. Neither command silently
  runs the other's copy. Two directories of ONE command keep the ordinary first-wins
  order. Two copies of a namespace need two realms (`--root`).
- **A deferred `:require` loads in the env that declared it**, whoever makes the first
  call (`Loader/ensure_deferred`). Global code's deferred dependency loads globally even
  when a realm's request triggers it; the realm's own declarations load in the realm.
  It loads what the declaring env would have loaded, from the dirs captured at
  declaration, so the triggering realm chooses neither the source nor the caps.
- **A build names its own modules.** `AOT/compile_source` and `compile_host_file`
  bind `:bl_artifact_compile`, and a claim stands aside: an artifact compiled from
  inside a realm keeps the names the build gives it (a realm package that wants
  `R<key>` names writes the segment first, through `Loader/namespace_context`).
- **The home is decided at declaration, so read it after.** `Emit/module_for ns` asked
  in a realm before `ns` is declared answers the platform's name; once declared it
  answers `R<key>`.
- **An env that declares a realm but has no key refuses** project code (`:keyless`,
  "the realm env loading it has no key") instead of publishing it under the platform's
  name.
- **Closing a realm retires its modules** (`vm.core/drain`: every `…R<key>.…` module,
  soft-purged; a busy one is retained and retried).

| before (v2026.12) | after |
|---|---|
| entry `serve.bl`, `(ns serve)`, realm k: `BeamLisp.Ns.Serve`, second realm `{:code_leased …}` | `BeamLisp.Ns.R<k>.Serve`, one per realm |
| `-p KIT` library `dossier.live`, realm k | `BeamLisp.Ns.R<k>.Dossier.Live` (unchanged: it went through `do_load`) |
| `std`/`lib`/`boot` namespaces | `BeamLisp.Ns.<Ns>`, shared (unchanged) |

## What stays one-per-VM

Isolation covers *code*. A named process, an ETS table or a `persistent_term` key in project code is still one per VM, and so is the OS environment (FUP-151, `:env`). See [`caveats.md`](caveats.md).
