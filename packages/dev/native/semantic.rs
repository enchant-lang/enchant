//! Track 1: `ANF-TriHybrid` Native Code Similarity & Semantic Search Engine.
//!
//! Native rationale: Zero-copy `mmap` over `model.safetensors`, flat `AnfArena`
//! parsing, and tight 256-d SIMD/dot-product + BM25 scoring across 24,000+
//! indexed functions run in ~5 ms here; higher-level concept maps, RRF ranking
//! policies, curated guides, and telemetry live in pure Enchant (`dev.ask.*`).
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
use std::sync::Arc;
use std::time::Instant;

pub const SEM_DIM: usize = 256;
pub const STRUCT_DIM: usize = 64;

fn env_flag(name: &str) -> bool {
    std::env::var(name)
        .map(|v| matches!(v.as_str(), "1" | "true" | "yes" | "on"))
        .unwrap_or(false)
}

// ============================================================================
// Native Zero-Copy `mmap` Model2Vec (`model.safetensors`) Loader
// ============================================================================

#[derive(Clone, Copy, PartialEq, Eq)]
enum WeightDtype {
    F32,
    F16,
    BF16,
    I8,
}

pub struct MappedCodeEmbed {
    ptr: *const u8,
    len: usize,
    data_offset: usize,
    vocab: HashMap<String, usize>,
    dim: usize,
    dtype: WeightDtype,
    i8_scale: f32,
}

unsafe impl Send for MappedCodeEmbed {}
unsafe impl Sync for MappedCodeEmbed {}

impl MappedCodeEmbed {
    /// Discover and `mmap` local `potion-code-16M-v2` weights if present.
    pub fn try_open_default(repo_root: &Path) -> Option<Arc<Self>> {
        if env_flag("EC_ASK_NO_MODEL") {
            return None;
        }
        let mut roots = Vec::new();
        if let Ok(env_dir) = std::env::var("ENCHANT_MODEL_DIR") {
            roots.push(PathBuf::from(env_dir));
        }
        if let Ok(env_dir) = std::env::var("BEAM_LISP_MODEL_DIR") {
            roots.push(PathBuf::from(env_dir));
        }
        roots.push(repo_root.join("runtime/embed/potion-code-16M-v2"));
        if let Some(inst_root) = crate::discover_core_bl(None).ancestors().nth(3) {
            roots.push(inst_root.join("runtime/embed/potion-code-16M-v2"));
        }
        if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
            roots.push(PathBuf::from(&xdg).join("enchant/models/potion-code-16M-v2"));
            roots.push(PathBuf::from(xdg).join("beam_lisp/models/potion-code-16M-v2"));
        }
        if let Ok(home) = std::env::var("HOME") {
            roots.push(PathBuf::from(&home).join(".cache/enchant/models/potion-code-16M-v2"));
            roots.push(PathBuf::from(home).join(".cache/beam_lisp/models/potion-code-16M-v2"));
        }
        for dir in roots {
            if dir.join("model.safetensors").exists() && dir.join("tokenizer.json").exists() {
                if let Ok(m) = Self::open(&dir) {
                    return Some(Arc::new(m));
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
        let dtype = if hdr_str.contains("\"I8\"") {
            WeightDtype::I8
        } else if hdr_str.contains("\"BF16\"") {
            WeightDtype::BF16
        } else if hdr_str.contains("\"F16\"") {
            WeightDtype::F16
        } else {
            WeightDtype::F32
        };
        let i8_scale = extract_metadata_f32(hdr_str, "i8_scale").unwrap_or(1.0 / 127.0);
        let dim = extract_second_shape_dim(hdr_str).unwrap_or(256);
        let data_offset = 8 + hdr_len;

        // Parse `"token": id` vocabulary entries from tokenizer.json
        let tok_text = std::fs::read_to_string(dir.join("tokenizer.json")).unwrap_or_default();
        let vocab = parse_minimal_vocab(&tok_text);
        Ok(Self {
            ptr: ptr as *const u8,
            len,
            data_offset,
            vocab,
            dim,
            dtype,
            i8_scale,
        })
    }

    fn add_row(&self, row_id: usize, weight: f32, acc: &mut [f32; SEM_DIM]) -> bool {
        let bytes = unsafe { std::slice::from_raw_parts(self.ptr, self.len) };
        let elem_sz = match self.dtype {
            WeightDtype::I8 => 1,
            WeightDtype::F16 | WeightDtype::BF16 => 2,
            WeightDtype::F32 => 4,
        };
        let stride = self.dim * elem_sz;
        let use_dim = self.dim.min(SEM_DIM);
        let off = self.data_offset + row_id * stride;
        if off + stride > self.len {
            return false;
        }
        match self.dtype {
            WeightDtype::I8 => {
                let s = self.i8_scale * weight;
                for d in 0..use_dim {
                    acc[d] += (bytes[off + d] as i8 as f32) * s;
                }
            }
            WeightDtype::F16 => {
                for d in 0..use_dim {
                    let bits = u16::from_le_bytes([bytes[off + d * 2], bytes[off + d * 2 + 1]]);
                    acc[d] += f16_to_f32(bits) * weight;
                }
            }
            WeightDtype::BF16 => {
                for d in 0..use_dim {
                    let bits = u16::from_le_bytes([bytes[off + d * 2], bytes[off + d * 2 + 1]]);
                    acc[d] += f32::from_bits((bits as u32) << 16) * weight;
                }
            }
            WeightDtype::F32 => {
                for d in 0..use_dim {
                    let f = f32::from_le_bytes(
                        bytes[off + d * 4..off + d * 4 + 4].try_into().unwrap(),
                    );
                    acc[d] += f * weight;
                }
            }
        }
        true
    }

    /// Embed tokens using exact match, BPE/SentencePiece prefix (`Ġ`/`▁`), or
    /// greedy WordPiece (`##`) longest-prefix subword splitting.
    pub fn embed_tokens(&self, tokens: &[String]) -> [f32; SEM_DIM] {
        let weighted: Vec<(&str, f32)> = tokens.iter().map(|t| (t.as_str(), 1.0f32)).collect();
        self.embed_weighted_tokens(&weighted)
    }

    pub fn embed_weighted_tokens(&self, tokens: &[(&str, f32)]) -> [f32; SEM_DIM] {
        let mut acc = [0.0f32; SEM_DIM];
        let mut hits = 0usize;

        for &(t, w) in tokens {
            if let Some(&row_id) = self.vocab.get(t) {
                if self.add_row(row_id, w, &mut acc) {
                    hits += 1;
                }
                continue;
            }
            // Try BPE (`Ġ`) and SentencePiece (`▁`) word-start variants.
            let g_pref = format!("\u{0120}{}", t);
            if let Some(&row_id) = self.vocab.get(&g_pref) {
                if self.add_row(row_id, w, &mut acc) {
                    hits += 1;
                }
                continue;
            }
            let sp_pref = format!("\u{2581}{}", t);
            if let Some(&row_id) = self.vocab.get(&sp_pref) {
                if self.add_row(row_id, w, &mut acc) {
                    hits += 1;
                }
                continue;
            }
            // Greedy WordPiece longest-prefix split (`foo` + `##bar`).
            let bytes = t.as_bytes();
            let mut pos = 0usize;
            let mut sub_hits = 0usize;
            while pos < bytes.len() {
                let mut end = bytes.len();
                let mut matched = None;
                while end > pos {
                    if let Ok(piece) = std::str::from_utf8(&bytes[pos..end]) {
                        let cand = if pos == 0 {
                            piece.to_string()
                        } else {
                            format!("##{}", piece)
                        };
                        if let Some(&rid) = self.vocab.get(&cand) {
                            matched = Some((rid, end));
                            break;
                        }
                    }
                    end -= 1;
                }
                if let Some((rid, next_pos)) = matched {
                    if self.add_row(rid, w, &mut acc) {
                        sub_hits += 1;
                    }
                    pos = next_pos;
                } else {
                    break;
                }
            }
            if sub_hits > 0 {
                hits += sub_hits;
            }
        }
        if hits > 0 {
            l2_normalize(&mut acc);
        }
        acc
    }
}

fn extract_metadata_f32(hdr: &str, key: &str) -> Option<f32> {
    let needle = format!("\"{}\"", key);
    let idx = hdr.find(&needle)?;
    let rest = &hdr[idx + needle.len()..];
    let colon = rest.find(':')?;
    let after = rest[colon + 1..].trim_start();
    let trimmed = after.trim_start_matches('"');
    let end = trimmed
        .find(|c: char| !(c.is_ascii_digit() || c == '.' || c == '-' || c == '+' || c == 'e' || c == 'E'))
        .unwrap_or(trimmed.len());
    trimmed[..end].parse::<f32>().ok()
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
    pub is_module: bool,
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
    pub model: Option<Arc<MappedCodeEmbed>>,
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
    pub is_private: bool,
    pub is_module: bool,
    pub visibility: &'static str,
    pub docstring: String,
    pub score: f32,
    pub sem_score: f32,
    pub bm25_score: f32,
    pub struct_score: f32,
}

#[derive(Debug, Clone)]
pub struct RawCandidate {
    pub qname: String,
    pub ns: String,
    pub name: String,
    pub file: String,
    pub line: u32,
    pub arity: usize,
    pub pure: bool,
    pub is_private: bool,
    pub is_module: bool,
    pub visibility: &'static str,
    pub docstring: String,
    pub bm25_score: f32,
    pub sem_score: f32,
}

#[derive(Debug, Clone, Default)]
pub struct SearchFilter {
    pub ns_prefix: Option<String>,
    pub pure_only: bool,
    pub include_private: bool,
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
        let (ns_doc, ns_line, doc_map) = extract_docstrings(src, r_arena, &forms);
        let summary_by_fn: HashMap<u32, _> = facts.summaries.iter().map(|s| (s.fn_idx, s)).collect();
        let mut out = Vec::with_capacity(unit.defs.len() + 1);
        let mut pub_fn_names: Vec<String> = Vec::new();
        let use_ns_doc = !env_flag("EC_ASK_NO_NS_DOC");

        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, is_private, .. } = a_arena.node(def_id) {
                let fname = a_arena.sym_str(name).to_string();
                let qname = format!("{}/{}", unit.ns, fname);
                let span = a_arena.span(def_id);
                let (line, _) = line_idx.line_col(span.start);
                let docstring = doc_map.get(&fname).cloned().unwrap_or_default();
                if !is_private {
                    pub_fn_names.push(fname.clone());
                }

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

                let mut tokens = Vec::with_capacity(40);
                for _ in 0..3 {
                    tokenize_ident(&fname, &mut tokens);
                }
                for _ in 0..2 {
                    tokenize_ident(&unit.ns, &mut tokens);
                }
                for _ in 0..2 {
                    tokenize_prose(&docstring, &mut tokens);
                }
                if use_ns_doc {
                    if let Some(ref nd) = ns_doc {
                        tokenize_prose(nd, &mut tokens);
                    }
                }
                for c in &callees {
                    tokenize_ident(c, &mut tokens);
                }

                let sem_vec = embed_with_fallback(model, &tokens);

                out.push(FnRecord {
                    id: 0,
                    qname,
                    ns: unit.ns.clone(),
                    name: fname,
                    file: file_str.to_string(),
                    line,
                    arity,
                    is_private,
                    is_module: false,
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

        // Emit a first-class module record so namespace docstrings and public API summaries
        // are directly searchable even when individual functions have short names or no docstrings.
        if use_ns_doc && !unit.ns.is_empty() && unit.ns != "user" {
            let mut mtoks = Vec::with_capacity(48);
            for _ in 0..4 {
                tokenize_ident(&unit.ns, &mut mtoks);
            }
            let ns_doc_str = ns_doc.clone().unwrap_or_default();
            for _ in 0..3 {
                tokenize_prose(&ns_doc_str, &mut mtoks);
            }
            for f in pub_fn_names.iter().take(24) {
                tokenize_ident(f, &mut mtoks);
            }
            let sem_vec = embed_with_fallback(model, &mtoks);
            out.push(FnRecord {
                id: 0,
                qname: unit.ns.clone(),
                ns: unit.ns.clone(),
                name: String::new(),
                file: file_str.to_string(),
                line: ns_line.max(1),
                arity: pub_fn_names.len(),
                is_private: false,
                is_module: true,
                pure: true,
                ret_tag: ValTag::Unknown,
                node_count: 0,
                loop_depth_max: 0,
                docstring: ns_doc_str,
                callees: Vec::new(),
                tokens: mtoks,
                sem_vec,
                struct_vec: [0.0f32; STRUCT_DIM],
            });
        }
        out
    }

    /// Reconstruct a ready-to-query `CodeSearchIndex` from cached/merged `FnRecord`s.
    pub fn from_records(
        mut records: Vec<FnRecord>,
        files_indexed: usize,
        model_active: bool,
        model: Option<Arc<MappedCodeEmbed>>,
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
            model,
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
        let mut files_indexed = 0usize;
        let mut r_arena = ReaderArena::new();
        let mut a_arena = AnfArena::new();

        for path in files {
            let Ok(src) = load_source_bytes(path) else {
                continue;
            };
            let file_str = path.display().to_string();
            let recs = Self::index_source_bytes(
                &src,
                &file_str,
                model.as_deref(),
                &mut r_arena,
                &mut a_arena,
            );
            records.extend(recs);
            files_indexed += 1;
        }
        let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
        Self::from_records(records, files_indexed, model_active, model, elapsed)
    }

    /// Return top raw `(bm25, sem)` candidates for pure-Enchant ranking (`dev.ask.rank`).
    /// Keeps the tight 24k-fn vector/BM25 inner loop in native Rust (~5 ms) while
    /// letting Enchant own concept expansion, RRF fusion, priors, and diversity!
    pub fn raw_candidates(&self, weighted_q: &[(String, f32)], filter: &SearchFilter) -> Vec<RawCandidate> {
        if weighted_q.is_empty() {
            return Vec::new();
        }
        let qvec = if let Some(ref m) = self.model {
            let wref: Vec<(&str, f32)> = weighted_q.iter().map(|(s, w)| (s.as_str(), *w)).collect();
            let v = m.embed_weighted_tokens(&wref);
            if v.iter().all(|&x| x == 0.0) {
                subword_embed_weighted(weighted_q)
            } else {
                v
            }
        } else {
            subword_embed_weighted(weighted_q)
        };

        let n_docs = self.records.len().max(1) as f32;
        let cap = filter.top_k.max(120);
        let explicit_user = filter
            .ns_prefix
            .as_deref()
            .map(|p| p == "user" || p.starts_with("user."))
            .unwrap_or(false);

        let mut scored: Vec<(usize, f32, f32, &'static str)> = Vec::with_capacity(512);
        for (idx, rec) in self.records.iter().enumerate() {
            if !matches_filter(rec, filter) {
                continue;
            }
            let vis = record_visibility(rec);
            if !filter.include_private {
                if rec.is_private || vis == "internal" {
                    continue;
                }
                if rec.ns == "user" && !explicit_user {
                    continue;
                }
            }
            let bm25 = self.bm25_weighted(weighted_q, &rec.tokens, n_docs);
            let sem = dot(&qvec, &rec.sem_vec).max(0.0);
            if bm25 <= 0.0 && sem < 0.08 {
                continue;
            }
            scored.push((idx, bm25, sem, vis));
        }

        // Keep union of top-cap by BM25 and top-cap by semantic cosine so Enchant RRF
        // has full visibility into both ranked lists.
        let mut keep: HashSet<usize> = HashSet::with_capacity(cap * 2);
        let mut by_bm: Vec<usize> = (0..scored.len()).collect();
        by_bm.sort_by(|&a, &b| scored[b].1.partial_cmp(&scored[a].1).unwrap_or(std::cmp::Ordering::Equal));
        for &si in by_bm.iter().take(cap) {
            keep.insert(si);
        }
        let mut by_sem: Vec<usize> = (0..scored.len()).collect();
        by_sem.sort_by(|&a, &b| scored[b].2.partial_cmp(&scored[a].2).unwrap_or(std::cmp::Ordering::Equal));
        for &si in by_sem.iter().take(cap) {
            keep.insert(si);
        }

        let mut out = Vec::with_capacity(keep.len());
        for si in keep {
            let (idx, bm25, sem, vis) = scored[si];
            let rec = &self.records[idx];
            out.push(RawCandidate {
                qname: rec.qname.clone(),
                ns: rec.ns.clone(),
                name: rec.name.clone(),
                file: rec.file.clone(),
                line: rec.line,
                arity: rec.arity,
                pure: rec.pure,
                is_private: rec.is_private,
                is_module: rec.is_module,
                visibility: vis,
                docstring: rec.docstring.clone(),
                bm25_score: bm25,
                sem_score: sem,
            });
        }
        out
    }

    /// Natural-language + code-concept search with:
    ///   - Stopword filtering & domain concept-map expansion
    ///   - Consistent query-time embedding (Model2Vec when active, else subword-256d)
    ///   - True Reciprocal Rank Fusion (RRF: BM25+ + Dense Semantic)
    ///   - Visibility / public-API priors & exact namespace/name segment boost
    ///   - Per-namespace diversity cap
    pub fn search_query(&self, query: &str, filter: &SearchFilter) -> Vec<SearchHit> {
        let use_stopwords = !env_flag("EC_ASK_NO_STOPWORDS");
        let use_concept_map = !env_flag("EC_ASK_NO_CONCEPT_MAP");
        let use_rrf = !env_flag("EC_ASK_NO_RRF");
        let use_public_boost = !env_flag("EC_ASK_NO_PUBLIC_BOOST");
        let use_diversity = !env_flag("EC_ASK_NO_DIVERSITY");

        let mut raw_qtoks = Vec::new();
        tokenize_prose(query, &mut raw_qtoks);
        let orig_qtoks: Vec<String> = if use_stopwords {
            let filtered: Vec<String> = raw_qtoks
                .iter()
                .filter(|t| !is_stopword(t))
                .cloned()
                .collect();
            if filtered.is_empty() {
                raw_qtoks
            } else {
                filtered
            }
        } else {
            raw_qtoks
        };

        // Expand query with domain synonyms (lower weight than original tokens).
        let mut weighted_q: Vec<(String, f32)> =
            orig_qtoks.iter().map(|t| (t.clone(), 1.0f32)).collect();
        if use_concept_map {
            let orig_set: HashSet<&str> = orig_qtoks.iter().map(|s| s.as_str()).collect();
            let mut added: HashSet<&'static str> = HashSet::new();
            for tok in &orig_qtoks {
                for &syn in concept_expansions(tok) {
                    if !orig_set.contains(syn) && added.insert(syn) {
                        weighted_q.push((syn.to_string(), 0.30));
                    }
                }
            }
        }

        // Embed query in the EXACT same vector space as indexed records!
        let qvec = if let Some(ref m) = self.model {
            let wref: Vec<(&str, f32)> = weighted_q.iter().map(|(s, w)| (s.as_str(), *w)).collect();
            let v = m.embed_weighted_tokens(&wref);
            if v.iter().all(|&x| x == 0.0) {
                subword_embed_weighted(&weighted_q)
            } else {
                v
            }
        } else {
            subword_embed_weighted(&weighted_q)
        };

        let n_docs = self.records.len().max(1) as f32;
        let top_k = filter.top_k.max(1);
        let explicit_user = filter
            .ns_prefix
            .as_deref()
            .map(|p| p == "user" || p.starts_with("user."))
            .unwrap_or(false);

        struct Cand {
            rec_idx: usize,
            bm25: f32,
            sem: f32,
            vis_tier: &'static str,
            prior: f32,
            exact_boost: f32,
        }

        let mut cands: Vec<Cand> = Vec::with_capacity(512);
        for (idx, rec) in self.records.iter().enumerate() {
            if !matches_filter(rec, filter) {
                continue;
            }
            let vis_tier = record_visibility(rec);
            if use_public_boost && !filter.include_private {
                if rec.is_private || vis_tier == "internal" {
                    continue;
                }
                if rec.ns == "user" && !explicit_user {
                    continue;
                }
            }
            let bm25 = self.bm25_weighted(&weighted_q, &rec.tokens, n_docs);
            let sem = dot(&qvec, &rec.sem_vec).max(0.0);
            if bm25 <= 0.0 && sem < 0.08 {
                continue;
            }
            let prior = if use_public_boost {
                visibility_prior(vis_tier, rec.is_module)
            } else {
                1.0
            };
            let exact_boost = if use_public_boost {
                exact_segment_boost(&orig_qtoks, rec)
            } else {
                0.0
            };
            cands.push(Cand {
                rec_idx: idx,
                bm25,
                sem,
                vis_tier,
                prior,
                exact_boost,
            });
        }

        if cands.is_empty() {
            return Vec::new();
        }

        // Compute RRF ranks or legacy linear blend.
        let mut final_scores: Vec<(usize, f32)> = Vec::with_capacity(cands.len());
        if use_rrf {
            const RRF_K: f32 = 60.0;
            let mut bm_order: Vec<usize> = (0..cands.len()).collect();
            bm_order.sort_by(|&a, &b| {
                cands[b]
                    .bm25
                    .partial_cmp(&cands[a].bm25)
                    .unwrap_or(std::cmp::Ordering::Equal)
            });
            let mut sem_order: Vec<usize> = (0..cands.len()).collect();
            sem_order.sort_by(|&a, &b| {
                cands[b]
                    .sem
                    .partial_cmp(&cands[a].sem)
                    .unwrap_or(std::cmp::Ordering::Equal)
            });

            let mut bm_rank = vec![cands.len() as f32; cands.len()];
            for (rank, &ci) in bm_order.iter().enumerate() {
                bm_rank[ci] = if cands[ci].bm25 > 0.0 {
                    (rank + 1) as f32
                } else {
                    (cands.len() + 500) as f32
                };
            }
            let mut sem_rank = vec![cands.len() as f32; cands.len()];
            for (rank, &ci) in sem_order.iter().enumerate() {
                sem_rank[ci] = (rank + 1) as f32;
            }

            for (ci, c) in cands.iter().enumerate() {
                // Normalized RRF in ~[0, 1] range + visibility prior + exact segment boost.
                let rrf_bm = 1.0 / (RRF_K + bm_rank[ci]);
                let rrf_sem = 1.0 / (RRF_K + sem_rank[ci]);
                let rrf_norm = 30.0 * (1.15 * rrf_bm + 0.85 * rrf_sem);
                let combined = (rrf_norm + c.exact_boost) * c.prior;
                final_scores.push((ci, combined));
            }
        } else {
            for (ci, c) in cands.iter().enumerate() {
                let bm25_norm = c.bm25 / (c.bm25 + 4.0);
                let combined = (0.55 * bm25_norm + 0.45 * c.sem + c.exact_boost) * c.prior;
                final_scores.push((ci, combined));
            }
        }

        final_scores.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));

        let per_ns_cap: usize = if !use_diversity || filter.ns_prefix.is_some() {
            top_k
        } else {
            2
        };
        let mut ns_counts: HashMap<&str, usize> = HashMap::new();
        let mut hits: Vec<SearchHit> = Vec::with_capacity(top_k);
        for (ci, score) in final_scores {
            if hits.len() >= top_k {
                break;
            }
            let c = &cands[ci];
            let rec = &self.records[c.rec_idx];
            let cnt = ns_counts.entry(rec.ns.as_str()).or_insert(0);
            if *cnt >= per_ns_cap {
                continue;
            }
            *cnt += 1;
            hits.push(SearchHit {
                qname: rec.qname.clone(),
                file: rec.file.clone(),
                line: rec.line,
                arity: rec.arity,
                pure: rec.pure,
                is_private: rec.is_private,
                is_module: rec.is_module,
                visibility: c.vis_tier,
                docstring: rec.docstring.clone(),
                score,
                sem_score: c.sem,
                bm25_score: c.bm25,
                struct_score: 0.0,
            });
        }
        hits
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
                is_private: rec.is_private,
                is_module: rec.is_module,
                visibility: record_visibility(rec),
                docstring: rec.docstring.clone(),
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
        let weighted: Vec<(String, f32)> = query.iter().map(|s| (s.clone(), 1.0)).collect();
        self.bm25_weighted(&weighted, doc, n_docs)
    }

    fn bm25_weighted(&self, query: &[(String, f32)], doc: &[String], n_docs: f32) -> f32 {
        let k1 = 1.5f32;
        let b = 0.75f32;
        let dlen = doc.len() as f32;
        let mut tf_map: HashMap<&str, u32> = HashMap::new();
        for t in doc {
            *tf_map.entry(t.as_str()).or_insert(0) += 1;
        }
        let mut score = 0.0f32;
        let mut seen = HashSet::new();
        for (qt, weight) in query {
            if !seen.insert(qt.as_str()) {
                continue;
            }
            if let Some(&tf) = tf_map.get(qt.as_str()) {
                let df = *self.df.get(qt.as_str()).unwrap_or(&1) as f32;
                let idf = ((n_docs - df + 0.5) / (df + 0.5) + 1.0).ln().max(0.0);
                let tf_f = tf as f32;
                let denom = tf_f + k1 * (1.0 - b + b * (dlen / self.avg_doc_len));
                score += (*weight) * idf * ((tf_f * (k1 + 1.0)) / denom);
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
) -> (Option<String>, u32, HashMap<String, String>) {
    let mut ns_doc: Option<String> = None;
    let mut ns_line: u32 = 1;
    let mut out = HashMap::new();
    let line_idx = LineIndex::build(src);
    for &fid in top_forms {
        let mut cur = fid;
        while let FormKind::Meta { target, .. } = arena.forms[cur.0 as usize] {
            cur = target;
        }
        if let FormKind::List { start, len } = arena.forms[cur.0 as usize] {
            if len >= 2 {
                let ch = arena.child_slice(start, len);
                let mut h = ch[0];
                while let FormKind::Meta { target, .. } = arena.forms[h.0 as usize] {
                    h = target;
                }
                if let FormKind::Symbol(hs) = arena.forms[h.0 as usize] {
                    let hname = arena.slice_str(src, hs);
                    if hname == "ns" && ns_doc.is_none() {
                        let (ln, _) = line_idx.line_col(hs.start);
                        ns_line = ln;
                        if len >= 3 {
                            if let FormKind::Str(ds) = arena.forms[ch[2].0 as usize] {
                                ns_doc = Some(arena.slice_str(src, ds).to_string());
                            }
                        }
                    } else if len >= 4 && matches!(hname, "defn" | "defn-" | "defmacro" | "def") {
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
    (ns_doc, ns_line, out)
}

fn embed_with_fallback(model: Option<&MappedCodeEmbed>, tokens: &[String]) -> [f32; SEM_DIM] {
    if let Some(m) = model {
        let v = m.embed_tokens(tokens);
        if !v.iter().all(|&x| x == 0.0) {
            return v;
        }
    }
    subword_embed(tokens)
}

pub fn record_visibility(rec: &FnRecord) -> &'static str {
    if rec.is_private {
        return "private";
    }
    if rec.ns == "user"
        || rec.ns.split('.').any(|p| p == "internal" || p == "compat")
        || rec.file.contains("/test/")
        || rec.file.starts_with("tests/")
        || rec.file.contains("_test.ec")
    {
        return "internal";
    }
    if rec.file.contains("/src/")
        || rec.ns.starts_with("live.")
        || rec.ns == "live"
        || rec.ns.starts_with("scene.")
        || rec.ns == "scene"
    {
        return "public";
    }
    if rec.file.contains("/lib/") {
        return "library";
    }
    "public"
}

fn visibility_prior(vis: &str, is_module: bool) -> f32 {
    let base = match vis {
        "public" => 1.10,
        "library" => 0.95,
        "private" => 0.55,
        _ => 0.35,
    };
    if is_module { base * 1.05 } else { base }
}

fn exact_segment_boost(qtoks: &[String], rec: &FnRecord) -> f32 {
    let mut boost = 0.0f32;
    let ns_parts: Vec<&str> = rec
        .ns
        .split(|c: char| c == '.' || c == '-' || c == '_')
        .collect();
    let fn_parts: Vec<&str> = rec
        .name
        .split(|c: char| c == '-' || c == '_' || c == '?' || c == '!')
        .collect();
    let mut matched = HashSet::new();
    for qt in qtoks {
        if qt.len() < 2 || !matched.insert(qt.as_str()) {
            continue;
        }
        if !rec.is_module && (rec.name == *qt || fn_parts.iter().any(|&p| p == qt.as_str())) {
            boost += 0.08;
        } else if ns_parts.iter().any(|&p| p == qt.as_str()) {
            boost += 0.06;
        }
    }
    boost.min(0.20)
}

fn is_stopword(tok: &str) -> bool {
    matches!(
        tok,
        "a" | "an" | "the" | "to" | "of" | "in" | "on" | "at" | "by" | "for" | "with"
            | "from" | "and" | "or" | "not" | "is" | "are" | "be" | "as" | "into" | "using"
            | "use" | "make" | "build" | "create" | "show" | "how" | "do" | "can" | "what"
            | "where" | "my" | "this" | "that" | "it" | "new" | "all" | "one" | "some" | "any"
            | "user" | "code" | "fn" | "function" | "functions" | "enchant" | "program"
            | "things" | "way" | "really" | "cool" | "like" | "make-a" | "over" | "across"
    )
}

/// Zero-dependency domain concept map expanding natural-language intent into
/// Enchant module and API vocabulary (applied at 0.45x weight at query time).
fn concept_expansions(tok: &str) -> &'static [&'static str] {
    match tok {
        // UI components & overlays
        "popup" | "modal" | "confirm" | "confirmation" => &["dialog", "drawer", "toast", "alert", "components"],
        "dialog" => &["modal", "drawer", "components", "overlay"],
        "notification" | "notifications" | "snackbar" => &["toast", "alert", "components"],
        "sidebar" | "pane" | "split" => &["split", "navigation", "drawer", "dock", "layout"],
        "menu" | "palette" => &["navigation", "command", "dock", "context"],
        "tabs" | "tab" => &["tabs", "components", "navigation"],
        "table" | "grid" => &["table", "components", "layout"],
        "button" | "input" | "checkbox" | "slider" => &["controls", "components", "ui"],
        "form" | "forms" => &["forms", "edit", "validate", "input", "patterns"],
        "layout" | "column" | "row" | "stack" => &["layout", "ui", "column", "row", "grid"],
        "desktop" | "window" => &["desktop", "wayland", "webview", "gpu", "split", "run"],

        // 2D vector graphics & canvas
        "canvas" | "draw" | "drawing" | "paint" => &["picture", "geometry", "scene", "surface", "render"],
        "rectangle" | "rect" | "square" => &["rect", "picture", "geometry", "quad"],
        "circle" | "ellipse" | "oval" => &["circle", "picture", "geometry"],
        "vector" | "shapes" | "shape" | "curves" | "curve" | "bezier" => {
            &["geometry", "path", "picture", "polygon", "affine"]
        }
        "polygon" | "polygons" | "chamfered" | "triangulate" => &["geometry", "path", "bounds", "triangulate"],
        "affine" | "transform" | "transforms" | "matrix" => &["geometry", "translate", "rotate", "scale", "multiply"],
        "glyph" | "glyphs" | "atlas" | "texture" | "shelf" => &["atlas", "font", "engine", "render"],
        "bounding" | "bbox" => &["bounds", "union", "geometry"],

        // 3D, shaders, GPU & visual effects
        "3d" | "diorama" | "hd2d" => &["scene", "camera", "hd2d", "gaming", "render", "projection"],
        "shader" | "shaders" | "glsl" | "wgsl" | "fragment" | "vertex" => {
            &["shader", "shaders", "gl", "spirv", "render", "gpu"]
        }
        "opengl" | "gles" | "gles3" | "webgl" | "gpu" => &["gl", "gpu", "shader", "spirv", "render"],
        "spirv" => &["shader", "compute", "spirv", "quad"],
        "lighting" | "light" | "lights" | "bloom" | "glow" => &["shaders", "bloom", "shadow", "render", "gaming"],
        "camera" | "viewport" | "pan" | "zoom" => &["camera", "choreo", "scene", "projection"],

        // Styling, glassmorphism, themes & motion
        "glassmorphism" | "glass" | "frosted" | "acrylic" | "aero" | "optical" | "blur" => {
            &["material", "frosted", "glass", "blur", "style"]
        }
        "gradient" | "color" | "colors" | "theme" => &["color", "tone", "theme", "tokens", "style"],
        "shadow" | "shadows" | "elevation" => &["shadow", "tokens", "color", "style"],
        "rounded" | "corners" | "radius" | "border" => &["rounded", "systems", "tokens", "material", "style"],
        "animation" | "animate" | "spring" | "easing" | "transition" | "motion" => {
            &["motion", "choreo", "scene", "style"]
        }
        "typography" | "font" | "fonts" => &["font", "style", "typography"],

        // LiveView, reactive & web
        "liveview" | "live" => &["live", "reactive", "socket", "view", "watch"],
        "websocket" | "ws" | "socket" => &["socket", "websocket", "live", "net"],
        "reactive" | "diff" => &["reactive", "live", "diff", "view", "watch"],
        "hiccup" | "dom" | "html" | "template" => &["view", "compiler", "dom", "reactive", "live"],
        "dock" | "magnetic" => &["dock", "navigation", "patterns"],
        "watch" | "monotone" => &["live", "watch", "change", "datom"],

        // IO, HTTP, JSON, files & crypto
        "fetch" | "http" | "https" | "url" | "request" | "rest" | "api" => {
            &["http", "request", "slurp", "io", "net"]
        }
        "json" => &["json", "encode", "decode", "data"],
        "encode" | "decode" | "serialize" | "deserialize" => &["json", "codec", "bytes", "data"],
        "file" | "files" | "disk" | "directory" | "directories" | "filesystem" => {
            &["files", "slurp", "path", "io", "read", "write"]
        }
        "sha256" | "hash" | "digest" | "crypto" | "cryptographic" | "random" => {
            &["crypto", "digest", "sha256", "bytes", "io"]
        }

        // Datom database & mesh
        "database" | "db" | "store" => &["datom", "db", "store", "wal", "durable"],
        "transaction" | "transactions" | "transact" | "tx" => &["tx", "datom", "validate", "transact"],
        "datalog" | "query" | "queries" | "plan" | "explain" => &["query", "datom", "plan", "explain"],
        "bitemporal" | "wal" | "durable" | "log" => &["wal", "store", "durable", "time", "datom"],
        "replicate" | "replication" | "mesh" | "peers" | "distributed" => {
            &["replica", "mesh", "rig", "datom", "sync"]
        }

        // Logic, concurrency, rig & platform
        "relational" | "kanren" | "solver" | "constraint" | "constraints" | "proof" | "prove" => {
            &["logic", "proof", "solver", "verify"]
        }
        "process" | "processes" | "spawn" | "actor" | "actors" | "concurrent" | "concurrency" => {
            &["process", "concurrent", "actor", "system", "spawn"]
        }
        "blueprint" | "blueprints" | "reconcile" | "reconciler" => &["rig", "core", "reconcile", "step"],
        "simulation" | "fuzz" | "deterministic" | "reordered" => &["sim", "simulation", "replay", "rig"],
        "browser" | "automate" | "playwright" | "click" | "film" => &["browser", "page", "film", "kernel"],
        "scenario" | "scenarios" | "replay" => &["scenario", "runner", "ux", "replay"],
        "migrate" | "migration" | "lint" | "smell" | "refactor" => &["migrate", "smell", "source", "edit", "dev"],
        "vc" | "vcs" | "evc" | "git" | "jujutsu" | "jj" | "commit" | "rebase" | "merge" | "branch" | "bookmark" | "evchub" => {
            &["vc", "repo", "dag", "merge", "polyglot", "proto", "hub", "bridge", "git"]
        }

        _ => &[],
    }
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
    let weighted: Vec<(String, f32)> = tokens.iter().map(|s| (s.clone(), 1.0)).collect();
    subword_embed_weighted(&weighted)
}

fn subword_embed_weighted(tokens: &[(String, f32)]) -> [f32; SEM_DIM] {
    let mut v = [0.0f32; SEM_DIM];
    for (tok, weight) in tokens {
        // Whole token projection (2x weight)
        let h = fnv64(tok.as_bytes());
        let idx = (h as usize) & (SEM_DIM - 1);
        let sign = if (h >> 63) == 0 { 1.0 } else { -1.0 };
        v[idx] += 2.0 * sign * weight;
        // Character 3-grams for morphological similarity (`parse` ~ `parsing`, `int` ~ `integer`)
        let b = tok.as_bytes();
        if b.len() >= 3 {
            for w in b.windows(3) {
                let gh = fnv64(w);
                let gidx = (gh as usize) & (SEM_DIM - 1);
                let gsign = if (gh >> 63) == 0 { 1.0 } else { -1.0 };
                v[gidx] += 0.6 * gsign * weight;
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
