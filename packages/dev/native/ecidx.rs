//! Track 5: Persistent Content-Addressed `.ecidx` Code Graph, Live Overlap Radar &
//! Semantic Contract-Drift Oracle.
//!
//! Three zero-dependency native primitives built directly on top of `ANF-TriHybrid`:
//!   1. **Incremental `.ecidx` Binary Cache (`enchant-native index`)**:
//!      Stores per-file `(path, mtime, len, sha256)` + precomputed `FnRecord`s (including
//!      256-d semantic vectors & 64-d `bl-ANF` WL structural sketches). Unchanged files
//!      skip disk reads, parsing, ANF compilation, and embedding completely — dropping
//!      16,470-function queries from ~450 ms cold to ~20–40 ms warm incremental!
//!   2. **Live Overlap Radar (`enchant-native radar`)**:
//!      Compiles a newly edited file and scans every `defn` against the `.ecidx` corpus
//!      in milliseconds, warning about high-overlap algorithmic twins before duplicates
//!      ever land in git (`[REUSE]`, `[UNIFY]`, `[OVERLAP]`).
//!   3. **Semantic Diff & Contract-Drift Oracle (`enchant-native drift`)**:
//!      Compares two versions of a file (or `--git <rev> <file>`) in flat `bl-ANF`,
//!      flagging silent purity regressions (`pure: true -> false`), newly introduced
//!      `datalog/n+1-read` loops, breaking public API/arity changes, loop-depth spikes,
//!      and major structural rewrites — with `--json` output for CI / LSP / agent hooks.

use crate::anf::{AnfArena, AnfNode, Compiler, NodeId};
use crate::facts::ValTag;
use crate::literate::load_source_bytes;
use crate::mem::MemStats;
use crate::native_store::sha256;
use crate::reader::{Reader, ReaderArena};
use crate::semantic::{
    dot, CodeSearchIndex, FnRecord, MappedCodeEmbed, SEM_DIM, STRUCT_DIM,
};
use crate::tools::collect_target_files;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Instant, UNIX_EPOCH};

const ECIDX_MAGIC: &[u8; 8] = b"ECIDX\x00\x03\x00";
pub const DEFAULT_ECIDX_PATH: &str = ".enchant-cache/code.ecidx";

#[derive(Clone)]
pub struct CachedFile {
    pub path: String,
    pub mtime_secs: u64,
    pub mtime_nanos: u32,
    pub byte_len: u64,
    pub sha256: [u8; 32],
    pub fns: Vec<FnRecord>,
}

#[derive(Debug, Default, Clone)]
pub struct EcidxStats {
    pub total_files: usize,
    pub cached_files: usize,
    pub reindexed_files: usize,
    pub total_fns: usize,
    pub load_ms: f64,
    pub reindex_ms: f64,
    pub save_ms: f64,
    pub index_bytes: usize,
    pub used_cache: bool,
}

// ============================================================================
// Binary `.ecidx` Serialization / Deserialization (Zero Dependencies)
// ============================================================================

fn put_u8(buf: &mut Vec<u8>, v: u8) {
    buf.push(v);
}
fn put_u32(buf: &mut Vec<u8>, v: u32) {
    buf.extend_from_slice(&v.to_le_bytes());
}
fn put_u64(buf: &mut Vec<u8>, v: u64) {
    buf.extend_from_slice(&v.to_le_bytes());
}
fn put_str(buf: &mut Vec<u8>, s: &str) {
    let b = s.as_bytes();
    put_u32(buf, b.len() as u32);
    buf.extend_from_slice(b);
}
fn put_str_vec(buf: &mut Vec<u8>, xs: &[String]) {
    put_u32(buf, xs.len() as u32);
    for s in xs {
        put_str(buf, s);
    }
}
/// Quantize a float vector to `i8` with a per-vector max-abs `f32` scale (4x smaller on disk).
fn put_q8_arr<const N: usize>(buf: &mut Vec<u8>, arr: &[f32; N]) {
    let mut max_abs = 0.0f32;
    for &f in arr {
        let a = f.abs();
        if a > max_abs {
            max_abs = a;
        }
    }
    let scale = if max_abs > 1e-8 { max_abs / 127.0 } else { 0.0 };
    buf.extend_from_slice(&scale.to_le_bytes());
    let inv = if scale > 0.0 { 1.0 / scale } else { 0.0 };
    for &f in arr {
        let q = (f * inv).round().clamp(-127.0, 127.0) as i8;
        buf.push(q as u8);
    }
}

struct Cursor<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }
    fn get_bytes(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.pos + n > self.data.len() {
            return Err("truncated .ecidx".into());
        }
        let s = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }
    fn get_u8(&mut self) -> Result<u8, String> {
        Ok(self.get_bytes(1)?[0])
    }
    fn get_u32(&mut self) -> Result<u32, String> {
        let b = self.get_bytes(4)?;
        Ok(u32::from_le_bytes(b.try_into().unwrap()))
    }
    fn get_u64(&mut self) -> Result<u64, String> {
        let b = self.get_bytes(8)?;
        Ok(u64::from_le_bytes(b.try_into().unwrap()))
    }
    fn get_str(&mut self) -> Result<String, String> {
        let n = self.get_u32()? as usize;
        let b = self.get_bytes(n)?;
        Ok(String::from_utf8_lossy(b).into_owned())
    }
    fn get_str_vec(&mut self) -> Result<Vec<String>, String> {
        let n = self.get_u32()? as usize;
        let mut out = Vec::with_capacity(n);
        for _ in 0..n {
            out.push(self.get_str()?);
        }
        Ok(out)
    }
    fn get_q8_arr<const N: usize>(&mut self) -> Result<[f32; N], String> {
        let sb = self.get_bytes(4)?;
        let scale = f32::from_le_bytes(sb.try_into().unwrap());
        let qb = self.get_bytes(N)?;
        let mut out = [0.0f32; N];
        if scale > 0.0 {
            for i in 0..N {
                out[i] = (qb[i] as i8 as f32) * scale;
            }
        }
        Ok(out)
    }
}

fn tag_to_u8(t: ValTag) -> u8 {
    match t {
        ValTag::Unknown => 0,
        ValTag::Int => 1,
        ValTag::Float => 2,
        ValTag::Bool => 3,
        ValTag::Nil => 4,
        ValTag::ByteSlice => 5,
    }
}
fn u8_to_tag(v: u8) -> ValTag {
    match v {
        1 => ValTag::Int,
        2 => ValTag::Float,
        3 => ValTag::Bool,
        4 => ValTag::Nil,
        5 => ValTag::ByteSlice,
        _ => ValTag::Unknown,
    }
}

pub fn save_ecidx(path: &Path, model_active: bool, files: &[CachedFile]) -> Result<usize, String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {}", parent.display(), e))?;
        }
    }
    let mut buf = Vec::with_capacity(files.len() * 4096 + 64);
    buf.extend_from_slice(ECIDX_MAGIC);
    put_u8(&mut buf, if model_active { 1 } else { 0 });
    put_u32(&mut buf, files.len() as u32);
    for f in files {
        put_str(&mut buf, &f.path);
        put_u64(&mut buf, f.mtime_secs);
        put_u32(&mut buf, f.mtime_nanos);
        put_u64(&mut buf, f.byte_len);
        buf.extend_from_slice(&f.sha256);
        put_u32(&mut buf, f.fns.len() as u32);
        for r in &f.fns {
            put_str(&mut buf, &r.qname);
            put_str(&mut buf, &r.ns);
            put_str(&mut buf, &r.name);
            put_u32(&mut buf, r.line);
            put_u32(&mut buf, r.arity as u32);
            put_u8(&mut buf, if r.is_private { 1 } else { 0 });
            put_u8(&mut buf, if r.is_module { 1 } else { 0 });
            put_u8(&mut buf, if r.pure { 1 } else { 0 });
            put_u8(&mut buf, tag_to_u8(r.ret_tag));
            put_u32(&mut buf, r.node_count as u32);
            put_u8(&mut buf, r.loop_depth_max);
            put_str(&mut buf, &r.docstring);
            put_str_vec(&mut buf, &r.callees);
            put_str_vec(&mut buf, &r.tokens);
            put_q8_arr(&mut buf, &r.sem_vec);
            put_q8_arr(&mut buf, &r.struct_vec);
        }
    }
    let tmp = path.with_extension("ecidx.tmp");
    fs::write(&tmp, &buf).map_err(|e| format!("write {}: {}", tmp.display(), e))?;
    fs::rename(&tmp, path).map_err(|e| format!("rename {}: {}", path.display(), e))?;
    Ok(buf.len())
}

pub fn load_ecidx(path: &Path) -> Result<(bool, Vec<CachedFile>, usize), String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {}", path.display(), e))?;
    let total_bytes = data.len();
    let mut c = Cursor::new(&data);
    let magic = c.get_bytes(8)?;
    if magic != ECIDX_MAGIC {
        return Err("invalid .ecidx magic/version".into());
    }
    let model_active = c.get_u8()? != 0;
    let file_count = c.get_u32()? as usize;
    let mut files = Vec::with_capacity(file_count);
    for _ in 0..file_count {
        let fpath = c.get_str()?;
        let mtime_secs = c.get_u64()?;
        let mtime_nanos = c.get_u32()?;
        let byte_len = c.get_u64()?;
        let mut hash = [0u8; 32];
        hash.copy_from_slice(c.get_bytes(32)?);
        let fn_count = c.get_u32()? as usize;
        let mut fns = Vec::with_capacity(fn_count);
        for _ in 0..fn_count {
            let qname = c.get_str()?;
            let ns = c.get_str()?;
            let name = c.get_str()?;
            let line = c.get_u32()?;
            let arity = c.get_u32()? as usize;
            let is_private = c.get_u8()? != 0;
            let is_module = c.get_u8()? != 0;
            let pure = c.get_u8()? != 0;
            let ret_tag = u8_to_tag(c.get_u8()?);
            let node_count = c.get_u32()? as usize;
            let loop_depth_max = c.get_u8()?;
            let docstring = c.get_str()?;
            let callees = c.get_str_vec()?;
            let tokens = c.get_str_vec()?;
            let sem_vec = c.get_q8_arr::<SEM_DIM>()?;
            let struct_vec = c.get_q8_arr::<STRUCT_DIM>()?;
            fns.push(FnRecord {
                id: 0,
                qname,
                ns,
                name,
                file: fpath.clone(),
                line,
                arity,
                is_private,
                is_module,
                pure,
                ret_tag,
                node_count,
                loop_depth_max,
                docstring,
                callees,
                tokens,
                sem_vec,
                struct_vec,
            });
        }
        files.push(CachedFile {
            path: fpath,
            mtime_secs,
            mtime_nanos,
            byte_len,
            sha256: hash,
            fns,
        });
    }
    Ok((model_active, files, total_bytes))
}

fn file_stat(p: &Path) -> Option<(u64, u32, u64)> {
    let md = fs::metadata(p).ok()?;
    let dur = md.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    Some((dur.as_secs(), dur.subsec_nanos(), md.len()))
}

/// Load `.ecidx` incrementally: stat files, skip unchanged ones, re-index ONLY modified/added files!
pub fn load_or_update(
    cache_path: &Path,
    paths: &[String],
    repo_root: &Path,
    write_back: bool,
) -> Result<(CodeSearchIndex, EcidxStats), String> {
    let t_total = Instant::now();
    let mut stats = EcidxStats::default();

    let t_load = Instant::now();
    let mut cached_map: HashMap<String, CachedFile> = HashMap::new();
    let mut cached_model_active = false;
    if cache_path.is_file() {
        if let Ok((ma, list, bytes)) = load_ecidx(cache_path) {
            cached_model_active = ma;
            stats.index_bytes = bytes;
            stats.used_cache = true;
            for cf in list {
                cached_map.insert(cf.path.clone(), cf);
            }
        }
    }
    stats.load_ms = t_load.elapsed().as_secs_f64() * 1000.0;

    let model = MappedCodeEmbed::try_open_default(repo_root);
    let model_active = model.is_some();
    let model_changed = stats.used_cache && (cached_model_active != model_active);

    // If no paths supplied, serve directly from the cached file list (refreshing changed files on disk!)
    let target_files: Vec<PathBuf> = if paths.is_empty() && !cached_map.is_empty() {
        let mut v: Vec<PathBuf> = cached_map.keys().map(PathBuf::from).collect();
        v.sort();
        v
    } else {
        collect_target_files(paths)
    };

    let t_reidx = Instant::now();
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();
    let mut out_files: Vec<CachedFile> = Vec::with_capacity(target_files.len());
    let mut dirty = model_changed || !stats.used_cache;

    for path in &target_files {
        let pstr = path.display().to_string();
        let Some((ms, mn, blen)) = file_stat(path) else {
            continue;
        };
        if !model_changed {
            let unchanged = cached_map.get(&pstr).map(|prev| prev.mtime_secs == ms && prev.mtime_nanos == mn && prev.byte_len == blen).unwrap_or(false);
            if unchanged {
                stats.cached_files += 1;
                if let Some(prev) = cached_map.remove(&pstr) {
                    out_files.push(prev);
                }
                continue;
            }
        }
        // Changed or new file: read bytes, compute SHA-256; if content hash still matches prev, reuse fns!
        let Ok(raw_disk) = fs::read(path) else {
            continue;
        };
        let hash = sha256(&raw_disk);
        if !model_changed {
            let same_hash = cached_map.get(&pstr).map(|prev| prev.sha256 == hash).unwrap_or(false);
            if same_hash {
                if let Some(mut updated) = cached_map.remove(&pstr) {
                    updated.mtime_secs = ms;
                    updated.mtime_nanos = mn;
                    updated.byte_len = blen;
                    stats.cached_files += 1;
                    dirty = true;
                    out_files.push(updated);
                    continue;
                }
            }
        }
        let Ok(src) = load_source_bytes(path) else {
            continue;
        };
        let fns = CodeSearchIndex::index_source_bytes(
            &src,
            &pstr,
            model.as_deref(),
            &mut r_arena,
            &mut a_arena,
        );
        stats.reindexed_files += 1;
        dirty = true;
        out_files.push(CachedFile {
            path: pstr,
            mtime_secs: ms,
            mtime_nanos: mn,
            byte_len: blen,
            sha256: hash,
            fns,
        });
    }

    if !cached_map.is_empty() {
        dirty = true;
    }
    stats.reindex_ms = t_reidx.elapsed().as_secs_f64() * 1000.0;
    stats.total_files = out_files.len();

    if write_back && dirty && !out_files.is_empty() {
        let t_save = Instant::now();
        stats.index_bytes = save_ecidx(cache_path, model_active, &out_files)?;
        stats.save_ms = t_save.elapsed().as_secs_f64() * 1000.0;
    }

    drop(cached_map);
    let mut all_recs = Vec::with_capacity(out_files.len() * 16);
    for f in out_files {
        all_recs.extend(f.fns);
    }
    stats.total_fns = all_recs.len();
    let total_ms = t_total.elapsed().as_secs_f64() * 1000.0;
    let idx = CodeSearchIndex::from_records(all_recs, stats.total_files, model_active, model, total_ms);
    Ok((idx, stats))
}

pub fn load_fast_readonly(cache_path: &Path) -> Result<(CodeSearchIndex, EcidxStats), String> {
    let t0 = Instant::now();
    let (model_active, files, bytes) = load_ecidx(cache_path)?;
    let load_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let total_files = files.len();
    let mut all_recs = Vec::with_capacity(total_files * 16);
    for f in files {
        all_recs.extend(f.fns);
    }
    let total_fns = all_recs.len();
    let model = if model_active {
        MappedCodeEmbed::try_open_default(Path::new("."))
    } else {
        None
    };
    let total_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let idx = CodeSearchIndex::from_records(all_recs, total_files, model_active, model, total_ms);
    let st = EcidxStats {
        total_files,
        cached_files: total_files,
        reindexed_files: 0,
        total_fns,
        load_ms,
        reindex_ms: 0.0,
        save_ms: 0.0,
        index_bytes: bytes,
        used_cache: true,
    };
    Ok((idx, st))
}

/// Resolve default source roots for `ec ask` / `ec index` when no explicit paths are given:
///   1. Project `env.ec` `:paths` (if present in `repo_root`)
///   2. Installed Enchant `PACKAGE_ROOTS` (relative to `discover_core_bl`)
///   3. Local `src/` and `lib/` directories (for external projects without `env.ec`)
pub fn default_index_paths(repo_root: &Path) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<PathBuf> = HashSet::new();
    let cwd = std::env::current_dir().unwrap_or_else(|_| repo_root.to_path_buf());

    let mut push_dir = |p: PathBuf| {
        if !p.is_dir() {
            return;
        }
        let canon = fs::canonicalize(&p).unwrap_or_else(|_| p.clone());
        if seen.insert(canon) {
            let rel = p.strip_prefix(&cwd).unwrap_or(&p);
            out.push(rel.display().to_string());
        }
    };

    // 1. Parse `:paths [...]` from env.ec if present.
    let env_ec = repo_root.join("env.ec");
    if let Ok(raw) = fs::read_to_string(&env_ec) {
        if let Some(pos) = raw.find(":paths") {
            if let Some(lb) = raw[pos..].find('[') {
                if let Some(rb) = raw[pos + lb..].find(']') {
                    let inner = &raw[pos + lb + 1..pos + lb + rb];
                    let bytes = inner.as_bytes();
                    let mut i = 0;
                    while i < bytes.len() {
                        if bytes[i] == b'"' {
                            i += 1;
                            let s = i;
                            while i < bytes.len() && bytes[i] != b'"' {
                                i += 1;
                            }
                            if let Ok(rel) = std::str::from_utf8(&bytes[s..i]) {
                                // Skip runtime/bootstrap unless explicitly requested.
                                if rel != "runtime/bootstrap" {
                                    push_dir(repo_root.join(rel));
                                }
                            }
                        }
                        i += 1;
                    }
                }
            }
        }
    }

    // 2. Installed Enchant PACKAGE_ROOTS.
    if let Some(inst_root) = crate::discover_core_bl(None).ancestors().nth(3) {
        for sub in crate::macro_eval::PACKAGE_ROOTS {
            push_dir(inst_root.join(sub));
        }
    }

    // 3. Fallback local src/lib for external projects without env.ec.
    for sub in ["src", "lib", "packages"] {
        push_dir(repo_root.join(sub));
    }

    out
}

/// Locate a bundled or cached stdlib `.ecidx` for zero-codebase-access discovery.
pub fn find_stdlib_ecidx(repo_root: &Path) -> Option<PathBuf> {
    let mut cands = Vec::new();
    if let Ok(p) = std::env::var("ENCHANT_STDLIB_INDEX") {
        cands.push(PathBuf::from(p));
    }
    if let Some(inst_root) = crate::discover_core_bl(None).ancestors().nth(3) {
        cands.push(inst_root.join("runtime/embed/stdlib.ecidx"));
    }
    cands.push(repo_root.join("runtime/embed/stdlib.ecidx"));
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        cands.push(PathBuf::from(xdg).join("enchant/stdlib.ecidx"));
    }
    if let Ok(home) = std::env::var("HOME") {
        cands.push(PathBuf::from(home).join(".cache/enchant/stdlib.ecidx"));
    }
    cands.into_iter().find(|p| p.is_file())
}

/// Load from an explicit `--index` path, OR auto-maintain `.enchant-cache/code.ecidx` over
/// `default_index_paths(repo_root)`, falling back to bundled `stdlib.ecidx` when outside a codebase.
pub fn build_or_load_for_tool(
    explicit_idx: Option<&Path>,
    paths: &[String],
    repo_root: &Path,
) -> Result<(CodeSearchIndex, Option<EcidxStats>), String> {
    if let Some(p) = explicit_idx {
        if paths.is_empty() && p.is_file() {
            let (idx, st) = load_fast_readonly(p)?;
            return Ok((idx, Some(st)));
        }
        let (idx, st) = load_or_update(p, paths, repo_root, true)?;
        return Ok((idx, Some(st)));
    }
    let default_p = repo_root.join(DEFAULT_ECIDX_PATH);
    if paths.is_empty() {
        let def_paths = default_index_paths(repo_root);
        if !def_paths.is_empty() {
            let (idx, st) = load_or_update(&default_p, &def_paths, repo_root, true)?;
            return Ok((idx, Some(st)));
        }
        if default_p.is_file() {
            let (idx, st) = load_fast_readonly(&default_p)?;
            return Ok((idx, Some(st)));
        }
        if let Some(stdlib_p) = find_stdlib_ecidx(repo_root) {
            let (idx, st) = load_fast_readonly(&stdlib_p)?;
            return Ok((idx, Some(st)));
        }
    }
    let files = collect_target_files(paths);
    Ok((CodeSearchIndex::build(&files, repo_root), None))
}

// ============================================================================
// Command 1: `enchant-native index [--out <file.ecidx>] <paths...>`
// ============================================================================

fn default_model_cache_dir() -> PathBuf {
    if let Ok(env_dir) = std::env::var("ENCHANT_MODEL_DIR") {
        return PathBuf::from(env_dir);
    }
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        return PathBuf::from(xdg).join("enchant/models/potion-code-16M-v2");
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join(".cache/enchant/models/potion-code-16M-v2");
    }
    PathBuf::from(".enchant-cache/models/potion-code-16M-v2")
}

fn default_stdlib_cache_path() -> PathBuf {
    if let Ok(p) = std::env::var("ENCHANT_STDLIB_INDEX") {
        return PathBuf::from(p);
    }
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        return PathBuf::from(xdg).join("enchant/stdlib.ecidx");
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join(".cache/enchant/stdlib.ecidx");
    }
    PathBuf::from(".enchant-cache/stdlib.ecidx")
}

fn fetch_potion_code_model(json_mode: bool) -> Result<PathBuf, String> {
    let dir = default_model_cache_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("mkdir {}: {}", dir.display(), e))?;
    let base_url = std::env::var("ENCHANT_MODEL_BASE_URL")
        .unwrap_or_else(|_| "https://huggingface.co/minishlab/potion-code-16M-v2/resolve/main".to_string());
    let files = ["config.json", "tokenizer.json", "model.safetensors"];
    let mut downloaded = 0usize;
    let mut total_bytes = 0u64;
    for fname in files {
        let dest = dir.join(fname);
        if dest.is_file() && dest.metadata().map(|m| m.len() > 0).unwrap_or(false) {
            total_bytes += dest.metadata().map(|m| m.len()).unwrap_or(0);
            continue;
        }
        let tmp = dir.join(format!("{}.tmp", fname));
        let url = format!("{}/{}", base_url.trim_end_matches('/'), fname);
        if !json_mode {
            eprintln!("[ec index] fetching {} -> {}", url, dest.display());
        }
        let status = Command::new("curl")
            .args(["-fSL", "--retry", "2", "-o"])
            .arg(&tmp)
            .arg(&url)
            .status()
            .map_err(|e| format!("failed to run curl: {}", e))?;
        if !status.success() {
            let _ = fs::remove_file(&tmp);
            return Err(format!("download failed for {} (exit {:?})", url, status.code()));
        }
        fs::rename(&tmp, &dest).map_err(|e| format!("rename {}: {}", dest.display(), e))?;
        total_bytes += dest.metadata().map(|m| m.len()).unwrap_or(0);
        downloaded += 1;
    }
    if json_mode {
        println!(
            "{{\"ok\":true,\"action\":\"fetch-model\",\"model\":\"minishlab/potion-code-16M-v2\",\"dir\":\"{}\",\"downloaded\":{},\"size_bytes\":{}}}",
            json_esc(&dir.display().to_string()),
            downloaded,
            total_bytes
        );
    } else {
        println!(
            "[ec index] Model2Vec ready: {} ({:.2} MB, {} file(s) fetched)",
            dir.display(),
            total_bytes as f64 / (1024.0 * 1024.0),
            downloaded
        );
    }
    Ok(dir)
}

pub fn cmd_index(args: &[String], repo_root: &Path) -> Result<(), String> {
    let mut out_path = PathBuf::from(DEFAULT_ECIDX_PATH);
    let mut out_explicit = false;
    let mut fetch_model = false;
    let mut stdlib_mode = false;
    let mut json_mode = false;
    let mut paths = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--out" || args[i] == "-o" {
            if i + 1 >= args.len() {
                return Err(format!("usage: ec index: {} requires a value", args[i]));
            }
            out_path = PathBuf::from(&args[i + 1]);
            out_explicit = true;
            i += 2;
        } else if args[i] == "--fetch-model" {
            fetch_model = true;
            i += 1;
        } else if args[i] == "--stdlib" {
            stdlib_mode = true;
            i += 1;
        } else if args[i] == "--json" {
            json_mode = true;
            i += 1;
        } else {
            paths.push(args[i].clone());
            i += 1;
        }
    }
    if fetch_model {
        fetch_potion_code_model(json_mode)?;
        if paths.is_empty() && !stdlib_mode && !out_explicit {
            // Also refresh the workspace index with the newly fetched embeddings.
            paths = default_index_paths(repo_root);
            if paths.is_empty() {
                return Ok(());
            }
        }
    }
    if stdlib_mode {
        if !out_explicit {
            out_path = default_stdlib_cache_path();
        }
        if paths.is_empty() {
            if let Some(inst_root) = crate::discover_core_bl(None).ancestors().nth(3) {
                for sub in crate::macro_eval::PACKAGE_ROOTS {
                    let d = inst_root.join(sub);
                    if d.is_dir() {
                        paths.push(d.display().to_string());
                    }
                }
            }
        }
    } else if paths.is_empty() {
        paths = default_index_paths(repo_root);
    }
    if paths.is_empty() && !out_path.is_file() {
        return Err("usage: ec index [--out <path.ecidx>] [--fetch-model] [--stdlib] [--json] [paths...]".into());
    }
    let (idx, st) = if stdlib_mode {
        // Portable stdlib index: public modules & public APIs only (compact & zero-noise).
        let (full_idx, mut st) = load_or_update(&out_path, &paths, repo_root, false)?;
        let mut by_file: HashMap<String, Vec<FnRecord>> = HashMap::new();
        for rec in full_idx.records {
            if !rec.is_private && crate::semantic::record_visibility(&rec) == "public" {
                by_file.entry(rec.file.clone()).or_default().push(rec);
            }
        }
        let mut pub_files: Vec<CachedFile> = by_file
            .into_iter()
            .map(|(path, fns)| CachedFile {
                path,
                mtime_secs: 0,
                mtime_nanos: 0,
                byte_len: 0,
                sha256: [0u8; 32],
                fns,
            })
            .collect();
        pub_files.sort_by(|a, b| a.path.cmp(&b.path));
        let t_save = Instant::now();
        st.index_bytes = save_ecidx(&out_path, full_idx.model_active, &pub_files)?;
        st.save_ms = t_save.elapsed().as_secs_f64() * 1000.0;
        st.total_files = pub_files.len();
        let mut all_recs = Vec::new();
        for f in pub_files {
            all_recs.extend(f.fns);
        }
        st.total_fns = all_recs.len();
        let pub_idx = CodeSearchIndex::from_records(
            all_recs,
            st.total_files,
            full_idx.model_active,
            full_idx.model,
            full_idx.index_ms,
        );
        (pub_idx, st)
    } else {
        load_or_update(&out_path, &paths, repo_root, true)?
    };
    let mem = MemStats::read_self();
    if json_mode {
        println!(
            "{{\"ok\":true,\"path\":\"{}\",\"model_active\":{},\"fns\":{},\"files\":{},\"cached_files\":{},\"reindexed_files\":{},\"load_ms\":{:.2},\"reindex_ms\":{:.2},\"save_ms\":{:.2},\"total_ms\":{:.2},\"size_bytes\":{},\"vm_hwm_mb\":{:.2}}}",
            json_esc(&out_path.display().to_string()),
            idx.model_active,
            st.total_fns,
            st.total_files,
            st.cached_files,
            st.reindexed_files,
            st.load_ms,
            st.reindex_ms,
            st.save_ms,
            idx.index_ms,
            st.index_bytes,
            mem.hwm_mb()
        );
    } else {
        println!(
            "[ec index] {} | model={} | {} fns in {} files ({} cached, {} reindexed) | load={:.1} ms reindex={:.1} ms save={:.1} ms total={:.1} ms | size={:.2} MB | VmHWM={:.2} MB",
            out_path.display(),
            if idx.model_active { "potion-code-16M-v2" } else { "subword-256d" },
            st.total_fns,
            st.total_files,
            st.cached_files,
            st.reindexed_files,
            st.load_ms,
            st.reindex_ms,
            st.save_ms,
            idx.index_ms,
            st.index_bytes as f64 / (1024.0 * 1024.0),
            mem.hwm_mb()
        );
    }
    Ok(())
}

// ============================================================================
// Command 2: Live Overlap Radar (`enchant-native radar`)
// ============================================================================

fn lexical_jaccard_cos(a: &[String], b: &[String]) -> f32 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let sa: HashSet<&str> = a.iter().map(|s| s.as_str()).collect();
    let sb: HashSet<&str> = b.iter().map(|s| s.as_str()).collect();
    let inter = sa.intersection(&sb).count() as f32;
    let denom = ((sa.len() as f32) * (sb.len() as f32)).sqrt().max(1.0);
    inter / denom
}

pub fn cmd_radar(args: &[String], repo_root: &Path) -> Result<(), String> {
    let mut threshold: f32 = 0.72;
    let mut json_out = false;
    let mut idx_path: Option<PathBuf> = None;
    let mut pos: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--threshold" && i + 1 < args.len() {
            threshold = args[i + 1].parse().unwrap_or(0.72);
            i += 2;
        } else if args[i] == "--index" && i + 1 < args.len() {
            idx_path = Some(PathBuf::from(&args[i + 1]));
            i += 2;
        } else if args[i] == "--json" {
            json_out = true;
            i += 1;
        } else {
            pos.push(args[i].clone());
            i += 1;
        }
    }
    if pos.is_empty() {
        return Err(
            "usage: ec radar [--threshold 0.72] [--index <code.ecidx>] [--json] <target-file> [corpus-paths...]"
                .into(),
        );
    }
    let target_file = PathBuf::from(&pos[0]);
    let corpus_paths: Vec<String> = pos[1..].to_vec();

    // Load corpus via explicit --index, default .ecidx, or direct paths
    let cache_p = idx_path.unwrap_or_else(|| PathBuf::from(DEFAULT_ECIDX_PATH));
    let (corpus, st) = if cache_p.is_file() || corpus_paths.is_empty() {
        let (c, s) = load_or_update(&cache_p, &corpus_paths, repo_root, true)?;
        (c, Some(s))
    } else {
        let files = collect_target_files(&corpus_paths);
        (CodeSearchIndex::build(&files, repo_root), None)
    };

    let t_scan = Instant::now();
    let target_src = load_source_bytes(&target_file)?;
    let model = MappedCodeEmbed::try_open_default(repo_root);
    let mut ra = ReaderArena::new();
    let mut aa = AnfArena::new();
    let target_str = target_file.display().to_string();
    let target_fns = CodeSearchIndex::index_source_bytes(
        &target_src,
        &target_str,
        model.as_deref(),
        &mut ra,
        &mut aa,
    );

    struct OverlapAlert {
        src_fn: String,
        src_line: u32,
        match_fn: String,
        match_file: String,
        match_line: u32,
        score: f32,
        anf_struct: f32,
        sem: f32,
        lex: f32,
        action: &'static str,
    }

    let mut alerts: Vec<OverlapAlert> = Vec::new();
    for tf in &target_fns {
        if tf.node_count < 6 {
            continue;
        }
        let mut best: Option<OverlapAlert> = None;
        for cf in &corpus.records {
            if cf.qname == tf.qname || cf.file == tf.file || cf.node_count < 6 {
                continue;
            }
            // Fast structural length ratio gate
            let ratio = (tf.node_count.min(cf.node_count) as f32)
                / (tf.node_count.max(cf.node_count) as f32);
            if ratio < 0.45 {
                continue;
            }
            let anf_s = dot(&tf.struct_vec, &cf.struct_vec);
            if anf_s < 0.55 {
                continue;
            }
            let sem_s = dot(&tf.sem_vec, &cf.sem_vec);
            let lex_s = lexical_jaccard_cos(&tf.tokens, &cf.tokens);
            let combined = 0.45 * anf_s + 0.35 * sem_s + 0.20 * lex_s;
            if combined >= threshold {
                let replace = best.as_ref().map(|b| combined > b.score).unwrap_or(true);
                if replace {
                    let action = if combined >= 0.85 {
                        "REUSE"
                    } else if combined >= 0.77 {
                        "UNIFY"
                    } else {
                        "CHECK"
                    };
                    best = Some(OverlapAlert {
                        src_fn: tf.qname.clone(),
                        src_line: tf.line,
                        match_fn: cf.qname.clone(),
                        match_file: cf.file.clone(),
                        match_line: cf.line,
                        score: combined,
                        anf_struct: anf_s,
                        sem: sem_s,
                        lex: lex_s,
                        action,
                    });
                }
            }
        }
        if let Some(a) = best {
            alerts.push(a);
        }
    }
    alerts.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    let scan_ms = t_scan.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();

    if json_out {
        println!("{{");
        println!("  \"target\": \"{}\",", json_esc(&target_str));
        println!("  \"corpus_fns\": {},", corpus.records.len());
        println!("  \"scan_ms\": {:.2},", scan_ms);
        println!("  \"alerts\": [");
        for (idx, a) in alerts.iter().enumerate() {
            let comma = if idx + 1 < alerts.len() { "," } else { "" };
            println!(
                "    {{\"action\":\"{}\",\"score\":{:.3},\"anf_struct\":{:.3},\"sem\":{:.3},\"lex\":{:.3},\"src_fn\":\"{}\",\"src_line\":{},\"match_fn\":\"{}\",\"match_file\":\"{}\",\"match_line\":{}}}{}",
                a.action, a.score, a.anf_struct, a.sem, a.lex,
                json_esc(&a.src_fn), a.src_line,
                json_esc(&a.match_fn), json_esc(&a.match_file), a.match_line, comma
            );
        }
        println!("  ]");
        println!("}}");
    } else {
        let cache_note = st
            .map(|s| format!("ecidx ({} cached, {} reidx, {:.1} ms)", s.cached_files, s.reindexed_files, corpus.index_ms))
            .unwrap_or_else(|| format!("fresh ({:.1} ms)", corpus.index_ms));
        println!(
            "[enchant-native radar {}] {} defs scanned against {} corpus fns | {} | scan={:.2} ms | {} alerts (>= {:.2}) | VmHWM={:.2} MB",
            target_str,
            target_fns.len(),
            corpus.records.len(),
            cache_note,
            scan_ms,
            alerts.len(),
            threshold,
            mem.hwm_mb()
        );
        for a in alerts.iter().take(25) {
            println!(
                "  [{:<5}] {:.3} (anf={:.2} sem={:.2} lex={:.2})  {}:{}  -->  {} ({}:{})",
                a.action, a.score, a.anf_struct, a.sem, a.lex,
                a.src_fn, a.src_line, a.match_fn, a.match_file, a.match_line
            );
        }
    }
    Ok(())
}

// ============================================================================
// Command 3: Semantic Diff & Contract-Drift Oracle (`enchant-native drift`)
// ============================================================================

fn count_n_plus_one_per_fn(src: &[u8]) -> HashMap<String, usize> {
    let mut ra = ReaderArena::new();
    let mut aa = AnfArena::new();
    let mut map = HashMap::new();
    let Ok(forms) = Reader::read_all(src, &mut ra) else {
        return map;
    };
    let unit = Compiler::compile_unit(src, &ra, &forms, &mut aa);
    for &def_id in &unit.defs {
        if let AnfNode::Def { name, init, .. } = aa.node(def_id) {
            let fname = format!("{}/{}", unit.ns, aa.sym_str(name));
            let mut hits = 0usize;
            if let AnfNode::Fn(fi) = aa.node(init) {
                let body = aa.fns[fi as usize].body;
                count_n1_node(&aa, body, 0, &mut hits);
            }
            map.insert(fname, hits);
        }
    }
    map
}

fn count_n1_node(arena: &AnfArena, id: NodeId, loop_depth: usize, hits: &mut usize) {
    match arena.node(id) {
        AnfNode::Loop {
            binds_start,
            binds_len,
            body,
        } => {
            for b in arena.loop_bind_slice(binds_start, binds_len).to_vec() {
                count_n1_node(arena, b.init, loop_depth, hits);
            }
            count_n1_node(arena, body, loop_depth + 1, hits);
        }
        AnfNode::Remote {
            mod_sym,
            fun_sym,
            args_start,
            args_len,
        } => {
            let m = arena.sym_str(mod_sym);
            let f = arena.sym_str(fun_sym);
            let is_datom = (m.starts_with("datom") || m.starts_with("d"))
                && matches!(f, "q" | "pull" | "entity" | "datoms" | "index-range");
            if loop_depth >= 1 && is_datom {
                *hits += 1;
            }
            let next_d = if matches!(f, "map" | "reduce" | "filter" | "each" | "flat_map" | "foldl") {
                loop_depth + 1
            } else {
                loop_depth
            };
            for a in arena.child_slice(args_start, args_len).to_vec() {
                count_n1_node(arena, a, next_d, hits);
            }
        }
        AnfNode::Call {
            callee,
            args_start,
            args_len,
        } => {
            let mut next_d = loop_depth;
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                if matches!(arena.sym_str(name), "map" | "mapv" | "filter" | "reduce" | "doseq" | "for" | "mapcat") {
                    next_d += 1;
                }
            }
            for a in arena.child_slice(args_start, args_len).to_vec() {
                count_n1_node(arena, a, next_d, hits);
            }
        }
        AnfNode::Let { init, body, .. } => {
            count_n1_node(arena, init, loop_depth, hits);
            count_n1_node(arena, body, loop_depth, hits);
        }
        AnfNode::If { test, then_br, else_br } => {
            count_n1_node(arena, test, loop_depth, hits);
            count_n1_node(arena, then_br, loop_depth, hits);
            count_n1_node(arena, else_br, loop_depth, hits);
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            for st in arena.child_slice(stmts_start, stmts_len).to_vec() {
                count_n1_node(arena, st, loop_depth, hits);
            }
        }
        AnfNode::Recur { args_start, args_len } => {
            for a in arena.child_slice(args_start, args_len).to_vec() {
                count_n1_node(arena, a, loop_depth, hits);
            }
        }
        AnfNode::Fn(fi) => {
            let b = arena.fns[fi as usize].body;
            count_n1_node(arena, b, loop_depth, hits);
        }
        _ => {}
    }
}

pub fn cmd_drift(args: &[String], repo_root: &Path) -> Result<(), String> {
    let t0 = Instant::now();
    let mut json_out = false;
    let mut git_rev: Option<String> = None;
    let mut pos: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--json" {
            json_out = true;
            i += 1;
        } else if args[i] == "--git" && i + 1 < args.len() {
            git_rev = Some(args[i + 1].clone());
            i += 2;
        } else {
            pos.push(args[i].clone());
            i += 1;
        }
    }

    let (old_label, old_bytes, new_label, new_bytes) = if let Some(rev) = git_rev {
        if pos.is_empty() {
            return Err("usage: ec drift [--json] --git <rev> <file>".into());
        }
        let fpath = &pos[0];
        let spec = format!("{}:{}", rev, fpath);
        let out = Command::new("git")
            .args(["show", &spec])
            .output()
            .map_err(|e| format!("git show {}: {}", spec, e))?;
        if !out.status.success() {
            return Err(format!(
                "git show {} failed: {}",
                spec,
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        let nb = load_source_bytes(Path::new(fpath))?;
        // Handle literate .ec.org/.bl.org in old_bytes too
        let ob = if fpath.ends_with(".org") || fpath.ends_with(".md") {
            let tmp = Path::new("/tmp/.enchant_drift_old.ec.org");
            fs::write(tmp, &out.stdout).map_err(|e| e.to_string())?;
            let b = load_source_bytes(tmp)?;
            let _ = fs::remove_file(tmp);
            b
        } else {
            out.stdout
        };
        (spec, ob, fpath.clone(), nb)
    } else {
        if pos.len() < 2 {
            return Err(
                "usage: ec drift [--json] <old-file> <new-file> | --git <rev> <file>"
                    .into(),
            );
        }
        let ob = load_source_bytes(Path::new(&pos[0]))?;
        let nb = load_source_bytes(Path::new(&pos[1]))?;
        (pos[0].clone(), ob, pos[1].clone(), nb)
    };

    let model = MappedCodeEmbed::try_open_default(repo_root);
    let mut ra = ReaderArena::new();
    let mut aa = AnfArena::new();
    let old_fns = CodeSearchIndex::index_source_bytes(&old_bytes, &old_label, model.as_deref(), &mut ra, &mut aa);
    let new_fns = CodeSearchIndex::index_source_bytes(&new_bytes, &new_label, model.as_deref(), &mut ra, &mut aa);
    let old_n1 = count_n_plus_one_per_fn(&old_bytes);
    let new_n1 = count_n_plus_one_per_fn(&new_bytes);

    let old_map: HashMap<&str, &FnRecord> = old_fns.iter().map(|r| (r.qname.as_str(), r)).collect();
    let new_map: HashMap<&str, &FnRecord> = new_fns.iter().map(|r| (r.qname.as_str(), r)).collect();

    struct DriftFinding {
        severity: &'static str,
        kind: &'static str,
        qname: String,
        line: u32,
        detail: String,
    }
    let mut findings: Vec<DriftFinding> = Vec::new();

    // Check removals
    for of in &old_fns {
        if !new_map.contains_key(of.qname.as_str()) && !of.is_private {
            findings.push(DriftFinding {
                severity: "BREAKING",
                kind: "API_REMOVED",
                qname: of.qname.clone(),
                line: of.line,
                detail: format!("public fn /{} removed", of.arity),
            });
        }
    }

    // Check modifications & new functions
    for nf in &new_fns {
        let n1_after = *new_n1.get(&nf.qname).unwrap_or(&0);
        if let Some(of) = old_map.get(nf.qname.as_str()) {
            let n1_before = *old_n1.get(&of.qname).unwrap_or(&0);
            if of.pure && !nf.pure {
                findings.push(DriftFinding {
                    severity: "HIGH",
                    kind: "PURITY_REGRESSION",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: "was pure=true, now pure=false (effects/impure calls introduced)".into(),
                });
            } else if !of.pure && nf.pure {
                findings.push(DriftFinding {
                    severity: "GOOD",
                    kind: "PURITY_IMPROVED",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: "became pure=true (eligible for SIMD/GPU/memoization)".into(),
                });
            }
            if n1_after > n1_before {
                findings.push(DriftFinding {
                    severity: "HIGH",
                    kind: "N_PLUS_ONE_INTRODUCED",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: format!("datalog/n+1-read sites increased {} -> {}", n1_before, n1_after),
                });
            }
            if !of.is_private && of.arity != nf.arity {
                findings.push(DriftFinding {
                    severity: "BREAKING",
                    kind: "ARITY_CHANGED",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: format!("public arity changed /{} -> /{}", of.arity, nf.arity),
                });
            }
            if nf.loop_depth_max > of.loop_depth_max {
                findings.push(DriftFinding {
                    severity: "WARN",
                    kind: "LOOP_DEPTH_INCREASED",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: format!("max loop nesting {} -> {}", of.loop_depth_max, nf.loop_depth_max),
                });
            }
            let anf_sim = dot(&of.struct_vec, &nf.struct_vec);
            let sem_sim = dot(&of.sem_vec, &nf.sem_vec);
            if anf_sim < 0.72 && (of.node_count >= 8 || nf.node_count >= 8) {
                findings.push(DriftFinding {
                    severity: "INFO",
                    kind: "STRUCTURAL_REWRITE",
                    qname: nf.qname.clone(),
                    line: nf.line,
                    detail: format!(
                        "ANF structural similarity={:.2}, sem={:.2}, nodes {}->{}",
                        anf_sim, sem_sim, of.node_count, nf.node_count
                    ),
                });
            }
        } else if n1_after > 0 {
            findings.push(DriftFinding {
                severity: "HIGH",
                kind: "N_PLUS_ONE_INTRODUCED",
                qname: nf.qname.clone(),
                line: nf.line,
                detail: format!("new fn contains {} datalog/n+1-read site(s)", n1_after),
            });
        }
    }

    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();

    if json_out {
        println!("{{");
        println!("  \"old\": \"{}\",", json_esc(&old_label));
        println!("  \"new\": \"{}\",", json_esc(&new_label));
        println!("  \"elapsed_ms\": {:.2},", elapsed_ms);
        println!("  \"findings\": [");
        for (idx, f) in findings.iter().enumerate() {
            let comma = if idx + 1 < findings.len() { "," } else { "" };
            println!(
                "    {{\"severity\":\"{}\",\"kind\":\"{}\",\"qname\":\"{}\",\"line\":{},\"detail\":\"{}\"}}{}",
                f.severity, f.kind, json_esc(&f.qname), f.line, json_esc(&f.detail), comma
            );
        }
        println!("  ]");
        println!("}}");
    } else {
        println!(
            "[enchant-native drift {} -> {}] {} old defs, {} new defs | {} findings | {:.2} ms | VmHWM={:.2} MB",
            old_label,
            new_label,
            old_fns.len(),
            new_fns.len(),
            findings.len(),
            elapsed_ms,
            mem.hwm_mb()
        );
        for f in &findings {
            println!(
                "  [{:<8}] {:<22} {:<38} :{} — {}",
                f.severity, f.kind, f.qname, f.line, f.detail
            );
        }
    }
    Ok(())
}

use crate::cli::json_escape as json_esc;
