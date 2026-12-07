//! Independent Tiny Trusted Proof-Checker Kernel (~150 LOC).
//!
//! Deliberately isolated from all heuristic synthesizers (IC3/PDR, AARA, QTT,
//! egglog). Every certificate emitted by `deep_verify` MUST pass this small,
//! human-auditable checker before being reported as `PROVED`.

pub const I48_MIN: i64 = -(1i64 << 47);
pub const I48_MAX: i64 = (1i64 << 47) - 1;

/// Transition-system safety certificate emitted by IC3/PDR.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvariantCert {
    pub fn_name: String,
    pub var_name: String,
    pub init_lo: i64,
    pub init_hi: i64,
    pub step_lo: i64,
    pub step_hi: i64,
    pub max_steps: u64,
    pub inv_lo: i64,
    pub inv_hi: i64,
    pub safety_lo: i64,
    pub safety_hi: i64,
    pub pdr_frames: usize,
}

/// Amortized Automatic Resource Analysis (AARA) worst-case heap-bound certificate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AaraHeapCert {
    pub fn_name: String,
    pub alloc_sites: u64,
    pub max_iters: u64,
    pub bytes_per_obj: u64,
    pub proven_max_bytes: u64,
}

/// Graded QTT `{0, 1, omega}` resource-usage certificate for a function's parameters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QttGrade {
    Zero,  // 0: unused / compile-time erasable
    One,   // 1: strictly linear -> zero-branch Perceus FBIP eligible!
    Omega, // w: unrestricted / shared
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QttLinearityCert {
    pub fn_name: String,
    pub param_grades: Vec<(String, QttGrade, usize, bool)>, // (name, grade, syntactic_uses, escapes)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelVerdict {
    Proved,
    Rejected(&'static str),
}

/// Independently verify an IC3/PDR inductive safety certificate:
///   1) Initiation:         init ⊆ inv
///   2) Bounded Consecution: init + [0..max_steps] * step ⊆ inv
///   3) Safety Implication: inv ⊆ safety
pub fn check_invariant_cert(c: &InvariantCert) -> KernelVerdict {
    if c.init_lo > c.init_hi || c.step_lo > c.step_hi || c.inv_lo > c.inv_hi || c.safety_lo > c.safety_hi {
        return KernelVerdict::Rejected("malformed_interval");
    }
    // 1. Initiation
    if c.inv_lo > c.init_lo || c.init_hi > c.inv_hi {
        return KernelVerdict::Rejected("initiation_failed");
    }
    // 2. Bounded Consecution (checked i128 arithmetic — zero silent overflow!)
    let steps = c.max_steps as i128;
    let min_delta = if c.step_lo < 0 { (c.step_lo as i128) * steps } else { 0 };
    let max_delta = if c.step_hi > 0 { (c.step_hi as i128) * steps } else { 0 };
    let reach_lo = (c.init_lo as i128) + min_delta;
    let reach_hi = (c.init_hi as i128) + max_delta;
    if reach_lo < (c.inv_lo as i128) || reach_hi > (c.inv_hi as i128) {
        return KernelVerdict::Rejected("consecution_failed");
    }
    // 3. Safety Implication
    if c.inv_lo < c.safety_lo || c.inv_hi > c.safety_hi {
        return KernelVerdict::Rejected("safety_implication_failed");
    }
    KernelVerdict::Proved
}

/// Independently verify an AARA heap-bound theorem using overflow-checked arithmetic.
pub fn check_aara_cert(c: &AaraHeapCert) -> KernelVerdict {
    let Some(total_objs) = c.alloc_sites.checked_mul(c.max_iters) else {
        return KernelVerdict::Rejected("aara_mul_overflow");
    };
    let Some(total_bytes) = total_objs.checked_mul(c.bytes_per_obj) else {
        return KernelVerdict::Rejected("aara_bytes_overflow");
    };
    if total_bytes <= c.proven_max_bytes {
        KernelVerdict::Proved
    } else {
        KernelVerdict::Rejected("aara_bound_exceeded")
    }
}

/// Independently verify a QTT linearity certificate.
pub fn check_qtt_cert(c: &QttLinearityCert) -> KernelVerdict {
    for &(_, grade, uses, escapes) in &c.param_grades {
        match grade {
            QttGrade::Zero => {
                if uses != 0 {
                    return KernelVerdict::Rejected("qtt_zero_grade_used");
                }
            }
            QttGrade::One => {
                if uses != 1 || escapes {
                    return KernelVerdict::Rejected("qtt_linear_grade_violated");
                }
            }
            QttGrade::Omega => {}
        }
    }
    KernelVerdict::Proved
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kernel_accepts_sound_ic3_cert_and_rejects_unsound_one() {
        let good = InvariantCert {
            fn_name: "sum-loop".into(),
            var_name: "acc".into(),
            init_lo: 0,
            init_hi: 0,
            step_lo: 0,
            step_hi: 1000,
            max_steps: 10_000,
            inv_lo: 0,
            inv_hi: 10_000_000,
            safety_lo: I48_MIN,
            safety_hi: I48_MAX,
            pdr_frames: 2,
        };
        assert_eq!(check_invariant_cert(&good), KernelVerdict::Proved);

        let mut bad = good.clone();
        bad.inv_hi = 500; // violates consecution!
        assert_eq!(check_invariant_cert(&bad), KernelVerdict::Rejected("consecution_failed"));
    }

    #[test]
    fn kernel_checks_aara_and_qtt_certificates() {
        let aara = AaraHeapCert {
            fn_name: "build-vec".into(),
            alloc_sites: 2,
            max_iters: 128,
            bytes_per_obj: 32,
            proven_max_bytes: 8192,
        };
        assert_eq!(check_aara_cert(&aara), KernelVerdict::Proved);

        let qtt_ok = QttLinearityCert {
            fn_name: "linear-fn".into(),
            param_grades: vec![("x".into(), QttGrade::One, 1, false)],
        };
        assert_eq!(check_qtt_cert(&qtt_ok), KernelVerdict::Proved);

        let qtt_bad = QttLinearityCert {
            fn_name: "nonlinear-fn".into(),
            param_grades: vec![("x".into(), QttGrade::One, 2, false)],
        };
        assert_eq!(check_qtt_cert(&qtt_bad), KernelVerdict::Rejected("qtt_linear_grade_violated"));
    }
}
