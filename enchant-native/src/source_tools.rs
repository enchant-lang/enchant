//! Project source discovery and transactional Smell CLI.
use crate::{
    digest::{hex_encode, Sha256},
    literate, smell, tasks,
};
use std::{
    collections::BTreeSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
};
type Result<T> = std::result::Result<T, String>;

fn json(s: &str) -> String {
    format!("\"{}\"", crate::cli::json_escape(s))
}
fn collect(p: &Path, files: &mut BTreeSet<PathBuf>, explicit: bool) -> Result<()> {
    let meta = p
        .symlink_metadata()
        .map_err(|e| format!("{}: {e}", p.display()))?;
    if meta.is_symlink() {
        return if explicit {
            Err(format!("refusing symlink {}", p.display()))
        } else {
            Ok(())
        };
    }
    if meta.is_dir() {
        for e in fs::read_dir(p).map_err(|e| e.to_string())? {
            let e = e.map_err(|e| e.to_string())?;
            let name = e.file_name();
            let name = name.to_string_lossy();
            if name.starts_with('.')
                || matches!(
                    &*name,
                    "target" | "deps" | "vendor" | "node_modules" | "_build" | "seed"
                )
            {
                continue;
            }
            collect(&e.path(), files, false)?;
        }
    } else if meta.is_file() && literate::is_source_file(p) {
        files.insert(p.canonicalize().map_err(|e| e.to_string())?);
    } else if explicit {
        return Err(format!("expected Enchant source: {}", p.display()));
    }
    Ok(())
}
fn files(paths: &[String]) -> Result<Vec<PathBuf>> {
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let mut roots: Vec<_> = paths.iter().map(PathBuf::from).collect();
    let mut root = cwd.clone();
    if let Some(p) = tasks::discover_manifest(&cwd) {
        let m = tasks::load_manifest(&p)?;
        root = m.root;
        if roots.is_empty() {
            roots = m.paths;
        }
    }
    if roots.is_empty() {
        roots.push(cwd.clone())
    }
    let mut found = BTreeSet::new();
    for p in roots {
        collect(&p, &mut found, true)?
    }
    let mut out = vec![];
    for p in found {
        if !p.starts_with(&root) {
            return Err(format!("outside project: {}", p.display()));
        }
        out.push(p.strip_prefix(&cwd).unwrap_or(&p).to_owned());
    }
    Ok(out)
}

pub fn discover(kind: &str, rest: &[String], as_json: bool) -> Result<()> {
    let mut paths = rest;
    let target = if let Some(first) = rest
        .first()
        .filter(|v| kind == "doc" || !Path::new(v).exists())
    {
        paths = &rest[1..];
        first.as_str()
    } else {
        ""
    };
    if kind == "doc" && !target.contains('/') {
        return Err("expected ec ask doc namespace/name [paths...]".into());
    }
    let mut rows = vec![];
    let mut errors = vec![];
    let mut sources = files(paths)?;
    if paths.is_empty() {
        if let Some(root) = crate::discover_core_bl(None).ancestors().nth(3) {
            let mut libraries = BTreeSet::new();
            for sub in [
                "src/ec",
                "packages/datom/src",
                "packages/ui/src",
                "packages/auth/src",
                "packages/ecvm/src",
            ] {
                let dir = root.join(sub);
                if dir.is_dir() {
                    collect(&dir, &mut libraries, false)?;
                }
            }
            let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
            sources.extend(
                libraries
                    .into_iter()
                    .map(|p| p.strip_prefix(&cwd).unwrap_or(&p).to_owned()),
            );
            sources.sort();
            sources.dedup();
        }
    }
    for p in sources {
        let raw = fs::read_to_string(&p).map_err(|e| e.to_string())?;
        match smell::Source::parse(&p, &raw) {
            Ok(src) => {
                for def in src.definitions((kind == "doc").then_some(target)) {
                    if kind == "modules"
                        && !target.is_empty()
                        && def.name != target
                        && !def.name.starts_with(&format!("{target}."))
                    {
                        continue;
                    }
                    rows.push((
                        def.name,
                        p.display().to_string(),
                        def.line,
                        def.doc,
                        def.source,
                    ))
                }
            }
            Err(e) => errors.push(e),
        }
    }
    rows.sort();
    rows.dedup();
    if kind == "doc" && rows.is_empty() {
        return Err(format!(
            "no indexed definition for {target} ({} unreadable files)",
            errors.len()
        ));
    }
    if as_json {
        let data = rows
            .iter()
            .map(|(name, p, line, doc, source)| {
                format!(
                    r#"{{"name":{},"file":{},"line":{},"doc":{},"source":{}}}"#,
                    json(name),
                    json(p),
                    line,
                    json(doc),
                    json(source)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        println!(
            r#"{{"ok":true,"kind":"{}","count":{},"results":[{}],"errors":[{}]}}"#,
            kind,
            rows.len(),
            data,
            errors.iter().map(|s| json(s)).collect::<Vec<_>>().join(",")
        );
    } else {
        for (name, p, line, doc, source) in rows {
            println!("{name}  {p}:{line}");
            if !source.is_empty() {
                println!("{source}")
            } else if !doc.is_empty() {
                println!("  {}", doc.lines().next().unwrap_or(""))
            }
        }
        for e in errors {
            eprintln!("Skipped: {e}")
        }
    }
    Ok(())
}

struct Change {
    path: PathBuf,
    before: String,
    after: String,
}
fn hash(s: &str) -> String {
    hex_encode(&Sha256::digest(s.as_bytes()), true)
}
fn replace(p: &Path, from: &str, to: &str) -> Result<()> {
    let meta = p.symlink_metadata().map_err(|e| e.to_string())?;
    if !meta.is_file() || fs::read(p).map_err(|e| e.to_string())? != from.as_bytes() {
        return Err(format!("stale source {}", p.display()));
    }
    let tmp = p.with_file_name(format!(".smell-{}.tmp", std::process::id()));
    let mut f = fs::File::create_new(&tmp).map_err(|e| e.to_string())?;
    let result = (|| -> std::io::Result<()> {
        f.write_all(to.as_bytes())?;
        f.set_permissions(meta.permissions())?;
        f.sync_all()?;
        fs::rename(&tmp, p)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result.map_err(|e| e.to_string())
}
fn commit(changes: &[Change]) -> Result<String> {
    let id = format!(
        "{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let dir = Path::new(".enchant/edit-history").join(&id);
    for parent in [Path::new(".enchant"), Path::new(".enchant/edit-history")] {
        if parent.is_symlink() {
            return Err(format!("refusing symlink {}", parent.display()));
        }
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    fs::create_dir(&dir).map_err(|e| e.to_string())?;
    let mut manifest = String::new();
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    for (i, c) in changes.iter().enumerate() {
        let path = c.path.canonicalize().map_err(|e| e.to_string())?;
        let rel = path
            .strip_prefix(&cwd)
            .map_err(|_| "run --apply from the project root")?
            .to_str()
            .ok_or("expected UTF-8 filename")?;
        if rel.contains(['\t', '\r', '\n']) {
            return Err("invalid filename".into());
        }
        fs::write(dir.join(i.to_string()), &c.before).map_err(|e| e.to_string())?;
        manifest.push_str(&format!(
            "{}\t{}\t{}\n",
            hash(&c.before),
            hash(&c.after),
            rel
        ));
    }
    fs::write(dir.join("manifest"), manifest).map_err(|e| e.to_string())?;
    for (i, c) in changes.iter().enumerate() {
        if let Err(error) = replace(&c.path, &c.before, &c.after) {
            for prev in changes[..i].iter().rev() {
                replace(&prev.path, &prev.after, &prev.before)
                    .map_err(|e| format!("{error}. Recovery required: {id}: {e}"))?
            }
            return Err(error);
        }
    }
    Ok(id)
}
fn undo(id: &str) -> Result<Vec<Change>> {
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_digit() || b == b'-') {
        return Err("invalid receipt".into());
    }
    let dir = Path::new(".enchant/edit-history").join(id);
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let manifest = fs::read_to_string(dir.join("manifest")).map_err(|e| e.to_string())?;
    let mut changes = vec![];
    for (i, line) in manifest.lines().enumerate() {
        let fields = line.split('\t').collect::<Vec<_>>();
        if fields.len() != 3 {
            return Err("invalid receipt".into());
        }
        let path = PathBuf::from(fields[2]);
        if !literate::is_source_file(&path)
            || path.is_absolute()
            || cwd.join(&path) != path.canonicalize().map_err(|e| e.to_string())?
        {
            return Err("invalid receipt path".into());
        }
        let before = fs::read_to_string(&path).map_err(|e| e.to_string())?;
        let after = fs::read_to_string(dir.join(i.to_string())).map_err(|e| e.to_string())?;
        if hash(&after) != fields[0] {
            return Err("damaged backup".into());
        }
        if before == after {
            continue;
        }
        if hash(&before) != fields[1] {
            return Err(format!(
                "refusing to overwrite changed file {}",
                path.display()
            ));
        }
        changes.push(Change {
            path,
            before,
            after,
        })
    }
    Ok(changes)
}
pub fn change(cmd: &str, args: &[String]) -> Result<bool> {
    let (mut apply, mut check, mut structured, mut version, mut receipt) =
        (false, false, false, None, None);
    let mut paths = vec![];
    let mut it = args.iter();
    while let Some(s) = it.next() {
        match s.as_str() {
            "--apply" => apply = true,
            "--check" => check = true,
            "--json" => structured = true,
            "--to" if cmd == "migrate" => {
                version = Some(it.next().ok_or("--to requires native-v1")?.as_str())
            }
            "--undo" => receipt = Some(it.next().ok_or("--undo requires a receipt")?),
            flag if flag.starts_with('-') => return Err(format!("unknown flag {flag}")),
            _ => paths.push(s.clone()),
        }
    }
    if check && apply {
        return Err("choose either --apply or --check".into());
    }
    let mut changes = vec![];
    if let Some(id) = receipt {
        if !paths.is_empty() || check || apply || version.is_some() {
            return Err("--undo takes a receipt only".into());
        }
        changes = undo(id)?;
        apply = true;
    } else {
        if cmd == "migrate" && version != Some("native-v1") {
            return Err("expected --to native-v1".into());
        }
        for path in files(&paths)? {
            let before = fs::read_to_string(&path).map_err(|e| e.to_string())?;
            let after = smell::transform(&path, &before, cmd == "migrate")
                .map_err(|e| format!("{}: {e}", path.display()))?;
            if before != after {
                changes.push(Change {
                    path,
                    before,
                    after,
                })
            }
        }
    }
    let receipt = if apply && !changes.is_empty() {
        Some(commit(&changes)?)
    } else {
        None
    };
    if structured {
        let data = changes
            .iter()
            .map(|c| {
                format!(
                    r#"{{"path":{},"before":{},"after":{}}}"#,
                    json(&c.path.display().to_string()),
                    json(&c.before),
                    json(&c.after)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        println!(
            r#"{{"changed":{},"applied":{},"receipt":{},"files":[{}]}}"#,
            changes.len(),
            apply,
            receipt
                .as_deref()
                .map(json)
                .unwrap_or_else(|| "null".into()),
            data
        )
    } else {
        for c in &changes {
            println!("--- {}\n+++ {}", c.path.display(), c.path.display());
            for (i, (old, new)) in c.before.split('\n').zip(c.after.split('\n')).enumerate() {
                if old != new {
                    println!("@@ line {} @@\n-{old}\n+{new}", i + 1)
                }
            }
        }
        println!(
            "{} file(s) {}",
            changes.len(),
            if apply { "updated" } else { "would change" }
        );
        if let Some(id) = receipt {
            println!("Undo with ec {cmd} --undo {id}")
        }
    }
    Ok(check && !changes.is_empty())
}
