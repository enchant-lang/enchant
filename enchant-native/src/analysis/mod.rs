//! Static Analysis, E-Graph Saturation & Formal Verification (`enchant-native/src/analysis/`).
//!
//! Domain-organized compiler intelligence & automatic guarantee engines:
//!   - `egglog`: Zero-dep union-find + hash-consed e-graph + Datalog lattice + Leapfrog WCOJ
//!   - `verify`: Multi-stage automatic guarantee verifier over flat `bl-ANF` (`ec verify`,
//!               `ec gate`, `ec daemon` MCP `enchant_verify`): purity, Abstract Interp i48 bounds,
//!               Perceus borrow eligibility, dynamic-atom DoS, monotone-footprint leak smells,
//!               IC3/PDR invariant synthesis, Graded QTT semiring & Concolic witnesses.

pub mod egglog;
pub mod verify;
