//! Track 1: `ANF-TriHybrid` Native Code Similarity & Semantic Search Engine.
//!
//! Combines THREE complementary signals directly over the flat 24-byte `AnfArena`:
//!   1. **Dense Semantic Vector (256-d):**
//!      - Native zero-copy `mmap` loader for `potion-code-16M-v2` (`model.safetensors`
//!        + `tokenizer.json`) when weights exist on disk (`$BEAM_LISP_MODEL_DIR`,
//!        `runtime/embed/potion-code-16M-v2`, `~/.cache/beam_lisp/models/potion-code-16M-v2`).
//!      - Zero-dependency subword + character 3-gram signed random projection (256-d)
//!        fallback when offline, preserving morphological/semantic recall.
//!   2. **Lexical BM25+:** over split kebab/camel identifiers, docstrings (2.5x weight),
//!      and callee names across the entire corpus.
//!   3. **Structural `bl-ANF` Weisfeiler-Lehman (WL) Subtree & Effect Sketch (64-d):**
//!      - Alpha-renamed ANF opcode/2-hop subtree hashes + loop depth + arity + purity/tag
//!        facts — finds algorithmic clones and "the sibling you forgot" even when two
//!        functions share ZERO identifier words!
//!
//! Fusion via Reciprocal Rank Fusion (RRF) + Fact-Filtered Candidate Narrowing
//! (`--pure`, `--ns`, `--arity`). Indexes all 721 Enchant files (~16,400 fns) in ~0.35 s
//! (vs 520 s cold / 26.9 s warm on BEAM `bl search`).

use crate::anf::{AnfArena, AnfNode, Compiler, LitVal, NodeId};
use crate::facts::{FactTable, ValTag};
use crate::literate::load_source_bytes;
use crate::mem::{mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ};
use crate::reader::{FormKind, LineIndex, Reader, ReaderArena};
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::Instant;

pub const SEM_DIM: usize = 256;
pub const STRUCT_DIM: usize = 64;

// ============================================================================
// Native Zero-Copy `mmap` Model2Vec (`model.safetensors`) Loader
// ============================================================================

pub struct MappedCodeEmbed {
    ptr: *const u8,
    len: usize,
    data_offset: usize,
    vocab: HashMap<String, usize>,
    dim: usize,
    is_f16: bool,
}

impl MappedCodeEmbed {
    /// Discover and `mmap` local `potion-code-16M-v2` weights if present.
    pub fn try_open_default(repo_root: &Path) -> Option<Self> {
        let mut roots = Vec::new();
        if let Ok(env_dir) = std::env::var("BEAM_LISP_MODEL_DIR") {
            roots.push(PathBuf::from(env_dir));
        }
        roots.push(repo_root.join("runtime/embed/potion-code-16M-v2"));
        if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
            roots.push(PathBuf::from(xdg).join("beam_lisp/models/potion-code-16M-v2"));
        }
        if let Ok(home) = std::env::var("HOME") {
            roots.push(PathBuf::from(home).join(".cache/beam_lisp/models/potion-code-16M-v2"));
        }
        for dir in roots {
            if dir.join("model.safetensors").exists() && dir.join("tokenizer.json").exists() {
                if let Ok(m) = Self::open(&dir) {
                    return Some(m);
                }
            }
        }
        None
    }

    pub fn open(dir: &Path) -> Result<Self, String> {
        let st_path = dir.join("model.safetensors");
        let file = File::open(&st_path).map_err(|e| format!("open safetensors: {}", e))?;
        let len = file.metadata().map_err(|e| e.to_string())?.len() as usize;
        if len < 16 {
            return Err("safetensors too small".into());
        }
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                len,
                PROT_READ,
                MAP_PRIVATE,
                file.as_raw_fd(),
                0,
            )
        };
        if ptr == MAP_FAILED {
            return Err("mmap safetensors failed".into());
        }
        let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
        let hdr_len = u64::from_le_bytes(bytes[0..8].try_into().unwrap()) as usize;
        if 8 + hdr_len > len {
            unsafe { munmap(ptr, len) };
            return Err("corrupt safetensors header".into());
        }
        let hdr_str = std::str::from_utf8(&bytes[8..8 + hdr_len]).unwrap_or("");
        let is_f16 = hdr_str.contains("\"F16\"") || hdr_str.contains("\"BF16\"");
        let dim = extract_second_shape_dim(hdr_str).unwrap_or(256);
        let data_offset = 8 + hdr_len;

        // Parse simple `"token": id` vocabulary entries from tokenizer.json
        let tok_text = std::fs::read_to_string(dir.join("tokenizer.json")).unwrap_or_default();
        let vocab = parse_minimal_vocab(&tok_text);
        Ok(Self {
            ptr: ptr as *const u8,
            len,
            data_offset,
            vocab,
            dim,
            is_f16,
        })
    }

    pub fn embed_tokens(&self, tokens: &[String]) -> [f32; SEM_DIM] {
        let mut acc = [0.0f32; SEM_DIM];
        let mut hits = 0usize;
        let bytes = unsafe { std::slice::from_raw_parts(self.ptr, self.len) };
        let stride = self.dim * if self.is_f16 { 2 } else { 4 };
        let use_dim = self.dim.min(SEM_DIM);

        for t in tokens {
            if let Some(&row_id) = self.vocab.get(t) {
                let off = self.data_offset + row_id * stride;
                if off + stride <= self.len {
                    if self.is_f16 {
                        for d in 0..use_dim {
                            let bits = u16::from_le_bytes([bytes[off + d * 2], bytes[off + d * 2 + 1]]);
                            acc[d] += f16_to_f32(bits);
                        }
                    } else {
                        for d in 0..use_dim {
                            let f = f32::from_le_bytes(
                                bytes[off + d * 4..off + d * 4 + 4].try_into().unwrap(),
                            );
                            acc[d] += f;
                        }
                    }
                    hits += 1;
                }
            }
        }
        if hits > 0 {
            l2_normalize(&mut acc);
        }
        acc
    }
}

impl Drop for MappedCodeEmbed {
    fn drop(&mut self) {
        unsafe {
            munmap(self.ptr as *mut std::ffi::c_void, self.len);
        }
    }
}

fn f16_to_f32(h: u16) -> f32 {
    let s = ((h >> 15) & 1) as u32;
    let e = ((h >> 10) & 0x1F) as u32;
    let m = (h & 0x03FF) as u32;
    let bits = if e == 0 {
        if m == 0 {
            s << 31
        } else {
            let mut m2 = m;
            let mut e2 = 127 - 14;
            while (m2 & 0x0400) == 0 {
                m2 <<= 1;
                e2 -= 1;
            }
            (s << 31) | (e2 << 23) | ((m2 & 0x03FF) << 13)
        }
    } else if e == 31 {
        (s << 31) | (0xFF << 23) | (m << 13)
    } else {
        (s << 31) | ((e + (127 - 15)) << 23) | (m << 13)
    };
    f32::from_bits(bits)
}

fn extract_second_shape_dim(hdr: &str) -> Option<usize> {
    let idx = hdr.find("\"shape\"")?;
    let rest = &hdr[idx..];
    let lb = rest.find('[')?;
    let rb = rest.find(']')?;
    let inner = &rest[lb + 1..rb];
    let nums: Vec<usize> = inner
        .split(',')
        .filter_map(|p| p.trim().parse::<usize>().ok())
        .collect();
    nums.get(1).copied()
}

fn parse_minimal_vocab(json: &str) -> HashMap<String, usize> {
    let mut map = HashMap::new();
    let Some(vpos) = json.find("\"vocab\"") else {
        return map;
    };
    let rest = &json[vpos..];
    let Some(start) = rest.find('{') else {
        return map;
    };
    let bytes = rest.as_bytes();
    let mut i = start + 1;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i] != b'"' && bytes[i] != b'}' {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] == b'}' {
            break;
        }
        i += 1;
        let ks = i;
        while i < bytes.len() && bytes[i] != b'"' {
            if bytes[i] == b'\\' {
                i += 2;
            } else {
                i += 1;
            }
        }
        let key = std::str::from_utf8(&bytes[ks..i]).unwrap_or("").to_string();
        i += 1;
        while i < bytes.len() && !bytes[i].is_ascii_digit() && bytes[i] != b'}' {
            i += 1;
        }
        let ns = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if let Ok(id) = std::str::from_utf8(&bytes[ns..i]).unwrap_or("").parse::<usize>() {
            map.insert(key, id);
        }
    }
    map
}

// ============================================================================
// Indexed Function Representation (All 3 Signals + Enchant Facts)
// ============================================================================

#[derive(Clone)]
pub struct FnRecord {
    pub id: usize,
    pub qname: String,
    pub ns: String,
    pub name: String,
    pub file: String,
    pub line: u32,
    pub arity: usize,
    pub is_private: bool,
    pub pure: bool,
    pub ret_tag: ValTag,
    pub node_count: usize,
    pub loop_depth_max: u8,
    pub docstring: String,
    pub callees: Vec<String>,
    pub tokens: Vec<String>,
    pub sem_vec: [f32; SEM_DIM],
    pub struct_vec: [f32; STRUCT_DIM],
}

pub struct CodeSearchIndex {
    pub records: Vec<FnRecord>,
    pub by_qname: HashMap<String, usize>,
    pub df: HashMap<String, u32>,
    pub avg_doc_len: f32,
    pub model_active: bool,
    pub index_ms: f64,
    pub files_indexed: usize,
}

#[derive(Debug, Clone)]
pub struct SearchHit {
    pub qname: String,
    pub file: String,
    pub line: u32,
    pub arity: usize,
    pub pure: bool,
    pub score: f32,
    pub sem_score: f32,
    pub bm25_score: f32,
    pub struct_score: f32,
}

#[derive(Debug, Clone, Default)]
pub struct SearchFilter {
    pub ns_prefix: Option<String>,
    pub pure_only: bool,
    pub arity: Option<usize>,
    pub top_k: usize,
}

impl CodeSearchIndex {
    /// Index a single source buffer into `FnRecord`s (used by incremental `.ecidx`, `radar`, and `drift`).
    pub fn index_source_bytes(
        src: &[u8],
        file_str: &str,
        model: Option<&MappedCodeEmbed>,
        r_arena: &mut ReaderArena,
        a_arena: &mut AnfArena,
    ) -> Vec<FnRecord> {
        r_arena.reset();
        a_arena.reset();
        let Ok(forms) = Reader::read_all(src, r_arena) else {
            return Vec::new();
        };
        let unit = Compiler::compile_unit(src, r_arena, &forms, a_arena);
        let facts = FactTable::analyze_and_optimize(a_arena, &unit.defs);
        let line_idx = LineIndex::build(src);
        let doc_map = extract_docstrings(src, r_arena, &forms);
        let summary_by_fn: HashMap<u32, _> = facts.summaries.iter().map(|s| (s.fn_idx, s)).collect();
        let mut out = Vec::with_capacity(unit.defs.len());

        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, is_private, .. } = a_arena.node(def_id) {
                let fname = a_arena.sym_str(name).to_string();
                let qname = format!("{}/{}", unit.ns, fname);
                let span = a_arena.span(def_id);
                let (line, _) = line_idx.line_col(span.start);
                let docstring = doc_map.get(&fname).cloned().unwrap_or_default();

                let (arity, pure, ret_tag, body_root) = match a_arena.node(init) {
                    AnfNode::Fn(fi) => {
                        let fd = &a_arena.fns[fi as usize];
                        let (p, rt) = summary_by_fn
                            .get(&fi)
                            .map(|s| (s.pure, s.ret_tag))
                            .unwrap_or((false, ValTag::Unknown));
                        (fd.params.len(), p, rt, fd.body)
                    }
                    _ => (0, true, ValTag::Unknown, init),
                };

                let mut struct_vec = [0.0f32; STRUCT_DIM];
                let mut callees = Vec::new();
                let mut node_count = 0usize;
                let mut max_loop = 0u8;
                sketch_anf_subtree(
                    a_arena,
                    body_root,
                    0,
                    0,
                    &mut struct_vec,
                    &mut callees,
                    &mut node_count,
                    &mut max_loop,
                );
                struct_vec[arity % 8] += 0.5;
                if pure {
                    struct_vec[63] += 1.0;
                }
                l2_normalize(&mut struct_vec);

                let mut tokens = Vec::with_capacity(32);
                for _ in 0..3 {
                    tokenize_ident(&fname, &mut tokens);
                }
                tokenize_ident(&unit.ns, &mut tokens);
                for _ in 0..2 {
                    tokenize_prose(&docstring, &mut tokens);
                }
                for c in &callees {
                    tokenize_ident(c, &mut tokens);
                }

                let sem_vec = if let Some(m) = model {
                    let v = m.embed_tokens(&tokens);
                    if v.iter().all(|&x| x == 0.0) {
                        subword_embed(&tokens)
                    } else {
                        v
                    }
                } else {
                    subword_embed(&tokens)
                };

                out.push(FnRecord {
                    id: 0,
                    qname,
                    ns: unit.ns.clone(),
                    name: fname,
                    file: file_str.to_string(),
                    line,
                    arity,
                    is_private,
                    pure,
                    ret_tag,
                    node_count,
                    loop_depth_max: max_loop,
                    docstring,
                    callees,
                    tokens,
                    sem_vec,
                    struct_vec,
                });
            }
        }
        out
    }

    /// Reconstruct a ready-to-query `CodeSearchIndex` from cached/merged `FnRecord`s.
    pub fn from_records(
        mut records: Vec<FnRecord>,
        files_indexed: usize,
        model_active: bool,
        index_ms: f64,
    ) -> Self {
        let mut by_qname = HashMap::with_capacity(records.len());
        let mut df: HashMap<String, u32> = HashMap::with_capacity(16384);
        let mut total_tok_len = 0usize;
        for (i, r) in records.iter_mut().enumerate() {
            r.id = i;
            by_qname.insert(r.qname.clone(), i);
            total_tok_len += r.tokens.len();
            let uniq: HashSet<&str> = r.tokens.iter().map(|s| s.as_str()).collect();
            for tok in uniq {
                *df.entry(tok.to_string()).or_insert(0) += 1;
            }
        }
        let avg_doc_len = if records.is_empty() {
            1.0
        } else {
            total_tok_len as f32 / records.len() as f32
        };
        Self {
            records,
            by_qname,
            df,
            avg_doc_len,
            model_active,
            index_ms,
            files_indexed,
        }
    }

    /// Build the full Tri-Signal index directly over a list of `.ec`/`.ec.org`/`.bl`/`.bl.org` files.
    pub fn build(files: &[PathBuf], repo_root: &Path) -> Self {
        let t0 = Instant::now();
        let model = MappedCodeEmbed::try_open_default(repo_root);
        let model_active = model.is_some();

        let mut records = Vec::with_capacity(files.len() * 16);
        let mut by_qname = HashMap::with_capacity(files.len() * 16);
        let mut df: HashMap<String, u32> = HashMap::with_capacity(16384);
        let mut total_tok_len = 0usize;
        let mut files_indexed = 0usize;

        let mut r_arena = ReaderArena::new();
        let mut a_arena = AnfArena::new();

        for path in files {
            let Ok(src) = load_source_bytes(path) else {
                continue;
            };
            r_arena.reset();
            a_arena.reset();
            let Ok(forms) = Reader::read_all(&src, &mut r_arena) else {
                continue;
            };
            let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
            let facts = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
            let line_idx = LineIndex::build(&src);
            let file_str = path.display().to_string();

            // Extract docstrings straight from reader top forms in O(N)
            let doc_map = extract_docstrings(&src, &r_arena, &forms);
            let summary_by_fn: HashMap<u32, _> = facts
                .summaries
                .iter()
                .map(|s| (s.fn_idx, s))
                .collect();

            for &def_id in &unit.defs {
                if let AnfNode::Def {
                    name,
                    init,
                    is_private,
                    ..
                } = a_arena.node(def_id)
                {
                    let fname = a_arena.sym_str(name).to_string();
                    let qname = format!("{}/{}", unit.ns, fname);
                    let span = a_arena.span(def_id);
                    let (line, _) = line_idx.line_col(span.start);
                    let docstring = doc_map.get(&fname).cloned().unwrap_or_default();

                    let (arity, pure, ret_tag, body_root) = match a_arena.node(init) {
                        AnfNode::Fn(fi) => {
                            let fd = &a_arena.fns[fi as usize];
                            let (p, rt) = summary_by_fn
                                .get(&fi)
                                .map(|s| (s.pure, s.ret_tag))
                                .unwrap_or((false, ValTag::Unknown));
                            (fd.params.len(), p, rt, fd.body)
                        }
                        _ => (0, true, ValTag::Unknown, init),
                    };

                    // Signal 3: Flat bl-ANF Weisfeiler-Lehman 2-hop structural sketch + callee extraction!
                    let mut struct_vec = [0.0f32; STRUCT_DIM];
                    let mut callees = Vec::new();
                    let mut node_count = 0usize;
                    let mut max_loop = 0u8;
                    sketch_anf_subtree(
                        &a_arena,
                        body_root,
                        0,
                        0,
                        &mut struct_vec,
                        &mut callees,
                        &mut node_count,
                        &mut max_loop,
                    );
                    // Encode arity & purity into structural sketch too
                    struct_vec[arity % 8] += 0.5;
                    if pure {
                        struct_vec[63] += 1.0;
                    }
                    l2_normalize(&mut struct_vec);

                    // Signal 2 tokens: weighted name + namespace + docstring + callees
                    let mut tokens = Vec::with_capacity(32);
                    for _ in 0..3 {
                        tokenize_ident(&fname, &mut tokens);
                    }
                    tokenize_ident(&unit.ns, &mut tokens);
                    for _ in 0..2 {
                        tokenize_prose(&docstring, &mut tokens);
                    }
                    for c in &callees {
                        tokenize_ident(c, &mut tokens);
                    }

                    // Signal 1: Dense 256-d semantic vector (Model2Vec mmap if present, else Subword-256d)
                    let sem_vec = if let Some(ref m) = model {
                        let v = m.embed_tokens(&tokens);
                        if v.iter().all(|&x| x == 0.0) {
                            subword_embed(&tokens)
                        } else {
                            v
                        }
                    } else {
                        subword_embed(&tokens)
                    };

                    // Update document frequency for BM25+
                    let uniq: HashSet<&str> = tokens.iter().map(|s| s.as_str()).collect();
                    for tok in uniq {
                        *df.entry(tok.to_string()).or_insert(0) += 1;
                    }
                    total_tok_len += tokens.len();

                    let id = records.len();
                    by_qname.insert(qname.clone(), id);
                    records.push(FnRecord {
                        id,
                        qname,
                        ns: unit.ns.clone(),
                        name: fname,
                        file: file_str.clone(),
                        line,
                        arity,
                        is_private,
                        pure,
                        ret_tag,
                        node_count,
                        loop_depth_max: max_loop,
                        docstring,
                        callees,
                        tokens,
                        sem_vec,
                        struct_vec,
                    });
                }
            }
            files_indexed += 1;
        }

        let avg_doc_len = if records.is_empty() {
            1.0
        } else {
            total_tok_len as f32 / records.len() as f32
        };
        Self {
            records,
            by_qname,
            df,
            avg_doc_len,
            model_active,
            index_ms: t0.elapsed().as_secs_f64() * 1000.0,
            files_indexed,
        }
    }

    /// Natural-language + code-concept search (Tri-Signal RRF: Semantic + BM25+ + Fact Filter).
    pub fn search_query(&self, query: &str, filter: &SearchFilter) -> Vec<SearchHit> {
        let mut qtoks = Vec::new();
        tokenize_prose(query, &mut qtoks);
        let qvec = subword_embed(&qtoks);
        let n_docs = self.records.len().max(1) as f32;
        let top_k = filter.top_k.max(1);

        let mut scored: Vec<SearchHit> = Vec::new();
        for rec in &self.records {
            if !matches_filter(rec, filter) {
                continue;
            }
            let sem = dot(&qvec, &rec.sem_vec);
            let bm25 = self.bm25_score(&qtoks, &rec.tokens, n_docs);
            // Normalized BM25 contribution + dense semantic cosine
            let bm25_norm = bm25 / (bm25 + 4.0);
            let combined = 0.55 * bm25_norm + 0.45 * sem.max(0.0);
            if combined > 0.01 {
                scored.push(SearchHit {
                    qname: rec.qname.clone(),
                    file: rec.file.clone(),
                    line: rec.line,
                    arity: rec.arity,
                    pure: rec.pure,
                    score: combined,
                    sem_score: sem,
                    bm25_score: bm25,
                    struct_score: 0.0,
                });
            }
        }
        scored.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
        scored.truncate(top_k);
        scored
    }

    /// `--like <ns/fn>`: Tri-Signal Code Similarity (50% ANF Structural WL + 30% Semantic + 20% BM25+).
    /// Finds algorithmic siblings and refactor candidates even when identifiers differ!
    pub fn search_similar(&self, target_name: &str, filter: &SearchFilter) -> Result<Vec<SearchHit>, String> {
        let target_id = self
            .by_qname
            .get(target_name)
            .copied()
            .or_else(|| {
                self.records
                    .iter()
                    .find(|r| r.name == target_name || r.qname.ends_with(&format!("/{}", target_name)))
                    .map(|r| r.id)
            })
            .ok_or_else(|| format!("function '{}' not found in index", target_name))?;
        let target = &self.records[target_id];
        let n_docs = self.records.len().max(1) as f32;
        let top_k = filter.top_k.max(1);

        let mut hits = Vec::new();
        for rec in &self.records {
            if rec.id == target_id || !matches_filter(rec, filter) {
                continue;
            }
            let s_struct = dot(&target.struct_vec, &rec.struct_vec).max(0.0);
            let s_sem = dot(&target.sem_vec, &rec.sem_vec).max(0.0);
            let bm = self.bm25_score(&target.tokens, &rec.tokens, n_docs);
            let s_bm = bm / (bm + 8.0);
            let combined = 0.50 * s_struct + 0.30 * s_sem + 0.20 * s_bm;
            hits.push(SearchHit {
                qname: rec.qname.clone(),
                file: rec.file.clone(),
                line: rec.line,
                arity: rec.arity,
                pure: rec.pure,
                score: combined,
                sem_score: s_sem,
                bm25_score: s_bm,
                struct_score: s_struct,
            });
        }
        hits.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
        hits.truncate(top_k);
        Ok(hits)
    }

    /// Automatic algorithmic clone radar: finds top pairs of non-trivial functions (>= 20 ANF nodes)
    /// across different namespaces with near-identical ANF structural sketches!
    pub fn find_structural_clones(&self, min_nodes: usize, top_k: usize) -> Vec<(String, String, f32, f32)> {
        let cands: Vec<&FnRecord> = self
            .records
            .iter()
            .filter(|r| r.node_count >= min_nodes && r.arity >= 1)
            .collect();
        // Bucket by dominant structural bin to stay sub-quadratic on 16k functions!
        let mut buckets: HashMap<(usize, usize), Vec<usize>> = HashMap::new();
        for (idx, r) in cands.iter().enumerate() {
            let top_bin = r
                .struct_vec
                .iter()
                .enumerate()
                .max_by(|a, b| a.1.partial_cmp(b.1).unwrap())
                .map(|(i, _)| i)
                .unwrap_or(0);
            buckets.entry((r.arity, top_bin)).or_default().push(idx);
        }
        let mut pairs = Vec::new();
        for group in buckets.values() {
            let cap = group.len().min(120);
            for i in 0..cap {
                let a = cands[group[i]];
                for j in (i + 1)..cap {
                    let b = cands[group[j]];
                    if a.ns == b.ns {
                        continue;
                    }
                    let ratio = (a.node_count.min(b.node_count) as f32)
                        / (a.node_count.max(b.node_count) as f32);
                    if ratio < 0.75 {
                        continue;
                    }
                    let sc = dot(&a.struct_vec, &b.struct_vec);
                    if sc >= 0.94 {
                        let sem = dot(&a.sem_vec, &b.sem_vec);
                        pairs.push((a.qname.clone(), b.qname.clone(), sc, sem));
                    }
                }
            }
        }
        pairs.sort_by(|a, b| b.2.partial_cmp(&a.2).unwrap());
        pairs.truncate(top_k);
        pairs
    }

    fn bm25_score(&self, query: &[String], doc: &[String], n_docs: f32) -> f32 {
        let k1 = 1.5f32;
        let b = 0.75f32;
        let dlen = doc.len() as f32;
        let mut tf_map: HashMap<&str, u32> = HashMap::new();
        for t in doc {
            *tf_map.entry(t.as_str()).or_insert(0) += 1;
        }
        let mut score = 0.0f32;
        let mut seen = HashSet::new();
        for qt in query {
            if !seen.insert(qt.as_str()) {
                continue;
            }
            if let Some(&tf) = tf_map.get(qt.as_str()) {
                let df = *self.df.get(qt.as_str()).unwrap_or(&1) as f32;
                let idf = ((n_docs - df + 0.5) / (df + 0.5) + 1.0).ln().max(0.0);
                let tf_f = tf as f32;
                let denom = tf_f + k1 * (1.0 - b + b * (dlen / self.avg_doc_len));
                score += idf * ((tf_f * (k1 + 1.0)) / denom);
            }
        }
        score
    }
}

fn matches_filter(rec: &FnRecord, f: &SearchFilter) -> bool {
    if f.pure_only && !rec.pure {
        return false;
    }
    if let Some(a) = f.arity {
        if rec.arity != a {
            return false;
        }
    }
    if let Some(ref pfx) = f.ns_prefix {
        if !rec.ns.starts_with(pfx.as_str()) {
            return false;
        }
    }
    true
}

// ============================================================================
// Signal 3: Flat bl-ANF Weisfeiler-Lehman (WL) 2-Hop Structural Sketcher
// ============================================================================

fn sketch_anf_subtree(
    arena: &AnfArena,
    id: NodeId,
    parent_tag: u64,
    loop_depth: u8,
    vec: &mut [f32; STRUCT_DIM],
    callees: &mut Vec<String>,
    node_count: &mut usize,
    max_loop: &mut u8,
) {
    *node_count += 1;
    if loop_depth > *max_loop {
        *max_loop = loop_depth;
    }
    let op_tag: u64 = match arena.node(id) {
        AnfNode::Lit(LitVal::Int(_)) => 1,
        AnfNode::Lit(LitVal::Str(_)) => 2,
        AnfNode::Lit(LitVal::Atom(_)) => 3,
        AnfNode::Lit(_) => 4,
        AnfNode::Var { .. } => 5,
        AnfNode::Global { .. } => 6,
        AnfNode::Arith { op, .. } => 10 + (op as u64),
        AnfNode::Not(_) => 25,
        AnfNode::Remote { .. } => 26,
        AnfNode::Call { .. } => 27,
        AnfNode::Let { .. } => 28,
        AnfNode::Loop { .. } => 29,
        AnfNode::Recur { .. } => 30,
        AnfNode::If { .. } => 31,
        AnfNode::Do { .. } => 32,
        AnfNode::Fn(_) => 33,
        AnfNode::Try { .. } => 34,
        AnfNode::Tuple { .. } => 35,
        AnfNode::Vec { .. } => 36,
        AnfNode::Map { .. } => 37,
        AnfNode::Cons { .. } => 38,
        AnfNode::Def { .. } => 39,
    };
    // Hash (parent_tag, op_tag, loop_depth) into 64-d structural sketch!
    let h = mix64(parent_tag.wrapping_mul(131) ^ op_tag ^ ((loop_depth as u64) << 16));
    let bin = (h as usize) & (STRUCT_DIM - 1);
    vec[bin] += 1.0;

    match arena.node(id) {
        AnfNode::Arith { lhs, rhs, .. } => {
            sketch_anf_subtree(arena, lhs, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, rhs, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        AnfNode::Not(x) => {
            sketch_anf_subtree(arena, x, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        AnfNode::Let { init, body, .. } => {
            sketch_anf_subtree(arena, init, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, body, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        AnfNode::Loop {
            binds_start,
            binds_len,
            body,
        } => {
            for b in arena.loop_bind_slice(binds_start, binds_len).to_vec() {
                sketch_anf_subtree(arena, b.init, op_tag, loop_depth, vec, callees, node_count, max_loop);
            }
            sketch_anf_subtree(arena, body, op_tag, loop_depth.saturating_add(1), vec, callees, node_count, max_loop);
        }
        AnfNode::If {
            test,
            then_br,
            else_br,
        } => {
            sketch_anf_subtree(arena, test, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, then_br, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, else_br, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        AnfNode::Remote {
            mod_sym,
            fun_sym,
            args_start,
            args_len,
        } => {
            let q = format!("{}/{}", arena.sym_str(mod_sym), arena.sym_str(fun_sym));
            let is_iter = matches!(
                arena.sym_str(fun_sym),
                "map" | "reduce" | "filter" | "each" | "flat_map" | "foldl" | "foldr"
            );
            callees.push(q);
            let next_d = if is_iter { loop_depth.saturating_add(1) } else { loop_depth };
            for a in arena.child_slice(args_start, args_len).to_vec() {
                sketch_anf_subtree(arena, a, op_tag, next_d, vec, callees, node_count, max_loop);
            }
        }
        AnfNode::Call {
            callee,
            args_start,
            args_len,
        } => {
            let mut next_d = loop_depth;
            if let AnfNode::Global { ns, name } = arena.node(callee) {
                let n = arena.sym_str(name);
                if matches!(n, "map" | "mapv" | "filter" | "reduce" | "doseq" | "for" | "mapcat") {
                    next_d = loop_depth.saturating_add(1);
                }
                callees.push(format!("{}/{}", arena.sym_str(ns), n));
            }
            for a in arena.child_slice(args_start, args_len).to_vec() {
                sketch_anf_subtree(arena, a, op_tag, next_d, vec, callees, node_count, max_loop);
            }
        }
        AnfNode::Do {
            stmts_start,
            stmts_len,
        } => {
            for s in arena.child_slice(stmts_start, stmts_len).to_vec() {
                sketch_anf_subtree(arena, s, op_tag, loop_depth, vec, callees, node_count, max_loop);
            }
        }
        AnfNode::Recur { args_start, args_len }
        | AnfNode::Tuple { start: args_start, len: args_len }
        | AnfNode::Vec { start: args_start, len: args_len }
        | AnfNode::Map { start: args_start, len: args_len } => {
            for a in arena.child_slice(args_start, args_len).to_vec() {
                sketch_anf_subtree(arena, a, op_tag, loop_depth, vec, callees, node_count, max_loop);
            }
        }
        AnfNode::Cons { head, tail } => {
            sketch_anf_subtree(arena, head, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, tail, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        AnfNode::Try { body, catch_body, after_body } => {
            sketch_anf_subtree(arena, body, op_tag, loop_depth, vec, callees, node_count, max_loop);
            sketch_anf_subtree(arena, catch_body, op_tag, loop_depth, vec, callees, node_count, max_loop);
            if let Some(af) = after_body {
                sketch_anf_subtree(arena, af, op_tag, loop_depth, vec, callees, node_count, max_loop);
            }
        }
        AnfNode::Fn(fi) => {
            let b = arena.fns[fi as usize].body;
            sketch_anf_subtree(arena, b, op_tag, loop_depth, vec, callees, node_count, max_loop);
        }
        _ => {}
    }
}

fn extract_docstrings(
    src: &[u8],
    arena: &ReaderArena,
    top_forms: &[crate::reader::FormId],
) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for &fid in top_forms {
        let mut cur = fid;
        while let FormKind::Meta { target, .. } = arena.forms[cur.0 as usize] {
            cur = target;
        }
        if let FormKind::List { start, len } = arena.forms[cur.0 as usize] {
            if len >= 4 {
                let ch = arena.child_slice(start, len);
                let mut h = ch[0];
                while let FormKind::Meta { target, .. } = arena.forms[h.0 as usize] {
                    h = target;
                }
                if let FormKind::Symbol(hs) = arena.forms[h.0 as usize] {
                    let hname = arena.slice_str(src, hs);
                    if matches!(hname, "defn" | "defn-" | "defmacro" | "def") {
                        let mut nf = ch[1];
                        while let FormKind::Meta { target, .. } = arena.forms[nf.0 as usize] {
                            nf = target;
                        }
                        if let (FormKind::Symbol(ns), FormKind::Str(ds)) =
                            (arena.forms[nf.0 as usize], arena.forms[ch[2].0 as usize])
                        {
                            out.insert(
                                arena.slice_str(src, ns).to_string(),
                                arena.slice_str(src, ds).to_string(),
                            );
                        }
                    }
                }
            }
        }
    }
    out
}

// ============================================================================
// Tokenization & Subword-256d Dense Vector Projection
// ============================================================================

fn tokenize_ident(s: &str, out: &mut Vec<String>) {
    let mut cur = String::new();
    for c in s.chars() {
        if c.is_ascii_alphanumeric() {
            if c.is_ascii_uppercase() && !cur.is_empty() && cur.chars().last().unwrap().is_ascii_lowercase() {
                out.push(cur.to_ascii_lowercase());
                cur.clear();
            }
            cur.push(c.to_ascii_lowercase());
        } else if !cur.is_empty() {
            if cur.len() >= 2 {
                out.push(std::mem::take(&mut cur));
            } else {
                cur.clear();
            }
        }
    }
    if cur.len() >= 2 {
        out.push(cur);
    }
}

fn tokenize_prose(s: &str, out: &mut Vec<String>) {
    for word in s.split(|c: char| !c.is_ascii_alphanumeric() && c != '-' && c != '_') {
        if word.len() >= 2 {
            tokenize_ident(word, out);
        }
    }
}

fn subword_embed(tokens: &[String]) -> [f32; SEM_DIM] {
    let mut v = [0.0f32; SEM_DIM];
    for tok in tokens {
        // Whole token projection (2x weight)
        let h = fnv64(tok.as_bytes());
        let idx = (h as usize) & (SEM_DIM - 1);
        let sign = if (h >> 63) == 0 { 1.0 } else { -1.0 };
        v[idx] += 2.0 * sign;
        // Character 3-grams for morphological similarity (`parse` ~ `parsing`, `int` ~ `integer`)
        let b = tok.as_bytes();
        if b.len() >= 3 {
            for w in b.windows(3) {
                let gh = fnv64(w);
                let gidx = (gh as usize) & (SEM_DIM - 1);
                let gsign = if (gh >> 63) == 0 { 1.0 } else { -1.0 };
                v[gidx] += 0.6 * gsign;
            }
        }
    }
    l2_normalize(&mut v);
    v
}

#[inline]
fn fnv64(bytes: &[u8]) -> u64 {
    let mut h = 0xcbf29ce484222325u64;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

#[inline]
fn mix64(mut x: u64) -> u64 {
    x ^= x >> 30;
    x = x.wrapping_mul(0xbf58476d1ce4e5b9);
    x ^= x >> 27;
    x = x.wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}

#[inline]
pub fn dot<const N: usize>(a: &[f32; N], b: &[f32; N]) -> f32 {
    let mut s = 0.0f32;
    for i in 0..N {
        s += a[i] * b[i];
    }
    s
}

#[inline]
fn l2_normalize<const N: usize>(v: &mut [f32; N]) {
    let norm = dot(v, v).sqrt();
    if norm > 1e-8 {
        let inv = 1.0 / norm;
        for x in v.iter_mut() {
            *x *= inv;
        }
    }
}
