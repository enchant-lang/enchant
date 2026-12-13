# Checked semantics: laws for tables, rules for the tier

December 2026 · Research prototype · Baseline `61748bb25` (main)

## Abstract

Two bugs reached production in one week. A table treated every two maps of
the same size as one key, so the auth token cache returned another token's
claims. The bytecode tier compiled `String/split` with a regex separator as
a text split, so a function changed its answer on its fourth call. Both were
claims written in Rust that nothing checked: "these two keys are equal",
"this opcode means that builtin".

This lab states those claims in Enchant and checks the runtime against them.
It is about 620 lines with no dependencies beyond core. On the runtime that
shipped the bugs it finds both, each in seconds and without being told what
to look for. On the patched pin and on main it finds more, listed below.

The proposal is three small pieces: keys derived from `=`, laws with retained
witnesses, and tier rewrites declared as Smell-shaped rules that a checker
holds the binary to.

## 1. Run it

```sh
R=path/to/enchant-native          # the runtime under test also runs the lab
$R --cold -p research/2612-checked-semantics run \
   research/2612-checked-semantics/run.ec $R enchant-native/src/ec_vm.rs
```

| File | Lines | What it is |
|---|---:|---|
| [lab/check.ec](lab/check.ec) | 121 | seeded values, `forall`, shrinking, retained examples |
| [lab/order.ec](lab/order.ec) | 111 | four laws: table keys, `compare` agrees with `=`, antisymmetry, transitivity |
| [lab/key.ec](lab/key.ec) | 49 | a table key derived from the rules of `=` |
| [lab/lower.ec](lab/lower.ec) | 177 | `deflower`, probe generation, the tier parity checker |
| [lab/rules.ec](lab/rules.ec) | 34 | twelve rewrites from `ec_vm.rs`, declared as rules |
| [lab/survey.ec](lab/survey.ec) | 79 | every lowering arm in `emit_call`, probed for local shadowing |
| [run.ec](run.ec) | 46 | the report |

Results for three runtimes are in [results/](results/).

The three runtimes are the pin that shipped both bugs (`fef9213f2`), the
same pin with the two production patches (what the workstation deploys
today), and main at `61748bb25`. Each report runs in about a minute.

## 2. Results

| Check | Shipped pin | Patched pin | Main |
|---|---|---|---|
| Table keys follow `=` (native) | refuted: `{:a 1}`/`{:a 2}`, `#{}`/`#{0}`, … | refuted: `:a`/`'a`, `1`/`1.0`, `nil`/`:nil`, values with metadata | refuted: same as patched |
| Table keys follow `=` (`lab.key`) | **checked**, 2400 cases | **checked** | **checked** |
| `compare` agrees with `=`, antisymmetric, transitive | checked | checked | checked |
| `split-on-literal` (the production split bug) | **refuted**: `"a b"` split on `#"\s+"` gives `["a" "b"]`, then `["a b"]` | checked | checked |
| Other tier rules (11) | 11 refuted | 11 refuted | 2 refuted: `String/slice`, `keyword` |
| Shadowable operators rewritten when a local shadows them | 57 of 64 | 57 of 64 | none (see note) |

Reading the table:

- **Both production bugs are found** on the runtime that shipped them, by
  checks written without knowing the bugs. The map collision falls to the
  first law. The split bug falls to the rule checker because one shared pool
  of awkward values contains a regex, and every pair of values is tried.
- **The map patch closed one collision of a family.** Native table keys on
  main still treat `:a` and `'a`, `1` and `1.0`, `nil` and `:nil`, and two
  vectors with metadata as one key. The native order removes metadata only
  at the top level, compares keywords, symbols and `nil` by name alone, and
  compares numbers by value across types. `lab.key` derives
  the key from the rules of `=`, and it holds on every runtime, including
  the broken ones.
- **The tier changes answers on main** for `(String/slice "a b" -1)`: `"a b"`
  interpreted, `"b"` once compiled. One of the two is wrong; the point is
  that a call's answer must not depend on how often it ran.
- **Scoping on the deployed pin is broken for 57 operators.** A parameter
  named `count`, `get` or `+` is replaced by the builtin from the fourth
  call. Main fixed this in `emit_call` with an explicit local check. The lab's
  survey reported four more (`and cond or when`); that was a false positive.
  It expected the local to win, but the interpreter does not let locals
  shadow special forms either, so both tiers agree. The landed test compares
  first and later calls instead, and finds none.
- A few disagreements involve inputs that make little sense, such as `conj`
  onto a string. The interpreter's answer may be the bug there. The rule
  stays the same: the tier must not change an answer, right or wrong.

## 3. The design this supports

The lab is the design at small scale. Each piece is short, and each moves a
claim out of unchecked Rust into Enchant, where tools can read it.

### 3.1 Keys derived from `=`  (`ec.data.key`, about 40 lines)

Move `lab.key` to `src/ec/data/key.ec`. The `ets` shim in `src/ec/compat.ec`
keys `:set` tables by `(key k)`. Equality is then correct by construction,
whatever the native order does, and the native order is left to
`:ordered_set` and sorting. `formal.identity` already canonicalizes data
for hashing; the difference is that table keys must follow `=` (vectors
equal lists, `0.0` equals `-0.0`), so the two stay separate functions with
one shared test.

The auth cache moves to the signature chain, `[root-pub
(codec/revocation-ids token)]`, independently: cheaper, and correct even
without 3.1.

### 3.2 Laws with retained witnesses  (`ec.dev.check.laws`)

`lab.check` plus the four laws, as a test that runs in CI on the runtime
being built. Every witness a law has ever produced is kept in the law's
`found` list and replayed first, so a fixed bug stays fixed. Laws are data
(`:law :gen :prop :says`), which is what lets `formal` later replace a
search by a proof where the domain allows.

### 3.3 Tier rewrites as rules  (`ec.runtime.compiler.lower`)

`deflower` has Smell's shape: a pattern, a replacement, a tier and a `:when`
guard, all readable data in an open registry. It shares the matcher the
hierarchy plan already merges into `ec.code.rewrite`, in a third, IR mode.
It differs from Smell in two ways:

- **checked, not reviewed.** A rule is admitted to the compiler only after
  the parity checker passes it on the binary being built: every shape
  (argument, inline literal, shadowed operator), every pair of pool values,
  each function called past the point where the tier compiles it;
- **closed to compile.** Anyone may declare a rule; only checked rules
  change compiled code.

The path there is straightforward:

1. Declare a rule for every arm in `emit_call` (85 today). The survey is the
   gate: an arm without a declared rule fails CI, and so does a refuted rule.
2. Generate the Rust arms from the declarations at build time. The match in
   `ec_vm.rs` shrinks to the opcodes themselves.
3. When the tier moves into Enchant, the rules are already the source.

### 3.4 Later: evidence beyond testing

The checker's verdicts are records. `formal.migration` already decides
whether a transform is equivalent on admitted inputs, with certificates
checked by `formal.certificate` independently of the solver. Arithmetic
rules can carry such a proof instead of a test; the rest stay "checked".
Stored as datoms, the records answer questions such as "which compiled call
sites depend on rules that were only tested?"

## 4. Limits

- The parity checker compares a function with itself across calls. It finds
  a tier that changes an answer, not an interpreter that was wrong from the
  start. Laws catch the second kind, where one has been written.
- The pool is small (26 values) and hand-chosen. Every pair is tried for
  rules with up to two variables; with more, every value reaches every
  position once and the other positions are drawn at random.
- Probes run in fresh processes, so the checker is slow by unit-test
  standards (a minute per runtime) but needs no hooks in the VM.
- Running the lab on main needed `ENCHANT_CORE_BL` unset: the workstation
  wrapper sets it with `--set-default`, so a shell started under an older
  runtime keeps pointing new binaries at the old core.

## 5. What landed

The landed fix differs from 3.1 in one respect. The `ets` shim is not the
only user of the native order: `ec.table` is used directly with structured
keys (persistent terms, the solver cache, timers), and sorted collections
use the same order. A canonical key in the shim would leave those broken.
The fix is in the order itself instead:

- `compare_terms` (`enchant-native/src/value.rs`) returns `Equal` only for
  values that are `=`. Metadata is ignored at every depth, because the
  equality check runs first. Values of one rank that compare as equal but
  are not `=` are then ordered by kind: `1 < 1.0`, `nil < :nil`,
  `:a < 'a`. The existing order is otherwise unchanged. Two Rust unit tests
  cover this.
- `String/slice` with a negative start counts from the end in the shim,
  as the opcode and `ec.str/slice` already did.
- `keyword` returns nil for a value it cannot name, as Clojure and the
  opcode do. Before, the interpreter stringified it.
- The auth cache keys on `[root-pub signatures]` (3.1, last paragraph).
- Compiled `first` and `second` returned nil for maps, sets and lazy
  sequences: the machine-code helpers handled vectors, tuples and lists
  only. They now hand any other collection back to the VM, as `empty?`
  already did. This regression arrived between `61748bb25` and `c9f0594a1`.
  The rule checker found it on its first run against the new main, once the
  pool held a two-entry map and set.

The laws and the rules became tests that run under `ec test all`:

| Test | What it holds |
|---|---|
| `test/ec/data/term_order_laws_test.ec` | table key ⇔ `=`, and sorting is order-independent except for `==` numbers (as in Clojure), over every pair of a 54-value pool |
| `test/ec/compiler/tier_rules_test.ec` | the fourteen `deflower` rules in `src/ec/runtime/compiler/lower.ec` |
| `test/ec/compiler/tier_shadowing_test.ec` | every operator with a lowering arm in `emit_call` keeps a shadowing local |
| `test/ec/auth/token_cache_test.ec` | near-identical tokens verify to their own claims, cached or not |

`lab.check` did not move. Deterministic, exhaustive pairs found everything
random search found, needed no seeds, and fail with the same witness every
time. That is also the Veritas guidance for the native runtime.

## 6. Next

1. Declare the remaining arms of `emit_call` as rules, and fail the survey
   on an arm without one.
2. Generate the Rust arms from the declarations.
