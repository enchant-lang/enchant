//! `ec install` — compile and atomically install standalone native binaries to the local machine.
//!
//! Two modes:
//!   1. **App mode** (`ec install <entry.ec|entry.ec.org|dir> [OPTIONS]`):
//!      Compiles an Enchant source file or project directory into a tree-shaken standalone
//!      native executable (`ECSTND01` trailer with Call-#1 Pre-JIT) and installs it atomically
//!      into `~/.local/bin/<name>` (or `--dir` / `--prefix` / `-o`).
//!   2. **Self-install mode** (`ec install` inside the Enchant repo, or `ec install --self`):
//!      Builds `enchant-native` in release mode (`cargo build --release --bin enchant-native`)
//!      and installs standalone `ec` atomically into `$XDG_BIN_HOME/ec` (`~/.local/bin/ec`),
//!      the runtime and standard libraries into `$XDG_DATA_HOME/enchant-native`
//!      (`~/.local/share/enchant-native`), and the `ec(1)` manual page into
//!      `$XDG_DATA_HOME/man/man1/ec.1` (`~/.local/share/man/man1/ec.1`).

use crate::{cli, ecimg, literate, macro_eval, reader, value};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

struct EnvGuard {
    key: &'static str,
    prev: Option<std::ffi::OsString>,
}

impl EnvGuard {
    fn set(key: &'static str, val: &str) -> Self {
        let prev = env::var_os(key);
        env::set_var(key, val);
        Self { key, prev }
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        match &self.prev {
            Some(v) => env::set_var(self.key, v),
            None => env::remove_var(self.key),
        }
    }
}

#[derive(Default)]
struct InstallArgs {
    target: Option<String>,
    self_install: bool,
    no_build: bool,
    no_man: bool,
    out_path: Option<PathBuf>,
    bin_dir: Option<PathBuf>,
    prefix: Option<PathBuf>,
    name: Option<String>,
    root: Option<String>,
    prewarm: Option<String>,
    core_path: Option<PathBuf>,
    load_paths: Vec<PathBuf>,
    shake: bool,
    keep_macros: bool,
    optimize_ast: bool,
    compile_bytecode: bool,
    strip_bytecode_ast: bool,
    json: bool,
    verify: bool,
}

fn parse_install_args(args: &[String], extra_paths: &[PathBuf], core_override: Option<&Path>, global_json: bool) -> Result<InstallArgs, String> {
    let mut cfg = InstallArgs {
        core_path: core_override.map(Path::to_path_buf),
        load_paths: extra_paths.to_vec(),
        shake: true,
        keep_macros: false,
        optimize_ast: true,
        compile_bytecode: true,
        strip_bytecode_ast: true,
        json: global_json,
        ..InstallArgs::default()
    };

    let mut i = 0usize;
    while i < args.len() {
        let a = args[i].as_str();
        match a {
            "--self" => cfg.self_install = true,
            "--no-build" => cfg.no_build = true,
            "--no-man" => cfg.no_man = true,
            "--json" => cfg.json = true,
            "--verify" => cfg.verify = true,
            "--shake" => {
                cfg.shake = true;
                cfg.keep_macros = false;
            }
            "--no-shake" | "--keep-repl" => {
                cfg.shake = false;
                cfg.keep_macros = true;
            }
            "--no-opt" => cfg.optimize_ast = false,
            "--no-bytecode" => {
                cfg.compile_bytecode = false;
                cfg.strip_bytecode_ast = false;
            }
            "--keep-ast" => cfg.strip_bytecode_ast = false,
            "-o" | "--out" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --out requires a file path")?;
                cfg.out_path = Some(PathBuf::from(v));
            }
            "--dir" | "--bin-dir" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --dir requires a directory path")?;
                cfg.bin_dir = Some(PathBuf::from(v));
            }
            "--prefix" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --prefix requires a directory path")?;
                cfg.prefix = Some(PathBuf::from(v));
            }
            "-n" | "--name" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --name requires a binary name")?;
                cfg.name = Some(v.clone());
            }
            "--root" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --root requires an entry symbol (ns/fn)")?;
                cfg.root = Some(v.clone());
            }
            "--prewarm" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --prewarm requires a symbol (ns/fn)")?;
                cfg.prewarm = Some(v.clone());
            }
            "--core" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: --core requires a file path")?;
                cfg.core_path = Some(PathBuf::from(v));
            }
            "-I" | "-p" | "--path" => {
                i += 1;
                let v = args.get(i).ok_or("usage: ec install: -I/--path requires a directory path")?;
                cfg.load_paths.push(PathBuf::from(v));
            }
            _ if a.starts_with("--out=") => cfg.out_path = Some(PathBuf::from(&a["--out=".len()..])),
            _ if a.starts_with("--dir=") => cfg.bin_dir = Some(PathBuf::from(&a["--dir=".len()..])),
            _ if a.starts_with("--bin-dir=") => cfg.bin_dir = Some(PathBuf::from(&a["--bin-dir=".len()..])),
            _ if a.starts_with("--prefix=") => cfg.prefix = Some(PathBuf::from(&a["--prefix=".len()..])),
            _ if a.starts_with("--name=") => cfg.name = Some(a["--name=".len()..].to_string()),
            _ if a.starts_with("--root=") => cfg.root = Some(a["--root=".len()..].to_string()),
            _ if a.starts_with("--prewarm=") => cfg.prewarm = Some(a["--prewarm=".len()..].to_string()),
            _ if a.starts_with("--core=") => cfg.core_path = Some(PathBuf::from(&a["--core=".len()..])),
            _ if a.starts_with('-') => {
                return Err(format!("usage: ec install: unknown option '{}'", a));
            }
            _ => {
                if cfg.target.is_none() {
                    cfg.target = Some(a.to_string());
                } else {
                    return Err(format!(
                        "usage: ec install: unexpected extra argument '{}' (already have target '{}')",
                        a,
                        cfg.target.as_deref().unwrap_or("")
                    ));
                }
            }
        }
        i += 1;
    }

    Ok(cfg)
}

/// Strip Enchant/Beam-Lisp source suffixes (`.ec.org`, `.bl.org`, `.bl.md`, `.ec`, `.bl`)
/// to derive a clean executable name from a file path.
pub(crate) fn strip_source_ext(path: &Path) -> Option<String> {
    let fname = path.file_name()?.to_str()?;
    for ext in [".ec.org", ".bl.org", ".bl.md", ".ec", ".bl"] {
        if let Some(stem) = fname.strip_suffix(ext) {
            if !stem.is_empty() {
                return Some(stem.to_string());
            }
        }
    }
    path.file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

fn validate_bin_name(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return Err(format!("install: invalid binary name '{}'", name));
    }
    Ok(())
}

// Use the same Enchant plan for standalone apps and the CLI itself.
fn destinations(cfg: &InstallArgs) -> Result<value::Value, String> {
    let path = |p: &Option<PathBuf>| match p {
        Some(p) => value::Value::string(&p.to_string_lossy()),
        None => value::Value::nil(),
    };
    cli::call_cli_fn("dev.install/destinations", &[path(&cfg.bin_dir), path(&cfg.prefix)])
}

fn destination(plan: &value::Value, key: &str) -> Option<PathBuf> {
    let v = plan.map_get(&value::Value::keyword(key));
    (!v.is_nil()).then(|| PathBuf::from(cli::val_to_string(&v)))
}

fn copy_path_recursive(src: &Path, dst: &Path) -> Result<(), String> {
    let meta = fs::metadata(src)
        .map_err(|e| format!("install: stat {}: {}", src.display(), e))?;
    if meta.is_dir() {
        fs::create_dir_all(dst)
            .map_err(|e| format!("install: mkdir {}: {}", dst.display(), e))?;
        let entries = fs::read_dir(src)
            .map_err(|e| format!("install: readdir {}: {}", src.display(), e))?;
        for entry in entries {
            let entry = entry.map_err(|e| format!("install: entry {}: {}", src.display(), e))?;
            let name = entry.file_name();
            copy_path_recursive(&entry.path(), &dst.join(name))?;
        }
        Ok(())
    } else {
        if let Some(parent) = dst.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("install: mkdir {}: {}", parent.display(), e))?;
            }
        }
        fs::copy(src, dst)
            .map_err(|e| format!("install: copy {} -> {}: {}", src.display(), dst.display(), e))?;
        Ok(())
    }
}

/// Stage and atomically swap `<share_root>/enchant-native` with the standard
/// Enchant runtime bootstrap, distribution packages, and UI/editor assets.
fn install_share_tree(
    repo_root: &Path,
    ec_bin: &Path,
    share_root: &Path,
) -> Result<PathBuf, String> {
    let core_src = repo_root.join("runtime").join("bootstrap").join("core.ec");
    let dist_script = repo_root.join("scripts").join("distribution.ec");
    if !core_src.is_file() || !dist_script.is_file() {
        return Err(format!(
            "install: missing runtime bootstrap or distribution script in {}",
            repo_root.display()
        ));
    }

    fs::create_dir_all(share_root)
        .map_err(|e| format!("install: create {}: {}", share_root.display(), e))?;
    let pid = std::process::id();
    let stage = share_root.join(format!(".enchant-native.ec-install.{}.tmp", pid));
    let target = share_root.join("enchant-native");
    let backup = share_root.join(format!(".enchant-native.ec-old.{}.tmp", pid));

    let _ = fs::remove_dir_all(&stage);
    let _ = fs::remove_dir_all(&backup);

    let stage_res = (|| -> Result<(), String> {
        fs::create_dir_all(stage.join("runtime"))
            .map_err(|e| format!("install: create {}: {}", stage.display(), e))?;

        let out = Command::new(ec_bin)
            .current_dir(repo_root)
            .env("ENCHANT_CORE", &core_src)
            .args(["run", "scripts/distribution.ec", "--", "standard", "--layout"])
            .output()
            .map_err(|e| format!("install: failed to run distribution.ec: {}", e))?;
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr);
            return Err(format!(
                "install: distribution.ec failed (exit {}): {}",
                out.status.code().unwrap_or(1),
                stderr.trim()
            ));
        }
        let listing = String::from_utf8(out.stdout)
            .map_err(|e| format!("install: invalid UTF-8 from distribution.ec: {}", e))?;

        if listing.trim().is_empty() {
            return Err("install: empty distribution".into());
        }
        for path in listing.lines() {
            let rel = Path::new(path);
            if !matches!(path.split('/').next(), Some("packages" | "apps" | "runtime"))
                || !rel.components().all(|c| matches!(c, std::path::Component::Normal(_)))
            {
                return Err(format!("install: invalid distribution path {path}"));
            }
            copy_path_recursive(&repo_root.join(rel), &stage.join(rel))?;
        }
        Ok(())
    })();

    if let Err(e) = stage_res {
        let _ = fs::remove_dir_all(&stage);
        return Err(e);
    }

    let had_existing = target.exists();
    if had_existing {
        if let Err(e) = fs::rename(&target, &backup) {
            let _ = fs::remove_dir_all(&stage);
            return Err(format!("install: replace {}: {}", target.display(), e));
        }
    }
    if let Err(e) = fs::rename(&stage, &target) {
        if had_existing {
            let _ = fs::rename(&backup, &target);
        }
        let _ = fs::remove_dir_all(&stage);
        return Err(format!("install: activate {}: {}", target.display(), e));
    }
    if had_existing {
        let _ = fs::remove_dir_all(&backup);
    }

    Ok(target)
}

fn dir_is_in_path(dir: &Path) -> bool {
    let Ok(path_var) = env::var("PATH") else {
        return false;
    };
    let canon_target = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    for entry in env::split_paths(&path_var) {
        if entry == dir {
            return true;
        }
        if let Ok(c) = fs::canonicalize(&entry) {
            if c == canon_target {
                return true;
            }
        }
    }
    false
}

/// Atomically install a symlink `dest -> target` via a sibling temp symlink + `rename`.
#[cfg(unix)]
fn write_atomic_symlink(target: &Path, dest: &Path) -> Result<(), String> {
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent).map_err(|e| format!("create {}: {}", parent.display(), e))?;
    let fname = dest
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("ec-install");
    let tmp = parent.join(format!(".{}.ec-link.{}.tmp", fname, std::process::id()));
    let _ = fs::remove_file(&tmp);
    std::os::unix::fs::symlink(target, &tmp)
        .map_err(|e| format!("symlink {} -> {}: {}", tmp.display(), target.display(), e))?;
    if let Err(e) = fs::rename(&tmp, dest) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("install symlink {}: {}", dest.display(), e));
    }
    Ok(())
}

/// Atomically write a file into `dest` via a sibling temporary file + `rename`
/// so replacing a currently running executable never hits `ETXTBSY`.
pub(crate) fn write_atomic(dest: &Path, bytes: &[u8], executable: bool) -> Result<(), String> {
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent).map_err(|e| format!("create {}: {}", parent.display(), e))?;
    let fname = dest
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("ec-install");
    let tmp = parent.join(format!(".{}.ec-install.{}.tmp", fname, std::process::id()));
    if let Err(e) = fs::write(&tmp, bytes) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("write {}: {}", tmp.display(), e));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = if executable { 0o755 } else { 0o644 };
        if let Err(e) = fs::set_permissions(&tmp, fs::Permissions::from_mode(mode)) {
            let _ = fs::remove_file(&tmp);
            return Err(format!("chmod {}: {}", tmp.display(), e));
        }
    }
    #[cfg(not(unix))]
    let _ = executable;
    if let Err(e) = fs::rename(&tmp, dest) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("install {}: {}", dest.display(), e));
    }
    Ok(())
}

/// Walk upward from `start` (and check `git rev-parse --show-toplevel`) to locate
/// `runtime/Cargo.toml` for self-install builds.
fn find_enchant_native_manifest(start: &Path) -> Option<PathBuf> {
    let mut cur = fs::canonicalize(start).unwrap_or_else(|_| start.to_path_buf());
    loop {
        let direct = cur.join("Cargo.toml");
        if direct.is_file()
            && cur.file_name().and_then(|s| s.to_str()) == Some("runtime")
        {
            return Some(direct);
        }
        let nested = cur.join("runtime").join("Cargo.toml");
        if nested.is_file() {
            return Some(nested);
        }
        if !cur.pop() {
            break;
        }
    }
    None
}

/// Extract the leading `(ns <name> ...)` symbol name from Enchant source bytes.
pub(crate) fn extract_ns_name(src: &[u8]) -> Option<String> {
    let mut arena = reader::ReaderArena::new();
    let forms = reader::Reader::read_all(src, &mut arena).ok()?;
    for &fid in &forms {
        let form = arena.forms.get(fid.0 as usize)?;
        if let reader::FormKind::List { start, len } = *form {
            if len >= 2 {
                let s = start as usize;
                let head_id = arena.children[s];
                let head_sym = match arena.forms.get(head_id.0 as usize)? {
                    reader::FormKind::Symbol(sr) => arena.slice_str(src, *sr),
                    _ => continue,
                };
                if head_sym == "ns" {
                    let mut name_id = arena.children[s + 1];
                    while let Some(reader::FormKind::Meta { target, .. }) =
                        arena.forms.get(name_id.0 as usize).copied()
                    {
                        name_id = target;
                    }
                    if let Some(reader::FormKind::Symbol(sr)) = arena.forms.get(name_id.0 as usize) {
                        return Some(arena.slice_str(src, *sr).to_string());
                    }
                }
            }
        }
    }
    None
}

/// Extract optional `:name`, `:entry`, and `:main` fields from a project's `env.ec` / `env.bl`.
fn read_manifest_install_meta(dir: &Path) -> (Option<String>, Option<String>, Option<String>) {
    for fname in ["env.ec", "env.bl"] {
        let p = dir.join(fname);
        if !p.is_file() {
            continue;
        }
        let Ok(bytes) = fs::read(&p) else { continue };
        let mut ra = reader::ReaderArena::new();
        let Ok(forms) = reader::Reader::read_all(&bytes, &mut ra) else { continue };
        let Some(&fid) = forms.first() else { continue };
        let val = macro_eval::EvalRuntime::form_to_value(&bytes, &ra, fid);
        let get_str = |kw: &str| -> Option<String> {
            let v = val.map_get(&value::Value::keyword(kw));
            if v.is_nil() {
                return None;
            }
            let mut scratch = [0u8; 5];
            if let Some(s) = v.as_str(&mut scratch) {
                return Some(s.to_string());
            }
            if let Some(id) = v.as_symbol() {
                return Some(value::atom_name(id));
            }
            None
        };
        return (get_str("name"), get_str("entry"), get_str("main"));
    }
    (None, None, None)
}

/// Resolve an entry `.ec`/`.ec.org`/`.bl` file from a directory target.
fn resolve_dir_entry(dir: &Path) -> Option<(PathBuf, Option<String>, Option<String>)> {
    let (m_name, m_entry, m_main) = read_manifest_install_meta(dir);
    if let Some(ref rel) = m_entry {
        let p = dir.join(rel);
        if p.is_file() {
            return Some((p, m_name, m_main));
        }
    }
    if let Some(stem) = dir.file_name().and_then(|s| s.to_str()) {
        for ext in [".ec", ".ec.org", ".bl", ".bl.org"] {
            let cand = dir.join(format!("{}{}", stem, ext));
            if cand.is_file() {
                return Some((cand, m_name, m_main));
            }
        }
    }
    for rel in ["main.ec", "src/main.ec", "main.ec.org", "main.bl"] {
        let cand = dir.join(rel);
        if cand.is_file() {
            return Some((cand, m_name, m_main));
        }
    }
    None
}

/// Strip an existing `ECSTND01` trailer from a host binary buffer if present so we
/// always append cleanly to the pure runtime ELF.
fn strip_existing_standalone_trailer(bytes: &mut Vec<u8>) {
    if bytes.len() < 20 {
        return;
    }
    let tail = &bytes[bytes.len() - 20..];
    if &tail[12..20] != crate::STANDALONE_MAGIC {
        return;
    }
    let entry_len = u32::from_le_bytes([tail[0], tail[1], tail[2], tail[3]]) as usize;
    let img_len = u64::from_le_bytes([
        tail[4], tail[5], tail[6], tail[7], tail[8], tail[9], tail[10], tail[11],
    ]) as usize;
    let total = img_len.saturating_add(entry_len).saturating_add(20);
    if total <= bytes.len() && entry_len > 0 && entry_len <= 1024 {
        let new_len = bytes.len() - total;
        bytes.truncate(new_len);
    }
}

fn install_self(cfg: &InstallArgs) -> Result<(), String> {
    let t0 = Instant::now();
    let name = cfg.name.as_deref().unwrap_or("ec");
    validate_bin_name(name)?;

    let cwd = env::current_dir().map_err(|e| format!("current_dir: {}", e))?;
    let manifest = find_enchant_native_manifest(&cwd).or_else(|| {
        env::var_os("ENCHANT_CORE")
            .map(PathBuf::from)
            .and_then(|p| p.ancestors().nth(3).map(Path::to_path_buf))
            .and_then(|root| find_enchant_native_manifest(&root))
    });
    let repo_root = manifest
        .as_ref()
        .and_then(|m| m.parent())
        .and_then(|runtime_dir| runtime_dir.parent())
        .map(Path::to_path_buf);

    let skip_build = cfg.no_build
        || env::var("ENCHANT_SKIP_SELF_BUILD")
            .ok()
            .as_deref()
            == Some("1");
    let source_bin = if skip_build {
        env::current_exe().map_err(|e| format!("current_exe: {}", e))?
    } else if let Some(ref manifest) = manifest {
        let mut cmd = Command::new("cargo");
        cmd.args(["build", "--release", "--bin", "enchant-native", "--manifest-path"])
            .arg(manifest);
        if cfg.json {
            // Keep stdout pure JSON while letting build progress stream to stderr.
            cmd.stdout(Stdio::from(std::io::stderr()));
        }
        let status = match cmd.status() {
            Ok(s) => s,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if let Some(ref root) = repo_root {
                    if root.join("flake.nix").is_file() {
                        let mut nix_cmd = Command::new("nix");
                        nix_cmd
                            .arg("develop")
                            .arg(root)
                            .args([
                                "--command",
                                "cargo",
                                "build",
                                "--release",
                                "--bin",
                                "enchant-native",
                                "--manifest-path",
                            ])
                            .arg(manifest);
                        if cfg.json {
                            nix_cmd.stdout(Stdio::from(std::io::stderr()));
                        }
                        nix_cmd
                            .status()
                            .map_err(|ne| format!("install: failed to run cargo or nix develop: {} / {}", e, ne))?
                    } else {
                        return Err(format!("install: failed to run cargo: {}", e));
                    }
                } else {
                    return Err(format!("install: failed to run cargo: {}", e));
                }
            }
            Err(e) => return Err(format!("install: failed to run cargo: {}", e)),
        };
        if !status.success() {
            return Err(format!(
                "install: cargo build failed (exit code {})",
                status.code().unwrap_or(1)
            ));
        }
        let crate_dir = manifest.parent().unwrap_or_else(|| Path::new("runtime"));
        let target_dir = env::var_os("CARGO_TARGET_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| crate_dir.join("target"));
        let bin = target_dir.join("release").join("enchant-native");
        if !bin.is_file() {
            return Err(format!("install: built binary not found at {}", bin.display()));
        }
        bin
    } else {
        return Err(
            "install: runtime/Cargo.toml not found (run inside the Enchant repository, or pass --no-build to install the running ec binary)"
                .into(),
        );
    };

    let mut exe_bytes =
        fs::read(&source_bin).map_err(|e| format!("read {}: {}", source_bin.display(), e))?;
    strip_existing_standalone_trailer(&mut exe_bytes);

    let plan = if cfg.out_path.is_none() { destinations(cfg)? } else { value::Value::nil() };
    let (dest_bin, dest_dir) = if let Some(ref out) = cfg.out_path {
        let d = out
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."))
            .to_path_buf();
        (out.clone(), d)
    } else {
        let d = destination(&plan, "bin").ok_or("install: missing bin directory")?;
        (d.join(name), d)
    };

    // Preserve the `enchant-native` executable name used for broker realm identification
    // (matching `scripts/package-enchant`), exposing `ec` as an atomic symlink to it.
    #[cfg(unix)]
    if name == "ec" && cfg.out_path.is_none() {
        let runtime_bin = dest_dir.join("enchant-native");
        write_atomic(&runtime_bin, &exe_bytes, true)?;
        write_atomic_symlink(Path::new("enchant-native"), &dest_bin)?;
    } else {
        write_atomic(&dest_bin, &exe_bytes, true)?;
    }
    #[cfg(not(unix))]
    write_atomic(&dest_bin, &exe_bytes, true)?;

    let share_root = if name == "ec" && cfg.out_path.is_none() {
        destination(&plan, "share")
    } else {
        None
    };

    let installed_share: Option<PathBuf> = match (&share_root, &repo_root) {
        (Some(share), Some(root)) => Some(install_share_tree(root, &dest_bin, share)?),
        _ => None,
    };

    let installed_man: Option<PathBuf> = if !cfg.no_man && name == "ec" && cfg.out_path.is_none() {
        if let Some(man_path) =
            destination(&plan, "man")
        {
            let page = if !skip_build {
                Command::new(&dest_bin)
                    .args(["man", "--roff"])
                    .output()
                    .ok()
                    .filter(|o| o.status.success())
                    .and_then(|o| String::from_utf8(o.stdout).ok())
                    .filter(|s| s.starts_with(".TH "))
                    .unwrap_or_else(|| cli::render_man_page("ec"))
            } else {
                cli::render_man_page("ec")
            };
            write_atomic(&man_path, page.as_bytes(), false)?;
            Some(man_path)
        } else {
            None
        }
    } else {
        None
    };

    let build_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let in_path = dir_is_in_path(&dest_dir);

    use value::Value;
    let optional = |p: Option<PathBuf>| p.map(|p| Value::string(&p.to_string_lossy())).unwrap_or_else(Value::nil);
    let receipt = cli::call_cli_fn("dev.install/receipt", &[
        Value::bool(cfg.json), Value::string(name), Value::string(cli::VERSION),
        Value::string(&dest_bin.to_string_lossy()), optional(installed_share), optional(installed_man),
        Value::int(exe_bytes.len() as i64), Value::bool(in_path), Value::float(build_ms),
    ])?;
    println!("{}", cli::val_to_string(&receipt));
    if !cfg.json && !in_path {
        eprintln!("note: {} is not on PATH", dest_dir.display());
    }
    Ok(())
}

fn install_app(cfg: &InstallArgs, target_str: &str) -> Result<(), String> {
    let t0 = Instant::now();
    let target_path = Path::new(target_str);

    let (entry_path, manifest_name, manifest_main) = if target_path.is_dir() {
        resolve_dir_entry(target_path).ok_or_else(|| {
            format!(
                "install: no Enchant entrypoint found in {} (expected env.ec :entry, <dir>.ec, or main.ec)",
                target_path.display()
            )
        })?
    } else if target_path.is_file() {
        (target_path.to_path_buf(), None, None)
    } else {
        return Err(format!("install: target '{}' does not exist", target_str));
    };

    let bin_name = cfg
        .name
        .clone()
        .or_else(|| if target_path.is_dir() { manifest_name } else { None })
        .or_else(|| strip_source_ext(&entry_path))
        .ok_or_else(|| format!("install: cannot infer binary name from {}", entry_path.display()))?;
    validate_bin_name(&bin_name)?;

    let src = literate::load_source_bytes(&entry_path)?;
    let detected_ns = extract_ns_name(&src);

    let mut rt = macro_eval::EvalRuntime::new(false);
    let core_p = crate::discover_core_bl(cfg.core_path.as_deref());
    rt.boot_standard_env(&core_p)?;
    {
        let mut w = rt.world.write().unwrap();
        // Auto-discover native library roots alongside core.bl (works in repo and prefix installs).
        if let Some(priv_dir) = core_p.parent().and_then(|p| p.parent()) {
            for d in crate::macro_eval::builtin_paths(priv_dir, false) {
                if d.is_dir() && !w.load_paths.contains(&d) {
                    w.load_paths.push(d);
                }
            }
        }
        if let Some(parent) = entry_path.parent() {
            if !parent.as_os_str().is_empty() && parent.is_dir() {
                let p = parent.to_path_buf();
                if !w.load_paths.contains(&p) {
                    w.load_paths.push(p);
                }
            }
        }
        for lp in &cfg.load_paths {
            if !w.load_paths.contains(lp) {
                w.load_paths.push(lp.clone());
            }
        }
    }
    let env_search_dir = entry_path.parent().unwrap_or_else(|| Path::new("."));
    if let Some(env_manifest) = crate::discover_env_bl(env_search_dir) {
        crate::apply_env_bl(&mut rt, &env_manifest);
    }

    if cfg.verify {
        let rep = crate::analysis::verify::verify_source_bytes(&entry_path.display().to_string(), &src)?;
        let errors: Vec<_> = rep.findings.iter().filter(|f| f.severity == "ERROR").collect();
        if !errors.is_empty() {
            let msgs: Vec<String> = errors
                .iter()
                .map(|f| format!("[{}] ({}) {}", f.rule, f.fn_name, f.message))
                .collect();
            return Err(format!(
                "install --verify failed ({} error(s)):\n  {}",
                errors.len(),
                msgs.join("\n  ")
            ));
        }
        if !cfg.json {
            eprintln!(
                "verified: {} (defs={}, pure={}, unbox={}, warnings={})",
                entry_path.display(),
                rep.defs,
                rep.pure_defs,
                rep.unbox_eligible,
                rep.findings.len()
            );
        }
    }

    {
        let _guard = EnvGuard::set("ENCHANT_BUILD_IMAGE", "1");
        let _ = rt.eval_source(&src)?;
    }

    if let Some(ref pw) = cfg.prewarm {
        let pw_fn = rt
            .resolve_symbol(value::intern_atom(pw))
            .ok_or_else(|| format!("install: prewarm symbol '{}' not found", pw))?;
        let _ = rt.apply_value(&pw_fn, &[])?;
    }

    // Resolve entry symbol: explicit --root > env.ec :main > auto-detected <ns>/main or <ns>/-main.
    let entry_sym = if let Some(ref explicit) = cfg.root {
        if rt.resolve_symbol(value::intern_atom(explicit)).is_none() {
            return Err(format!("install: entry symbol '{}' not found after loading {}", explicit, entry_path.display()));
        }
        explicit.clone()
    } else if let Some(ref m) = manifest_main {
        if rt.resolve_symbol(value::intern_atom(m)).is_none() {
            return Err(format!("install: manifest :main symbol '{}' not found after loading {}", m, entry_path.display()));
        }
        m.clone()
    } else {
        let mut candidates: Vec<String> = Vec::new();
        if let Some(ref ns) = detected_ns {
            candidates.push(format!("{}/main", ns));
            candidates.push(format!("{}/-main", ns));
        }
        candidates.push("user/main".to_string());
        candidates.push("main".to_string());
        candidates
            .into_iter()
            .find(|sym| rt.resolve_symbol(value::intern_atom(sym)).is_some())
            .ok_or_else(|| match detected_ns {
                Some(ref ns) => format!(
                    "install: could not find `{}/main` or `{}/-main` in {} (pass --root=<ns/fn>)",
                    ns,
                    ns,
                    entry_path.display()
                ),
                None => format!(
                    "install: could not find a `main` entry function in {} (pass --root=<ns/fn>)",
                    entry_path.display()
                ),
            })?
    };

    let mut opts = ecimg::ImageOptions::default();
    opts.shake = cfg.shake;
    opts.keep_macros = cfg.keep_macros;
    opts.optimize_ast = cfg.optimize_ast;
    opts.compile_bytecode = cfg.compile_bytecode;
    opts.strip_bytecode_ast = cfg.strip_bytecode_ast;
    opts.roots.push(entry_sym.clone());

    let (img_bytes, _rep) = ecimg::save_ecimg_with_options(&mut rt, &opts)?;

    let t_load = Instant::now();
    let _verified_rt = ecimg::load_ecimg(&img_bytes)?;
    let load_ms = t_load.elapsed().as_secs_f64() * 1000.0;

    let exe_path = env::current_exe().map_err(|e| format!("current_exe: {}", e))?;
    let mut exe_bytes =
        fs::read(&exe_path).map_err(|e| format!("read {}: {}", exe_path.display(), e))?;
    strip_existing_standalone_trailer(&mut exe_bytes);

    let eb = entry_sym.as_bytes();
    exe_bytes.extend_from_slice(&img_bytes);
    exe_bytes.extend_from_slice(eb);
    exe_bytes.extend_from_slice(&(eb.len() as u32).to_le_bytes());
    exe_bytes.extend_from_slice(&(img_bytes.len() as u64).to_le_bytes());
    exe_bytes.extend_from_slice(crate::STANDALONE_MAGIC);

    let plan = if cfg.out_path.is_none() { destinations(cfg)? } else { value::Value::nil() };
    let (dest_bin, dest_dir) = if let Some(ref out) = cfg.out_path {
        let d = out
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."))
            .to_path_buf();
        (out.clone(), d)
    } else {
        let d = destination(&plan, "bin").ok_or("install: missing bin directory")?;
        (d.join(&bin_name), d)
    };

    write_atomic(&dest_bin, &exe_bytes, true)?;

    let build_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let in_path = dir_is_in_path(&dest_dir);

    if cfg.json {
        println!(
            "{{\"ok\":true,\"mode\":\"app\",\"name\":\"{}\",\"entry\":\"{}\",\"root\":\"{}\",\"bin\":\"{}\",\"total_bytes\":{},\"ecimg_bytes\":{},\"shake\":{},\"in_path\":{},\"build_ms\":{:.2},\"load_ms\":{:.2}}}",
            cli::json_escape(&bin_name),
            cli::json_escape(&entry_path.display().to_string()),
            cli::json_escape(&entry_sym),
            cli::json_escape(&dest_bin.display().to_string()),
            exe_bytes.len(),
            img_bytes.len(),
            opts.shake,
            in_path,
            build_ms,
            load_ms
        );
    } else {
        println!(
            "installed standalone binary: {} ({:.2} MB total, {:.1} KB {} .ecimg, entry={}) | build={:.1}ms load={:.2}ms",
            dest_bin.display(),
            exe_bytes.len() as f64 / (1024.0 * 1024.0),
            img_bytes.len() as f64 / 1024.0,
            if opts.shake { "shaken" } else { "full" },
            entry_sym,
            build_ms,
            load_ms
        );
        if !in_path {
            eprintln!(
                "note: {} is not on PATH; add `export PATH=\"{}:$PATH\"` to your shell profile",
                dest_dir.display(),
                dest_dir.display()
            );
        }
    }
    Ok(())
}

pub fn cmd_install(
    args: &[String],
    extra_paths: &[PathBuf],
    core_override: Option<&Path>,
    global_json: bool,
) -> Result<(), String> {
    let cfg = parse_install_args(args, extra_paths, core_override, global_json)?;

    if cfg.self_install {
        return install_self(&cfg);
    }
    if let Some(ref target) = cfg.target {
        return install_app(&cfg, target);
    }

    // No explicit target: self-install if inside the Enchant repo, else install current app dir.
    let cwd = env::current_dir().map_err(|e| format!("current_dir: {}", e))?;
    if find_enchant_native_manifest(&cwd).is_some() {
        return install_self(&cfg);
    }
    if resolve_dir_entry(&cwd).is_some() {
        return install_app(&cfg, ".");
    }
    Err(
        "usage: ec install [OPTIONS] <file.ec|dir> (or run `ec install` inside the Enchant repo / with --self)"
            .into(),
    )
}

const EMBEDDED_CLOJURE_STRING: &[u8] = include_bytes!("../../ec/lib/clojure/string.ec");
const EMBEDDED_INSTALL_EC: &[u8] = include_bytes!("../src/install.ec");
const EMBEDDED_UPDATE_EC: &[u8] = include_bytes!("../src/install/update.ec");

pub fn cmd_update(args: &[String], global_json: bool) -> Result<(), String> {
    let owned_args: Vec<String> = args.to_vec();
    let exe_path = env::current_exe()
        .ok()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();

    let result = std::thread::Builder::new()
        .name("ec-update".into())
        .stack_size(32 * 1024 * 1024)
        .spawn(move || -> Result<(bool, i32, String, String, bool), String> {
            let mut rt = macro_eval::EvalRuntime::new(true);
            rt.boot_standard_env(Path::new(""))?;
            rt.eval_source(EMBEDDED_CLOJURE_STRING)?;
            rt.eval_source(EMBEDDED_INSTALL_EC)?;
            rt.eval_source(EMBEDDED_UPDATE_EC)?;

            let f = rt
                .resolve_symbol(value::intern_atom("dev.install.update/run-cli!"))
                .ok_or("dev.install.update/run-cli! not found")?;

            let argv_val = value::Value::vec(
                owned_args.iter().map(|s| value::Value::string(s)).collect(),
            );
            let mut ctx = value::Value::empty_map();
            ctx = ctx.map_assoc(value::Value::keyword("os"), value::Value::string(env::consts::OS));
            ctx = ctx.map_assoc(value::Value::keyword("arch"), value::Value::string(env::consts::ARCH));
            ctx = ctx.map_assoc(
                value::Value::keyword("pkg-version"),
                value::Value::string(env!("CARGO_PKG_VERSION")),
            );
            ctx = ctx.map_assoc(
                value::Value::keyword("build-version"),
                value::Value::string(cli::VERSION),
            );
            ctx = ctx.map_assoc(
                value::Value::keyword("git-rev"),
                value::Value::string(env!("EC_GIT_REV")),
            );
            ctx = ctx.map_assoc(value::Value::keyword("exe-path"), value::Value::string(&exe_path));
            ctx = ctx.map_assoc(value::Value::keyword("global-json"), value::Value::bool(global_json));

            let res = rt.apply_value(&f, &[argv_val, ctx])?;
            let ok = res.map_get(&value::Value::keyword("ok")).is_truthy();
            let exit_code = res
                .map_get(&value::Value::keyword("exit"))
                .as_int()
                .unwrap_or(if ok { 0 } else { 1 }) as i32;
            let stdout_v = res.map_get(&value::Value::keyword("stdout"));
            let stderr_v = res.map_get(&value::Value::keyword("stderr"));
            let json_out = res.map_get(&value::Value::keyword("json")).is_truthy();
            let stdout = if stdout_v.is_nil() {
                String::new()
            } else {
                cli::val_to_string(&stdout_v)
            };
            let stderr = if stderr_v.is_nil() {
                String::new()
            } else {
                cli::val_to_string(&stderr_v)
            };
            Ok((ok, exit_code, stdout, stderr, json_out))
        })
        .map_err(|e| format!("update: spawn thread: {e}"))?
        .join()
        .map_err(|_| "update: worker thread panicked".to_string())??;

    let (ok, exit_code, stdout, stderr, json_out) = result;
    if !stdout.is_empty() {
        println!("{stdout}");
    }
    if ok {
        Ok(())
    } else if json_out && !stdout.is_empty() {
        std::process::exit(exit_code);
    } else if !stderr.is_empty() {
        Err(stderr)
    } else {
        Err("update failed".into())
    }
}

pub struct CachedUpdate {
    pub latest_tag: String,
    pub latest_rev: String,
    pub current_version: String,
    pub release_url: String,
}

fn update_checks_disabled() -> bool {
    env_truthy("ENCHANT_NO_UPDATE_CHECK") || env::var_os("CI").is_some_and(|v| !v.is_empty())
}

fn update_cache_file() -> Option<PathBuf> {
    let base = env::var_os("XDG_CACHE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            env::var_os("HOME")
                .filter(|v| !v.is_empty())
                .map(|h| PathBuf::from(h).join(".cache"))
        })?;
    Some(base.join("enchant").join("update-check.json"))
}

fn json_str_field<'a>(json: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{key}\"");
    let pos = json.find(&pat)? + pat.len();
    let rest = json[pos..].trim_start();
    let rest = rest.strip_prefix(':')?.trim_start();
    let rest = rest.strip_prefix('"')?;
    let end = rest.find('"')?;
    Some(&rest[..end])
}

fn json_bool_field(json: &str, key: &str) -> Option<bool> {
    let pat = format!("\"{key}\"");
    let pos = json.find(&pat)? + pat.len();
    let rest = json[pos..].trim_start().strip_prefix(':')?.trim_start();
    if rest.starts_with("true") {
        Some(true)
    } else if rest.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn json_u64_field(json: &str, key: &str) -> Option<u64> {
    let pat = format!("\"{key}\"");
    let pos = json.find(&pat)? + pat.len();
    let rest = json[pos..].trim_start().strip_prefix(':')?.trim_start();
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn rev_prefix_matches(a: &str, b: &str) -> bool {
    let a = a.trim();
    let b = b.trim();
    a.len() >= 7
        && b.len() >= 7
        && (a.to_ascii_lowercase().starts_with(&b.to_ascii_lowercase())
            || b.to_ascii_lowercase().starts_with(&a.to_ascii_lowercase()))
}

fn parse_cached_update(
    cache_json: &str,
    pkg_version: &str,
    build_version: &str,
    git_rev: &str,
) -> Option<CachedUpdate> {
    if json_bool_field(cache_json, "update_available") != Some(true) {
        return None;
    }
    let latest_tag = json_str_field(cache_json, "latest_tag").filter(|s| !s.is_empty())?;
    let latest_rev = json_str_field(cache_json, "latest_rev").unwrap_or("");
    let release_url = json_str_field(cache_json, "release_url").unwrap_or("");
    let short_rev = build_version.split_once('-').map(|(_, r)| r).unwrap_or("");

    if (!git_rev.is_empty() && rev_prefix_matches(git_rev, latest_rev))
        || (!short_rev.is_empty() && rev_prefix_matches(short_rev, latest_rev))
        || latest_tag.trim_start_matches('v') == pkg_version
    {
        return None;
    }

    Some(CachedUpdate {
        latest_tag: latest_tag.to_string(),
        latest_rev: latest_rev.to_string(),
        current_version: build_version.to_string(),
        release_url: release_url.to_string(),
    })
}

fn format_update_notice(
    cache_json: &str,
    cli_name: &str,
    pkg_version: &str,
    build_version: &str,
    git_rev: &str,
) -> Option<String> {
    let u = parse_cached_update(cache_json, pkg_version, build_version, git_rev)?;
    Some(format!(
        "note: Enchant {} is available (current: {}). Run `{cli_name} update` to upgrade.",
        u.latest_tag, u.current_version
    ))
}

fn env_truthy(key: &str) -> bool {
    env::var(key)
        .ok()
        .map(|v| {
            let t = v.trim().to_ascii_lowercase();
            matches!(t.as_str(), "1" | "true" | "yes" | "on")
        })
        .unwrap_or(false)
}

/// Read the local update cache (zero network I/O) and return metadata if a newer
/// Enchant release is available for the currently running binary.
pub fn cached_update_info() -> Option<CachedUpdate> {
    if update_checks_disabled() {
        return None;
    }
    let cache_p = update_cache_file()?;
    let text = fs::read_to_string(&cache_p).ok()?;
    parse_cached_update(
        &text,
        env!("CARGO_PKG_VERSION"),
        cli::VERSION,
        env!("EC_GIT_REV"),
    )
}

/// Return a single-line update notice for humans and agents when a newer release
/// is known in the local update cache.
pub fn cached_update_notice(cli_name: &str) -> Option<String> {
    let u = cached_update_info()?;
    Some(format!(
        "Update available: Enchant {} is available (current: {}). Run `{cli_name} update` to upgrade.",
        u.latest_tag, u.current_version
    ))
}

/// Spawn a detached background update check at most once per 24 hours without
/// blocking the caller. Skips CI, explicit opt-outs, and ephemeral temp homes.
pub fn maybe_refresh_update_cache() {
    if update_checks_disabled() {
        return;
    }
    let Some(cache_p) = update_cache_file() else {
        return;
    };
    if !env_truthy("ENCHANT_UPDATE_CHECK_FORCE") && cache_p.starts_with(env::temp_dir()) {
        return;
    }
    let interval_secs: u64 = env::var("ENCHANT_UPDATE_CHECK_INTERVAL_HOURS")
        .ok()
        .and_then(|s| s.trim().parse::<u64>().ok())
        .map(|h| h.saturating_mul(3600))
        .unwrap_or(86_400);
    if interval_secs == 0 {
        return;
    }

    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

    let existing = fs::read_to_string(&cache_p).ok();
    let last_checked = existing
        .as_deref()
        .and_then(|s| json_u64_field(s, "checked_at"))
        .unwrap_or(0);

    if now_secs.saturating_sub(last_checked) >= interval_secs {
        // Stamp checked_at immediately so concurrent CLI/agent sessions do not stampede.
        if existing.is_none() {
            let stub = format!(
                "{{\"schema_version\":1,\"checked_at\":{now_secs},\"update_available\":false}}\n"
            );
            let _ = write_atomic(&cache_p, stub.as_bytes(), false);
        }
        if let Ok(exe) = env::current_exe() {
            let _ = Command::new(exe)
                .args(["update", "--check", "--cache-only"])
                .env("ENCHANT_NO_UPDATE_CHECK", "1")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn();
        }
    }
}

/// Zero-latency passive version check for both interactive terminals and AI agents.
/// Prints a 1-line notice to stderr (never corrupting stdout JSON) when a newer
/// release is cached, and refreshes the cache in the background at most once per 24 hours.
pub fn maybe_notify_update(cli_name: &str) {
    if update_checks_disabled() {
        return;
    }
    if let Some(u) = cached_update_info() {
        eprintln!(
            "note: Enchant {} is available (current: {}). Run `{cli_name} update` to upgrade.",
            u.latest_tag, u.current_version
        );
    }
    maybe_refresh_update_cache();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn update_notice_respects_matching_version_and_revision() {
        let avail = r#"{"schema_version":1,"checked_at":100,"update_available":true,"latest_tag":"v2026.14","latest_rev":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#;
        let msg = format_update_notice(avail, "ec", "0.69.0", "0.69.0-111111111111", "1111111111111111111111111111111111111111");
        assert!(msg.is_some());
        assert!(msg.unwrap().contains("v2026.14"));

        // Matching git rev suppresses stale cache notice.
        let same_rev = format_update_notice(avail, "ec", "0.69.0", "0.69.0-aaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assert!(same_rev.is_none());

        // Matching semver suppresses notice.
        let same_ver = r#"{"schema_version":1,"checked_at":100,"update_available":true,"latest_tag":"v0.69.0","latest_rev":""}"#;
        assert!(format_update_notice(same_ver, "ec", "0.69.0", "0.69.0", "").is_none());

        // update_available=false produces no notice.
        let none = r#"{"schema_version":1,"checked_at":100,"update_available":false,"latest_tag":"v2026.14"}"#;
        assert!(format_update_notice(none, "ec", "0.69.0", "0.69.0", "").is_none());
    }

    #[test]
    fn strip_source_ext_handles_plain_and_literate() {
        assert_eq!(strip_source_ext(Path::new("examples/els/els.ec")).as_deref(), Some("els"));
        assert_eq!(strip_source_ext(Path::new("tools/my-app.ec.org")).as_deref(), Some("my-app"));
        assert_eq!(strip_source_ext(Path::new("legacy.bl.md")).as_deref(), Some("legacy"));
        assert_eq!(strip_source_ext(Path::new("script.bl")).as_deref(), Some("script"));
    }

    #[test]
    fn extract_ns_name_finds_namespace_with_or_without_meta() {
        assert_eq!(
            extract_ns_name(b";; comment\n(ns my.tool (:require [clojure.string :as s]))\n(defn main [] nil)"),
            Some("my.tool".to_string())
        );
        assert_eq!(
            extract_ns_name(b"(ns ^:no-doc demo.cli)\n(defn main [] nil)"),
            Some("demo.cli".to_string())
        );
        assert_eq!(extract_ns_name(b"(defn main [] 42)"), None);
    }

    #[test]
    fn atomic_write_replaces_existing_file() {
        let dir = env::temp_dir().join(format!("ec-install-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let target = dir.join("sample");
        write_atomic(&target, b"first", true).unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"first");
        write_atomic(&target, b"second", true).unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"second");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn strip_trailer_round_trips_cleanly() {
        let mut buf = b"FAKEELF_PAYLOAD".to_vec();
        let orig_len = buf.len();
        let img = b"ECIMG_BYTES";
        let entry = b"app/main";
        buf.extend_from_slice(img);
        buf.extend_from_slice(entry);
        buf.extend_from_slice(&(entry.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(img.len() as u64).to_le_bytes());
        buf.extend_from_slice(crate::STANDALONE_MAGIC);
        strip_existing_standalone_trailer(&mut buf);
        assert_eq!(buf.len(), orig_len);
        assert_eq!(&buf, b"FAKEELF_PAYLOAD");
    }

    #[test]
    fn validate_bin_name_rejects_traversal() {
        assert!(validate_bin_name("els").is_ok());
        assert!(validate_bin_name("my-tool_2").is_ok());
        assert!(validate_bin_name("").is_err());
        assert!(validate_bin_name("..").is_err());
        assert!(validate_bin_name("../evil").is_err());
        assert!(validate_bin_name("a/b").is_err());
    }

}
