//! Old World Contender: Idiomatic Rust (`rustc -O`) on the exact same
//! 50,000-entity live collaborative workspace as `new_dimension.bl`.
//!
//! Models a standard high-performance Rust web backend:
//!   - Dynamic entity maps (`HashMap<&'static str, Val>`, like serde_json::Value / ORM rows)
//!   - Typed struct entities (`struct Entity`, best-case static Rust)
//!   - Full HTML-escaped SSR rendering of a 200-row (65.6 KB) table
//!   - Standard O(N) re-query + re-render + line-diff on 1-cell mutation at N=50,000
//!   - Standard Rust heap allocator (`String` + `Vec<u64>`) for ephemeral request nodes

use std::collections::HashMap;
use std::fmt::Write;
use std::time::Instant;

#[derive(Clone)]
enum Val {
    Int(i64),
    Bool(bool),
    Sym(&'static str),
    Str(String),
}

#[derive(Clone)]
struct DocRow {
    id: String,
    title: String,
    owner: String,
    status: &'static str,
    updated: &'static str,
}

#[derive(Clone)]
struct TypedEntity {
    id: i64,
    kind: &'static str,
    place: i64,
    active: bool,
    price: i64,
}

fn escape_html_into(s: &str, out: &mut String) {
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(c),
        }
    }
}

fn render_page_html(rows: &[DocRow]) -> String {
    let mut out = String::with_capacity(65536);
    out.push_str("<table class=\"doc-table\"><thead><tr><th>Title</th><th>Owner</th><th>Status</th><th>Updated</th></tr></thead><tbody>");
    for r in rows {
        out.push_str("<tr class=\"row\" data-key=\"");
        escape_html_into(&r.id, &mut out);
        out.push_str("\" data-status=\"");
        escape_html_into(r.status, &mut out);
        out.push_str("\"><td class=\"cell-title\"><a class=\"doc-link\" href=\"/docs/");
        escape_html_into(&r.id, &mut out);
        out.push_str("\">");
        escape_html_into(&r.title, &mut out);
        out.push_str("</a></td><td class=\"cell-owner\"><span class=\"badge\">");
        escape_html_into(&r.owner, &mut out);
        out.push_str("</span></td><td class=\"cell-status\"><span class=\"pill\">");
        escape_html_into(r.status, &mut out);
        out.push_str("</span></td><td class=\"cell-date\">");
        escape_html_into(r.updated, &mut out);
        out.push_str("</td></tr>");
    }
    out.push_str("</tbody></table>");
    out
}

fn main() {
    println!("==========================================================================");
    println!(" OLD WORLD CONTENDER: Compiled Rust (rustc -O) — 50,000-Entity Workspace");
    println!("==========================================================================");

    // Build 50,000 entities (both HashMap dynamic rows & static typed structs)
    let mut dyn_entities: Vec<HashMap<&'static str, Val>> = Vec::with_capacity(50_000);
    let mut typed_entities: Vec<TypedEntity> = Vec::with_capacity(50_000);
    for i in 0..50_000i64 {
        let kind = if i % 4 == 0 { "task" } else { "doc" };
        let place = i % 10;
        let active = i % 2 == 0;
        let price = 1 + (i % 50);
        let mut m = HashMap::with_capacity(6);
        m.insert("id", Val::Int(i));
        m.insert("kind", Val::Sym(kind));
        m.insert("place", Val::Int(place));
        m.insert("active", Val::Bool(active));
        m.insert("price", Val::Int(price));
        dyn_entities.push(m);
        typed_entities.push(TypedEntity { id: i, kind, place, active, price });
    }

    // 1. Analytical Scan (20x 50,000 = 1,000,000 entity scans)
    let t0 = Instant::now();
    let mut sum_dyn = 0i64;
    for _ in 0..20 {
        for e in &dyn_entities {
            let is_task = matches!(e.get("kind"), Some(Val::Sym("task")));
            let is_p4 = matches!(e.get("place"), Some(Val::Int(4)));
            let is_act = matches!(e.get("active"), Some(Val::Bool(true)));
            if is_task && is_p4 && is_act {
                if let Some(Val::Int(p)) = e.get("price") {
                    sum_dyn += *p;
                }
            }
        }
    }
    let dyn_scan_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t1 = Instant::now();
    let mut sum_typed = 0i64;
    for _ in 0..20 {
        for e in &typed_entities {
            if e.kind == "task" && e.place == 4 && e.active {
                sum_typed += e.price;
            }
        }
    }
    let typed_scan_ms = t1.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(sum_dyn, sum_typed);
    println!("[1] 1M Entity Analytical Scan (20x 50k):");
    println!("    Rust -O HashMap entities : {:.3} ms ({:.3} ms/50k, sum={})", dyn_scan_ms, dyn_scan_ms / 20.0, sum_dyn);
    println!("    Rust -O Typed Structs    : {:.3} ms ({:.3} ms/50k, sum={})", typed_scan_ms, typed_scan_ms / 20.0, sum_typed);

    // 2. Initial SSR First Paint (200-row 65.6 KB HTML page x 100)
    let mut rows: Vec<DocRow> = (0..200)
        .map(|i| DocRow {
            id: format!("doc-{}", i),
            title: format!("Architecture Spec & Notes #{}", i),
            owner: format!("member-{}", i % 7),
            status: if i % 3 == 0 { "Active" } else { "Review" },
            updated: "2026-12-09",
        })
        .collect();
    let t2 = Instant::now();
    let mut last_len = 0usize;
    for _ in 0..100 {
        let html = render_page_html(&rows);
        last_len = html.len();
    }
    let ssr_ms = t2.elapsed().as_secs_f64() * 1000.0;
    println!("[2] Initial SSR First Paint (200 rows, {} B, 100x):", last_len);
    println!("    Rust -O HTML Builder     : {:.3} ms/page ({:.3} ms total)", ssr_ms / 100.0, ssr_ms);

    // 3. 1-Cell Live Mutation at N=50,000 (update 1 row + recompute 50k group-by + re-render 200 rows)
    let t3 = Instant::now();
    let mut mut_acc = 0i64;
    for iter in 0..50 {
        // Mutate entity #4
        typed_entities[4].price = 100 + iter;
        rows[4].title = format!("UPDATED-{}", iter);
        // Old World O(N): recompute group-by over 50k entities + re-render 200-row view
        let mut group_sums = [0i64; 10];
        for e in &typed_entities {
            if e.active {
                group_sums[e.place as usize] += e.price;
            }
        }
        let html = render_page_html(&rows);
        mut_acc += group_sums[4] + html.len() as i64;
    }
    let mut_ms = t3.elapsed().as_secs_f64() * 1000.0 / 50.0;
    println!("[3] 1-Cell Live Mutation at N=50,000 (O(N) re-query + re-render, 50x avg):");
    println!("    Rust -O O(N) Pipeline    : {:.3} ms/tx (acc={})", mut_ms, mut_acc);

    // 4. Irrelevant Write Storm (1,000 :last-viewed-at writes triggering O(N) re-render)
    let t4 = Instant::now();
    let mut storm_bytes = 0usize;
    for i in 0..1000 {
        let _ = write!(&mut String::new(), "{}", i);
        let html = render_page_html(&rows);
        storm_bytes += html.len();
    }
    let storm_ms = t4.elapsed().as_secs_f64() * 1000.0;
    println!("[4] Irrelevant Write Storm (1,000 :last-viewed-at writes):");
    println!("    Rust -O O(N) Re-Render   : {:.3} ms total ({:.3} ms/tx, bytes={})", storm_ms, storm_ms / 1000.0, storm_bytes);

    // 5. Ephemeral Request Allocations (500 reqs x 200 nodes = 100,000 allocs)
    let t5 = Instant::now();
    let mut alloc_acc = 0usize;
    for _ in 0..500 {
        let mut nodes = Vec::with_capacity(200);
        for i in 0..200 {
            let s = String::from("row-item-title");
            let v = vec![i as u64, (i + 1) as u64, (i + 2) as u64, (i + 3) as u64];
            alloc_acc = alloc_acc.wrapping_add(s.len() + v.len());
            nodes.push((s, v));
        }
        std::hint::black_box(&nodes);
    }
    let heap_ms = t5.elapsed().as_secs_f64() * 1000.0;
    println!("[5] Ephemeral Request Allocations (100,000 Vec+String allocs):");
    println!("    Rust -O Standard Heap    : {:.3} ms (checksum={})", heap_ms, alloc_acc);
}
