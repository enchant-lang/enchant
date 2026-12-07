//! Compiler & Static-Guarantee Analysis Modules (`enchant-native/src/analysis/`).
//!
//! Domain-organized verification and optimization primitives:
//!   - `egglog`:       Zero-dependency E-Graph + Datalog lattice + Leapfrog WCOJ engine
//!   - `verify`:       Automatic static-guarantee verifier (`ec verify`, `ec gate`, `ec daemon`)
//!   - `proof_kernel`: Tiny independent trusted proof-checker kernel (IC3/PDR, AARA, QTT)
//!   - `deep_verify`:  Multi-stage solver ladder (`ec verify --deep`: Interval + QTT + IC3/PDR + AARA + Concolic + SHA-256 memo)

pub mod deep_verify;
pub mod egglog;
pub mod proof_kernel;
pub mod verify;
