# Enchant Next — Proof-Directed Modal Regions, Effect-Actors, `egglog`-ANF & The Full Vision

This folder holds the complete architecture journals, **8 dedicated frontier monographs** (written for technical builders with zero compiler prerequisites), **11 zero-dependency Rust Silicon Micro-Kernel prototypes**, **9 self-hosted Enchant (`.ec`) prototypes** (**20/20 verified**), and the machine-readable evidence receipt for the next generation of **Enchant Native** (`enchant-native/`).

## Builder Guides (`guides/`) — Start Here!

Written in a direct, builder-to-builder voice (zero compiler prerequisites assumed):
1. **[guides/00-the-full-vision-guide.bl.org](guides/00-the-full-vision-guide.bl.org)** — Plain-English mental models of all 7 core mechanisms, measured prototype numbers, honest tradeoffs, and competitive landscape.
2. **[guides/01-prototypes-to-production-playbook.bl.org](guides/01-prototypes-to-production-playbook.bl.org)** — The wider-vision purpose of every single one of our 20 prototypes (11 Rust + 9 `.ec`) and the exact non-disruptive productization path into `enchant-native/src/` and `priv/std/ec/`.

## Master Journals (`journal/`)

1. **[journal/00-architecture-blueprint.bl.org](journal/00-architecture-blueprint.bl.org)** — Core Architecture Blueprint, Production Audit + Worktree Synthesis, ~4,000-LOC Rust Silicon Micro-Kernel vs. Self-Hosted Enchant Boundary & 7/7 Locked Decisions.
2. **[journal/01-frontiers-dbsp-wcoj-qtt-pdr-choreography.bl.org](journal/01-frontiers-dbsp-wcoj-qtt-pdr-choreography.bl.org)** — Six Frontier Layers (DBSP Z-Sets, Free Join WCOJ, 6-Stage Solver Ladder, Choreographic EPP, Editable Provenance, Neuro-Symbolic Loop & Live Host Hardware MPK `pkey=1`).
3. **[journal/02-full-vision-lisp-machine-and-models.bl.org](journal/02-full-vision-lisp-machine-and-models.bl.org)** — Plain-English Master Vision, Honest Tradeoffs, Competitive Comparison (BEAM, Rust, Lean 4, Koka/Pony/Verona/Vale, Bend/Futhark/Mojo/JAX, Unison/Pharo/Genera, FoundationDB/Feldera/Datomic), Smalltalk/Lisp-Machine Rebirth, Native AI/ML Model Development, and Full Phase 0 → Phase 6 Engineering Plan (49 Primary Sources).

## Dedicated Frontier Monographs (`frontiers/`)

One standalone, accessible, source-backed guide per frontier:
- **[frontiers/00-phase0-recursive-lisp-machine.bl.org](frontiers/00-phase0-recursive-lisp-machine.bl.org)** — **Phase 0**: Recursive Self-Improving Human+AI Workbench (going beyond `enchant-tools`, `inspector.md`, and `executable-changes.bl.org`; Thin Phase 0-A vs. Phase 1 ordering).
- **[frontiers/01-modal-regions-and-zero-cycles.bl.org](frontiers/01-modal-regions-and-zero-cycles.bl.org)** — **Frontier I**: Modal Regions, Acyclic `TAG_HANDLE` / `TAG_IMMORTAL` Memory & Perceus FBIP.
- **[frontiers/02-effect-actors-dst-and-mpk.bl.org](frontiers/02-effect-actors-dst-and-mpk.bl.org)** — **Frontier II**: 128 B Stackless Effect-Actors, `io_uring`, Tag-Indexed Receive, Built-In DST & Hardware MPK.
- **[frontiers/03-egglog-wcoj-and-guardless-jit.bl.org](frontiers/03-egglog-wcoj-and-guardless-jit.bl.org)** — **Frontier III**: `egglog`-ANF, Free Join (WCOJ), Guardless Gen-JIT, Gibbon/LoCal Packed Data & Monoid Parallelism.
- **[frontiers/04-six-stage-solver-ladder-and-qtt.bl.org](frontiers/04-six-stage-solver-ladder-and-qtt.bl.org)** — **Frontier IV**: The 6-Stage Logic & Solver Ladder (Abstract Interp → QTT Semiring → IC3/PDR → SMT/AARA → Concolic → Tiny Checker).
- **[frontiers/05-dbsp-choreographies-calm-and-lenses.bl.org](frontiers/05-dbsp-choreographies-calm-and-lenses.bl.org)** — **Frontier V & VI**: DBSP Reactive Z-Sets, Choreographic EPP, CALM & Editable Provenance / Cambria Lenses.
- **[frontiers/06-smalltalk-lisp-machine-rebirth.bl.org](frontiers/06-smalltalk-lisp-machine-rebirth.bl.org)** — **Frontier VII**: Rebirthing the Smalltalk & Symbolics Lisp Machine Without Image Rot.
- **[frontiers/07-native-ai-ml-model-development.bl.org](frontiers/07-native-ai-ml-model-development.bl.org)** — **Frontier VIII**: Native AI & ML Model Development (Autodiff Effects, QTT FBIP Tensors, Shape/VRAM Proofs, Zero-Copy Pipelines & Neuro-Symbolic Loops).

## Prototypes (20/20 Verified)

- **11 Zero-Crate Rust Prototypes** ([prototypes/src/main.rs](prototypes/src/main.rs), Peak `VmHWM = 43.55 MB`):
  - `proto1_modal_memory.rs` · `proto2_effect_actors_dst.rs` · `proto3_io_reactor.rs` · `proto4_egglog_perceus.rs` · `proto5_guardless_local_heartbeat.rs` · `proto6_calm_ocap_lenses.rs` · `proto7_selfhost_boundary.rs` · `proto8_dbsp_wcoj.rs` · `proto9_solvers_ai_pdr_qtt.rs` · `proto10_choreography_mpk_concolic.rs` · `proto11_autodiff_fbip_and_resumable_frame.rs`
- **9 Self-Hosted Enchant (`.ec`) Prototypes** ([prototypes/selfhost/](prototypes/selfhost/), `~4.5–4.8 MB VmHWM`):
  - `phase0_recursive_workbench.ec` · `egglog_rules.ec` · `dst_chaos.ec` · `policies_ocap_calm_cambria.ec` · `dbsp_reactive_ui.ec` · `choreography_epp.ec` · `qtt_graded_and_provenance.ec` · `frontier7_living_image_time_travel.ec` · `frontier8_autodiff_fbip_models.ec`
- **Machine-Readable Receipt**: [evidence/prototype-results.json](evidence/prototype-results.json)

## Reproducing

```bash
# Check & execute all 3 journals + all 8 frontier monographs
for doc in research/enchant-next/guides/*.bl.org research/enchant-next/journal/*.bl.org research/enchant-next/frontiers/*.bl.org; do
  ./bin/ec check "$doc" && ./bin/ec run "$doc"
done

# Check & execute all 9 self-hosted Enchant prototypes
for f in research/enchant-next/prototypes/selfhost/*.ec; do
  ./bin/ec check "$f" && ./bin/ec run "$f"
done

# Build & run all 11 zero-crate Rust prototypes
cd research/enchant-next/prototypes && cargo run --release
```
