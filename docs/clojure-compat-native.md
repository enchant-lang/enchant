# Enchant-Native Clojure Compatibility Test Suites

`enchant-native` runs unmodified upstream test suites from five Clojure ecosystems directly on the native runtime—with zero edits to vendored `.clj`/`.cljc`/`.cljs` files and an explicit `:xfail` ratchet so regressions fail immediately while remaining gaps are tracked and closed incrementally.

## Running the suite

```sh
./bin/ec test list             # list all named test subcommands
./bin/ec test compat           # all 5 upstream Clojure compat suites + harness (aligned table)
./bin/ec test compat --json    # machine-readable JSON report for agents & CI
./bin/ec test clojure          # JVM Clojure (clojure/clojure test_clojure/)
./bin/ec test clojurescript    # ClojureScript (alias: cljs)
./bin/ec test sci              # SCI
./bin/ec test jank             # jank (clojure-test-suite; alias: cts)
./bin/ec test jolt             # Jolt JVM-certified :common corpus
./bin/ec test compat core      # combine multiple subcommands (runs in parallel by default)
./bin/ec test -j 4 compat      # limit worker processes (or --serial / -j 1)
./bin/ec test                  # all Enchant-native suites under test/ec
```

All 6 test files run in isolated `enchant-native` runtimes in ~620 ms.

## Upstream ecosystems & pinned baseline

Exact repository URLs, branches, commit SHAs, and file counts are recorded in
`test/fixtures/clojure-compat/PROVENANCE.edn`.

| Suite | Upstream source | Runner (`test/ec/compat/`) | Vendored | Wired & locked baseline |
|---|---|---|---:|---|
| **Clojure (full `test_clojure/`)** | `clojure/clojure` (`test/clojure/test_clojure/`) | `clojure_upstream_test.ec` | **88 files (entire tree)** | 35 files, **363 passing deftests** (`math.clj` 41/41, `string.clj` 24/24, `for.clj` 17/17, `other_functions.clj` 15/15, `clojure_set.clj` 12/12, `transients.clj` 11/11, `clojure_walk.clj` 9/9, `reducers.clj` 8/8, `logic.clj` 6/6, `metadata.clj` 6/6, `parse.clj` 6/6, `test_fixtures.clj` 5/5, `tap.clj` 2/2, `volatiles.clj` 2/2, `data.clj` 1/1 full-green; `sequences.clj` 40/71, `data_structures.clj` 36/49 incl. `test-queues` & 16/16 Clojure 1.11/1.13 destructuring, `reader.cljc` 21/39, `transducers.clj` 18/19, `control.clj` 14/15, `printer.clj` 12/13, `special.clj` 11/18, `multimethods.clj` 9/11, `vars.clj` 6/9, `macros.clj` 6/11, `atoms.clj` 4/5, `errors.clj` 4/7; 13,238 assertions); all 88 classified in `MANIFEST.edn` |
| **ClojureScript** | `clojure/clojurescript` (`src/test/cljs/cljs/`) | `clojurescript_upstream_test.ec` | 9 `.cljs`/`.cljc` files | 6 files, **21 passing deftests** (`letfn_test` & `other_functions_test` full-green; 420 assertions) |
| **SCI** | `babashka/sci` (`test/sci/`) | `sci_upstream_test.ec` | 6 `.cljc` files | 5 files, **27 passing deftests** (`multimethods_test` & `clojure_destructure_test` full-green, `defrecords_and_deftype_test` 16 pass, `protocols_test` 4 pass) |
| **jank (`clojure-test-suite`)** | `jank-lang/clojure-test-suite` (`test/clojure/core_test/`) | `jank_cts_upstream_test.ec` | 93 `.cljc` files | 45 files, **22 full-green core files** + 23 tracked (1,033 assertions) |
| **Jolt** | `jolt-lang/jolt` (`test/chez/corpus.edn` `:common` rows) | `jolt_corpus_test.ec` | 5,229 `:common` rows | 45 suites, **304 passing JVM-certified assertions** |
| **Harness** | Enchant-native compat primitives | `harness_test.ec` | — | **19 passing deftests** (328 assertions) |

## Full JVM Clojure (`test_clojure/`) classification

Every single file in `clojure/clojure/test/clojure/test_clojure/` (88 files at pinned SHA `fa861c4ea728`) is vendored verbatim under `test/fixtures/clojure-compat/clojure/` and classified in `test/fixtures/clojure-compat/clojure/MANIFEST.edn`:

| Portability tier | Files | Meaning | Current status |
|---|---:|---|---|
| **`:portable`** | **21** | Pure Clojure language & stdlib semantics (**100% target**) | 5 partial, 5 fail (running), 1 zero (`edn.clj`), 1 timeout (`for.clj`), 8 load-err (`math`, `data`, `zip`, `pprint`, `transducers`, `test`), 1 helper-included (`pprint/test_cl_format.clj`) |
| **`:mixed`** | **27** | Portable Clojure semantics + JVM class/exception/thread checks | 7 partial (`data_structures`, `vectors`, `other_functions`, `special`, `evaluation`, `multimethods`, `transients`), 8 fail (`numbers`, `atoms`, `delays`, `errors`, `ns_libs`, `printer`, `try_catch`, `vars`), 2 timeout (`sequences`, `macros`), 10 load-err (`reader.cljc`, `predicates`, `keywords`, `metadata`, `protocols`, `def`, `reducers`, `repl`, `main`, `server`) |
| **`:jvm-only`** | **27** | JVM bytecode, reflection, `gen-class`, Java interop, Java IO/streams (`java_interop`, `genclass`, `compilation`, `reflect`, `param_tags`, `method_thunks`, `clearing`, `generated_*`, `java/*`, `agents`, `refs`, `parallel`, `rt`, `serialization`, `streams`, `array_symbols`, `annotations`, `api`, `clojure_xml`, `repl/deps`, `data_structures_interop`, `protocols/hash_collisions`) | 2 partial (`java/io`, `serialization`), 9 fail, 12 load-err, 3 zero, 1 no-ns |
| **`:helper`** | **13** | Support/fixture modules loaded by other test namespaces (`generators`, `ns_libs_load_later`, `pprint/test_helper`, `repl/example`, `protocols/*examples*`, `compilation/*`, `genclass/examples`, `proxy/examples`, `annotations/java_*`) | Loaded by parent suites |

### Roadmap to 100% `:portable` + `:mixed` Clojure compatibility

1. **Close missing stdlib namespaces (unlocks 8 `:portable`/`:mixed` files immediately)**: `clojure.math`, `clojure.data`, `clojure.zip`, `clojure.instant` (`reader.cljc`), `clojure.stacktrace` (`test.clj`), `clojure.inspector` (`metadata.clj`), `clojure.core.reducers` (`reducers.clj`).
2. **Make sequence ops truly lazy on infinite seqs (unlocks `sequences.clj`, `for.clj`, `macros.clj`, and remaining `jank-cts` files)**: avoid eager `seq_to_vec_forced` in `map`, `filter`, `remove`, `concat`, `zipmap`, and `for`.
3. **Collection metadata & sorted collections**: preserve `with-meta` across `assoc`/`conj`/`dissoc` and preserve `sorted?` on `sorted-map`/`sorted-set` (clears dozens of assertions in `data_structures.clj`, `clojure_set.clj`, `clojure_walk.clj`, and `jank-cts`).
4. **Protocol/multimethod completeness**: `deftype`, `remove-method`, `prefer-method`, `remove-all-methods`, `methods`, `get-method` (unlocks `protocols.clj`, `multimethods.clj`, and SCI's `protocols_test.cljc` / `defrecords_and_deftype_test.cljc`).
5. **Numbers & predicates**: IEEE `NaN` comparisons (`(= ##NaN ##NaN)` / `(> ##NaN 0)` -> `false`), exact `Ratio` arithmetic (`1/2`), `==` numeric equality, `parse-long`/`parse-double`/`parse-boolean`/`parse-uuid` (`parse.clj`, `numbers.clj`).

## Native compatibility layer (`priv/compat/`)

Unmodified upstream tests load directly through `enchant-native`'s reader and module loader:

- **Reader (`enchant-native/src/reader.rs`)**: `#?` and `#?@` reader conditionals select `:ec` → `:default` (omitting non-matching host-only branches per the Clojure reader conditional spec), with full `#?@` splicing into collections and top-level forms, ratio literals (`1/2`), and `##Inf`, `##-Inf`, `##NaN`.
- **Loader & evaluator (`enchant-native/src/macro_eval.rs`)**: `.clj`/`.cljc`/`.cljs` module resolution, `ns` `:use`/`:require`/`:require-macros`/`:refer-macros`/`:only` and prefix lists, transitive macro `:refer` resolution, pre-registered `clojure.core`/`cljs.core`, and native `eval`, `resolve`, `in-ns`, `var`, `set!`, `import`, `bigdec`, `bigint`, `ec.sys/load-file`, `ec.env/current-ns`, `ec.val/lazy-seq?`, and `ec.val/big-int?`.
- **Pure-Enchant test & portability shims (`priv/compat/`)**:
  - `clojure/test.ec` — atom-backed `deftest`, `is` (including Clojure-arity `thrown?` and `thrown-with-msg?`), `are`, `testing`, `use-fixtures`, and `run-ns-report` with `:xfail` / `:skip` / `:xpass` reporting.
  - `cljs/test.ec` — alias re-exporting `clojure.test` for unmodified ClojureScript suites.
  - `clojure/core_test/portability.ec` & `number_range.ec` — native Enchant implementation of `jank-lang/clojure-test-suite`'s portability layer.
  - `clojure/test_helper.ec` & `clojure/pprint.ec` — lightweight stubs for upstream `clojure/clojure` suites.
  - `sci/core.ec` & `sci/test_utils.ec` — routes `sci/eval-string` into `ec.sys/eval-string` so SCI's tests exercise `enchant-native` directly.
  - `ec/compat/runner.ec` — shared batch runner and Jolt EDN corpus runner.

## Ratcheting `:xfail` → green

When a fix in `enchant-native` makes a previously xfailed test pass, `ec.runtime.internal.compat.runner` prints:

```text
  [XPASS] <namespace> -> remove from :xfail: [...]
```

Remove the test name from `:xfail` (or add the label to `:required` in `jolt_corpus_test.ec`) and bump the runner's minimum `:passed` assertion to lock in the gain permanently.

## Immediate runtime bugs caught & fixed during setup

1. **`drop` 1-arity transducer panic** (`macro_eval.rs`): `(drop n)` panicked with index-out-of-bounds; implemented 1-arity transducer and arity checks on `take`/`drop`.
2. **`assoc` bounds & shape validation** (`macro_eval.rs`): out-of-bounds vector indices, odd arg counts, and non-map/non-vector targets now raise errors matching Clojure instead of silently succeeding.
3. **`atom`/`reset!`/`swap!`/`nth` panics** (`macro_eval.rs`): bad arities and negative/out-of-bounds `nth` indices now raise clean errors (or return `not-found`) instead of panicking.
4. **Lazy `second` on infinite sequences** (`compat.ec`): `(second (range))` previously forced the entire infinite sequence via destructuring; overridden with `(first (next xs))`.
5. **Hierarchy API** (`compat.ec`): added `make-hierarchy`, `derive`, `underive`, `parents`, `ancestors`, `descendants`, `isa?`, `not-empty`, `empty`, `uuid`/`uuid?`.

## Completed 6-PR Portable Clojure Compatibility Roadmap

All 6 phases are implemented under a strict **zero external Rust crates** and **minimal Rust / maximum pure Enchant** policy:

1. **Numeric Tower**: arbitrary-precision `BigInt`/`Ratio`/`Decimal`, IEEE `NaN`, `=` vs `==`, `parse-*`, pure-Enchant `clojure.math`, `:ec` reader conditionals.
2. **Metadata, Sorted Collections & `clojure.instant`**: zero-overhead `WithMeta`, `SortedMap`/`SortedSet` (`subseq`/`rsubseq`/`rseq`), order-independent CHAMP hashing, `#inst`/`#uuid`/`#:ns{...}`/`*data-readers*`/`tagged-literal`.
3. **Option A Hybrid Laziness & Full Transducers**: concrete finite collections stay eager/FBIP/JIT while `LazySeq` inputs stream lazily; `for`/`doseq`/`lazy-cat`, full transducer arities (`cat`/`completing`/`eduction`/`sequence`/`halt-when`/`distinct`/`dedupe`/`partition-*`/`interpose`/`map-indexed`/`keep-indexed`), pure-Enchant `volatile!` and `tap>`.
4. **Pure-Enchant Clojure Stdlib**: `clojure.string`, `clojure.data`, `clojure.zip`, `clojure.walk` (incl. `transform-keys`), `clojure.edn`, `clojure.pprint`, `clojure.stacktrace`, `clojure.inspector`, `clojure.core.reducers`.
5. **Protocols, Multimethods, Dynamic `binding` & `delay`**: clean `defrecord`, `deftype`, `reify`, `extend`/`extends?`/`satisfies?`/`record?`/`instance?`, 100% pure-Enchant multimethods with hierarchy & indirect preferences, fiber-local `binding`/`with-redefs`/`with-local-vars`, lazy variadic `apply`, and `delay`/`force`/`promise`/`future`.
6. **Clojure 1.11 Trailing Kwargs & Clojure 1.13 Destructuring**: `::kw` & `#::{...}`, `seq-to-map-for-destructuring`, `:keys!`, `:syms!`, `:strs!`, `:ns/keys!`, `&` non-binding keys, `:req!`, `:missing`, `:select`, `:excess`, `:all`, key-based `:or`, `selector`, `req!`, `assoc-some`, `some-vals`, `merge-deep`, `merge-deep-with`.
7. **Wave 2 Portable Compat Closure**: `swap-vals!`/`reset-vals!`, `condp`, multi-constant `case`, `as->`, `new` + `java.util.Date.`, `fnil` 4-arg, `every-pred`, `some-fn`, `fnext`/`ffirst`/`nfirst`/`nnext`, `max-key`/`min-key` tie-break-last, `update-vals`/`update-keys` metadata preservation, `re-matcher`/`re-groups`/`re-find` 1-arg/`nth` matcher, `Throwable->map` & 3-arg `ex-info`, full `clojure.test` `use-fixtures` replacement + `test-vars` + dynamic `report`, pure-Enchant printer controls (`*print-length*`, `*print-level*`, `*print-dup*`, `*print-meta*`, `*print-namespace-maps*`, `with-out-str`, `#'ns/var`, `#error`), real transients with post-`persistent!` guard, `PersistentQueue` + `hash`, BigDecimal `with-precision` + `*math-context*` rounding modes, lazy `partition-by`/`partitionv`/`partitionv-all`/`reductions`/`iteration`, `:extend-via-metadata true` & multi-arity protocol methods, plus Tier-0/Tier-1 VM dynamic-var and metadata-vector `Op::Subvec`/`Op::IsVec` fixes.
