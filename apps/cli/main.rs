#![allow(dead_code)]
//! Native Enchant CLI assembly. The independent execution kernel lives in runtime/kernel.

#[path = "../../runtime/src/actor.rs"]
mod actor;
#[path = "../../packages/ui/native/android_jni.rs"]
mod android_jni;
#[path = "../../packages/compiler/native/analysis/mod.rs"]
mod analysis;
#[path = "../../packages/compiler/native/anf.rs"]
mod anf;
#[path = "../../packages/compiler/native/arena_ec.rs"]
mod arena_ec;
#[path = "../../packages/datom/native/columnar_ec.rs"]
mod columnar_ec;
#[path = "../../packages/datom/native/query_jit_ec.rs"]
mod query_jit_ec;
#[path = "../../packages/datom/native/slab_ec.rs"]
mod slab_ec;
#[path = "../../packages/compiler/native/aot_cmp.rs"]
mod aot_cmp;
#[path = "../../runtime/src/boot_rt.rs"]
mod boot_rt;
#[path = "../../packages/dev/native/cli.rs"]
mod cli;
#[path = "../../packages/dev/native/daemon.rs"]
mod daemon;
#[path = "../../packages/dev/native/treesitter_ec.rs"]
mod treesitter_ec;
#[path = "../../runtime/src/dispatch.rs"]
mod dispatch;
#[path = "../../packages/dev/native/ecidx.rs"]
mod ecidx;
#[path = "../../packages/compiler/native/facts.rs"]
mod facts;
#[path = "../../packages/dev/native/frontiers.rs"]
mod frontiers;
#[path = "../../packages/compute/native/gpu_ptx.rs"]
mod gpu_ptx;
#[path = "../../packages/compute/native/npu_xdna.rs"]
mod npu_xdna;
#[cfg(unix)]
#[path = "../../packages/compute/native/npu_gemm.rs"]
mod npu_gemm;
#[cfg(unix)]
#[path = "../../packages/compute/native/llm_gguf.rs"]
mod llm_gguf;
#[path = "../../packages/dev/native/horizons.rs"]
mod horizons;
#[path = "../../packages/compiler/native/image.rs"]
mod image;
#[path = "../../packages/dev/native/install.rs"]
mod install;
#[path = "../../packages/compiler/native/jit_cnp.rs"]
mod jit_cnp;
#[path = "../../packages/compiler/native/jit_cnp_arm64.rs"]
mod jit_cnp_arm64;
#[path = "../../packages/compiler/native/jit_x64.rs"]
mod jit_x64;
#[path = "../../packages/compiler/native/literate.rs"]
mod literate;
#[path = "../../packages/compiler/native/lower_js.rs"]
mod lower_js;
#[path = "../../packages/dev/native/lsp.rs"]
mod lsp;
#[path = "../../runtime/src/ed25519_ec.rs"]
mod ed25519_ec;
#[path = "../../runtime/src/zlib_ec.rs"]
mod zlib_ec;
#[path = "../../packages/ui/native/html_ec.rs"]
mod html_ec;
#[path = "../../runtime/src/phash2_ec.rs"]
mod phash2_ec;
#[path = "../../packages/ui/native/pty_vt.rs"]
mod pty_vt;
#[path = "../../runtime/src/tls_ec.rs"]
mod tls_ec;
#[path = "../../runtime/src/host_ec.rs"]
mod host_ec;
#[path = "../../runtime/src/os_ec.rs"]
mod os_ec;
#[path = "../../packages/ecvm/native/kvm_ec.rs"]
mod kvm_ec;
#[path = "../../runtime/src/struct_pack.rs"]
mod struct_pack;
#[path = "../../packages/ui/native/ft_font.rs"]
mod ft_font;
#[path = "../../packages/ui/native/ttf_font.rs"]
mod ttf_font;
#[path = "../../packages/ui/native/wl_ec.rs"]
mod wl_ec;
#[path = "../../packages/ui/native/rm_ec.rs"]
mod rm_ec;
#[path = "../../packages/ui/native/wl_font8x8.rs"]
mod wl_font8x8;
#[path = "../../packages/ui/native/gl_ec.rs"]
mod gl_ec;
#[path = "../../runtime/src/fd_ec.rs"]
mod fd_ec;
#[path = "../../packages/ui/native/web_ec.rs"]
mod web_ec;
#[path = "../../packages/dev/native/commands.rs"]
mod dev_commands;
#[path = "../../runtime/src/macro_eval.rs"]
mod macro_eval;
#[path = "../../runtime/src/closure_edges.rs"]
mod closure_edges;
#[path = "../../runtime/src/arithmetic.rs"]
mod arithmetic;
#[path = "../../runtime/src/mem.rs"]
mod mem;
#[path = "../../packages/dev/native/mem_cli.rs"]
mod mem_cli;
#[path = "../../packages/datom/native/native_store.rs"]
mod native_store;
#[path = "../../runtime/src/digest.rs"]
mod digest;
#[path = "../../packages/dev/native/smell.rs"]
mod smell;
#[path = "../../packages/dev/native/architecture.rs"]
mod architecture;
#[path = "../../packages/dev/native/source_tools.rs"]
mod source_tools;
#[path = "../../runtime/src/byte_buf.rs"]
mod byte_buf;
#[path = "../../runtime/src/civil_time.rs"]
mod civil_time;
#[path = "../../runtime/src/numeric.rs"]
mod numeric;
#[path = "../../runtime/src/reactor.rs"]
mod reactor;
#[path = "../../packages/datom/native/reactive/mod.rs"]
mod reactive;
#[path = "../../runtime/src/runtime/mod.rs"]
mod runtime;
#[path = "../../packages/compiler/native/reader.rs"]
mod reader;
#[path = "../../packages/dev/native/realm.rs"]
mod realm;
#[path = "../../packages/dev/native/repl.rs"]
mod repl;
#[path = "../../packages/dev/native/semantic.rs"]
mod semantic;
#[path = "../../packages/dev/native/tasks.rs"]
mod tasks;
#[path = "../../packages/dev/native/tools.rs"]
mod tools;
#[path = "../../packages/dev/native/track3a.rs"]
mod track3a;
#[path = "../../packages/dev/native/track4.rs"]
mod track4;
#[path = "../../runtime/src/value.rs"]
mod value;
#[path = "../../runtime/src/vm.rs"]
mod vm;
#[path = "../../packages/compiler/native/bytecode.rs"]
mod bytecode;
#[path = "../../runtime/src/ec_vm.rs"]
mod ec_vm;
#[path = "../../packages/compiler/native/ecimg.rs"]
mod ecimg;

use anf::{materialize_anf_map, AnfArena, AnfShapes, Compiler};
use facts::FactTable;
use image::{write_image, MappedImage};
use jit_x64::jit_compile_fn;
use mem::MemStats;
use reader::{LineIndex, Reader, ReaderArena};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;
use value::{fbip_stats, reset_fbip_counters, Value};
use vm::Vm;
use crate::bytecode::compile_bytecode;

fn collect_bl_files(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(entries) = fs::read_dir(dir) {
        let mut items: Vec<_> = entries.flatten().map(|e| e.path()).collect();
        items.sort();
        for p in items {
            if p.is_dir() {
                if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
                    if name == "seed" || name.starts_with('.') {
                        continue;
                    }
                }
                collect_bl_files(&p, out);
            } else if literate::is_source_file(&p) {
                // In corpus bench, load .ec, .ec.org, .bl, .bl.org (skip .bl.md docs with prose fences if not needed)
                let s = p.to_str().unwrap_or("");
                if s.ends_with(".ec") || s.ends_with(".ec.org") || s.ends_with(".bl") || s.ends_with(".bl.org") {
                    out.push(p);
                }
            }
        }
    }
}

fn cmd_build_image(out_path: &Path) -> Result<(), String> {
    let t0 = Instant::now();
    // Minimal boot prelude compiled into Tier-0 bytecode
    let boot_src = br#"
(ns boot.core)
(defn add1 [x] (+ x 1))
(defn square [x] (* x x))
"#;
    let mut r_arena = ReaderArena::new();
    let forms = Reader::read_all(boot_src, &mut r_arena).map_err(|e| e.msg)?;
    let mut a_arena = AnfArena::new();
    let unit = Compiler::compile_unit(boot_src, &r_arena, &forms, &mut a_arena);
    let bc = compile_bytecode(&a_arena, &unit);

    // Append a 16 MB page-aligned cold stdlib payload (simulating the full 667-unit stdlib
    // in a real `.blimg`) so we can empirically prove Linux demand-paging keeps cold RSS tiny!
    let cold_stdlib = vec![0xA5u8; 16 * 1024 * 1024];
    let bytes = write_image(out_path, &[bc], &cold_stdlib)?;
    println!(
        "Built .blimg at {} ({:.2} MB incl. 16 MB cold stdlib payload) in {:.2} ms",
        out_path.display(),
        bytes as f64 / (1024.0 * 1024.0),
        t0.elapsed().as_secs_f64() * 1000.0
    );
    Ok(())
}

fn cmd_run(image_path: Option<&Path>, expr: &str) -> Result<(), String> {
    let t0 = Instant::now();
    let mut mapped_info = String::from("no-image");
    let _img = if let Some(p) = image_path {
        let img = MappedImage::open(p)?;
        let (atoms, mods) = img.load_boot()?;
        mapped_info = format!(
            "mmap {:.1} MB ({} atoms, {} boot mods)",
            img.size_bytes() as f64 / (1024.0 * 1024.0),
            atoms,
            mods.len()
        );
        Some(img)
    } else {
        None
    };

    let maybe_path = Path::new(expr);
    let owned_src: Vec<u8>;
    let src: &[u8] = if maybe_path.is_file() {
        owned_src = literate::load_source_bytes(maybe_path)?;
        &owned_src
    } else {
        expr.as_bytes()
    };
    let mut r_arena = ReaderArena::new();
    let forms = Reader::read_all(src, &mut r_arena).map_err(|e| e.msg)?;
    let mut a_arena = AnfArena::new();
    let unit = Compiler::compile_unit(src, &r_arena, &forms, &mut a_arena);
    let bc = compile_bytecode(&a_arena, &unit);

    let mut vm = Vm::new(false);
    if let Some(init_id) = bc.init_fn {
        let _ = vm.call(&bc, init_id, &[]);
    }
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    eprintln!(
        "[enchant-native run] {} | wall={:.3} ms | VmHWM={:.2} MB | VmRSS={:.2} MB (anon={:.2} MB, shared-file={:.2} MB)",
        mapped_info,
        elapsed_ms,
        mem.hwm_mb(),
        mem.rss_mb(),
        mem.anon_mb(),
        mem.file_mb()
    );
    Ok(())
}

fn cmd_bench_reader(path: &Path) -> Result<(), String> {
    let src = literate::load_source_bytes(path)?;
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();

    // Warmup
    for _ in 0..5 {
        r_arena.reset();
        a_arena.reset();
        let forms = Reader::read_all(&src, &mut r_arena).map_err(|e| e.msg)?;
        let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
        let _facts = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
        let _ = lower_js::JsEmitter::emit_unit(&a_arena, &unit).len();
    }

    let rounds = 32;
    let mut read_ms = Vec::with_capacity(rounds);
    let mut compile_ms = Vec::with_capacity(rounds);
    let mut emit_ms = Vec::with_capacity(rounds);
    let mut total_ms = Vec::with_capacity(rounds);
    let mut last_forms = 0;
    let mut last_nodes = 0;
    let mut last_defs = 0;
    let mut last_js_bytes = 0;

    for _ in 0..rounds {
        r_arena.reset();
        a_arena.reset();

        let t0 = Instant::now();
        let forms = Reader::read_all(&src, &mut r_arena).map_err(|e| e.msg)?;
        let t1 = Instant::now();
        let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
        let _facts = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
        let t2 = Instant::now();
        let bytes = lower_js::JsEmitter::emit_unit(&a_arena, &unit).len();
        let t3 = Instant::now();

        read_ms.push((t1 - t0).as_secs_f64() * 1000.0);
        compile_ms.push((t2 - t1).as_secs_f64() * 1000.0);
        emit_ms.push((t3 - t2).as_secs_f64() * 1000.0);
        total_ms.push((t3 - t0).as_secs_f64() * 1000.0);

        last_forms = unit.forms_read;
        last_nodes = unit.nodes_emitted;
        last_defs = unit.defs.len();
        last_js_bytes = bytes;
    }

    let median = |v: &mut Vec<f64>| {
        v.sort_by(|a, b| a.partial_cmp(b).unwrap());
        v[v.len() / 2]
    };
    let mr = median(&mut read_ms);
    let mc = median(&mut compile_ms);
    let me = median(&mut emit_ms);
    let mt = median(&mut total_ms);
    let mem = MemStats::read_self();

    println!("=== Matched Reader Benchmark ({}, {} bytes, {} defs) ===", path.display(), src.len(), last_defs);
    println!("Forms read: {} | Flat ANF nodes: {} ({} B/node) | JavaScript emitted: {} bytes",
        last_forms, last_nodes, std::mem::size_of::<anf::AnfNode>(), last_js_bytes);
    println!("Median over {} rounds: read={:.3} ms | compile+facts={:.3} ms | emit_js={:.3} ms | TOTAL={:.3} ms",
        rounds, mr, mc, me, mt);
    println!("Speedup vs recorded baselines on packages/compiler/lib/reader.ec:");
    println!("  vs Gambit (833.8 ms):     {:.1}x faster", 833.8 / mt);
    println!("  vs Warm BEAM (158.3 ms):  {:.1}x faster", 158.3 / mt);
    println!("  vs Chez tuned (125.9 ms): {:.1}x faster", 125.9 / mt);
    println!("Memory: VmHWM={:.2} MB | VmRSS={:.2} MB (anon={:.2} MB)",
        mem.hwm_mb(), mem.rss_mb(), mem.anon_mb());
    Ok(())
}

fn cmd_bench_corpus(root: &Path) -> Result<(), String> {
    let mut files = Vec::new();
    for sub in ["boot", "host", "std", "lib"] {
        let p = root.join(sub);
        if p.exists() {
            collect_bl_files(&p, &mut files);
        }
    }
    if files.is_empty() {
        collect_bl_files(root, &mut files);
    }

    // Pre-read file contents into memory (or read on the fly—let's measure BOTH disk+compile!)
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();

    let t_wall = Instant::now();
    let mut ok_count = 0usize;
    let mut err_files: Vec<(PathBuf, String)> = Vec::new();
    let mut total_src_bytes = 0usize;
    let mut total_forms = 0usize;
    let mut total_nodes = 0usize;
    let mut total_defs = 0usize;
    let mut total_js_bytes = 0usize;
    let mut per_unit_ms = Vec::with_capacity(files.len());
    let mut read_total_ms = 0.0f64;
    let mut compile_total_ms = 0.0f64;
    let mut emit_total_ms = 0.0f64;

    for path in &files {
        let src = match literate::load_source_bytes(path) {
            Ok(b) => b,
            Err(e) => {
                err_files.push((path.clone(), e));
                continue;
            }
        };
        total_src_bytes += src.len();
        r_arena.reset();
        a_arena.reset();

        let u0 = Instant::now();
        let forms = match Reader::read_all(&src, &mut r_arena) {
            Ok(f) => f,
            Err(e) => {
                let li = LineIndex::build(&src);
                let (ln, col) = li.line_col(e.offset);
                err_files.push((path.clone(), format!("{}:{}: {}", ln, col, e.msg)));
                continue;
            }
        };
        let u1 = Instant::now();
        let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
        let _facts = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
        let u2 = Instant::now();
        let cbytes = lower_js::JsEmitter::emit_unit(&a_arena, &unit).len();
        let u3 = Instant::now();

        let rms = (u1 - u0).as_secs_f64() * 1000.0;
        let cms = (u2 - u1).as_secs_f64() * 1000.0;
        let ems = (u3 - u2).as_secs_f64() * 1000.0;
        read_total_ms += rms;
        compile_total_ms += cms;
        emit_total_ms += ems;
        per_unit_ms.push(rms + cms + ems);

        total_forms += unit.forms_read;
        total_nodes += unit.nodes_emitted;
        total_defs += unit.defs.len();
        total_js_bytes += cbytes;
        ok_count += 1;
    }

    let wall_ms = t_wall.elapsed().as_secs_f64() * 1000.0;
    per_unit_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let med_ms = per_unit_ms.get(per_unit_ms.len() / 2).copied().unwrap_or(0.0);
    let p90_ms = per_unit_ms
        .get((per_unit_ms.len() * 9) / 10)
        .copied()
        .unwrap_or(0.0);
    let max_ms = per_unit_ms.last().copied().unwrap_or(0.0);
    let mem = MemStats::read_self();

    println!("=== Real Enchant Corpus Front-to-JS Benchmark ({}) ===", root.display());
    println!(
        "Files parsed & lowered: {}/{} ({:.2} MB source, {} forms, {} ANF nodes, {} defs, {:.2} MB JavaScript)",
        ok_count,
        files.len(),
        total_src_bytes as f64 / (1024.0 * 1024.0),
        total_forms,
        total_nodes,
        total_defs,
        total_js_bytes as f64 / (1024.0 * 1024.0),
    );
    if !err_files.is_empty() {
        println!("Parse errors ({}):", err_files.len());
        for (p, m) in err_files.iter().take(10) {
            println!("  {}: {}", p.display(), m);
        }
    }
    println!(
        "Total wall (incl. disk I/O): {:.1} ms ({:.2} s) | throughput: {:.1} MB/s",
        wall_ms,
        wall_ms / 1000.0,
        (total_src_bytes as f64 / (1024.0 * 1024.0)) / (wall_ms / 1000.0)
    );
    println!(
        "Phase breakdown: read={:.1} ms | compile+facts={:.1} ms | emit_js={:.1} ms",
        read_total_ms, compile_total_ms, emit_total_ms
    );
    println!(
        "Per-unit latency: median={:.3} ms | p90={:.3} ms | max={:.3} ms",
        med_ms, p90_ms, max_ms
    );
    println!(
        "Memory (ALL {} files reused ONE arena!): VmHWM={:.2} MB | VmRSS={:.2} MB (anon={:.2} MB)",
        ok_count,
        mem.hwm_mb(),
        mem.rss_mb(),
        mem.anon_mb()
    );
    Ok(())
}

// ============================================================================
// Speed Corpus Oracle & Tier-0 / Tier-1 Native JIT Benchmark (vs Bend!)
// ============================================================================

fn comb(n: usize, k: usize) -> i64 {
    let k = k.min(n - k);
    let mut res = 1i128;
    for i in 0..k {
        res = res * ((n - i) as i128) / ((i + 1) as i128);
    }
    res as i64
}

fn oracle_serial(n: i64, seed: i64) -> i64 {
    let mut v = seed;
    for _ in 0..n {
        v = (3 * v + 1) % 65521;
    }
    v
}

fn oracle_tree(depth: usize, seed: i64) -> i64 {
    (0..=depth)
        .map(|i| comb(depth, i) * ((seed + i as i64).pow(2) + 1))
        .sum()
}

fn oracle_scan(data: &[u8]) -> i64 {
    let mut runs = 0i64;
    let mut inside = false;
    for &b in data {
        let digit = b >= b'0' && b <= b'9';
        if digit && !inside {
            runs += 1;
        }
        inside = digit;
    }
    runs
}

fn oracle_mapped(data: &[u8]) -> i64 {
    data.iter().map(|&x| (x as i64 + 255) / 2).sum()
}

fn oracle_pipeline(data: &[u8], seed: i64) -> i64 {
    let mut acc = seed;
    for &x in data {
        let y = (3 * (x as i64) + 7) % 256;
        if y < 128 {
            acc += y;
        }
    }
    acc
}

fn cmd_bench_kernels(kernels_path: &Path, compiler_bl_path: &Path) -> Result<(), String> {
    let src = fs::read(kernels_path)
        .map_err(|e| format!("read {}: {}", kernels_path.display(), e))?;
    let corpus = fs::read(compiler_bl_path)
        .map_err(|e| format!("read {}: {}", compiler_bl_path.display(), e))?;

    let t_comp = Instant::now();
    let mut r_arena = ReaderArena::new();
    let forms = Reader::read_all(&src, &mut r_arena).map_err(|e| e.msg)?;
    let mut a_arena = AnfArena::new();
    let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
    let fact_table = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
    let bc_mod = compile_bytecode(&a_arena, &unit);

    let mut jits = std::collections::HashMap::new();
    let mut total_code_bytes = 0usize;
    for s in &fact_table.summaries {
        match jit_compile_fn(&a_arena, s) {
            Ok(jf) => {
                total_code_bytes += jf.code_bytes;
                jits.insert(s.name.clone(), jf);
            }
            Err(e) => {
                println!("  [note] {} stayed on Tier-0 VM: {}", s.name, e);
            }
        }
    }
    let compile_us = t_comp.elapsed().as_secs_f64() * 1e6;

    println!(
        "=== Speed Corpus on UNMODIFIED {} (vs Bend 2.0.40 & Enchant BEAM/Gambit) ===",
        kernels_path.display()
    );
    println!(
        "Read -> Flat ANF -> Facts ({} fusion(s)) -> Tier-0 Bytecode + Tier-1 x86_64 JIT ({} fns, {} B machine code): {:.1} us",
        fact_table.fusions_applied,
        jits.len(),
        total_code_bytes,
        compile_us
    );
    for s in &fact_table.summaries {
        println!(
            "  fn {:<10} params={:<28} ret={:?} pure={} unbox={} fork_join={} fused={}",
            s.name,
            format!("{:?}", s.param_tags),
            s.ret_tag,
            s.pure,
            s.unbox_eligible,
            s.parallel_fork_join,
            s.fused_map_fold
        );
    }

    // Exact inputs from research/checked-tiles/speed/run.py
    let seed = 17i64;
    let n_bytes = 32768usize;
    let scan_start = (seed as usize) * 43;
    let scan_data = &corpus[scan_start..scan_start + n_bytes];
    let byte_data: Vec<u8> = (0..n_bytes)
        .map(|i| (((i % 256) * 37 + seed as usize) % 256) as u8)
        .collect();

    // Verify exact mathematical oracle outputs FIRST (correctness gate!)
    let check = |name: &str, got: i64, expected: i64| -> Result<(), String> {
        if got != expected {
            return Err(format!("ORACLE MISMATCH on {}: got {}, expected {}", name, got, expected));
        }
        Ok(())
    };

    check("serial/32768", jits["serial"].call_ii(32768, seed), oracle_serial(32768, seed))?;
    check("tree/15 (1T)", jits["tree"].call_ii(15, seed), oracle_tree(15, seed))?;
    check("tree/15 (4T)", jits["tree"].call_tree_parallel(15, seed, 4), oracle_tree(15, seed))?;
    check("scan/32768", jits["scan"].call_bytes(scan_data), oracle_scan(scan_data))?;
    check("mapped/32768 (fused)", jits["mapped"].call_bytes(&byte_data), oracle_mapped(&byte_data))?;
    check("fused/32768", jits["fused"].call_bytes(&byte_data), oracle_mapped(&byte_data))?;
    check("moments/15", jits["moments"].call_ii(15, seed), oracle_tree(15, seed))?;
    check("pipeline/32768", jits["pipeline"].call_bytes_i(&byte_data, seed), oracle_pipeline(&byte_data, seed))?;

    // Also verify Tier-0 Bytecode VM produces exact oracle output on serial/4096 & moments/15!
    let mut vm = Vm::new(true);
    let vm_serial = vm
        .call(&bc_mod, bc_mod.by_name["serial"], &[Value::int(4096), Value::int(seed)])
        .as_int()
        .unwrap();
    check("Tier-0 VM serial/4096", vm_serial, oracle_serial(4096, seed))?;
    let vm_moments = vm
        .call(&bc_mod, bc_mod.by_name["moments"], &[Value::int(15), Value::int(seed)])
        .as_int()
        .unwrap();
    check("Tier-0 VM moments/15", vm_moments, oracle_tree(15, seed))?;

    println!("\nAll 10 oracle checks PASSED (bit-exact match with speed/run.py)!\n");

    // Time each workload (median of 25 trials, inner batching for sub-ms precision)
    fn time_ms(iters: usize, mut f: impl FnMut() -> i64) -> f64 {
        let mut sink = 0i64;
        // warmup
        for _ in 0..3 {
            sink ^= f();
        }
        let mut samples = Vec::with_capacity(25);
        for _ in 0..25 {
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= std::hint::black_box(f());
            }
            samples.push((t.elapsed().as_secs_f64() * 1000.0) / iters as f64);
        }
        std::hint::black_box(sink);
        samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
        samples[samples.len() / 2]
    }

    let t_serial = time_ms(100, || jits["serial"].call_ii(32768, seed));
    let t_tree_1t = time_ms(50, || jits["tree"].call_ii(15, seed));
    let t_tree_4t = time_ms(50, || jits["tree"].call_tree_parallel(15, seed, 4));
    let t_scan = time_ms(100, || jits["scan"].call_bytes(scan_data));
    let t_mapped = time_ms(100, || jits["mapped"].call_bytes(&byte_data));
    let t_fused = time_ms(100, || jits["fused"].call_bytes(&byte_data));
    let t_moments = time_ms(5000, || jits["moments"].call_ii(15, seed));
    let t_pipeline = time_ms(100, || jits["pipeline"].call_bytes_i(&byte_data, seed));
    let t_vm_serial = time_ms(10, || {
        vm.call(&bc_mod, bc_mod.by_name["serial"], &[Value::int(32768), Value::int(seed)])
            .as_int()
            .unwrap()
    });

    // Recorded numbers from research/checked-tiles/evidence/speed-corpus.json (ms):
    println!(
        "{:<18} {:>12} {:>12} {:>12} {:>12} {:>12}",
        "Workload", "Our JIT (ms)", "Bend CPU1", "Bend CPU4", "Old Native", "vs Bend CPU1"
    );
    println!("{}", "-".repeat(82));
    let rows = [
        ("serial/32768", t_serial, 0.10336, 0.10258, 1.73786),
        ("tree/15 (1T)", t_tree_1t, 0.19704, 0.08736, 3.39952),
        ("tree/15 (4T)", t_tree_4t, 0.19704, 0.08736, 3.39952),
        ("scan/32768", t_scan, 0.14683, 0.14644, 1.41738),
        ("mapped/32768*", t_mapped, 0.28479, 0.28647, 2.85000),
        ("fused/32768", t_fused, 0.14211, 0.14422, 1.41000),
        ("moments/15", t_moments, 0.01115, 0.01087, 0.02456),
        ("pipeline/32768", t_pipeline, 0.14741, 0.14673, 1.75000),
    ];
    for (name, ours, b1, b4, old) in rows {
        println!(
            "{:<18} {:>12.5} {:>12.5} {:>12.5} {:>12.5} {:>10.1}x",
            name,
            ours,
            b1,
            b4,
            old,
            b1 / ours.max(1e-7)
        );
    }
    println!("  (*mapped/32768 was automatically fused by facts.rs `:strict-map-fold` into zero-alloc native loop!)");
    println!(
        "  Tier-0 Register VM serial/32768 (no JIT): {:.3} ms (Tier-1 JIT speedup over Tier-0: {:.1}x)",
        t_vm_serial,
        t_vm_serial / t_serial.max(1e-7)
    );
    let mem = MemStats::read_self();
    println!(
        "Memory: VmHWM={:.2} MB | VmRSS={:.2} MB (anon={:.2} MB)",
        mem.hwm_mb(),
        mem.rss_mb(),
        mem.anon_mb()
    );
    Ok(())
}

fn cmd_bench_memory(reader_bl: &Path) -> Result<(), String> {
    println!("=== Memory Efficiency, Perceus FBIP, Lazy ANF Map View & 100k Stackless Actors ===\n");

    // 1. Value size & Perceus FBIP reuse proof on 32-way CHAMP map & Vec
    println!(
        "1. Value representation: size_of::<Value>() = {} bytes (NaN-boxed: f64, i48, AtomId, <=5B inline UTF-8, 48-bit RC ptr)",
        std::mem::size_of::<Value>()
    );
    reset_fbip_counters();
    let t_unique = Instant::now();
    let mut m = Value::empty_map();
    for i in 0..50_000i64 {
        m = m.map_assoc(Value::int(i), Value::int(i * 3));
    }
    let unique_ms = t_unique.elapsed().as_secs_f64() * 1000.0;
    let (hits_u, clones_u) = fbip_stats();
    assert_eq!(m.map_len(), 50_000);
    assert_eq!(m.map_get(&Value::int(49_999)), Value::int(49_999 * 3));

    // Now test shared persistent branching (hold a snapshot so rc == 2 -> CoW preserves immutability!)
    reset_fbip_counters();
    let snapshot = m.clone();
    let mut m2 = m;
    for i in 0..5_000i64 {
        m2 = m2.map_assoc(Value::int(i), Value::int(i * 99));
    }
    let (hits_s, clones_s) = fbip_stats();
    // Snapshot MUST still hold original values!
    assert_eq!(snapshot.map_get(&Value::int(42)), Value::int(42 * 3));
    assert_eq!(m2.map_get(&Value::int(42)), Value::int(42 * 99));
    println!(
        "   CHAMP 50k unique inserts (Perceus FBIP): {:.2} ms | in-place reuses={} | clones={} (100% immutable semantics!)",
        unique_ms, hits_u, clones_u
    );
    println!(
        "   CHAMP 5k shared-snapshot updates (CoW):  in-place reuses={} | path-clones={} | snapshot integrity=VERIFIED",
        hits_s, clones_s
    );
    drop(snapshot);
    drop(m2);

    // 2. Lazy Canonical bl-ANF Map Reflection View parity proof
    let src = fs::read(reader_bl).map_err(|e| e.to_string())?;
    let mut r_arena = ReaderArena::new();
    let forms = Reader::read_all(&src, &mut r_arena).map_err(|e| e.msg)?;
    let mut a_arena = AnfArena::new();
    let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
    let line_index = LineIndex::build(&src);
    let shapes = AnfShapes::init();
    // Pick a real `If` node from reader.bl and materialize it as canonical ShapeMap!
    let sample_if = (0..a_arena.nodes.len() as u32)
        .map(anf::NodeId)
        .find(|&id| matches!(a_arena.node(id), anf::AnfNode::If { .. }))
        .unwrap();
    let view = materialize_anf_map(&a_arena, sample_if, &line_index, &shapes);
    assert_eq!(view.map_get(&Value::keyword("op")), Value::keyword("if"));
    let ann = view.map_get(&Value::keyword("ann"));
    let line = ann.map_get(&Value::keyword("line")).as_int().unwrap();
    let col = ann.map_get(&Value::keyword("col")).as_int().unwrap();
    println!(
        "\n2. Lazy bl-ANF Reflection View on {} ({} nodes, {} B/node in arena):",
        reader_bl.display(),
        unit.nodes_emitted,
        std::mem::size_of::<anf::AnfNode>()
    );
    println!(
        "   Materialized ShapeMap for If node #{}: :op={} :ann={{:line {}, :col {}}} (zero map cost during compile!)",
        sample_if.0,
        view.map_get(&Value::keyword("op")),
        line,
        col
    );

    // 3. 100,000 Stackless Actors + Pinned-Generation Live Reload & Retirement
    let mem_before = MemStats::read_self();
    let res = actor::run_actor_live_reload_bench(100_000);
    let mem_after = MemStats::read_self();
    println!("\n3. 100,000 Stackless Actors + Pinned-Generation Live Reload (v1 -> v2):");
    println!(
        "   Actor frame size: {} bytes (vs ~2,600 B BEAM min process / full call/cc stack in Chez)",
        res.actor_struct_bytes
    );
    println!(
        "   Processed {} messages across {} actors in {:.2} ms ({:.2}M msgs/sec)",
        res.total_messages,
        res.actor_count,
        res.elapsed_ms,
        res.msgs_per_sec / 1e6
    );
    println!(
        "   v1 handled={} | v2 handled={} | v1 retired cleanly={} | checksum={} (VERIFIED)",
        res.v1_handled, res.v2_handled, res.v1_retired_cleanly, res.final_checksum
    );
    println!(
        "   RSS delta for 100k actors: {:.2} MB -> {:.2} MB (VmHWM={:.2} MB)",
        mem_before.rss_mb(),
        mem_after.rss_mb(),
        mem_after.hwm_mb()
    );
    Ok(())
}

fn split_index_flag(args: &[String]) -> (Option<PathBuf>, Vec<String>) {
    let mut idx = None;
    let mut rest = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--index" && i + 1 < args.len() {
            idx = Some(PathBuf::from(&args[i + 1]));
            i += 2;
        } else {
            rest.push(args[i].clone());
            i += 1;
        }
    }
    (idx, rest)
}


pub(crate) fn discover_core_bl(explicit: Option<&Path>) -> PathBuf {
    if let Some(p) = explicit {
        if p.is_file() {
            return p.to_path_buf();
        }
    }
    // Old shells can export ENCHANT_CORE_BL pointing into a different SDK.
    if let Some(path) = std::env::var_os("ENCHANT_CORE").map(PathBuf::from).filter(|p| p.is_file()) {
        return path;
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(bin_dir) = exe.parent() {
            let share_core = bin_dir.join("../share/enchant-native/runtime/bootstrap/core.ec");
            if share_core.is_file() {
                return share_core;
            }
        }
    }
    for cand in [
        "runtime/bootstrap/core.ec",
        "../runtime/bootstrap/core.ec",
    ] {
        let pb = PathBuf::from(cand);
        if pb.is_file() {
            return pb;
        }
    }
    let xdg_data = std::env::var("XDG_DATA_HOME")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .map(|h| PathBuf::from(h).join(".local").join("share"))
        });
    if let Some(share_dir) = xdg_data {
        let xdg_core = share_dir.join("enchant-native/runtime/bootstrap/core.ec");
        if xdg_core.is_file() {
            return xdg_core;
        }
    }
    PathBuf::from("runtime/bootstrap/core.ec")
}

pub(crate) fn discover_env_bl(start: &Path) -> Option<PathBuf> {
    tasks::discover_manifest(start)
}

pub(crate) fn apply_env_bl(rt: &mut macro_eval::EvalRuntime, env_bl: &Path) {
    let Ok(bytes) = std::fs::read(env_bl) else { return; };
    let mut ra = reader::ReaderArena::new();
    let Ok(forms) = reader::Reader::read_all(&bytes, &mut ra) else { return; };
    let Some(fid) = forms.first() else { return; };
    let raw_val = macro_eval::EvalRuntime::form_to_value(&bytes, &ra, *fid);
    let base = env_bl.parent().unwrap_or_else(|| Path::new("."));
    // Literal map env.bl is read as data; computed env.bl (e.g. `(let [...] {...})`) is evaluated!
    let val = if !raw_val.map_entries().is_empty() {
        raw_val
    } else {
        let prev_cwd = std::env::current_dir().ok();
        let _ = std::env::set_current_dir(base);
        let env = macro_eval::EnvFrame::default();
        let mut last = value::Value::nil();
        for f in &forms {
            let fv = macro_eval::EvalRuntime::form_to_value(&bytes, &ra, *f);
            if let Ok(r) = rt.eval_val(&fv, &env) {
                last = r;
            }
        }
        if let Some(d) = prev_cwd {
            let _ = std::env::set_current_dir(d);
        }
        last
    };
    let paths_val = val.map_get(&value::Value::keyword("paths"));
    if let Some(h) = paths_val.as_heap() {
        if let value::HeapPayload::Vec(xs) = &h.payload {
            for item in xs.iter().rev() {
                let s = host_ec::value_to_string_loose(item);
                if !s.is_empty() {
                    let expanded = if s.starts_with("~/") {
                        let home = std::env::var("HOME").unwrap_or_default();
                        PathBuf::from(home).join(&s[2..])
                    } else if Path::new(&s).is_absolute() {
                        PathBuf::from(&s)
                    } else {
                        base.join(&s)
                    };
                    rt.add_load_path(expanded);
                }
            }
        }
    }
    // Support `:source/imports` bundle manifests ({:format "enchant.source-bundle/1" :sources {"ns" "rel.bl"}})
    let imports_val = val.map_get(&value::Value::keyword("source/imports"));
    for (_imp_key, spec) in imports_val.map_entries() {
        let file_v = spec.map_get(&value::Value::keyword("file"));
        if file_v.is_nil() { continue; }
        let rel = host_ec::value_to_string_loose(&file_v);
        let bundle_path = if Path::new(&rel).is_absolute() {
            PathBuf::from(&rel)
        } else {
            base.join(&rel)
        };
        if let Ok(b_bytes) = std::fs::read(&bundle_path) {
            let mut bra = reader::ReaderArena::new();
            if let Ok(b_forms) = reader::Reader::read_all(&b_bytes, &mut bra) {
                if let Some(bfid) = b_forms.first() {
                    let bmap = macro_eval::EvalRuntime::form_to_value(&b_bytes, &bra, *bfid);
                    let bdir = bundle_path.parent().unwrap_or(base);
                    let sources = bmap.map_get(&value::Value::keyword("sources"));
                    for (ns_k, src_rel_v) in sources.map_entries() {
                        let ns_name = host_ec::value_to_string_loose(&ns_k);
                        let src_rel = host_ec::value_to_string_loose(&src_rel_v);
                        if !ns_name.is_empty() && !src_rel.is_empty() {
                            rt.add_ns_path(ns_name, bdir.join(src_rel));
                        }
                    }
                }
            }
        }
    }
    // Support `:auth/realms` + `:auth/imports` (local transport)
    let realms_val = val.map_get(&value::Value::keyword("auth/realms"));
    let auth_imports_val = val.map_get(&value::Value::keyword("auth/imports"));
    for (local_ns_v, spec) in auth_imports_val.map_entries() {
        let local_ns = host_ec::value_to_string_loose(&local_ns_v);
        let from_k = spec.map_get(&value::Value::keyword("from"));
        let target_ns_v = spec.map_get(&value::Value::keyword("namespace"));
        let target_ns = host_ec::value_to_string_loose(&target_ns_v);
        if local_ns.is_empty() || target_ns.is_empty() { continue; }
        let realm_spec = realms_val.map_get(&from_k);
        let root_v = realm_spec.map_get(&value::Value::keyword("root"));
        if !root_v.is_nil() {
            let rpath = PathBuf::from(host_ec::value_to_string_loose(&root_v));
            rt.add_load_path(rpath.join("src"));
            rt.add_load_path(rpath);
        }
        let only_v = spec.map_get(&value::Value::keyword("only"));
        let only_vec: Option<Vec<String>> = if let Some(h) = only_v.as_heap() {
            if let value::HeapPayload::Vec(xs) = &h.payload {
                Some(xs.iter().map(host_ec::value_to_string_loose).collect())
            } else {
                None
            }
        } else {
            None
        };
        let _ = rt.bind_auth_import(&local_ns, &target_ns, only_vec.as_deref());
    }
    let env_val = val.map_get(&value::Value::keyword("env"));
    for (k, v) in env_val.map_entries() {
        let ks = host_ec::value_to_string_loose(&k);
        if !ks.is_empty() && std::env::var_os(&ks).is_none() && !v.is_nil() {
            std::env::set_var(&ks, host_ec::value_to_string_loose(&v));
        }
    }
    tasks::apply_aliases_and_deps(rt, env_bl, &[]);
}

fn cmd_run_source(
    script: &Path,
    extra_paths: &[PathBuf],
    extra_aliases: &[String],
    core_override: Option<&Path>,
    script_args: Vec<String>,
) -> Result<(), String> {
    host_ec::set_script_argv(script_args);
    host_ec::set_process_program(script);
    let core_p = discover_core_bl(core_override);
    let mut rt = macro_eval::EvalRuntime::new(false);
    if let Some(priv_dir) = core_p.parent().and_then(|p| p.parent()) {
        rt.add_builtin_paths(priv_dir, true);
    }
    rt.boot_standard_env(&core_p)?;
    let env_bl_found = std::env::current_dir()
        .ok()
        .and_then(|cwd| discover_env_bl(&cwd))
        .or_else(|| {
            let abs = if script.is_absolute() {
                script.to_path_buf()
            } else {
                std::env::current_dir().map(|c| c.join(script)).unwrap_or_else(|_| script.to_path_buf())
            };
            abs.parent().and_then(discover_env_bl)
        });
    if let Some(eb) = env_bl_found {
        apply_env_bl(&mut rt, &eb);
        if !extra_aliases.is_empty() {
            tasks::apply_aliases_and_deps(&mut rt, &eb, extra_aliases);
        }
    }
    if let Some(sp) = script.parent() {
        if !sp.as_os_str().is_empty() {
            rt.add_load_path(sp.to_path_buf());
        }
    }
    for p in extra_paths.iter().rev() {
        rt.add_load_path(p.clone());
    }
    eval_script(&mut rt, script)
}

// Native rationale: commands that own credentials or reviewed writes must
// boot from the installation before project aliases or load paths are applied.
fn cmd_builtin(core: &Path, args: &[String], entry: &str) -> Result<(), String> {
    let priv_dir = core.parent().and_then(Path::parent)
        .ok_or_else(|| format!("missing runtime directory for {}", core.display()))?;
    let script = priv_dir.join("../packages").join(entry);
    if !script.is_file() {
        return Err(format!("missing built-in entry point {}", script.display()));
    }
    host_ec::set_script_argv(args.to_vec());
    host_ec::set_process_program(&script);
    let mut rt = macro_eval::EvalRuntime::new(false);
    rt.world.write().unwrap().load_paths.clear();
    rt.add_builtin_paths(priv_dir, true);
    rt.add_load_path(priv_dir.join("bootstrap"));
    rt.boot_standard_env(core)?;
    eval_script(&mut rt, &script)
}

fn eval_script(rt: &mut macro_eval::EvalRuntime, script: &Path) -> Result<(), String> {
    let src = literate::load_source_bytes(script)?;
    let mut ra = reader::ReaderArena::new();
    let forms = reader::Reader::read_all(&src, &mut ra)
        .map_err(|e| format!("{}: {}", script.display(), e.msg))?;
    let env = macro_eval::EnvFrame::default();
    for fid in &forms {
        let v = rt.form_to_value_rt(&src, &ra, *fid)?;
        let _ = rt.eval_val(&v, &env)?;
    }
    Ok(())
}

fn default_or_arg<'a>(args: &'a [String], idx: usize, default: &'a str) -> &'a str {
    args.get(idx).map(|s| s.as_str()).unwrap_or(default)
}

fn cmd_bench(cli_name: &str, args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        let _ = cli::print_command_help(cli_name, "bench");
        return Ok(());
    }
    match args[0].as_str() {
        "reader" => cmd_bench_reader(Path::new(default_or_arg(args, 1, "packages/compiler/lib/reader.ec"))),
        "corpus" => cmd_bench_corpus(Path::new(default_or_arg(args, 1, "runtime"))),
        "kernels" => {
            let k = args.get(1).ok_or_else(|| {
                format!("usage: {} bench kernels <kernels.bl> <packages/compiler/src/compiler.ec>", cli_name)
            })?;
            let c = args.get(2).ok_or_else(|| {
                format!("usage: {} bench kernels <kernels.bl> <packages/compiler/src/compiler.ec>", cli_name)
            })?;
            cmd_bench_kernels(Path::new(k), Path::new(c))
        }
        "memory" => cmd_bench_memory(Path::new(default_or_arg(args, 1, "packages/compiler/lib/reader.ec"))),
        other => Err(format!(
            "unknown bench subcommand '{}' (available: reader, corpus, kernels, memory)\n\nRun '{} bench --help' for details.",
            other, cli_name
        )),
    }
}

fn cmd_dev(cli_name: &str, args: &[String], core_override: Option<&Path>) -> Result<(), String> {
    if args.is_empty() {
        let _ = cli::print_command_help(cli_name, "dev");
        return Ok(());
    }
    match args[0].as_str() {
        "boot-core" => {
            let p = args
                .get(1)
                .map(PathBuf::from)
                .unwrap_or_else(|| discover_core_bl(core_override));
            boot_rt::cmd_boot_core(&p)
        }
        "build-image" => {
            let out = args
                .get(1)
                .ok_or_else(|| format!("usage: {} dev build-image <out.ecimg>", cli_name))?;
            cmd_build_image(Path::new(out))
        }
        "horizons" => horizons::run_all_horizons(Path::new(default_or_arg(args, 1, "."))),
        "track3a" => track3a::cmd_track3a(Path::new(".")),
        "track3b" => aot_cmp::cmd_track3b(Path::new(".")),
        "track4" => track4::cmd_track4(Path::new(".")),
        "track6" => {
            let no_gpu = args[1..].iter().any(|a| a == "--no-gpu");
            dispatch::cmd_track6(Path::new("."), no_gpu)
        }
        other => Err(format!(
            "unknown dev subcommand '{}' (available: boot-core, build-image, horizons, track3a, track3b, track4, track6)\n\nRun '{} dev --help' for details.",
            other, cli_name
        )),
    }
}

fn cmd_image_group(cli_name: &str, args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        let _ = cli::print_command_help(cli_name, "image");
        return Ok(());
    }
    match args[0].as_str() {
        "build" => cmd_build_ecimg(&args[1..]),
        "run" => cmd_run_ecimg(&args[1..]),
        "exec" => cmd_exec_ecimg(&args[1..]),
        _ => cmd_build_ecimg(args),
    }
}

fn with_global_json(args: &[String], global_json: bool) -> Vec<String> {
    if !global_json || cli::has_json_flag(args) {
        return args.to_vec();
    }
    let mut out = Vec::with_capacity(args.len() + 1);
    out.push("--json".to_string());
    out.extend_from_slice(args);
    out
}

struct IntelFlags {
    idx_p: Option<PathBuf>,
    pure_only: bool,
    include_private: bool,
    ns_prefix: Option<String>,
    json_mode: bool,
    top_k: usize,
    rest: Vec<String>,
}

fn parse_intel_flags(args: &[String], default_k: usize) -> IntelFlags {
    let (idx_p, filtered) = split_index_flag(args);
    let mut pure_only = false;
    let mut include_private = false;
    let mut ns_prefix = None;
    let mut json_mode = false;
    let mut top_k = default_k;
    let mut rest = Vec::new();
    let mut i = 0;
    let is_modules = filtered.first().map(|s| s.as_str()) == Some("modules");
    while i < filtered.len() {
        match filtered[i].as_str() {
            "--pure" => {
                pure_only = true;
                i += 1;
            }
            "--all" if !is_modules => {
                include_private = true;
                i += 1;
            }
            "--ns" if i + 1 < filtered.len() => {
                ns_prefix = Some(filtered[i + 1].clone());
                i += 2;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "-k" | "--top-k" if i + 1 < filtered.len() => {
                top_k = filtered[i + 1].parse().unwrap_or(default_k);
                i += 2;
            }
            _ => {
                rest.push(filtered[i].clone());
                i += 1;
            }
        }
    }
    IntelFlags {
        idx_p,
        pure_only,
        include_private,
        ns_prefix,
        json_mode,
        top_k,
        rest,
    }
}

pub(crate) const STANDALONE_MAGIC: &[u8; 8] = b"ECSTND01";

/// If the running binary has an appended standalone `.ecimg` trailer (`ECSTND01`),
/// load and invoke its entry function directly in ~0.2ms and exit.
fn try_run_embedded_standalone(raw_args: &[String]) {
    // Fast path: skip `/proc/self/exe` open+seek+read (~0.3ms) when invoked as the
    // standard `enchant-native` / `ec` CLI binary rather than a standalone executable.
    if env::var_os("ENCHANT_CLI_NAME").is_some() {
        return;
    }
    if let Some(a0) = raw_args.first() {
        if let Some(base) = Path::new(a0).file_name().and_then(|s| s.to_str()) {
            if base == "enchant-native" || base == "ec" {
                return;
            }
        }
    }
    use std::io::{Read, Seek, SeekFrom};
    let Ok(exe) = env::current_exe() else { return };
    let Ok(mut f) = fs::File::open(&exe) else { return };
    let Ok(file_len) = f.metadata().map(|m| m.len()) else { return };
    if file_len < 20 {
        return;
    }
    if f.seek(SeekFrom::End(-20)).is_err() {
        return;
    }
    let mut tail = [0u8; 20];
    if f.read_exact(&mut tail).is_err() {
        return;
    }
    if &tail[12..20] != STANDALONE_MAGIC {
        return;
    }
    let entry_len = u32::from_le_bytes([tail[0], tail[1], tail[2], tail[3]]) as u64;
    let img_len = u64::from_le_bytes([
        tail[4], tail[5], tail[6], tail[7], tail[8], tail[9], tail[10], tail[11],
    ]);
    let total_payload = img_len.saturating_add(entry_len).saturating_add(20);
    if total_payload > file_len || entry_len == 0 || entry_len > 1024 {
        return;
    }
    let img_start = file_len - total_payload;
    if f.seek(SeekFrom::Start(img_start)).is_err() {
        return;
    }
    #[cfg(target_os = "linux")]
    let rt = {
        use std::os::unix::io::AsRawFd;
        unsafe extern "C" {
            fn mmap(addr: *mut core::ffi::c_void, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut core::ffi::c_void;
            fn munmap(addr: *mut core::ffi::c_void, len: usize) -> i32;
        }
        const PROT_READ: i32 = 1;
        const MAP_PRIVATE: i32 = 2;
        let ptr = unsafe { mmap(std::ptr::null_mut(), file_len as usize, PROT_READ, MAP_PRIVATE, f.as_raw_fd(), 0) };
        if !ptr.is_null() && ptr as isize != -1 {
            let full = unsafe { std::slice::from_raw_parts(ptr as *const u8, file_len as usize) };
            let start = img_start as usize;
            let img_bytes = &full[start..start + img_len as usize];
            let entry_bytes = &full[start + img_len as usize..start + img_len as usize + entry_len as usize];
            let entry_sym_owned = match std::str::from_utf8(entry_bytes) {
                Ok(s) => s.to_string(),
                Err(_) => {
                    unsafe { munmap(ptr, file_len as usize); }
                    return;
                }
            };
            host_ec::set_script_argv(raw_args.get(1..).unwrap_or(&[]).to_vec());
            let loaded = match ecimg::load_ecimg(img_bytes) {
                Ok(r) => r,
                Err(e) => {
                    unsafe { munmap(ptr, file_len as usize); }
                    eprintln!("standalone image load error: {}", e);
                    std::process::exit(1);
                }
            };
            unsafe { munmap(ptr, file_len as usize); }
            (loaded, entry_sym_owned)
        } else {
            let mut payload = vec![0u8; (img_len + entry_len) as usize];
            if f.read_exact(&mut payload).is_err() { return; }
            let (img_bytes, entry_bytes) = payload.split_at(img_len as usize);
            let entry_sym_owned = match std::str::from_utf8(entry_bytes) {
                Ok(s) => s.to_string(),
                Err(_) => return,
            };
            host_ec::set_script_argv(raw_args.get(1..).unwrap_or(&[]).to_vec());
            let loaded = match ecimg::load_ecimg(img_bytes) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("standalone image load error: {}", e);
                    std::process::exit(1);
                }
            };
            (loaded, entry_sym_owned)
        }
    };
    #[cfg(not(target_os = "linux"))]
    let rt = {
        let mut payload = vec![0u8; (img_len + entry_len) as usize];
        if f.read_exact(&mut payload).is_err() { return; }
        let (img_bytes, entry_bytes) = payload.split_at(img_len as usize);
        let entry_sym_owned = match std::str::from_utf8(entry_bytes) {
            Ok(s) => s.to_string(),
            Err(_) => return,
        };
        host_ec::set_script_argv(raw_args.get(1..).unwrap_or(&[]).to_vec());
        let loaded = match ecimg::load_ecimg(img_bytes) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("standalone image load error: {}", e);
                std::process::exit(1);
            }
        };
        (loaded, entry_sym_owned)
    };
    let entry_sym = rt.1.as_str();
    let mut rt = rt.0;
    let pj = ec_vm::pre_jit_loaded_world(&mut rt);
    if std::env::var_os("EC_PREJIT_STATS").is_some() {
        eprintln!("[ec pre-jit] compiled={} arities | code={} B | time={} us", pj.compiled_arities, pj.total_code_bytes, pj.compile_us);
    }
    let entry_fn = match rt.resolve_symbol(value::intern_atom(entry_sym)) {
        Some(v) => v,
        None => {
            eprintln!("standalone entry symbol '{}' not found", entry_sym);
            std::process::exit(1);
        }
    };
    if let Err(e) = rt.apply_value(&entry_fn, &[]) {
        eprintln!("error: {}", e);
        std::process::exit(1);
    }
    std::process::exit(0);
}

fn emit_cli_error(msg: &str, json_mode: bool, exit_code: i32) -> ! {
    if json_mode {
        eprintln!(
            "{{\"ok\":false,\"error\":\"{}\",\"exit_code\":{}}}",
            cli::json_escape(msg),
            exit_code
        );
    } else {
        eprintln!("error: {}", msg);
    }
    std::process::exit(exit_code);
}

fn main() {
    let _ = host_ec::MCP_SERVICE.set(daemon::dispatch_mcp_builtin);
    os_ec::early_block_signals();
    host_ec::init_allocator_tuning();
    #[cfg(unix)]
    unsafe {
        extern "C" { fn signal(sig: i32, handler: usize) -> usize; }
        signal(13, 0); // SIGPIPE -> SIG_DFL for clean piping to head/grep
    }
    let raw_args: Vec<String> = env::args().collect();
    try_run_embedded_standalone(&raw_args);
    let cli_name = cli::detect_cli_name(raw_args.first().map(|s| s.as_str()).unwrap_or("ec"));

    let mut extra_paths: Vec<PathBuf> = Vec::new();
    let mut extra_aliases: Vec<String> = Vec::new();
    let mut core_override: Option<PathBuf> = None;
    let mut global_json = false;
    let mut want_help = false;
    let mut want_version = false;

    let mut args: Vec<String> = vec![raw_args[0].clone()];
    let mut idx = 1usize;
    let mut after_sep = false;
    while idx < raw_args.len() {
        let a = &raw_args[idx];
        if !after_sep && a == "--" {
            after_sep = true;
            args.push(a.clone());
            idx += 1;
            continue;
        }
        if !after_sep && args.len() == 1 {
            if a == "--cold" || a == "--share-vm" {
                idx += 1;
                continue;
            }
            if a == "-h" || a == "--help" {
                want_help = true;
                idx += 1;
                continue;
            }
            if a == "-V" || a == "--version" {
                want_version = true;
                idx += 1;
                continue;
            }
            if a == "--json" {
                global_json = true;
                idx += 1;
                continue;
            }
            if a == "-p" || a == "--path" {
                if idx + 1 >= raw_args.len() {
                    emit_cli_error(&format!("usage: {} requires a directory path", a), global_json, 2);
                }
                extra_paths.push(PathBuf::from(&raw_args[idx + 1]));
                idx += 2;
                continue;
            }
            if let Some(rest) = a.strip_prefix("-A") {
                if !rest.is_empty() {
                    extra_aliases.extend(tasks::parse_alias_spec_arg(rest));
                    idx += 1;
                    continue;
                } else {
                    if idx + 1 >= raw_args.len() {
                        emit_cli_error("usage: -A requires an alias name (e.g. -A:dev)", global_json, 2);
                    }
                    extra_aliases.extend(tasks::parse_alias_spec_arg(&raw_args[idx + 1]));
                    idx += 2;
                    continue;
                }
            }
            if a == "--alias" {
                if idx + 1 >= raw_args.len() {
                    emit_cli_error("usage: --alias requires an alias name", global_json, 2);
                }
                extra_aliases.extend(tasks::parse_alias_spec_arg(&raw_args[idx + 1]));
                idx += 2;
                continue;
            }
            if a == "--core" {
                if idx + 1 >= raw_args.len() {
                    emit_cli_error("usage: --core requires a file path", global_json, 2);
                }
                core_override = Some(PathBuf::from(&raw_args[idx + 1]));
                idx += 2;
                continue;
            }
        }
        args.push(a.clone());
        idx += 1;
    }

    if want_version {
        let j = global_json || cli::has_json_flag(&args[1..]);
        cli::print_version(&cli_name, j);
        install::maybe_notify_update(&cli_name);
        return;
    }

    // Bare invocation (`ec`), `ec --help`, `ec -h`, `ec --help --json`, `ec --help <cmd>`
    if args.len() < 2 || want_help {
        let target = args.get(1).map(|s| s.as_str()).filter(|s| !s.starts_with('-'));
        let j = global_json || cli::has_json_flag(&args[1..]);
        let r = if j {
            cli::print_help_json(&cli_name, target)
        } else if let Some(cmd) = target {
            cli::print_command_help(&cli_name, cmd)
        } else {
            cli::print_root_help(&cli_name);
            Ok(())
        };
        if let Err(e) = r {
            emit_cli_error(&e, j, 2);
        }
        install::maybe_notify_update(&cli_name);
        return;
    }

    let cmd = args[1].as_str();
    let raw_sub_args = &args[2..];

    if cmd == "help" {
        if raw_sub_args.iter().any(|a| a == "--man") {
            print!("{}", cli::render_man_page(&cli_name));
            return;
        }
        let j = global_json || cli::has_json_flag(raw_sub_args);
        let target = raw_sub_args
            .iter()
            .find(|a| !a.starts_with('-'))
            .map(|s| s.as_str());
        let r = if j {
            cli::print_help_json(&cli_name, target)
        } else if let Some(t) = target {
            cli::print_command_help(&cli_name, t)
        } else {
            cli::print_root_help(&cli_name);
            Ok(())
        };
        if let Err(e) = r {
            emit_cli_error(&e, j, 2);
        }
        install::maybe_notify_update(&cli_name);
        return;
    }

    if cmd == "version" {
        let j = global_json || cli::has_json_flag(raw_sub_args);
        cli::print_version(&cli_name, j);
        install::maybe_notify_update(&cli_name);
        return;
    }

    // A shebang passes the script path as the command. Keep bare command and
    // task names unambiguous, but allow extensionless paths such as ./hello.
    let script = Path::new(cmd);
    let implicit_script = !cmd.starts_with('-')
        && (literate::is_source_file(script) || cmd.contains(std::path::is_separator))
        && script.is_file();

    // Per-command `--help` / `-h` (respecting `--` passthrough!)
    if !implicit_script && cli::has_help_flag(raw_sub_args) {
        let j = global_json || cli::has_json_flag(raw_sub_args);
        let r = if j {
            cli::print_help_json(&cli_name, Some(cmd))
        } else {
            cli::print_command_help(&cli_name, cmd)
        };
        if let Err(e) = r {
            emit_cli_error(&e, j, 2);
        }
        return;
    }

    if !extra_aliases.is_empty() {
        if let Some(mpath) = std::env::current_dir().ok().and_then(|d| tasks::discover_manifest(&d)) {
            if let Ok(m) = tasks::load_manifest(&mpath) {
                let (apaths, aenv) = tasks::resolve_manifest_paths_and_env(&m, &extra_aliases);
                for p in apaths {
                    if !extra_paths.contains(&p) {
                        extra_paths.push(p);
                    }
                }
                for (k, v) in aenv {
                    if std::env::var_os(&k).is_none() {
                        std::env::set_var(&k, &v);
                    }
                }
            }
        }
    }

    let sub_args = with_global_json(raw_sub_args, global_json);
    let any_json = global_json || (!implicit_script && cli::has_json_flag(raw_sub_args));
    let mut is_usage_err = false;
    if matches!(cmd, "eval" | "repl" | "test" | "build" | "build-image" | "gate")
        || (cmd == "task" && raw_sub_args.first().is_some_and(|s| s != "list"))
        || (cmd == "realm" && raw_sub_args.first().is_some_and(|s| s == "serve"))
    {
        source_tools::upgrade::preflight(None, any_json);
    }

    let res = match cmd {
        _ if implicit_script => {
            source_tools::upgrade::preflight(Some(script), global_json);
            cmd_run_source(script, &extra_paths, &extra_aliases, core_override.as_deref(), raw_sub_args.to_vec())
        }
        "run" => {
            let mut script_paths = extra_paths.clone();
            let mut img_opt: Option<PathBuf> = None;
            let mut target: Option<String> = None;
            let mut script_args: Vec<String> = Vec::new();
            let mut i = 0usize;
            let mut passthrough = false;
            while i < raw_sub_args.len() {
                if passthrough {
                    script_args.push(raw_sub_args[i].clone());
                    i += 1;
                } else if raw_sub_args[i] == "--" {
                    passthrough = true;
                    i += 1;
                } else if raw_sub_args[i] == "--image" && i + 1 < raw_sub_args.len() {
                    img_opt = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if (raw_sub_args[i] == "-p" || raw_sub_args[i] == "--path") && i + 1 < raw_sub_args.len() {
                    script_paths.push(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--core" && i + 1 < raw_sub_args.len() {
                    core_override = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--cold" || raw_sub_args[i] == "--no-dev" {
                    i += 1;
                } else if raw_sub_args[i] == "--root" && i + 1 < raw_sub_args.len() {
                    let _ = std::env::set_current_dir(&raw_sub_args[i + 1]);
                    i += 2;
                } else if target.is_none() {
                    target = Some(raw_sub_args[i].clone());
                    i += 1;
                } else {
                    script_args.push(raw_sub_args[i].clone());
                    i += 1;
                }
            }
            match (img_opt, target) {
                (Some(img), Some(tgt)) => cmd_run(Some(&img), &tgt),
                (None, Some(tgt)) => {
                    let tp = Path::new(&tgt);
                    source_tools::upgrade::preflight(Some(tp), any_json);
                    if tp.is_file()
                        && (tgt.ends_with(".bl")
                            || tgt.ends_with(".ec")
                            || tgt.ends_with(".bl.org")
                            || tgt.ends_with(".ec.org")
                            || tgt.ends_with(".bl.md"))
                    {
                        cmd_run_source(tp, &script_paths, &extra_aliases, core_override.as_deref(), script_args)
                    } else {
                        cmd_run(None, &tgt)
                    }
                }
                _ => {
                    is_usage_err = true;
                    Err(format!("usage: {} run [OPTIONS] <file|expr> [-- args...]", cli_name))
                }
            }
        }
        "eval" => {
            let mut explicit_core: Option<PathBuf> = core_override.clone();
            let mut img_p: Option<PathBuf> = None;
            let mut expr_parts = Vec::new();
            let mut eval_usage_err: Option<String> = None;
            let mut i = 0;
            while i < raw_sub_args.len() {
                if raw_sub_args[i] == "--json" {
                    eval_usage_err = Some(format!("usage: --json is not supported on '{} eval'", cli_name));
                    break;
                } else if raw_sub_args[i] == "--core" {
                    if i + 1 >= raw_sub_args.len() {
                        eval_usage_err = Some(format!("usage: {} eval: --core requires a file path", cli_name));
                        break;
                    }
                    explicit_core = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--image" {
                    if i + 1 >= raw_sub_args.len() {
                        eval_usage_err = Some(format!("usage: {} eval: --image requires a file path", cli_name));
                        break;
                    }
                    img_p = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else {
                    expr_parts.push(raw_sub_args[i].clone());
                    i += 1;
                }
            }
            if let Some(err) = eval_usage_err {
                is_usage_err = true;
                Err(err)
            } else if expr_parts.is_empty() {
                is_usage_err = true;
                Err(format!("usage: {} eval [--core <core.ec>] [--image <.ecimg>] <expr>", cli_name))
            } else {
                let resolved_core = discover_core_bl(explicit_core.as_deref());
                track4::cmd_eval(&expr_parts.join(" "), &resolved_core, img_p.as_deref())
            }
        }
        "repl" => {
            let core_p = discover_core_bl(core_override.as_deref());
            let is_socket = raw_sub_args.iter().any(|a| a == "--socket");
            if !is_socket {
                install::maybe_notify_update(&cli_name);
            }
            let use_classic = raw_sub_args.iter().any(|a| {
                matches!(a.as_str(), "--classic" | "--socket" | "--image" | "--init" | "-i")
            });
            let has_smart = Path::new("packages/dev/src/repl/terminal.ec").is_file()
                || core_p
                    .parent()
                    .and_then(|p| p.parent())
                    .map(|p| p.join("../packages/dev/src/repl/terminal.ec").is_file())
                    .unwrap_or(false);
            if !use_classic && has_smart {
                daemon::run_pure_enchant_entry(
                    Path::new("."),
                    &core_p,
                    &extra_paths,
                    "(require [dev.repl.terminal :as term]) (term/run-repl! \".\")",
                )
            } else {
                repl::cmd_repl(raw_sub_args, &extra_paths, &core_p)
            }
        }
        "socket-repl" => {
            let core_p = discover_core_bl(core_override.as_deref());
            repl::cmd_socket_repl(raw_sub_args, &extra_paths, &core_p)
        }
        "nrepl-server" | "nrepl" => {
            let core_p = discover_core_bl(core_override.as_deref());
            repl::cmd_nrepl_server(raw_sub_args, &extra_paths, &core_p)
        }
        "tasks" => tasks::cmd_tasks(&sub_args),
        "task" if raw_sub_args.first().is_some_and(|arg| arg == "list") =>
            tasks::cmd_tasks(&with_global_json(&raw_sub_args[1..], global_json)),
        "task" => {
            let core_p = discover_core_bl(core_override.as_deref());
            let task_args = if raw_sub_args.len() > 1 && raw_sub_args[0] == "run" {
                with_global_json(&raw_sub_args[1..], global_json)
            } else { sub_args };
            tasks::cmd_task(&task_args, &extra_aliases, &extra_paths, &core_p)
        }
        "test" => {
            let core_p = discover_core_bl(core_override.as_deref());
            dev_commands::cmd_test(&sub_args, &core_p)
        }
        "serve" => {
            let mut script_paths = extra_paths.clone();
            let mut target: Option<String> = None;
            let mut script_args: Vec<String> = Vec::new();
            let mut i = 0usize;
            let mut passthrough = false;
            while i < raw_sub_args.len() {
                if passthrough {
                    script_args.push(raw_sub_args[i].clone());
                    i += 1;
                } else if raw_sub_args[i] == "--" {
                    passthrough = true;
                    i += 1;
                } else if (raw_sub_args[i] == "-p" || raw_sub_args[i] == "--path") && i + 1 < raw_sub_args.len() {
                    script_paths.push(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--port" && i + 1 < raw_sub_args.len() {
                    std::env::set_var("PORT", &raw_sub_args[i + 1]);
                    i += 2;
                } else if raw_sub_args[i] == "--core" && i + 1 < raw_sub_args.len() {
                    core_override = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--cold" {
                    i += 1;
                } else if target.is_none() {
                    target = Some(raw_sub_args[i].clone());
                    i += 1;
                } else {
                    script_args.push(raw_sub_args[i].clone());
                    i += 1;
                }
            }
            if let Some(tgt) = target {
                cmd_run_source(Path::new(&tgt), &script_paths, &extra_aliases, core_override.as_deref(), script_args)
                    .map(|()| web_ec::wait_while_servers_active())
            } else {
                is_usage_err = true;
                Err(format!("usage: {} serve [--port N] [-p <dir>]... <app.ec|app.bl> [-- args...]", cli_name))
            }
        }
        "memory" | "mem" => mem_cli::run(&sub_args, &discover_core_bl(core_override.as_deref()), &extra_paths),
        "watch" => {
            let core_p = discover_core_bl(core_override.as_deref());
            dev_commands::cmd_watch(raw_sub_args, Path::new("."), &core_p)
        }
        "probe" => {
            let core_p = discover_core_bl(core_override.as_deref());
            dev_commands::cmd_probe(&sub_args, &core_p)
        }
        "check" => {
            if sub_args.iter().all(|a| a.starts_with('-')) {
                is_usage_err = true;
                Err(format!("usage: {} check [--json] <paths...>", cli_name))
            } else {
                tools::cmd_check(&sub_args)
            }
        }
        "lint" => {
            if sub_args.iter().all(|a| a.starts_with('-')) {
                is_usage_err = true;
                Err(format!("usage: {} lint [--json] <paths...>", cli_name))
            } else {
                tools::cmd_lint(&sub_args)
            }
        }
        // Native rationale: refresh the same native call index used by ask
        // and bootstrap the Enchant checker with the current project's paths.
        "prove" => {
            let core = discover_core_bl(core_override.as_deref());
            let root = core.ancestors().nth(3).unwrap_or(Path::new("."));
            let entry = root.join("packages/dev/src/verify/internal/main.ec");
            let index = Path::new(".enchant-cache/prove.ecidx");
            let fixtures = env::var_os("ENCHANT_PROOF_FIXTURES")
                .map(PathBuf::from)
                .filter(|p| p.is_dir())
                .or_else(|| {
                    let packaged = root.join("packages/logic/assets/lean");
                    packaged.is_dir().then_some(packaged)
                })
                .or_else(|| {
                    let repo = root.join("tests/fixtures/lean");
                    repo.is_dir().then_some(repo)
                })
                .or_else(|| {
                    let cwd = PathBuf::from("tests/fixtures/lean");
                    cwd.is_dir().then_some(cwd)
                })
                .unwrap_or_else(|| root.join("packages/logic/assets/lean"));
            let mut argv = vec![fixtures.display().to_string()];
            match ecidx::load_or_update(index, &[".".to_owned()], Path::new("."), true) {
                Ok(_) => argv.push(index.display().to_string()),
                Err(e) => { eprintln!("Caller index unavailable: {e}"); argv.push(String::new()); }
            }
            argv.extend_from_slice(&sub_args);
            cmd_run_source(&entry, &extra_paths, &extra_aliases, core_override.as_deref(), argv)
        }
        "verify" => analysis::verify::cmd_verify(&sub_args),
        "smell" if sub_args.iter().any(|s| matches!(s.as_str(), "--fix" | "--undo")) => {
            let args: Vec<_> = sub_args.iter().filter(|s| *s != "--fix").cloned().collect();
            match source_tools::change("smell", &args) {
                Ok(true) => std::process::exit(1),
                Ok(false) => Ok(()),
                Err(e) => { is_usage_err = true; Err(e) }
            }
        }
        "smell" => {
            let report = architecture::run(&sub_args)
                .unwrap_or_else(|e| emit_cli_error(&e, any_json, 2));
            println!("{}", report.text);
            if !report.ok { std::process::exit(1); }
            Ok(())
        }
        "gate" => {
            let core_p = discover_core_bl(core_override.as_deref());
            dev_commands::cmd_gate(&sub_args, Path::new("."), &core_p)
        }
        "nix" => {
            let core = discover_core_bl(core_override.as_deref());
            let entry = core.ancestors().nth(3).unwrap_or(Path::new("."))
                .join("packages/dev/src/build/nix/cli.ec");
            cmd_run_source(&entry, &extra_paths, &extra_aliases, core_override.as_deref(), sub_args.to_vec())
        }
        "fix" | "migrate" => match source_tools::change(cmd, &sub_args) {
            Ok(true) => std::process::exit(1),
            Ok(false) => Ok(()),
            Err(e) => { is_usage_err = true; Err(e) }
        },
        "ask" => {
            let f = parse_intel_flags(&sub_args, 8);
            if f.rest.is_empty() {
                is_usage_err = true;
                Err(format!(
                    "usage: {} ask [--index <.ecidx>] [--ns <prefix>] [--pure] [--all] [-k N] [--json] <question | modules|doc|callers|impact|reachable|symbols|dead-code> [target] [paths...]",
                    cli_name
                ))
            } else {
                let q = f.rest[0].as_str();
                if matches!(q, "modules" | "doc") {
                    source_tools::discover(q, &f.rest[1..], f.json_mode)
                } else if matches!(q, "callers" | "impact" | "reachable" | "symbols" | "dead-code") {
                    let needs_target = matches!(q, "callers" | "impact" | "reachable");
                    if needs_target && f.rest.len() < 2 {
                        is_usage_err = true;
                        Err(format!("usage: {} ask {} <target> [paths...]", cli_name, q))
                    } else {
                        let (tgt, rest) = if needs_target {
                            (Some(f.rest[1].as_str()), &f.rest[2..])
                        } else {
                            (None, &f.rest[1..])
                        };
                        tools::cmd_ask(q, tgt, rest, Path::new("."), f.idx_p.as_deref(), f.json_mode)
                    }
                } else {
                    tools::cmd_search(
                        q,
                        &f.rest[1..],
                        Path::new("."),
                        f.pure_only,
                        f.include_private,
                        f.ns_prefix.as_deref(),
                        f.top_k,
                        f.idx_p.as_deref(),
                        f.json_mode,
                    )
                }
            }
        }
        "search" => {
            let f = parse_intel_flags(&sub_args, 8);
            if f.rest.is_empty() {
                is_usage_err = true;
                Err(format!("usage: {} search [--index <.ecidx>] [--ns <prefix>] [--pure] [--all] [-k N] [--json] <query> [paths...]", cli_name))
            } else {
                tools::cmd_search(
                    &f.rest[0],
                    &f.rest[1..],
                    Path::new("."),
                    f.pure_only,
                    f.include_private,
                    f.ns_prefix.as_deref(),
                    f.top_k,
                    f.idx_p.as_deref(),
                    f.json_mode,
                )
            }
        }
        "similar" => {
            let f = parse_intel_flags(&sub_args, 8);
            if f.rest.is_empty() {
                is_usage_err = true;
                Err(format!("usage: {} similar [--index <.ecidx>] [-k N] [--json] <fn> [paths...]", cli_name))
            } else {
                tools::cmd_similar(&f.rest[0], &f.rest[1..], Path::new("."), f.top_k, f.idx_p.as_deref(), f.json_mode)
            }
        }
        "clones" => {
            let f = parse_intel_flags(&sub_args, 12);
            tools::cmd_clones(&f.rest, Path::new("."), f.top_k, f.idx_p.as_deref(), f.json_mode)
        }
        "index" => ecidx::cmd_index(&sub_args, Path::new(".")),
        "overlap" | "radar" => ecidx::cmd_radar(&sub_args, Path::new(".")),
        "drift" => ecidx::cmd_drift(&sub_args, Path::new(".")),
        "image" => cmd_image_group(&cli_name, raw_sub_args),
        "install" => install::cmd_install(&sub_args, &extra_paths, core_override.as_deref(), any_json),
        "update" | "self-update" => install::cmd_update(raw_sub_args, any_json),
        "run-image" => cmd_run_ecimg(raw_sub_args),
        "exec-image" => cmd_exec_ecimg(raw_sub_args),
        "lsp" => lsp::cmd_lsp(raw_sub_args),
        "mcp" => daemon::cmd_mcp(raw_sub_args, Path::new(".")),
        "daemon" => daemon::cmd_daemon(raw_sub_args, Path::new(".")),
        "realm" => {
            let core_p = discover_core_bl(core_override.as_deref());
            match raw_sub_args.first().map(|s| s.as_str()) {
                Some("serve") => {
                    let mut root = ".".to_string();
                    let mut sock = ".enchant/realm.sock".to_string();
                    let mut i = 1;
                    while i < raw_sub_args.len() {
                        match raw_sub_args[i].as_str() {
                            "--root" if i + 1 < raw_sub_args.len() => {
                                root = raw_sub_args[i + 1].clone();
                                i += 2;
                            }
                            "--socket" if i + 1 < raw_sub_args.len() => {
                                sock = raw_sub_args[i + 1].clone();
                                i += 2;
                            }
                            _ => i += 1,
                        }
                    }
                    let code = format!(
                        "(require [dev.realm.host :as rh]) (ec.io.files/mkdir-p {:?}) (let [r (rh/boot-project-realm! {:?})] (println (str \"[ec realm] living project realm listening on unix://\" {:?} \" (project=\" (:project r) \", ns=\" (:init-ns r) \")\")) (rh/serve-unix! r {:?}))",
                        Path::new(&sock).parent().map(|p| p.to_string_lossy().to_string()).unwrap_or_else(|| ".".into()),
                        root,
                        sock,
                        sock
                    );
                    daemon::run_pure_enchant_entry(Path::new(&root), &core_p, &extra_paths, &code)
                }
                Some("repl") => {
                    let root = raw_sub_args.get(1).cloned().unwrap_or_else(|| ".".into());
                    let code = format!(
                        "(require [dev.repl.terminal :as term]) (term/run-repl! {:?})",
                        root
                    );
                    daemon::run_pure_enchant_entry(Path::new(&root), &core_p, &extra_paths, &code)
                }
                _ => web_ec::cmd_realm(raw_sub_args, &core_p),
            }
        }
        "man" => {
            let mut out_file: Option<PathBuf> = None;
            let mut force_roff = false;
            let mut i = 0;
            while i < raw_sub_args.len() {
                if raw_sub_args[i] == "-o" || raw_sub_args[i] == "--out" {
                    if i + 1 >= raw_sub_args.len() {
                        emit_cli_error(&format!("usage: {} man: {} requires a file path", cli_name, raw_sub_args[i]), any_json, 2);
                    }
                    out_file = Some(PathBuf::from(&raw_sub_args[i + 1]));
                    i += 2;
                } else if raw_sub_args[i] == "--roff" || raw_sub_args[i] == "--raw" {
                    force_roff = true;
                    i += 1;
                } else {
                    i += 1;
                }
            }
            let page = cli::render_man_page(&cli_name);
            if let Some(p) = out_file {
                if let Some(parent) = p.parent() {
                    if !parent.as_os_str().is_empty() {
                        let _ = fs::create_dir_all(parent);
                    }
                }
                fs::write(&p, page)
                    .map(|()| eprintln!("Wrote manual page to {}", p.display()))
                    .map_err(|e| format!("write {}: {}", p.display(), e))
            } else if !force_roff && cli::stdout_is_tty() {
                use std::io::Write;
                use std::process::{Command, Stdio};
                match Command::new("man").args(["-l", "-"]).stdin(Stdio::piped()).spawn() {
                    Ok(mut child) => {
                        if let Some(mut stdin) = child.stdin.take() {
                            let _ = stdin.write_all(page.as_bytes());
                        }
                        let _ = child.wait();
                        Ok(())
                    }
                    Err(_) => {
                        print!("{}", page);
                        Ok(())
                    }
                }
            } else {
                print!("{}", page);
                Ok(())
            }
        }
        "api" => {
            let entry = if raw_sub_args.first().is_some_and(|cmd| cmd == "settings") {
                "dev/src/connections/cli.ec"
            } else {
                "gateway/src/main.ec"
            };
            cmd_builtin(&discover_core_bl(core_override.as_deref()), raw_sub_args, entry)
        }
        "review" => cmd_builtin(&discover_core_bl(core_override.as_deref()), &sub_args, "dev/src/review/internal/main.ec"),
        "mesh" => cmd_builtin(&discover_core_bl(core_override.as_deref()), &sub_args, "dev/src/mesh/main.ec"),
        "vc" => cmd_builtin(&discover_core_bl(core_override.as_deref()), &sub_args, "vc/src/internal/main.ec"),
        "bench" => cmd_bench(&cli_name, raw_sub_args),
        "dev" => cmd_dev(&cli_name, raw_sub_args, core_override.as_deref()),
        // Backwards-compatible legacy top-level aliases
        "bench-reader" => cmd_bench_reader(Path::new(default_or_arg(raw_sub_args, 0, "packages/compiler/lib/reader.ec"))),
        "bench-corpus" => cmd_bench_corpus(Path::new(default_or_arg(raw_sub_args, 0, "runtime"))),
        "bench-kernels" => {
            let mut bargs = vec!["kernels".to_string()];
            bargs.extend_from_slice(raw_sub_args);
            cmd_bench(&cli_name, &bargs)
        }
        "bench-memory" => cmd_bench_memory(Path::new(default_or_arg(raw_sub_args, 0, "packages/compiler/lib/reader.ec"))),
        "build-image" => {
            let mut dargs = vec!["build-image".to_string()];
            dargs.extend_from_slice(raw_sub_args);
            cmd_dev(&cli_name, &dargs, core_override.as_deref())
        }
        "boot-core" => {
            let mut dargs = vec!["boot-core".to_string()];
            dargs.extend_from_slice(raw_sub_args);
            cmd_dev(&cli_name, &dargs, core_override.as_deref())
        }
        "horizons" => horizons::run_all_horizons(Path::new(default_or_arg(raw_sub_args, 0, "."))),
        "track3a" => track3a::cmd_track3a(Path::new(".")),
        "track3b" => aot_cmp::cmd_track3b(Path::new(".")),
        "track4" => track4::cmd_track4(Path::new(".")),
        "track6" => {
            let no_gpu = raw_sub_args.iter().any(|a| a == "--no-gpu");
            dispatch::cmd_track6(Path::new("."), no_gpu)
        }
        other => {
            if tasks::has_project_task(other) {
                let core_p = discover_core_bl(core_override.as_deref());
                let mut targs = vec![other.to_string()];
                targs.extend_from_slice(&sub_args);
                tasks::cmd_task(&targs, &extra_aliases, &extra_paths, &core_p)
            } else {
                is_usage_err = true;
                Err(cli::format_unknown_command(&cli_name, other))
            }
        }
    };

    if let Err(e) = res {
        let code = if is_usage_err
            || e.starts_with("usage:")
            || e.starts_with("unknown bench subcommand")
            || e.starts_with("unknown dev subcommand")
        {
            2
        } else {
            1
        };
        if e == "architecture checks failed" || (matches!(cmd, "check" | "test") && any_json && code == 1) {
            std::process::exit(1);
        }
        emit_cli_error(&e, any_json, code);
    }

    if matches!(
        cmd,
        "tasks"
            | "task"
            | "test"
            | "probe"
            | "check"
            | "lint"
            | "prove"
            | "verify"
            | "fix"
            | "migrate"
            | "smell"
            | "gate"
            | "ask"
            | "search"
            | "similar"
            | "clones"
            | "index"
            | "overlap"
            | "radar"
            | "drift"
            | "install"
    ) {
        install::maybe_notify_update(&cli_name);
    }
}


fn cmd_build_ecimg(args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        return Err("usage: ec image <entry.ec|entry.bl> [-o <out.ecimg>] [--shake|--keep-repl] [--root=ns/fn] [--prewarm=ns/fn] [--no-opt] [--no-bytecode] [--keep-ast] [--prune-pt-prefix=prefix] [--core=path/to/core.ec] [-I load_path]".into());
    }
    let mut entry: Option<String> = None;
    let mut out_path = std::path::PathBuf::from("world.ecimg");
    let mut core_path: Option<std::path::PathBuf> = None;
    let mut prewarm: Option<String> = None;
    let mut load_paths: Vec<std::path::PathBuf> = Vec::new();
    let mut opts = ecimg::ImageOptions::default();
    let mut standalone = false;

    let mut i = 0usize;
    while i < args.len() {
        let a = args[i].as_str();
        match a {
            "-o" | "--out" => {
                i += 1;
                out_path = std::path::PathBuf::from(args.get(i).ok_or("missing path after -o")?);
            }
            "-I" => {
                i += 1;
                load_paths.push(std::path::PathBuf::from(args.get(i).ok_or("missing dir after -I")?));
            }
            "--shake" => opts.shake = true,
            "--standalone" => {
                standalone = true;
                opts.shake = true;
            }
            "--keep-repl" | "--no-shake" => {
                opts.shake = false;
                opts.keep_macros = true;
            }
            "--no-bytecode" => {
                opts.compile_bytecode = false;
                opts.strip_bytecode_ast = false;
            }
            "--keep-ast" => opts.strip_bytecode_ast = false,
            "--no-opt" => opts.optimize_ast = false,
            _ if a.starts_with("--root=") => opts.roots.push(a["--root=".len()..].to_string()),
            _ if a.starts_with("--prewarm=") => prewarm = Some(a["--prewarm=".len()..].to_string()),
            _ if a.starts_with("--prune-pt-prefix=") => {
                opts.prune_pt_prefixes.push(a["--prune-pt-prefix=".len()..].to_string());
            }
            _ if a.starts_with("--core=") => {
                core_path = Some(std::path::PathBuf::from(&a["--core=".len()..]));
            }
            _ => {
                if entry.is_none() {
                    entry = Some(a.to_string());
                } else {
                    out_path = std::path::PathBuf::from(a);
                }
            }
        }
        i += 1;
    }

    let entry = entry.ok_or("image: missing entry file")?;
    let t0 = std::time::Instant::now();
    let mut rt = macro_eval::EvalRuntime::new(false);
    let core_p = core_path.unwrap_or_else(|| {
        let p1 = std::path::PathBuf::from("runtime/bootstrap/core.ec");
        if p1.exists() { p1 } else { std::path::PathBuf::from("../runtime/bootstrap/core.ec") }
    });
    rt.boot_standard_env(&core_p)?;
    {
        let mut w = rt.world.write().unwrap();
        // Auto-discover native library roots alongside core.ec so `ec image build`
        // resolves standard library, Loom, and Clojure compat namespaces without manual -I flags.
        if let Some(priv_dir) = core_p.parent().and_then(|p| p.parent()) {
            for d in crate::macro_eval::builtin_paths(priv_dir, false) {
                if d.is_dir() && !w.load_paths.contains(&d) {
                    w.load_paths.push(d);
                }
            }
        }
        for lp in load_paths {
            if !w.load_paths.contains(&lp) {
                w.load_paths.push(lp);
            }
        }
    }
    let src = literate::load_source_bytes(Path::new(&entry))?;
    let prev_build_img = env::var_os("ENCHANT_BUILD_IMAGE");
    env::set_var("ENCHANT_BUILD_IMAGE", "1");
    let eval_res = rt.eval_source(&src);
    match prev_build_img {
        Some(v) => env::set_var("ENCHANT_BUILD_IMAGE", v),
        None => env::remove_var("ENCHANT_BUILD_IMAGE"),
    }
    let _ = eval_res?;
    let boot_ms = t0.elapsed().as_secs_f64() * 1000.0;

    if let Some(ref pw) = prewarm {
        let pw_fn = rt
            .resolve_symbol(value::intern_atom(pw))
            .ok_or_else(|| format!("image: prewarm symbol '{}' not found", pw))?;
        let _ = rt.apply_value(&pw_fn, &[])?;
    }

    if opts.shake && opts.roots.is_empty() {
        opts.shake = false;
        opts.keep_macros = true;
    }

    let t1 = std::time::Instant::now();
    let (bytes, rep) = ecimg::save_ecimg_with_options(&mut rt, &opts)?;
    let save_ms = t1.elapsed().as_secs_f64() * 1000.0;

    let t2 = std::time::Instant::now();
    let _rt2 = ecimg::load_ecimg(&bytes)?;
    let load_ms = t2.elapsed().as_secs_f64() * 1000.0;

    if standalone {
        let entry_sym = opts
            .roots
            .first()
            .cloned()
            .ok_or_else(|| "usage: --standalone requires --root=<ns/fn> (e.g. --root=app/main)".to_string())?;
        let exe_path = env::current_exe().map_err(|e| format!("current_exe: {}", e))?;
        let mut exe_bytes = std::fs::read(&exe_path).map_err(|e| format!("read {}: {}", exe_path.display(), e))?;
        let eb = entry_sym.as_bytes();
        exe_bytes.extend_from_slice(&bytes);
        exe_bytes.extend_from_slice(eb);
        exe_bytes.extend_from_slice(&(eb.len() as u32).to_le_bytes());
        exe_bytes.extend_from_slice(&(bytes.len() as u64).to_le_bytes());
        exe_bytes.extend_from_slice(STANDALONE_MAGIC);
        std::fs::write(&out_path, &exe_bytes).map_err(|e| format!("write {}: {}", out_path.display(), e))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&out_path, std::fs::Permissions::from_mode(0o755));
        }
        println!(
            "standalone binary: {} ({:.2} MB total, {:.1} KB shaken .ecimg, entry={}) | load={:.2}ms",
            out_path.display(),
            exe_bytes.len() as f64 / (1024.0 * 1024.0),
            bytes.len() as f64 / 1024.0,
            entry_sym,
            load_ms
        );
        return Ok(());
    }
    std::fs::write(&out_path, &bytes).map_err(|e| format!("write {}: {}", out_path.display(), e))?;
    println!(
        "ecimg (ECIMG003, shake={}, opt={}): {} ({:.1} KB) | fns: {} -> {} ({} bytecode, {} ast-stripped) | atoms: {} -> {} | shapes={} cells={} envs={} | boot={:.1}ms save={:.1}ms load={:.2}ms",
        opts.shake,
        opts.optimize_ast,
        out_path.display(),
        rep.bytes as f64 / 1024.0,
        rep.total_fns_before,
        rep.kept_fns,
        rep.bytecode_fns,
        rep.stripped_ast_fns,
        rep.total_atoms_before,
        rep.kept_atoms,
        rep.kept_shapes,
        rep.atom_cells,
        rep.env_frames,
        boot_ms,
        save_ms,
        load_ms
    );
    Ok(())
}

fn cmd_run_ecimg(args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        return Err("usage: ec image run <file.ecimg> [expr]".into());
    }
    let bytes = std::fs::read(&args[0]).map_err(|e| format!("read {}: {}", args[0], e))?;
    let t0 = std::time::Instant::now();
    let mut rt = ecimg::load_ecimg(&bytes)?;
    let load_ms = t0.elapsed().as_secs_f64() * 1000.0;
    if let Some(expr) = args.get(1) {
        let t1 = std::time::Instant::now();
        let val = rt.eval_source(expr.as_bytes())?;
        let eval_ms = t1.elapsed().as_secs_f64() * 1000.0;
        println!("{}  (load={:.2}ms eval={:.2}ms)", val, load_ms, eval_ms);
    } else {
        println!("loaded {} in {:.2}ms", args[0], load_ms);
    }
    Ok(())
}

fn cmd_exec_ecimg(args: &[String]) -> Result<(), String> {
    if args.len() < 2 {
        return Err("usage: ec image exec <file.ecimg> <ns/fn|expr> [-- args...]".into());
    }
    let img_path = &args[0];
    let expr = &args[1];
    let mut script_args: Vec<String> = Vec::new();
    let mut i = 2usize;
    if i < args.len() && args[i] == "--" {
        i += 1;
    }
    while i < args.len() {
        script_args.push(args[i].clone());
        i += 1;
    }
    host_ec::set_script_argv(script_args);
    let bytes = std::fs::read(img_path).map_err(|e| format!("read {}: {}", img_path, e))?;
    let mut rt = ecimg::load_ecimg(&bytes)?;
    let trimmed = expr.trim();
    // Fast path: bare qualified entry symbol (e.g. `els/main` or `--entry=els/main`)
    // invokes the compiled closure directly without booting the UTF-8 reader or AST evaluator.
    let direct_sym = trimmed.strip_prefix("--entry=").or_else(|| {
        if !trimmed.is_empty()
            && !trimmed.starts_with('(')
            && !trimmed.contains(char::is_whitespace)
            && trimmed.contains('/')
        {
            Some(trimmed)
        } else {
            None
        }
    });
    if let Some(sym) = direct_sym {
        let entry_fn = rt
            .resolve_symbol(value::intern_atom(sym))
            .ok_or_else(|| format!("exec-image: entry symbol '{}' not found", sym))?;
        let _ = rt.apply_value(&entry_fn, &[])?;
        return Ok(());
    }
    // `*command-line-args*` is a def evaluated when the image was built, so it
    // holds the builder's (empty) argv. Bind this run's arguments around the
    // entry expression. Re-def'ing the var in `core` instead breaks dispatch of
    // every function loaded from the image (FunctionClauseError on main/0).
    if expr.contains("*command-line-args*") {
        let wrapped = format!(
            "(let [*command-line-args* (let [a (ec.sys/argv)] (when (seq a) (apply list a)))] {})",
            expr
        );
        let _ = rt.eval_source(wrapped.as_bytes())?;
        return Ok(());
    }
    let _ = rt.eval_source(expr.as_bytes())?;
    Ok(())
}
