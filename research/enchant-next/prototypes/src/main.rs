mod proto1_modal_memory;
mod proto2_effect_actors_dst;
mod proto3_io_reactor;
mod proto4_egglog_perceus;
mod proto5_guardless_local_heartbeat;
mod proto6_calm_ocap_lenses;
mod proto7_selfhost_boundary;
mod proto8_dbsp_wcoj;
mod proto9_solvers_ai_pdr_qtt;
mod proto10_choreography_mpk_concolic;
mod proto11_autodiff_fbip_and_resumable_frame;

use std::fs;
use std::path::Path;

fn read_hwm_mb() -> f64 {
    if let Ok(s) = fs::read_to_string("/proc/self/status") {
        for line in s.lines() {
            if let Some(rest) = line.strip_prefix("VmHWM:") {
                let kb = rest
                    .split_whitespace()
                    .next()
                    .and_then(|n| n.parse::<u64>().ok())
                    .unwrap_or(0);
                return kb as f64 / 1024.0;
            }
        }
    }
    0.0
}

fn main() {
    println!("=============================================================================");
    println!("  ENCHANT NEXT — 11-PROTOTYPE FULL-SPECTRUM ARCHITECTURAL FRONTIER SUITE");
    println!("  (Zero external crates · Real Linux kernel, x86_64 JIT, RSS & DST probes)");
    println!("=============================================================================");

    let p1 = proto1_modal_memory::run_proto1();
    let p2 = proto2_effect_actors_dst::run_proto2();
    let p3 = proto3_io_reactor::run_proto3();
    let p4 = proto4_egglog_perceus::run_proto4();
    let p5 = proto5_guardless_local_heartbeat::run_proto5();
    let p6 = proto6_calm_ocap_lenses::run_proto6();
    let p7 = proto7_selfhost_boundary::run_proto7();
    let p8 = proto8_dbsp_wcoj::run_proto8();
    let p9 = proto9_solvers_ai_pdr_qtt::run_proto9();
    let p10 = proto10_choreography_mpk_concolic::run_proto10();
    let p11 = proto11_autodiff_fbip_and_resumable_frame::run_proto11();

    let hwm_mb = read_hwm_mb();
    println!("\n=============================================================================");
    println!("  ALL 11 PROTOTYPES PASSED | Peak Process VmHWM = {:.2} MB", hwm_mb);
    println!("=============================================================================");

    // Emit machine-readable evidence receipt
    let json = format!(
        r#"{{
  "schema": "enchant.next.prototypes.v1",
  "peak_vm_hwm_mb": {:.2},
  "proto1_modal_memory": {{
    "cycle_leaked_objs": {},
    "stale_handle_caught": {},
    "watcher_fired_count": {},
    "immortal_ns_per_op": {:.3},
    "local_rc_ns_per_op": {:.3},
    "shared_atomic_8t_ns_per_op": {:.3},
    "immortal_8t_ns_per_op": {:.3},
    "transfer_deep_copy_us": {:.2},
    "transfer_freeze_us": {:.2},
    "transfer_linear_iso_us": {:.3},
    "arena_kill_reclaim_us": {:.3},
    "sync_drop_500k_us": {:.2},
    "deferred_drop_max_step_us": {:.3}
  }},
  "proto2_effect_actors_dst": {{
    "actor_cb_bytes": {},
    "actors_250k_rss_delta_mb": {:.2},
    "bytes_per_actor_rss": {:.1},
    "churn_1m_ms": {:.2},
    "churn_leaked_slots": {},
    "vecdeque_scan_20k_us": {:.2},
    "indexed_recv_20k_us": {:.4},
    "preemptive_kill_us": {:.3},
    "ward_reaped_unlinked": {},
    "dst_seeds_passed": {},
    "dst_bug_replay_exact": {}
  }},
  "proto3_io_reactor": {{
    "io_uring_supported": {},
    "io_uring_features": {},
    "poll5ms_p50_us": {:.1},
    "poll5ms_p99_us": {:.1},
    "reactor_p50_us": {:.2},
    "reactor_p99_us": {:.2},
    "reactor_rps": {:.1},
    "wheel_100k_timers_ms": {:.2},
    "dirty_io_fast_5k_actors_us": {:.2},
    "dirty_io_40_ops_ms": {:.2}
  }},
  "proto4_egglog_perceus": {{
    "egglog_rounds": {},
    "egglog_cost_before": {},
    "egglog_cost_after": {},
    "egglog_saturate_us": {:.2},
    "perceus_rc_eliminated_pct": {:.1},
    "perceus_allocs_eliminated_pct": {:.1},
    "bounded_server_max_heap_bytes": {},
    "leaking_server_rejected": {},
    "solver_memo_hit": {}
  }},
  "proto5_guardless_local_heartbeat": {{
    "box_tree_ms": {:.3},
    "local_packed_ms": {:.3},
    "local_speedup": {:.2},
    "local_mem_mb": {:.2},
    "hashmap_route_ns": {:.2},
    "guardless_jit_route_ns": {:.2},
    "guardless_speedup": {:.2},
    "gen_v1_retired_cleanly": {},
    "scan_16m_seq_ms": {:.2},
    "scan_16m_par_monoid_ms": {:.2},
    "scan_par_speedup": {:.2},
    "heartbeat_tree_ms": {:.2},
    "seq_tree_ms": {:.2}
  }},
  "proto6_calm_ocap_lenses": {{
    "calm_all_coord_ms": {:.2},
    "calm_split_ms": {:.2},
    "calm_speedup": {:.2},
    "ifc_safe_passed": {},
    "ifc_leak_rejected": {},
    "flight_recorder_ns_per_event": {:.3},
    "cambria_lens_verified_states": {}
  }},
  "proto7_selfhost_boundary": {{
    "generic_aot_rust_ms": {:.3},
    "specialized_selfhost_ms": {:.3},
    "futamura_speedup": {:.2},
    "unfused_3crates_us": {:.1},
    "fused_cross_lib_us": {:.1},
    "cross_lib_fusion_speedup": {:.2},
    "fused_bytes_exact": {}
  }},
  "proto8_dbsp_wcoj": {{
    "dbsp_full_recompute_ms": {:.2},
    "dbsp_incremental_ms": {:.4},
    "dbsp_speedup": {:.1},
    "dbsp_exact": {},
    "wcoj_pairwise_ms": {:.2},
    "wcoj_leapfrog_ms": {:.3},
    "wcoj_speedup": {:.2},
    "wcoj_pairwise_intermediates": {},
    "wcoj_triangles_exact": {}
  }},
  "proto9_solvers_ai_pdr_qtt": {{
    "ai_bounds_and_i48_proved": {},
    "ai_us": {:.2},
    "pdr_rounds": {},
    "pdr_kernel_verified": {},
    "qtt_erased_proofs": {},
    "qtt_static_linear_fbip": {},
    "qtt_privacy_overflow_caught": {}
  }},
  "proto10_choreography_mpk_concolic": {{
    "chor_ok_branch_deadlock_free": {},
    "chor_deny_branch_deadlock_free": {},
    "chor_msgs_ok": {},
    "concolic_steps": {},
    "concolic_us": {:.2},
    "hardware_mpk_supported": {}
  }},
  "proto11_autodiff_fbip_resumable": {{
    "ml_unfused_alloc_us": {:.2},
    "ml_fused_fbip_us": {:.2},
    "ml_fused_fbip_speedup": {:.2},
    "ml_bit_exact": {},
    "suspend_patch_resume_ns": {:.2},
    "resumed_total_exact": {}
  }}
}}
"#,
        hwm_mb,
        p1.cycle_leaked_objs,
        p1.stale_handle_caught,
        p1.watcher_fired_count,
        p1.immortal_ns_per_op,
        p1.local_rc_ns_per_op,
        p1.shared_atomic_8t_ns_per_op,
        p1.immortal_8t_ns_per_op,
        p1.transfer_deep_copy_us,
        p1.transfer_freeze_us,
        p1.transfer_linear_iso_us,
        p1.arena_kill_reclaim_us,
        p1.sync_drop_500k_us,
        p1.deferred_drop_max_step_us,
        p2.actor_cb_bytes,
        p2.actors_250k_rss_delta_mb,
        p2.bytes_per_actor_rss,
        p2.churn_1m_ms,
        p2.churn_leaked_slots,
        p2.vecdeque_scan_20k_us,
        p2.indexed_recv_20k_us,
        p2.preemptive_kill_us,
        p2.ward_reaped_unlinked,
        p2.dst_seeds_passed,
        p2.dst_bug_replay_exact,
        p3.io_uring_supported,
        p3.io_uring_features,
        p3.poll5ms_p50_us,
        p3.poll5ms_p99_us,
        p3.reactor_p50_us,
        p3.reactor_p99_us,
        p3.reactor_rps,
        p3.wheel_100k_timers_ms,
        p3.dirty_io_fast_5k_actors_us,
        p3.dirty_io_40_ops_ms,
        p4.egglog_rounds,
        p4.egglog_cost_before,
        p4.egglog_cost_after,
        p4.egglog_saturate_us,
        p4.perceus_rc_eliminated_pct,
        p4.perceus_allocs_eliminated_pct,
        p4.bounded_server_max_heap_bytes,
        p4.leaking_server_rejected,
        p4.solver_memo_hit,
        p5.box_tree_ms,
        p5.local_packed_ms,
        p5.local_speedup,
        p5.local_mem_mb,
        p5.hashmap_route_ns,
        p5.guardless_jit_route_ns,
        p5.guardless_speedup,
        p5.gen_v1_retired_cleanly,
        p5.scan_16m_seq_ms,
        p5.scan_16m_par_monoid_ms,
        p5.scan_par_speedup,
        p5.heartbeat_tree_ms,
        p5.seq_tree_ms,
        p6.calm_all_coord_ms,
        p6.calm_split_ms,
        p6.calm_speedup,
        p6.ifc_safe_passed,
        p6.ifc_leak_rejected,
        p6.flight_recorder_ns_per_event,
        p6.cambria_lens_verified_states,
        p7.generic_aot_rust_ms,
        p7.specialized_selfhost_ms,
        p7.futamura_speedup,
        p7.unfused_3crates_us,
        p7.fused_cross_lib_us,
        p7.cross_lib_fusion_speedup,
        p7.fused_bytes_exact,
        p8.dbsp_full_recompute_ms,
        p8.dbsp_incremental_ms,
        p8.dbsp_speedup,
        p8.dbsp_exact,
        p8.wcoj_pairwise_ms,
        p8.wcoj_leapfrog_ms,
        p8.wcoj_speedup,
        p8.wcoj_pairwise_intermediates,
        p8.wcoj_triangles_exact,
        p9.ai_bounds_and_i48_proved,
        p9.ai_us,
        p9.pdr_rounds,
        p9.pdr_kernel_verified,
        p9.qtt_erased_proofs,
        p9.qtt_static_linear_fbip,
        p9.qtt_privacy_overflow_caught,
        p10.chor_ok_branch_deadlock_free,
        p10.chor_deny_branch_deadlock_free,
        p10.chor_msgs_ok,
        p10.concolic_steps,
        p10.concolic_us,
        p10.hardware_mpk_supported,
        p11.ml_unfused_alloc_us,
        p11.ml_fused_fbip_us,
        p11.ml_fused_fbip_speedup,
        p11.ml_bit_exact,
        p11.suspend_patch_resume_ns,
        p11.resumed_total_exact
    );
    let out_dir = Path::new("../evidence");
    let _ = fs::create_dir_all(out_dir);
    let out_file = out_dir.join("prototype-results.json");
    fs::write(&out_file, json).expect("write prototype-results.json");
    println!("Receipt written to {}", out_file.display());
}
