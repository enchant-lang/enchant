//! First-use discovery and explicit Git acceptance. Never invoke Git on startup.
use super::*;
use crate::cli::VERSION;
use std::process::Command;

fn rules() -> String {
    hash(concat!(
        env!("EC_BUILD_VERSION"),
        include_str!("smell.rs"),
        include_str!("../../../tools/smell/packages.ec"),
        include_str!("../../compiler/native/reader.rs"),
        include_str!("../../compiler/native/literate.rs")
    ))
}

// Use the same source selection from a subdirectory as from the manifest root.
fn scope(strict: bool) -> Result<(PathBuf, Vec<PathBuf>)> {
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let manifest = tasks::discover_manifest(&cwd).ok_or("no project manifest")?;
    let m = tasks::load_manifest(&manifest)?;
    if m.paths.is_empty() {
        if !strict {
            return Ok((m.root, vec![]));
        }
        return Err("declare project :paths or pass explicit source paths".into());
    }
    let mut found = BTreeSet::new();
    collect_inner(&manifest, &mut found, true, strict, &m.root)?;
    for path in m.paths {
        let path = migrated_root(&m.root, path);
        if !path.starts_with(&m.root)
            || path
                .components()
                .any(|c| c == std::path::Component::ParentDir)
            || path
                .canonicalize()
                .map_err(|e| format!("{}: {e}", path.display()))?
                != path
        {
            return Err(format!("unsupported project path {}", path.display()));
        }
        if strict {
            for dir in path.ancestors().take_while(|d| *d != m.root) {
                if dir.join(".git").exists() {
                    return Err(format!("nested repository {}", dir.display()));
                }
            }
        }
        collect_inner(&path, &mut found, true, strict, &m.root)?;
    }
    Ok((m.root, found.into_iter().collect()))
}

fn scan(paths: &[PathBuf]) -> Result<Vec<Change>> {
    let mut out = vec![];
    for path in paths {
        let before = fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        let after = smell::transform(path, &before, true)
            .map_err(|e| format!("{}: {e}", path.display()))?;
        if before != after {
            out.push(Change {
                path: path.clone(),
                before,
                after,
            });
        }
    }
    Ok(out)
}

// A positive cache only skips parsing. Explicit previews and commits never
// trust this cache. Use Unix inode and change time to invalidate even when mtime is restored.
fn cache(root: &Path, paths: &[PathBuf]) -> Option<(PathBuf, String)> {
    let dir = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".cache")))?
        .join("enchant/smell");
    if !dir.is_absolute() || dir.starts_with(root) {
        return None;
    }
    let mut h = Sha256::new();
    h.update(rules().as_bytes());
    for path in paths {
        h.update(path.to_str()?.as_bytes());
        h.update(&[0]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let m = path.metadata().ok()?;
            for n in [
                m.dev(),
                m.ino(),
                m.size(),
                m.ctime() as u64,
                m.ctime_nsec() as u64,
                m.mtime() as u64,
                m.mtime_nsec() as u64,
            ] {
                h.update(&n.to_le_bytes())
            }
        }
        #[cfg(not(unix))]
        h.update(&Sha256::digest(&fs::read(path).ok()?));
    }
    Some((
        dir.join(hash(root.to_str()?)),
        hex_encode(&h.finalize(), true),
    ))
}

fn pending(target: Option<&Path>) -> Result<Option<(usize, Option<PathBuf>)>> {
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let target = target.filter(|p| p.is_file() && literate::is_source_file(p));
    if tasks::discover_manifest(&cwd).is_none() {
        return match target {
            Some(p) if !scan(&[p.to_owned()])?.is_empty() => Ok(Some((1, Some(p.to_owned())))),
            _ => Ok(None),
        };
    }
    let (root, paths) = scope(false)?;
    let cached = cache(&root, &paths);
    if !cached
        .as_ref()
        .is_some_and(|(file, key)| fs::read_to_string(file).ok().as_ref() == Some(key))
    {
        let count = scan(&paths)?.len();
        if count > 0 {
            return Ok(Some((count, None)));
        }
        if let Some((file, key)) = cached {
            // Cache failure is harmless. Rename a new file rather than following links.
            let tmp = file.with_extension(format!("{}.tmp", std::process::id()));
            if fs::create_dir_all(file.parent().unwrap()).is_ok() {
                if let Ok(mut f) = fs::File::create_new(&tmp) {
                    if f.write_all(key.as_bytes()).is_ok() {
                        let _ = fs::rename(&tmp, &file);
                    }
                    let _ = fs::remove_file(tmp);
                }
            }
        }
    }
    if let Some(p) = target {
        if !paths.contains(&p.canonicalize().map_err(|e| e.to_string())?)
            && !scan(&[p.to_owned()])?.is_empty()
        {
            return Ok(Some((1, Some(p.to_owned()))));
        }
    }
    Ok(None)
}

pub(crate) fn preflight(target: Option<&Path>, structured: bool) {
    match pending(target) {
        Ok(None) => return,
        Ok(Some((count, path))) => {
            let arg = path.as_ref().map(|p| p.display().to_string());
            if structured {
                let extra = arg
                    .as_ref()
                    .map(|s| format!(",{}", json(s)))
                    .unwrap_or_default();
                eprintln!(
                    r#"{{"code":"EC_MIGRATION_AVAILABLE","version":{},"changed":{count},"started":false,"review":["ec","migrate"{extra}]}}"#,
                    json(VERSION)
                );
            } else {
                eprintln!("Enchant {VERSION} found {count} file(s) to upgrade. Execution has not started.");
                if let Some(p) = arg {
                    eprintln!(
                        "Review this file with ec migrate '{}'",
                        p.replace('\'', "'\\''")
                    );
                } else {
                    eprintln!("Run ec migrate to review changes and see how to apply them.");
                }
            }
        }
        Err(e) => {
            if structured {
                eprintln!(
                    r#"{{"code":"EC_MIGRATION_SCAN_FAILED","started":false,"error":{}}}"#,
                    json(&e)
                );
            } else {
                eprintln!("Cannot check project for upgrades: {e}. Review with ec migrate.");
            }
        }
    }
    std::process::exit(3)
}

struct Repo {
    root: PathBuf,
}
impl Repo {
    fn git(&self, args: &[&str]) -> Result<String> {
        let out = Command::new("git")
            .current_dir(&self.root)
            .args([
                "--literal-pathspecs",
                "--no-optional-locks",
                "-c",
                "core.fsmonitor=false",
            ])
            .args(args)
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(format!(
                "git {} failed: {}",
                args[0],
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        Ok(String::from_utf8(out.stdout)
            .map_err(|_| "expected UTF-8 Git output")?
            .trim_end_matches('\n')
            .to_owned())
    }
    fn identity(&self) -> Result<(String, String, PathBuf)> {
        if [
            "GIT_INDEX_FILE",
            "GIT_WORK_TREE",
            "GIT_DIR",
            "GIT_COMMON_DIR",
        ]
        .iter()
        .any(|s| std::env::var_os(s).is_some())
        {
            return Err("use a normal Git worktree outside Git hooks".into());
        }
        if Path::new(&self.git(&["rev-parse", "--show-toplevel"])?) != self.root {
            return Err("project must be the Git root".into());
        }
        let dir = PathBuf::from(self.git(&["rev-parse", "--absolute-git-dir"])?);
        for op in [
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REVERT_HEAD",
            "rebase-merge",
            "rebase-apply",
            "sequencer",
            "BISECT_START",
            "index.lock",
            "smell-pending",
        ] {
            if dir.join(op).exists() {
                return Err(format!(
                    "inspect unfinished operation {}",
                    dir.join(op).display()
                ));
            }
        }
        let branch = self
            .git(&["symbolic-ref", "-q", "HEAD"])
            .map_err(|_| "checkout a named branch first")?;
        let head = self.git(&["rev-parse", "--verify", "HEAD"])?;
        self.clean()?;
        Ok((branch, head, dir))
    }
    fn clean(&self) -> Result<()> {
        if !self
            .git(&[
                "status",
                "--porcelain=v1",
                "-z",
                "--untracked-files=all",
                "--ignore-submodules=none",
            ])?
            .is_empty()
        {
            return Err("commit or set aside existing edits and untracked files first".into());
        }
        Ok(())
    }
}

fn relative<'a>(repo: &Repo, path: &'a Path) -> Result<&'a str> {
    path.strip_prefix(&repo.root)
        .ok()
        .and_then(Path::to_str)
        .filter(|s| !s.contains(['\n', '\r', '\t']))
        .ok_or("unsupported project filename".into())
}

struct Plan {
    repo: Repo,
    id: String,
    head: String,
    dir: PathBuf,
    branch: String,
}

fn plan(changes: &[Change]) -> Result<Plan> {
    let (root, paths) = scope(true)?;
    let repo = Repo { root };
    let (branch, head, dir) = repo.identity()?;
    let mut key = format!("{:?}", (&repo.root, &head, &branch, rules()));
    repo.git(&["var", "GIT_AUTHOR_IDENT"])?;
    repo.git(&["var", "GIT_COMMITTER_IDENT"])?;
    let tracked = repo.git(&["ls-files", "-v", "--stage", "-z"])?;
    let entries: std::collections::BTreeMap<_, _> = tracked
        .split('\0')
        .filter_map(|l| l.split_once('\t'))
        .map(|(a, b)| (b, a))
        .collect();
    if entries
        .values()
        .any(|v| v.starts_with("H 160000") || !v.starts_with("H "))
    {
        return Err("unsupported submodule or hidden index entry".into());
    }
    for path in &paths {
        let name = relative(&repo, path)?;
        if !entries
            .get(name)
            .is_some_and(|v| v.starts_with("H 100644 ") || v.starts_with("H 100755 "))
        {
            return Err(format!("expected tracked regular source {name}"));
        }
        key.push_str(&format!("{name:?}"));
    }
    for c in changes {
        let name = relative(&repo, &c.path)?;
        if !paths.contains(&c.path)
            || repo.git(&["hash-object", "--no-filters", "--", name])?
                != repo.git(&["rev-parse", &format!("HEAD:{name}")])?
            || !repo.git(&["check-attr", "-a", "--", name])?.is_empty()
        {
            return Err(format!(
                "unsupported attributes, filters or edits on {name}"
            ));
        }
        key.push_str(&format!("{name:?}{}{}", hash(&c.before), hash(&c.after)));
    }
    Ok(Plan {
        repo,
        id: hash(&key),
        head,
        dir,
        branch,
    })
}

// Git's --only prepares its own temporary index, runs configured hooks and
// signing, then publishes the index. HEAD is the backup for every preimage.
fn accept(expected: &str, changes: &[Change]) -> Result<String> {
    if changes.is_empty() {
        return Err("no changes remain. Run ec migrate for a fresh review".into());
    }
    let p = plan(changes)?;
    let repo = &p.repo;
    let journal = p.dir.join("smell-pending");
    if expected != p.id {
        return Err("stale review. Run ec migrate again".into());
    }
    let mut f =
        fs::File::create_new(&journal).map_err(|e| format!("{}: {e}", journal.display()))?;
    let mut record = format!("{} {}\n", p.head, p.id);
    let mut names = vec![];
    for c in changes {
        let name = relative(repo, &c.path)?;
        names.push(name);
        record.push_str(&format!("{} {name}\n", hash(&c.after)));
    }
    f.write_all(record.as_bytes())
        .and_then(|_| f.sync_all())
        .map_err(|e| e.to_string())?;
    let same_base = || {
        repo.git(&["rev-parse", "HEAD"]).as_ref() == Ok(&p.head)
            && repo.git(&["symbolic-ref", "-q", "HEAD"]).as_ref() == Ok(&p.branch)
    };
    let mut written = 0;
    let result = (|| {
        repo.clean()?;
        if !same_base() {
            return Err("branch changed".into());
        }
        for c in changes {
            if c.path.canonicalize().ok().as_ref() != Some(&c.path) {
                return Err("source path changed".into());
            }
            replace(&c.path, &c.before, &c.after)?;
            written += 1;
        }
        if !same_base()
            || !repo
                .git(&["diff", "--cached", "--name-only", "-z"])?
                .is_empty()
            || !scan(&scope(true)?.1)?.is_empty()
        {
            return Err("project changed during migration".into());
        }
        for c in changes {
            if fs::read(&c.path).ok().as_deref() != Some(c.after.as_bytes()) {
                return Err("source changed during migration".into());
            }
        }
        let message = format!("Upgrade Enchant imports for {VERSION}\n\nSmell-Plan: {expected}");
        let mut args = vec!["commit", "--only", "-m", &message, "--"];
        args.extend(&names);
        repo.git(&args)?;
        let sha = repo.git(&["rev-parse", "HEAD"])?;
        let changed = repo.git(&["diff", "--name-only", "-z", "--no-renames", &p.head, &sha])?;
        if repo.git(&["rev-parse", "HEAD^"])? != p.head
            || repo.git(&["symbolic-ref", "-q", "HEAD"])? != p.branch
            || changed.split_terminator('\0').collect::<BTreeSet<_>>()
                != names.into_iter().collect()
        {
            return Err("unexpected commit or branch".into());
        }
        repo.clean()?;
        for c in changes {
            let file = format!("{sha}:{}", relative(repo, &c.path)?);
            if repo.git(&["cat-file", "blob", &file])? != c.after.trim_end_matches('\n')
                || fs::read(&c.path).ok().as_deref() != Some(c.after.as_bytes())
            {
                return Err("unexpected committed source".into());
            }
        }
        Ok(sha)
    })();
    if let Err(e) = &result {
        let mut safe = same_base();
        if safe {
            for c in changes[..written].iter().rev() {
                if c.path.canonicalize().ok().as_ref() != Some(&c.path)
                    || replace(&c.path, &c.after, &c.before).is_err()
                {
                    safe = false
                }
            }
        }
        if !safe || repo.clean().is_err() {
            return Err(format!(
                "{e}. Inspect git status, git log and {} before continuing. Original HEAD was {}",
                journal.display(),
                p.head
            ));
        }
    }
    fs::remove_file(&journal)
        .map_err(|e| format!("inspect Git history and {}: {e}", journal.display()))?;
    result
}

pub(super) fn review(
    changes: &[Change],
    expected: Option<&str>,
    structured: bool,
) -> Result<String> {
    let mut fields = String::new();
    if let Some(id) = expected {
        let sha = accept(id, changes)?;
        fields = format!(r#","commit":{}"#, json(&sha));
        if !structured {
            println!("Committed {sha}. Undo with git revert {sha}");
        }
    } else if !changes.is_empty() {
        match plan(changes) {
            Ok(p) => {
                fields = format!(
                    r#","plan":{},"accept":["ec","migrate","--commit",{}]"#,
                    json(&p.id),
                    json(&p.id)
                );
                if !structured {
                    println!(
                        "After review, apply and commit with ec migrate --commit {}",
                        p.id
                    )
                }
            }
            Err(e) => {
                fields = format!(r#","commit_blocked":{}"#, json(&e));
                if !structured {
                    println!(
                        "Git commit unavailable ({e}). Use ec migrate --apply to edit without Git."
                    )
                }
            }
        }
    }
    Ok(fields)
}
