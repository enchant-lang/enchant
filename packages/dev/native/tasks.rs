//! Project Manifest (`env.ec` / `env.bl`), Composable `:aliases` (`deps.edn`-style),
//! Map-Keyed `:deps` (`:local/root`), and Native Task Runner (`ec tasks` / `ec task` /
//! `ec <task>`).
//!
//! Zero external crates. Pure data on read: listing or planning tasks never executes
//! arbitrary code from the manifest.

use crate::cli::json_escape;
use crate::host_ec;
use crate::literate;
use crate::macro_eval::{EnvFrame, EvalRuntime};
use crate::reader::{FormId, FormKind, Reader, ReaderArena};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Instant, SystemTime};

// ============================================================================
// Data Model
// ============================================================================

#[derive(Debug, Clone, Default)]
pub struct LocalDep {
    pub name: String,
    pub local_root: Option<PathBuf>,
    pub git_url: Option<String>,
    pub git_sha: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct AliasSpec {
    pub name: String,
    pub extra_paths: Vec<PathBuf>,
    pub extra_deps: Vec<LocalDep>,
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
pub enum TaskAction {
    RunFile(String),
    InlineExpr(String),
    ShellCmd(String),
    ShellArgs(Vec<String>),
    FnCall(String),
    GroupOnly,
}

impl TaskAction {
    pub fn kind_str(&self) -> &'static str {
        match self {
            TaskAction::RunFile(_) => "run",
            TaskAction::InlineExpr(_) => "task",
            TaskAction::ShellCmd(_) | TaskAction::ShellArgs(_) => "shell",
            TaskAction::FnCall(_) => "fn",
            TaskAction::GroupOnly => "group",
        }
    }
}

#[derive(Debug, Clone)]
pub struct TaskSpec {
    pub name: String,
    pub doc: Option<String>,
    pub action: TaskAction,
    pub depends: Vec<String>,
    pub inputs: Vec<String>,
    pub outputs: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub dir: Option<String>,
    pub paths: Vec<String>,
    pub aliases: Vec<String>,
    pub args: Vec<String>,
    pub private: bool,
}

#[derive(Debug, Clone)]
pub struct ProjectManifest {
    pub path: PathBuf,
    pub root: PathBuf,
    pub name: Option<String>,
    pub paths: Vec<PathBuf>,
    pub env: BTreeMap<String, String>,
    pub deps: Vec<LocalDep>,
    pub aliases: BTreeMap<String, AliasSpec>,
    pub tasks_init: Option<String>,
    pub tasks: BTreeMap<String, TaskSpec>,
}

// ============================================================================
// Discovery & Pure AST Parsing (Zero Side-Effects on Read)
// ============================================================================

/// Walk upward from `start` looking for `env.ec` (preferred) or `env.bl` (compat).
pub fn discover_manifest(start: &Path) -> Option<PathBuf> {
    let mut cur = if start.is_file() {
        start.parent().map(|p| p.to_path_buf())
    } else {
        Some(start.to_path_buf())
    };
    while let Some(dir) = cur {
        let ec = dir.join("env.ec");
        if ec.is_file() {
            return Some(ec);
        }
        let bl = dir.join("env.bl");
        if bl.is_file() {
            return Some(bl);
        }
        cur = dir.parent().map(|p| p.to_path_buf());
    }
    None
}

fn expand_path(base: &Path, raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/") {
        let home = std::env::var("HOME").unwrap_or_default();
        PathBuf::from(home).join(rest)
    } else if Path::new(raw).is_absolute() {
        PathBuf::from(raw)
    } else {
        base.join(raw)
    }
}

fn form_slice_str(src: &[u8], arena: &ReaderArena, fid: FormId) -> String {
    let sp = arena.spans[fid.0 as usize];
    let s = (sp.start as usize).min(src.len());
    let e = (sp.start as usize + sp.len as usize).min(src.len());
    String::from_utf8_lossy(&src[s..e]).into_owned()
}

fn form_atom_str(src: &[u8], arena: &ReaderArena, fid: FormId) -> Option<String> {
    match arena.forms[fid.0 as usize] {
        FormKind::Keyword(sr) | FormKind::Symbol(sr) | FormKind::Str(sr) => {
            Some(arena.slice_str(src, sr).to_string())
        }
        FormKind::Int(n) => Some(n.to_string()),
        FormKind::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

fn form_string_vec(src: &[u8], arena: &ReaderArena, fid: FormId) -> Vec<String> {
    match arena.forms[fid.0 as usize] {
        FormKind::Vector { start, len } | FormKind::List { start, len } => {
            let mut out = Vec::with_capacity(len as usize);
            for k in 0..len {
                let cid = arena.children[(start + k) as usize];
                if let Some(s) = form_atom_str(src, arena, cid) {
                    out.push(s);
                }
            }
            out
        }
        _ => Vec::new(),
    }
}

fn form_map_entries(arena: &ReaderArena, fid: FormId) -> Vec<(FormId, FormId)> {
    match arena.forms[fid.0 as usize] {
        FormKind::Map { start, len } => {
            let mut out = Vec::with_capacity((len / 2) as usize);
            let mut k = 0;
            while k + 1 < len {
                let kf = arena.children[(start + k) as usize];
                let vf = arena.children[(start + k + 1) as usize];
                out.push((kf, vf));
                k += 2;
            }
            out
        }
        _ => Vec::new(),
    }
}

fn parse_env_map(src: &[u8], arena: &ReaderArena, fid: FormId) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (kf, vf) in form_map_entries(arena, fid) {
        if let (Some(k), Some(v)) = (form_atom_str(src, arena, kf), form_atom_str(src, arena, vf)) {
            out.insert(k, v);
        }
    }
    out
}

fn parse_deps_form(src: &[u8], arena: &ReaderArena, fid: FormId, base: &Path) -> Vec<LocalDep> {
    let mut out = Vec::new();
    if let FormKind::Map { .. } = arena.forms[fid.0 as usize] {
        for (kf, vf) in form_map_entries(arena, fid) {
            let Some(lib_name) = form_atom_str(src, arena, kf) else {
                continue;
            };
            let mut dep = LocalDep {
                name: lib_name,
                ..Default::default()
            };
            for (ck, cv) in form_map_entries(arena, vf) {
                let Some(cname) = form_atom_str(src, arena, ck) else {
                    continue;
                };
                match cname.as_str() {
                    "local/root" => {
                        if let Some(r) = form_atom_str(src, arena, cv) {
                            dep.local_root = Some(expand_path(base, &r));
                        }
                    }
                    "git/url" => {
                        dep.git_url = form_atom_str(src, arena, cv);
                    }
                    "git/sha" => {
                        dep.git_sha = form_atom_str(src, arena, cv);
                    }
                    _ => {}
                }
            }
            out.push(dep);
        }
    }
    out
}

fn parse_alias_spec(
    name: String,
    src: &[u8],
    arena: &ReaderArena,
    fid: FormId,
    base: &Path,
) -> AliasSpec {
    let mut al = AliasSpec {
        name,
        ..Default::default()
    };
    for (kf, vf) in form_map_entries(arena, fid) {
        let Some(k) = form_atom_str(src, arena, kf) else {
            continue;
        };
        match k.as_str() {
            "extra-paths" | "paths" => {
                for p in form_string_vec(src, arena, vf) {
                    al.extra_paths.push(expand_path(base, &p));
                }
            }
            "extra-deps" | "deps" => {
                al.extra_deps.extend(parse_deps_form(src, arena, vf, base));
            }
            "env" => {
                al.env.extend(parse_env_map(src, arena, vf));
            }
            _ => {}
        }
    }
    al
}

fn parse_task_spec(name: String, src: &[u8], arena: &ReaderArena, fid: FormId) -> TaskSpec {
    // Shorthand: `:demo "examples/hello.ec"`
    if let FormKind::Str(sr) = arena.forms[fid.0 as usize] {
        return TaskSpec {
            private: name.starts_with('-'),
            name,
            doc: None,
            action: TaskAction::RunFile(arena.slice_str(src, sr).to_string()),
            depends: Vec::new(),
            inputs: Vec::new(),
            outputs: Vec::new(),
            env: BTreeMap::new(),
            dir: None,
            paths: Vec::new(),
            aliases: Vec::new(),
            args: Vec::new(),
        };
    }

    let mut doc: Option<String> = None;
    let mut action = TaskAction::GroupOnly;
    let mut depends = Vec::new();
    let mut inputs = Vec::new();
    let mut outputs = Vec::new();
    let mut env = BTreeMap::new();
    let mut dir: Option<String> = None;
    let mut paths = Vec::new();
    let mut aliases = Vec::new();
    let mut args = Vec::new();
    let mut private = name.starts_with('-');

    for (kf, vf) in form_map_entries(arena, fid) {
        let Some(k) = form_atom_str(src, arena, kf) else {
            continue;
        };
        match k.as_str() {
            "doc" => doc = form_atom_str(src, arena, vf),
            "run" => {
                if let Some(f) = form_atom_str(src, arena, vf) {
                    action = TaskAction::RunFile(f);
                }
            }
            "task" => {
                action = TaskAction::InlineExpr(form_slice_str(src, arena, vf));
            }
            "shell" => match arena.forms[vf.0 as usize] {
                FormKind::Str(sr) => {
                    action = TaskAction::ShellCmd(arena.slice_str(src, sr).to_string());
                }
                FormKind::Vector { .. } | FormKind::List { .. } => {
                    action = TaskAction::ShellArgs(form_string_vec(src, arena, vf));
                }
                _ => {}
            },
            "fn" | "exec-fn" => {
                if let Some(f) = form_atom_str(src, arena, vf) {
                    action = TaskAction::FnCall(f);
                }
            }
            "depends" => {
                depends = form_string_vec(src, arena, vf);
            }
            "inputs" => {
                inputs = form_string_vec(src, arena, vf);
            }
            "outputs" => {
                outputs = form_string_vec(src, arena, vf);
            }
            "env" => {
                env.extend(parse_env_map(src, arena, vf));
            }
            "dir" | "cd" => {
                dir = form_atom_str(src, arena, vf);
            }
            "paths" | "extra-paths" => {
                paths = form_string_vec(src, arena, vf);
            }
            "aliases" => {
                aliases = form_string_vec(src, arena, vf);
            }
            "args" => {
                args = form_string_vec(src, arena, vf);
            }
            "private" => {
                if let FormKind::Bool(b) = arena.forms[vf.0 as usize] {
                    private = b;
                }
            }
            _ => {}
        }
    }

    TaskSpec {
        name,
        doc,
        action,
        depends,
        inputs,
        outputs,
        env,
        dir,
        paths,
        aliases,
        args,
        private,
    }
}

pub fn load_manifest(path: &Path) -> Result<ProjectManifest, String> {
    let src = fs::read(path).map_err(|e| format!("read {}: {}", path.display(), e))?;
    let root = path
        .parent()
        .map(|p| {
            if p.as_os_str().is_empty() {
                PathBuf::from(".")
            } else {
                p.to_path_buf()
            }
        })
        .unwrap_or_else(|| PathBuf::from("."));

    let mut ra = ReaderArena::new();
    let forms = Reader::read_all(&src, &mut ra)
        .map_err(|e| format!("{}: parse error: {}", path.display(), e.msg))?;

    let mut manifest = ProjectManifest {
        path: path.to_path_buf(),
        root: root.clone(),
        name: None,
        paths: Vec::new(),
        env: BTreeMap::new(),
        deps: Vec::new(),
        aliases: BTreeMap::new(),
        tasks_init: None,
        tasks: BTreeMap::new(),
    };

    let Some(&top_fid) = forms.first() else {
        return Ok(manifest);
    };
    if !matches!(ra.forms[top_fid.0 as usize], FormKind::Map { .. }) {
        return Ok(manifest);
    }

    for (kf, vf) in form_map_entries(&ra, top_fid) {
        let Some(k) = form_atom_str(&src, &ra, kf) else {
            continue;
        };
        match k.as_str() {
            "name" => manifest.name = form_atom_str(&src, &ra, vf),
            "paths" => {
                for p in form_string_vec(&src, &ra, vf) {
                    manifest.paths.push(expand_path(&root, &p));
                }
            }
            "env" => {
                manifest.env.extend(parse_env_map(&src, &ra, vf));
            }
            "deps" => {
                manifest
                    .deps
                    .extend(parse_deps_form(&src, &ra, vf, &root));
            }
            "aliases" => {
                for (ak, av) in form_map_entries(&ra, vf) {
                    if let Some(aname) = form_atom_str(&src, &ra, ak) {
                        let spec = parse_alias_spec(aname.clone(), &src, &ra, av, &root);
                        manifest.aliases.insert(aname, spec);
                    }
                }
            }
            "tasks" => {
                for (tk, tv) in form_map_entries(&ra, vf) {
                    let Some(tname) = form_atom_str(&src, &ra, tk) else {
                        continue;
                    };
                    if tname == "init" {
                        manifest.tasks_init = Some(form_slice_str(&src, &ra, tv));
                        continue;
                    }
                    let spec = parse_task_spec(tname.clone(), &src, &ra, tv);
                    manifest.tasks.insert(tname, spec);
                }
            }
            _ => {}
        }
    }

    Ok(manifest)
}

/// Resolve load paths and env from a manifest + requested `:aliases` + `:local/root` deps.
pub fn resolve_manifest_paths_and_env(
    manifest: &ProjectManifest,
    active_aliases: &[String],
) -> (Vec<PathBuf>, BTreeMap<String, String>) {
    let mut paths = manifest.paths.clone();
    let mut env = manifest.env.clone();
    let mut deps = manifest.deps.clone();

    for aname in active_aliases {
        let key = aname.trim_start_matches(':');
        if let Some(al) = manifest.aliases.get(key) {
            paths.extend(al.extra_paths.clone());
            deps.extend(al.extra_deps.clone());
            for (k, v) in &al.env {
                env.insert(k.clone(), v.clone());
            }
        }
    }

    // Project roots precede direct dependencies, then transitive roots.
    // Module imports remain lazy even when two packages use one another.
    let mut seen = HashSet::new();
    seen.insert(manifest.root.canonicalize().unwrap_or_else(|_| manifest.root.clone()));
    let mut pending = std::collections::VecDeque::from(deps);
    while let Some(dep) = pending.pop_front() {
        if let Some(ref lroot) = dep.local_root {
            if !seen.insert(lroot.canonicalize().unwrap_or_else(|_| lroot.clone())) {
                continue;
            }
            if let Some(sub_m) = discover_manifest(lroot)
                .filter(|p| p.parent() == Some(lroot.as_path()))
                .and_then(|p| load_manifest(&p).ok())
            {
                pending.extend(sub_m.deps);
                if sub_m.paths.is_empty() {
                    paths.push(lroot.join("src"));
                    paths.push(lroot.clone());
                } else {
                    paths.extend(sub_m.paths);
                }
            } else {
                let src_dir = lroot.join("src");
                if src_dir.is_dir() {
                    paths.push(src_dir);
                }
                paths.push(lroot.clone());
            }
        }
    }

    (paths, env)
}

/// Apply manifest `:local/root` deps and requested `:aliases` to an `EvalRuntime`.
pub fn apply_aliases_and_deps(
    rt: &mut EvalRuntime,
    manifest_path: &Path,
    active_aliases: &[String],
) {
    let Ok(m) = load_manifest(manifest_path) else {
        return;
    };
    for alias in active_aliases {
        if !m.aliases.contains_key(alias) {
            let avail: Vec<&str> = m.aliases.keys().map(|k| k.as_str()).collect();
            eprintln!("[ec] warning: unknown alias '{}' (available: {})", alias, if avail.is_empty() { "none".to_string() } else { avail.join(", ") });
        }
    }
    for dep in &m.deps {
        if dep.local_root.is_none() {
            if let Some(ref url) = dep.git_url {
                eprintln!("[ec] warning: :git/url dep '{}' ({}) has no :local/root checkout yet", dep.name, url);
            }
        }
    }
    let (paths, env) = resolve_manifest_paths_and_env(&m, active_aliases);
    for p in paths.into_iter().rev() {
        rt.add_load_path(p);
    }
    for (k, v) in env {
        if std::env::var_os(&k).is_none() {
            std::env::set_var(&k, &v);
        }
    }
}

/// Parse `-A:dev:test` or `--alias dev,test` into alias names `["dev", "test"]`.
pub fn parse_alias_spec_arg(raw: &str) -> Vec<String> {
    raw.split(|c| c == ':' || c == ',')
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .collect()
}

// ============================================================================
// DAG Planning & Cycle Detection
// ============================================================================

#[derive(Debug, Clone)]
pub struct PlanStep {
    pub name: String,
    pub kind: &'static str,
    pub skipped: bool,
    pub reason: Option<String>,
}

pub fn resolve_task_dag(manifest: &ProjectManifest, root_task: &str) -> Result<Vec<String>, String> {
    if !manifest.tasks.contains_key(root_task) {
        return Err(format!(
            "unknown task '{}' in {}",
            root_task,
            manifest.path.display()
        ));
    }
    let mut order: Vec<String> = Vec::new();
    let mut visiting: Vec<String> = Vec::new();
    let mut visited: HashSet<String> = HashSet::new();

    fn visit(
        name: &str,
        manifest: &ProjectManifest,
        visiting: &mut Vec<String>,
        visited: &mut HashSet<String>,
        order: &mut Vec<String>,
    ) -> Result<(), String> {
        if visited.contains(name) {
            return Ok(());
        }
        if let Some(pos) = visiting.iter().position(|v| v == name) {
            let mut cyc: Vec<String> = visiting[pos..].to_vec();
            cyc.push(name.to_string());
            return Err(format!("task dependency cycle detected: {}", cyc.join(" -> ")));
        }
        let spec = manifest.tasks.get(name).ok_or_else(|| {
            format!(
                "task dependency '{}' not found in {}",
                name,
                manifest.path.display()
            )
        })?;
        visiting.push(name.to_string());
        for dep in &spec.depends {
            visit(dep, manifest, visiting, visited, order)?;
        }
        visiting.pop();
        visited.insert(name.to_string());
        order.push(name.to_string());
        Ok(())
    }

    visit(root_task, manifest, &mut visiting, &mut visited, &mut order)?;
    Ok(order)
}

// ============================================================================
// Incremental Freshness (`:inputs` / `:outputs` with glob & `**`)
// ============================================================================

fn glob_match_segment(pat: &str, text: &str) -> bool {
    let p: Vec<char> = pat.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_p, mut star_t) = (None, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_p = Some(pi);
            pi += 1;
            star_t = ti;
        } else if let Some(sp) = star_p {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

fn glob_match_path(pattern: &str, rel_path: &str) -> bool {
    let p_segs: Vec<&str> = pattern.split('/').filter(|s| !s.is_empty()).collect();
    let t_segs: Vec<&str> = rel_path.split('/').filter(|s| !s.is_empty()).collect();

    fn rec(p: &[&str], t: &[&str]) -> bool {
        if p.is_empty() {
            return t.is_empty();
        }
        if p[0] == "**" {
            return rec(&p[1..], t) || (!t.is_empty() && rec(p, &t[1..]));
        }
        if t.is_empty() {
            return false;
        }
        glob_match_segment(p[0], t[0]) && rec(&p[1..], &t[1..])
    }

    rec(&p_segs, &t_segs)
}

fn collect_dir_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    for entry in rd.flatten() {
        let p = entry.path();
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name == ".git" || name == "target" || name == ".local" || name == "_build" || name == ".enchant-cache" || name == "node_modules" {
            continue;
        }
        if p.is_dir() {
            collect_dir_files(&p, out);
        } else if p.is_file() {
            out.push(p);
        }
    }
}

fn expand_glob_pattern(base: &Path, pattern: &str) -> Vec<PathBuf> {
    if !pattern.contains('*') && !pattern.contains('?') {
        let p = expand_path(base, pattern);
        if p.is_dir() {
            let mut files = Vec::new();
            collect_dir_files(&p, &mut files);
            return files;
        }
        return if p.exists() { vec![p] } else { vec![] };
    }

    // Find static directory prefix before first wildcard segment
    let segs: Vec<&str> = pattern.split('/').collect();
    let mut prefix = base.to_path_buf();
    let mut first_wild = 0usize;
    for (idx, seg) in segs.iter().enumerate() {
        if seg.contains('*') || seg.contains('?') {
            first_wild = idx;
            break;
        }
        if !seg.is_empty() {
            prefix.push(seg);
        }
        first_wild = idx + 1;
    }
    let sub_pat = segs[first_wild..].join("/");
    let mut all = Vec::new();
    collect_dir_files(&prefix, &mut all);
    all.into_iter()
        .filter(|p| {
            let rel = p
                .strip_prefix(&prefix)
                .unwrap_or(p)
                .to_string_lossy()
                .replace('\\', "/");
            glob_match_path(&sub_pat, &rel)
        })
        .collect()
}

pub fn check_task_up_to_date(base: &Path, spec: &TaskSpec, force: bool) -> (bool, Option<String>) {
    if force || spec.inputs.is_empty() || spec.outputs.is_empty() {
        return (false, None);
    }

    let mut min_out: Option<SystemTime> = None;
    for out_pat in &spec.outputs {
        let out_p = expand_path(base, out_pat);
        let Ok(md) = fs::metadata(&out_p) else {
            return (false, Some(format!("missing output {}", out_pat)));
        };
        let Ok(mt) = md.modified() else {
            return (false, None);
        };
        min_out = Some(match min_out {
            Some(prev) => prev.min(mt),
            None => mt,
        });
    }
    let Some(min_out_t) = min_out else {
        return (false, None);
    };

    let mut max_in: Option<SystemTime> = None;
    for in_pat in &spec.inputs {
        for f in expand_glob_pattern(base, in_pat) {
            if let Ok(md) = fs::metadata(&f) {
                if let Ok(mt) = md.modified() {
                    max_in = Some(match max_in {
                        Some(prev) => prev.max(mt),
                        None => mt,
                    });
                }
            }
        }
    }

    if let Some(max_in_t) = max_in {
        if max_in_t <= min_out_t {
            return (true, Some("up-to-date".to_string()));
        }
        return (false, Some("inputs newer than outputs".to_string()));
    }
    (false, None)
}

// ============================================================================
// Task Execution
// ============================================================================

const TASK_PRELUDE_EC: &str = r#"
(defn sh
  ([prog] (sh prog []))
  ([prog args]
   (let [res (ec.sys/cmd prog args)
         out (nth res 0)
         code (nth res 1)]
     {:out out :exit code})))

(defn shell
  ([cmd-or-prog]
   (let [code (ec.sys/shell "sh" ["-c" cmd-or-prog])]
     (if (= code 0)
       0
       (throw (str "shell exited with status " code ": " cmd-or-prog)))))
  ([prog args]
   (let [code (ec.sys/shell prog args)]
     (if (= code 0)
       0
       (throw (str "shell exited with status " code ": " prog)))))
  ([prog args opts]
   (let [code (ec.sys/shell prog args opts)]
     (if (= code 0)
       0
       (throw (str "shell exited with status " code ": " prog))))))
"#;

fn run_single_task(
    manifest: &ProjectManifest,
    spec: &TaskSpec,
    extra_aliases: &[String],
    extra_paths: &[PathBuf],
    core_path: &Path,
    cli_args: &[String],
    is_target: bool,
) -> Result<(), String> {
    let mut combined_aliases = extra_aliases.to_vec();
    combined_aliases.extend(spec.aliases.clone());
    let (mut load_paths, mut env_map) =
        resolve_manifest_paths_and_env(manifest, &combined_aliases);
    for p in &spec.paths {
        load_paths.push(expand_path(&manifest.root, p));
    }
    for p in extra_paths {
        load_paths.push(p.clone());
    }
    for (k, v) in &spec.env {
        env_map.insert(k.clone(), v.clone());
    }

    let work_dir = match spec.dir {
        Some(ref d) => expand_path(&manifest.root, d),
        None => manifest.root.clone(),
    };

    let mut full_args = spec.args.clone();
    if is_target {
        full_args.extend_from_slice(cli_args);
    }

    match &spec.action {
        TaskAction::GroupOnly => Ok(()),
        TaskAction::ShellCmd(cmd_str) => {
            let mut command = Command::new("sh");
            command.arg("-c").arg(cmd_str).current_dir(&work_dir);
            for (k, v) in &env_map {
                command.env(k, v);
            }
            let status = command
                .status()
                .map_err(|e| format!("task '{}' shell failed: {}", spec.name, e))?;
            if !status.success() {
                return Err(format!(
                    "task '{}' exited with status {}",
                    spec.name,
                    status.code().unwrap_or(-1)
                ));
            }
            Ok(())
        }
        TaskAction::ShellArgs(argv) => {
            if argv.is_empty() {
                return Ok(());
            }
            let mut command = Command::new(&argv[0]);
            command
                .args(&argv[1..])
                .args(&full_args)
                .current_dir(&work_dir);
            for (k, v) in &env_map {
                command.env(k, v);
            }
            let status = command
                .status()
                .map_err(|e| format!("task '{}' ({}) failed: {}", spec.name, argv[0], e))?;
            if !status.success() {
                return Err(format!(
                    "task '{}' exited with status {}",
                    spec.name,
                    status.code().unwrap_or(-1)
                ));
            }
            Ok(())
        }
        TaskAction::RunFile(_) | TaskAction::InlineExpr(_) | TaskAction::FnCall(_) => {
            let prev_cwd = std::env::current_dir().ok();
            let mut saved_env: HashMap<String, Option<String>> = HashMap::new();
            for (k, v) in &env_map {
                saved_env.insert(k.clone(), std::env::var(k).ok());
                std::env::set_var(k, v);
            }
            let _ = std::env::set_current_dir(&work_dir);
            host_ec::set_script_argv(full_args.clone());

            let exec_res = (|| -> Result<(), String> {
                let mut rt = EvalRuntime::new(false);
                if let Some(priv_dir) = core_path.parent().and_then(|p| p.parent()) {
                    if priv_dir.is_dir() {
                        rt.add_builtin_paths(priv_dir, true);
                        rt.add_load_path(priv_dir.join("bootstrap"));
                    }
                }
                rt.boot_standard_env(core_path)?;
                for p in load_paths.iter().rev() {
                    rt.add_load_path(p.clone());
                }
                rt.set_current_ns("user".to_string());
                // Inject lightweight task helpers (`sh`, `shell`, `task-name`, `task-root`, `task-args`)
                let _ = rt.eval_source(TASK_PRELUDE_EC.as_bytes())?;
                rt.define_var(
                    crate::value::intern_atom("task-name"),
                    crate::value::Value::string(&spec.name),
                );
                rt.define_var(
                    crate::value::intern_atom("task-root"),
                    crate::value::Value::string(&manifest.root.display().to_string()),
                );
                rt.define_var(
                    crate::value::intern_atom("task-args"),
                    crate::value::Value::vec(
                        full_args
                            .iter()
                            .map(|a| crate::value::Value::string(a))
                            .collect(),
                    ),
                );

                if let Some(ref init_src) = manifest.tasks_init {
                    let _ = rt.eval_source(init_src.as_bytes())?;
                }

                match &spec.action {
                    TaskAction::RunFile(rel_file) => {
                        let fpath = expand_path(&manifest.root, rel_file);
                        if let Some(sp) = fpath.parent() {
                            if !sp.as_os_str().is_empty() {
                                rt.add_load_path(sp.to_path_buf());
                            }
                        }
                        let src = literate::load_source_bytes(&fpath)?;
                        let mut ra = ReaderArena::new();
                        let forms = Reader::read_all(&src, &mut ra)
                            .map_err(|e| format!("{}: {}", fpath.display(), e.msg))?;
                        let env = EnvFrame::default();
                        for fid in &forms {
                            let v = EvalRuntime::form_to_value(&src, &ra, *fid);
                            let _ = rt.eval_val(&v, &env)?;
                        }
                        Ok(())
                    }
                    TaskAction::InlineExpr(expr_src) => {
                        let _ = rt.eval_source(expr_src.as_bytes())?;
                        Ok(())
                    }
                    TaskAction::FnCall(fn_sym) => {
                        if let Some((ns_part, _)) = fn_sym.split_once('/') {
                            let req_code = format!("(require '{})", ns_part);
                            let _ = rt.eval_source(req_code.as_bytes())?;
                        }
                        let args_lit: Vec<String> = full_args
                            .iter()
                            .map(|a| format!("{:?}", a))
                            .collect();
                        let call_code = if args_lit.is_empty() {
                            format!("({} [])", fn_sym)
                        } else {
                            format!("({} [{}])", fn_sym, args_lit.join(" "))
                        };
                        let _ = rt.eval_source(call_code.as_bytes())?;
                        Ok(())
                    }
                    _ => Ok(()),
                }
            })();

            if let Some(d) = prev_cwd {
                let _ = std::env::set_current_dir(d);
            }
            for (k, old) in saved_env {
                match old {
                    Some(v) => std::env::set_var(&k, v),
                    None => std::env::remove_var(&k),
                }
            }

            exec_res
        }
    }
}

// ============================================================================
// CLI Entrypoints: `ec tasks`, `ec task`, and top-level `ec <task>`
// ============================================================================

/// Check whether `name` is a declared task in the nearest `env.ec` / `env.bl`.
pub fn has_project_task(name: &str) -> bool {
    let Ok(cwd) = std::env::current_dir() else {
        return false;
    };
    let Some(mpath) = discover_manifest(&cwd) else {
        return false;
    };
    load_manifest(&mpath)
        .map(|m| m.tasks.contains_key(name))
        .unwrap_or(false)
}

/// `ec tasks [--all] [--json]`
pub fn cmd_tasks(args: &[String]) -> Result<(), String> {
    let mut show_all = false;
    let mut json_mode = false;
    let mut manifest_override: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--all" | "-a" => {
                show_all = true;
                i += 1;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "--manifest" | "-f" if i + 1 < args.len() => {
                manifest_override = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            _ => i += 1,
        }
    }

    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let mpath = match manifest_override {
        Some(p) => p,
        None => discover_manifest(&cwd).ok_or_else(|| {
            "no env.ec or env.bl found in this directory or any parent directory".to_string()
        })?,
    };
    let manifest = load_manifest(&mpath)?;

    let visible: Vec<&TaskSpec> = manifest
        .tasks
        .values()
        .filter(|t| show_all || !t.private)
        .collect();

    if json_mode {
        let tj: Vec<String> = visible
            .iter()
            .map(|t| {
                let deps: Vec<String> = t
                    .depends
                    .iter()
                    .map(|d| format!("\"{}\"", json_escape(d)))
                    .collect();
                let ins: Vec<String> = t
                    .inputs
                    .iter()
                    .map(|s| format!("\"{}\"", json_escape(s)))
                    .collect();
                let outs: Vec<String> = t
                    .outputs
                    .iter()
                    .map(|s| format!("\"{}\"", json_escape(s)))
                    .collect();
                let doc = match t.doc {
                    Some(ref d) => format!("\"{}\"", json_escape(d)),
                    None => "null".to_string(),
                };
                format!(
                    "{{\"name\":\"{}\",\"kind\":\"{}\",\"doc\":{},\"depends\":[{}],\"inputs\":[{}],\"outputs\":[{}],\"private\":{}}}",
                    json_escape(&t.name),
                    t.action.kind_str(),
                    doc,
                    deps.join(","),
                    ins.join(","),
                    outs.join(","),
                    t.private
                )
            })
            .collect();
        let aliases: Vec<String> = manifest
            .aliases
            .keys()
            .map(|a| format!("\"{}\"", json_escape(a)))
            .collect();
        println!(
            "{{\"ok\":true,\"manifest\":\"{}\",\"aliases\":[{}],\"count\":{},\"tasks\":[{}]}}",
            json_escape(&manifest.path.display().to_string()),
            aliases.join(","),
            visible.len(),
            tj.join(",")
        );
        return Ok(());
    }

    if visible.is_empty() {
        println!(
            "No tasks declared in {} — add a :tasks map to env.ec or env.bl.",
            manifest.path.display()
        );
        return Ok(());
    }

    println!("Tasks in {}:\n", manifest.path.display());
    for t in &visible {
        let doc = t.doc.as_deref().unwrap_or("");
        let dep_note = if t.depends.is_empty() {
            String::new()
        } else {
            format!("  [depends: {}]", t.depends.join(", "))
        };
        println!("  {:<16} {:<6} {}{}", t.name, t.action.kind_str(), doc, dep_note);
    }
    if !manifest.aliases.is_empty() {
        let anames: Vec<&str> = manifest.aliases.keys().map(|s| s.as_str()).collect();
        println!("\nAliases: {} (activate with `-A:<alias>`)", anames.join(", "));
    }
    Ok(())
}

/// `ec task [--plan|--dry-run] [--force] [--json] <name> [-- args...]`
pub fn cmd_task(
    args: &[String],
    extra_aliases: &[String],
    extra_paths: &[PathBuf],
    core_path: &Path,
) -> Result<(), String> {
    let mut plan_only = false;
    let mut force = false;
    let mut json_mode = false;
    let mut manifest_override: Option<PathBuf> = None;
    let mut task_name: Option<String> = None;
    let mut task_args: Vec<String> = Vec::new();
    let mut passthrough = false;

    let mut i = 0;
    while i < args.len() {
        if passthrough {
            task_args.push(args[i].clone());
            i += 1;
            continue;
        }
        match args[i].as_str() {
            "--" => {
                passthrough = true;
                i += 1;
            }
            "--plan" | "--dry-run" => {
                plan_only = true;
                i += 1;
            }
            "--force" => {
                force = true;
                i += 1;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "--manifest" | "-f" if i + 1 < args.len() => {
                manifest_override = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            s if task_name.is_none() && !s.starts_with('-') => {
                task_name = Some(s.to_string());
                i += 1;
            }
            _ => {
                if task_name.is_none() {
                    task_name = Some(args[i].clone());
                } else {
                    task_args.push(args[i].clone());
                }
                i += 1;
            }
        }
    }

    let Some(target) = task_name else {
        let list_args: Vec<String> = if json_mode {
            vec!["--json".to_string()]
        } else {
            Vec::new()
        };
        return cmd_tasks(&list_args);
    };

    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let mpath = match manifest_override {
        Some(p) => p,
        None => discover_manifest(&cwd).ok_or_else(|| {
            "no env.ec or env.bl found in this directory or any parent directory".to_string()
        })?,
    };
    let manifest = load_manifest(&mpath)?;
    let order = resolve_task_dag(&manifest, &target)?;

    let mut steps: Vec<PlanStep> = Vec::with_capacity(order.len());
    for name in &order {
        let spec = &manifest.tasks[name];
        let (skipped, reason) = check_task_up_to_date(&manifest.root, spec, force);
        steps.push(PlanStep {
            name: name.clone(),
            kind: spec.action.kind_str(),
            skipped,
            reason,
        });
    }

    if plan_only {
        if json_mode {
            let sj: Vec<String> = steps
                .iter()
                .map(|s| {
                    let r = match s.reason {
                        Some(ref x) => format!("\"{}\"", json_escape(x)),
                        None => "null".to_string(),
                    };
                    format!(
                        "{{\"name\":\"{}\",\"kind\":\"{}\",\"action\":\"{}\",\"reason\":{}}}",
                        json_escape(&s.name),
                        s.kind,
                        if s.skipped { "skip" } else { "run" },
                        r
                    )
                })
                .collect();
            println!(
                "{{\"ok\":true,\"plan\":true,\"target\":\"{}\",\"steps\":[{}]}}",
                json_escape(&target),
                sj.join(",")
            );
        } else {
            println!("Task plan for '{}' ({}):", target, manifest.path.display());
            for (idx, s) in steps.iter().enumerate() {
                let verb = if s.skipped { "SKIP" } else { "RUN " };
                let r = s
                    .reason
                    .as_deref()
                    .map(|x| format!(" ({})", x))
                    .unwrap_or_default();
                println!("  {}. [{}] {:<16} ({}){}", idx + 1, verb, s.name, s.kind, r);
            }
        }
        return Ok(());
    }

    let t_all = Instant::now();
    let mut executed = 0usize;
    let mut skipped_count = 0usize;
    let mut results_json: Vec<String> = Vec::new();

    for step in &steps {
        let spec = &manifest.tasks[&step.name];
        if step.skipped {
            skipped_count += 1;
            if json_mode {
                results_json.push(format!(
                    "{{\"name\":\"{}\",\"status\":\"skipped\",\"reason\":\"up-to-date\"}}",
                    json_escape(&step.name)
                ));
            } else {
                eprintln!("[ec task] skip {} (up-to-date)", step.name);
            }
            continue;
        }
        let t0 = Instant::now();
        let is_target = step.name == target;
        run_single_task(
            &manifest,
            spec,
            extra_aliases,
            extra_paths,
            core_path,
            &task_args,
            is_target,
        )?;
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        executed += 1;
        if json_mode {
            results_json.push(format!(
                "{{\"name\":\"{}\",\"status\":\"ok\",\"elapsed_ms\":{:.2}}}",
                json_escape(&step.name),
                ms
            ));
        }
    }

    if json_mode {
        println!(
            "{{\"ok\":true,\"target\":\"{}\",\"ran\":{},\"skipped\":{},\"elapsed_ms\":{:.2},\"steps\":[{}]}}",
            json_escape(&target),
            executed,
            skipped_count,
            t_all.elapsed().as_secs_f64() * 1000.0,
            results_json.join(",")
        );
    }
    Ok(())
}

// ============================================================================
// Unit & End-to-End Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_test_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "enchant-tasks-test-{}-{}",
            tag,
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn parses_manifest_aliases_local_deps_and_dag() {
        let dir = temp_test_dir("dag");
        let lib_dir = dir.join("my-lib/src");
        fs::create_dir_all(&lib_dir).unwrap();
        let env_ec = dir.join("env.ec");
        fs::write(
            &env_ec,
            r#"{:name "demo-proj"
 :paths ["src"]
 :env {"APP_MODE" "dev"}
 :deps {my/lib {:local/root "my-lib"}}
 :aliases {:test {:extra-paths ["test"] :env {"TEST_RUN" "1"}}}
 :tasks
 {:a {:doc "step a" :shell "true"}
  :b {:doc "step b" :depends [:a] :task (+ 1 2)}
  :c {:doc "step c" :depends [:a] :task (+ 3 4)}
  :all {:doc "all" :depends [:b :c]}
  :-hidden {:task (+ 9 9)}}}"#,
        )
        .unwrap();

        let m = load_manifest(&env_ec).unwrap();
        assert_eq!(m.name.as_deref(), Some("demo-proj"));
        assert!(m.tasks["-hidden"].private);
        assert!(!m.tasks["all"].private);

        let order = resolve_task_dag(&m, "all").unwrap();
        assert_eq!(order, vec!["a", "b", "c", "all"]);

        let (paths, env) = resolve_manifest_paths_and_env(&m, &["test".into()]);
        assert!(paths.iter().any(|p| p.ends_with("src")));
        assert!(paths.iter().any(|p| p.ends_with("test")));
        assert!(paths.iter().any(|p| p.ends_with("my-lib/src")));
        assert_eq!(env.get("TEST_RUN").map(|s| s.as_str()), Some("1"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_roots_are_transitive_and_cycle_safe() {
        let dir = temp_test_dir("local-graph");
        for (name, dep) in [("app", "one"), ("one", "two"), ("two", "one")] {
            let root = dir.join(name);
            fs::create_dir_all(root.join("src")).unwrap();
            fs::write(root.join("env.ec"), format!(
                r#"{{:paths ["src"] :deps {{{dep} {{:local/root "../{dep}"}}}}}}"#
            )).unwrap();
        }
        let m = load_manifest(&dir.join("app/env.ec")).unwrap();
        let (paths, _) = resolve_manifest_paths_and_env(&m, &[]);
        assert_eq!(paths.len(), 3);
        assert!(paths[2].ends_with("two/src"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn detects_dependency_cycles() {
        let dir = temp_test_dir("cycle");
        let env_ec = dir.join("env.ec");
        fs::write(
            &env_ec,
            r#"{:tasks {:a {:depends [:b]} :b {:depends [:a]}}}"#,
        )
        .unwrap();
        let m = load_manifest(&env_ec).unwrap();
        let err = resolve_task_dag(&m, "a").unwrap_err();
        assert!(err.contains("cycle"), "expected cycle error, got: {}", err);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn inputs_outputs_freshness_skips_when_up_to_date() {
        let dir = temp_test_dir("fresh");
        let src = dir.join("src");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("a.ec"), "(+ 1 1)").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        let out_f = dir.join("out.txt");
        fs::write(&out_f, "built").unwrap();

        let env_ec = dir.join("env.ec");
        fs::write(
            &env_ec,
            r#"{:tasks {:build {:inputs ["src/**/*.ec"] :outputs ["out.txt"] :shell "echo built > out.txt"}}}"#,
        )
        .unwrap();
        let m = load_manifest(&env_ec).unwrap();
        let (skip, reason) = check_task_up_to_date(&m.root, &m.tasks["build"], false);
        assert!(skip, "expected skip, got {:?}", reason);

        let (skip_forced, _) = check_task_up_to_date(&m.root, &m.tasks["build"], true);
        assert!(!skip_forced);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn executes_inline_enchant_task_and_shell_end_to_end() {
        let dir = temp_test_dir("exec");
        let env_ec = dir.join("env.ec");
        let marker = dir.join("done.txt");
        fs::write(
            &env_ec,
            format!(
                r#"{{:tasks
 {{:prep {{:shell "printf hello > {}"}}
  :verify {{:depends [:prep]
            :task (let [r (sh "cat" ["{}"])]
                    (if (= (:out r) "hello")
                      :ok
                      (throw (str "unexpected: " (:out r)))))}}}}}}"#,
                marker.display(),
                marker.display()
            ),
        )
        .unwrap();

        let core_p = PathBuf::from("nonexistent-uses-embedded-core.bl");
        let args = vec![
            "--manifest".to_string(),
            env_ec.display().to_string(),
            "verify".to_string(),
        ];
        cmd_task(&args, &[], &[], &core_p).expect("task DAG execution");
        assert_eq!(fs::read_to_string(&marker).unwrap(), "hello");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn alias_spec_parsing_supports_colon_and_comma() {
        assert_eq!(parse_alias_spec_arg(":dev:test"), vec!["dev", "test"]);
        assert_eq!(parse_alias_spec_arg("dev,test"), vec!["dev", "test"]);
    }
}
