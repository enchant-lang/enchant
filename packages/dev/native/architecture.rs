// Native rationale: reuse Smell's span-preserving reader and the CLI's Git and
// image boundaries. No file from the inspected project is evaluated.
#[path = "package_graph.rs"]
mod package_graph;
use crate::{
    cli,
    value::{intern_atom, Value},
};
use crate::{
    reader::{FormId, FormKind as K},
    smell::{self, Source},
};
use package_graph::{scan, Graph};
use std::{
    collections::{BTreeMap as Map, BTreeSet as Set},
    fs,
    path::Path,
    process::Command,
};

pub struct Report {
    pub ok: bool,
    can_add_deps: bool,
    pub text: String,
}
#[derive(Default)]
struct Audit {
    rows: Set<(String, String, usize, String)>,
    files: usize,
    modules: Vec<Value>,
    missing: Graph,
}
impl Audit {
    fn add(&mut self, rule: &str, path: &str, line: usize, detail: impl Into<String>) {
        self.rows
            .insert((rule.into(), path.into(), line, detail.into()));
    }
    fn render(self, base: &str, json: bool) -> Result<Report, String> {
        let mut rt = crate::macro_eval::EvalRuntime::new(true);
        rt.boot_standard_env(Path::new(""))?;
        rt.eval_source(include_bytes!("../src/smell.ec"))?;
        let rows = self
            .rows
            .into_iter()
            .map(|(code, file, line, detail)| {
                Value::vec(vec![
                    Value::string(&code),
                    Value::string(&file),
                    Value::int(line as i64),
                    Value::string(&detail),
                ])
            })
            .collect();
        let f = rt
            .resolve_symbol(intern_atom("dev.smell/report"))
            .ok_or("missing dev.smell/report")?;
        let result = rt.apply_value(
            &f,
            &[
                Value::vec(rows),
                Value::vec(self.modules),
                Value::int(self.files as i64),
                Value::string(base),
                Value::bool(json),
                Value::bool(cli::stdout_is_tty() && std::env::var_os("NO_COLOR").is_none()),
            ],
        )?;
        Ok(Report {
            can_add_deps: result.map_get(&Value::keyword("can-add-deps")).is_truthy(),
            ok: result.map_get(&Value::keyword("ok")).is_truthy(),
            text: cli::val_to_string(&result.map_get(&Value::keyword("text"))),
        })
    }
}

fn git(args: &[&str]) -> Result<String, String> {
    let out = Command::new("git")
        .args(args)
        .output()
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_owned());
    }
    String::from_utf8(out.stdout).map_err(|e| e.to_string())
}
fn walk(dir: &Path, out: &mut Set<String>) -> Result<(), String> {
    for e in fs::read_dir(dir).map_err(|e| e.to_string())? {
        let e = e.map_err(|e| e.to_string())?;
        let p = e.path();
        let kind = e.file_type().map_err(|e| e.to_string())?;
        if kind.is_dir() {
            if !matches!(
                e.file_name().to_str(),
                Some(".git" | ".enchant-cache" | "target" | "node_modules" | ".direnv")
            ) {
                walk(&p, out)?;
            }
        } else if kind.is_file() {
            out.insert(
                p.strip_prefix(".")
                    .unwrap_or(&p)
                    .to_string_lossy()
                    .into_owned(),
            );
        }
    }
    Ok(())
}
fn client(path: &str) -> bool {
    (path.starts_with("tests/") || path.starts_with("examples/") || path.starts_with("scripts/"))
        && (path.ends_with(".ec") || path.ends_with(".ec.org"))
}

fn paths(raw: &str) -> Set<String> {
    raw.split_terminator('\0').map(String::from).collect()
}

struct Tree {
    files: Set<String>,
    changed: Set<String>,
    added: Set<String>,
    previous: Set<String>,
    revision: Option<String>,
    base: String,
}
impl Tree {
    fn read(base: Option<&str>) -> Result<Self, String> {
        let mut files = Set::new();
        let in_git = git(&["rev-parse", "--is-inside-work-tree"]).is_ok();
        if in_git {
            files = paths(&git(&[
                "ls-files",
                "-z",
                "--cached",
                "--others",
                "--exclude-standard",
                "--",
                ".",
            ])?);
            files.retain(|p| {
                (source(p).is_some()
                    || client(p)
                    || p.ends_with("env.ec")
                    || p.ends_with(".1")
                    || matches!(
                        Path::new(p)
                            .extension()
                            .and_then(|s| s.to_str())
                            .map(str::to_ascii_lowercase)
                            .as_deref(),
                        Some("rs" | "c" | "cpp" | "cc" | "zig" | "md" | "markdown")
                    ))
                    && fs::symlink_metadata(p).is_ok_and(|m| m.is_file())
            });
        } else {
            walk(Path::new("."), &mut files)?;
        }
        let rev = base.unwrap_or("HEAD");
        let resolved = git(&[
            "rev-parse",
            "--verify",
            "--end-of-options",
            &format!("{rev}^{{commit}}"),
        ]);
        if base.is_some() && resolved.is_err() {
            return Err(format!("Cannot resolve Smell base {rev}"));
        }
        if let Ok(id) = resolved {
            let id = id.trim();
            let untracked = paths(&git(&[
                "ls-files",
                "-z",
                "--others",
                "--exclude-standard",
                "--",
                ".",
            ])?);
            let mut changed = paths(&git(&[
                "diff",
                "--name-only",
                "-z",
                "--no-renames",
                id,
                "--",
                ".",
            ])?);
            let mut added = paths(&git(&[
                "diff",
                "--name-only",
                "-z",
                "--find-renames",
                "-l0",
                "--diff-filter=A",
                id,
                "--",
                ".",
            ])?);
            changed.extend(untracked.clone());
            added.extend(untracked);
            Ok(Self {
                files,
                changed,
                added,
                previous: paths(&git(&[
                    "diff",
                    "--name-only",
                    "-z",
                    "--no-renames",
                    "--diff-filter=MDT",
                    id,
                    "--",
                    ".",
                ])?),
                revision: Some(id.into()),
                base: rev.into(),
            })
        } else {
            Ok(Self {
                changed: files.clone(),
                added: files.clone(),
                files,
                previous: Set::new(),
                revision: None,
                base: "working tree".into(),
            })
        }
    }
    fn old(&self, path: &str) -> Result<Option<String>, String> {
        let Some(id) = &self.revision else {
            return Ok(None);
        };
        if !self.previous.contains(path) {
            return Ok(None);
        }
        git(&["show", &format!("{id}:./{path}")]).map(Some)
    }
}

fn source(path: &str) -> Option<(&str, &str, &str)> {
    let name = path
        .strip_suffix(".ec.org")
        .or_else(|| path.strip_suffix(".ec"))?;
    if let Some(rel) = name.strip_prefix("src/") {
        return Some(("project", "src", rel));
    }
    if let Some((owner, rel)) = name.split_once("/src/") {
        if owner.starts_with("packages/") || owner.starts_with("apps/") {
            return Some((owner, "src", rel));
        }
    }
    if let Some((owner, rel)) = name.split_once("/lib/") {
        if owner.starts_with("packages/") {
            return Some((owner, "lib", rel));
        }
    }
    None
}

fn dependencies(src: &Source) -> Set<String> {
    let mut deps = Set::new();
    for &root in &src.roots {
        for field in src.kids(root).chunks_exact(2) {
            if src.text(field[0]) == ":deps" {
                for entry in src.kids(field[1]).chunks_exact(2) {
                    let name = src
                        .text(entry[0])
                        .trim_matches('"')
                        .rsplit('/')
                        .next()
                        .unwrap();
                    deps.insert(name.into());
                }
            }
        }
    }
    deps
}

#[derive(Default)]
struct Module {
    owner: String,
    ns: String,
    line: usize,
    uses: Set<String>,
    references: Set<String>,
    exports: Map<String, Set<String>>,
    aliases: Map<String, String>,
}
fn arity(s: &Source, args: FormId) -> String {
    let xs = s.kids(args);
    if let Some(n) = xs.iter().position(|&x| s.sym(x) == "&") {
        format!("{n}+")
    } else {
        xs.len().to_string()
    }
}
fn module(s: &Source, owner: &str) -> Module {
    let mut m = Module {
        owner: owner.into(),
        ..Default::default()
    };
    let mut qualified = Map::new();
    for &root in &s.roots {
        scan(s, root, &mut m.uses);
        let xs = s.kids(root);
        if xs.len() < 2 {
            continue;
        }
        let name = s.sym(xs[1]);
        if s.head(root) == "ns" {
            // Only the primary declaration owns the file. Host compatibility
            // files can switch namespace to install additional bindings.
            if !m.ns.is_empty() {
                break;
            }
            for &clause in &xs[2..] {
                for &spec in s.kids(clause).iter().skip(1) {
                    let fields = s.kids(spec);
                    for pair in fields.windows(2) {
                        if s.text(pair[0]) == ":as" {
                            qualified.insert(s.sym(pair[1]), s.sym(fields[0]));
                        }
                    }
                }
            }
            m.ns = name.into();
            m.line = s.code[..s.span(root).0]
                .bytes()
                .filter(|&b| b == 10)
                .count()
                + 1;
        } else if matches!(
            s.head(root),
            "defn" | "defmacro" | "def" | "defprotocol" | "defrecord"
        ) && !name.is_empty()
            && !s.text(xs[1]).contains(":private")
        {
            if s.head(root) == "def" && xs.len() == 3 && s.sym(xs[2]).contains('/') {
                if let Some((prefix, symbol)) = s.sym(xs[2]).split_once('/') {
                    let target = qualified.get(prefix).copied().unwrap_or(prefix);
                    m.aliases
                        .insert(name.to_owned(), format!("{target}/{symbol}"));
                }
            }
            let signatures = m.exports.entry(name.into()).or_default();
            if matches!(s.head(root), "defn" | "defmacro") {
                for &x in &xs[2..] {
                    match s.kind(x) {
                        K::Vector { .. } => {
                            signatures.insert(arity(s, x));
                            break;
                        }
                        K::List { .. } => {
                            if let Some(&args) = s.kids(x).first() {
                                if matches!(s.kind(args), K::Vector { .. }) {
                                    signatures.insert(arity(s, args));
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
    }
    // Declared providers already appear in uses. A local alias such as
    // str/join is not a dependency on a second namespace called "str".
    for &root in &s.roots {
        uses(s, root, &mut m.references);
    }
    m.references.remove(&m.ns);
    m.references.retain(|ns| !qualified.contains_key(ns.as_str()));
    m
}

fn cycles(g: &Graph, audit: &mut Audit) {
    fn visit<'a>(
        node: &'a str,
        g: &'a Graph,
        stack: &mut Vec<&'a str>,
        done: &mut Set<&'a str>,
        a: &mut Audit,
    ) {
        if let Some(start) = stack.iter().position(|x| *x == node) {
            let mut chain = stack[start..].to_vec();
            chain.push(node);
            let file = if node.ends_with(".ec") || node.ends_with(".ec.org") {
                node.to_owned()
            } else {
                format!("{node}/env.ec")
            };
            a.add("cycle", &file, 1, chain.join(" → "));
            return;
        }
        if !done.insert(node) {
            return;
        }
        stack.push(node);
        for next in g.get(node).into_iter().flatten() {
            visit(next, g, stack, done, a)
        }
        stack.pop();
    }
    let mut done = Set::new();
    for n in g.keys() {
        visit(n, g, &mut Vec::new(), &mut done, audit)
    }
}

type Bodies = Map<String, Set<(String, usize, String)>>;

// Canonicalize parameter names, keeping calls, literals and form boundaries.
fn bodies(s: &Source, path: &str, groups: &mut Bodies) {
    fn key(s: &Source, id: FormId, params: &Map<String, usize>, out: &mut String) {
        let children = s.kids(id);
        if children.is_empty() {
            if let Some(i) = params.get(s.sym(id)) {
                out.push_str(&format!("\0{i} "))
            } else {
                out.push_str(s.text(id));
                out.push(' ')
            }
        } else {
            out.push(s.text(id).chars().next().unwrap_or('('));
            for &x in children {
                key(s, x, params, out)
            }
            out.push(')');
        }
    }
    let mut offset = 0;
    let mut line = 1;
    for &f in &s.roots {
        let start = s.span(f).0;
        line += s.code[offset..start].bytes().filter(|&b| b == 10).count();
        offset = start;
        let xs = s.kids(f);
        if !matches!(s.head(f), "defn" | "defn-") || xs.len() < 4 {
            continue;
        }
        let Some(args) = xs
            .iter()
            .skip(2)
            .position(|&x| matches!(s.kind(x), K::Vector { .. }))
            .map(|i| i + 2)
        else {
            continue;
        };
        let params = s
            .kids(xs[args])
            .iter()
            .enumerate()
            .filter_map(|(i, &x)| {
                let n = s.sym(x);
                (!n.is_empty()).then(|| (n.to_owned(), i))
            })
            .collect();
        let mut body = String::new();
        for &x in &xs[args..] {
            key(s, x, &params, &mut body)
        }
        if body.len() >= 90 {
            groups
                .entry(body)
                .or_default()
                .insert((path.into(), line, s.sym(xs[1]).into()));
        }
    }
}
fn public(ns: &str) -> bool {
    !ns.split('.').any(|n| matches!(n, "internal" | "compat"))
}
// A bundle exposes a provider only when both the declared name and the
// relative file match. Keep exposure separate from initialization edges.
fn bundle_sources(s: &Source, path: &str, refs: &mut Set<(String, String)>) {
    let entries = s.kids(s.roots[0]);
    if !entries
        .chunks_exact(2)
        .any(|e| s.text(e[0]) == ":format" && s.text(e[1]) == r#""enchant.source-bundle/1""#)
    {
        return;
    }
    for e in entries.chunks_exact(2) {
        if s.text(e[0]) == ":sources" && matches!(s.kind(e[1]), K::Map { .. }) {
            for pair in s.kids(e[1]).chunks_exact(2) {
                if let (Some(name), Some(file)) = (literal(s, pair[0]), literal(s, pair[1])) {
                    let target = Path::new(path).with_file_name(file);
                    refs.insert((name.into(), target.to_string_lossy().into_owned()));
                }
            }
        }
    }
}

fn literal(s: &Source, id: FormId) -> Option<&str> {
    if matches!(s.kind(id), K::Str(_)) {
        s.text(id).strip_prefix('"')?.strip_suffix('"')
    } else {
        None
    }
}

// Recognize the runtime's literal embedded module table. Never open a path
// supplied by the inspected source or treat arbitrary Rust strings as calls.
fn embedded_sources(path: &str, raw: &str, refs: &mut Set<(String, String)>) {
    for line in raw.lines() {
        let Some(row) = line.trim().strip_prefix("(\"") else {
            continue;
        };
        let Some((name, rest)) = row.split_once("\", include_bytes!(\"") else {
            continue;
        };
        let Some((file, _)) = rest.split_once("\")") else {
            continue;
        };
        let mut target = Path::new(path).to_path_buf();
        target.pop();
        for part in file.split('/') {
            match part {
                ".." => {
                    target.pop();
                }
                "." => {}
                _ => target.push(part),
            }
        }
        refs.insert((name.into(), target.to_string_lossy().into_owned()));
    }
}

// Qualified references count as usage even when the runtime preloads a provider.
// A reference alone is not an import edge in the initialization graph.
fn uses(src: &Source, id: FormId, refs: &mut Set<String>) {
    if matches!(src.head(id), "quote" | "syntax-quote" | "comment") {
        return;
    }
    if src.head(id) == "ec.sys/ensure-loaded" {
        if let [_, arg] = src.kids(id) {
            if let Some(name) = literal(src, *arg) {
                refs.insert(name.into());
            }
        }
    }
    if let Some((ns, _)) = src.sym(id).split_once('/') {
        if !ns.is_empty() {
            refs.insert(ns.to_owned());
        }
    }
    for &kid in src.kids(id) {
        uses(src, kid, refs);
    }
}
fn inspect(tree: &Tree, all: bool) -> Result<Audit, String> {
    let mut a = Audit::default();
    let mut modules = Map::new();
    let mut providers = Map::new();
    let mut declared = Graph::new();
    let mut shapes = Bodies::new();
    let mut imports = Graph::new();
    let mut owners = Graph::new();
    // The entry point is embedded directly in this command.
    let mut referenced = Set::from(["dev.smell".to_string()]);
    let mut exposed = Set::new();
    let changed = |p: &str| all || tree.changed.contains(p);
    for p in &tree.files {
        if p == "runtime/src/macro_eval.rs" {
            embedded_sources(
                p,
                &fs::read_to_string(p).map_err(|e| e.to_string())?,
                &mut exposed,
            );
        }
        let lower = p.to_ascii_lowercase();
        if tree.added.contains(p) {
            if lower.ends_with(".md") || lower.ends_with(".markdown") {
                a.add(
                    "markdown",
                    p,
                    1,
                    "New documentation belongs in a literate Org file.",
                )
            }
            if [".rs", ".c", ".cpp", ".zig", ".cc"]
                .iter()
                .any(|e| lower.ends_with(e))
                && !p.contains("/tests/")
            {
                let text = fs::read_to_string(p).map_err(|e| format!("{p}: {e}"))?;
                if !text.lines().any(|l| {
                    l.to_lowercase()
                        .split_once("native rationale:")
                        .is_some_and(|(_, reason)| !reason.trim().is_empty())
                }) {
                    a.add("native", p, 1, "No Native rationale comment was found.")
                }
            }
        }
        if let Some(owner) = p
            .strip_suffix("/env.ec")
            .filter(|x| x.starts_with("packages/") && x.matches('/').count() == 1)
        {
            let raw = fs::read_to_string(p).map_err(|e| e.to_string())?;
            match Source::parse(Path::new(p), &raw) {
                Ok(s) => {
                    let deps = dependencies(&s);
                    for d in &deps {
                        owners
                            .entry(owner.into())
                            .or_default()
                            .insert(format!("packages/{d}"));
                    }
                    declared.insert(owner.to_string(), deps);
                }
                Err(e) => a.add("source", p, 1, e),
            }
        }
        let Some((owner, root, rel)) = source(p) else {
            continue;
        };
        // JS twins are read through a target-specific root, outside the native load path.
        if p.starts_with("packages/compiler/lib/js/twin/") {
            continue;
        }
        a.files += 1;
        let raw = fs::read_to_string(p).map_err(|e| format!("{p}: {e}"))?;
        let s = match Source::parse(Path::new(p), &raw) {
            Ok(s) => s,
            Err(e) => {
                a.add("source", p, 1, e);
                continue;
            }
        };
        let m = module(&s, owner);
        referenced.extend(m.references.iter().cloned());
        let pkg = owner.strip_prefix("packages/");
        let mut expected = rel.replace('/', ".");
        if let Some(n) = pkg.filter(|_| root == "src") {
            let legacy = !tree.files.contains("packages/dev/src/cli.ec")
                && Path::new(owner).join("src").join(n).is_dir();
            if expected != n && !legacy {
                expected = format!("{n}.{expected}");
            }
        }
        if m.ns.is_empty() {
            let bundle = p.ends_with(".bundle.ec")
                && s.roots.len() == 1
                && matches!(s.kind(s.roots[0]), K::Map { .. });
            if bundle {
                bundle_sources(&s, p, &mut exposed);
            }
            if pkg.is_some() && root == "src" && !s.roots.is_empty() && !bundle {
                a.add(
                    "namespace-path",
                    p,
                    1,
                    format!("Expected (ns {expected} …)"),
                )
            }
            continue;
        }
        if m.ns.replace('-', "_") != expected.replace('-', "_") {
            a.add(
                "namespace-path",
                p,
                m.line,
                format!("Found {} · expected {expected}", m.ns),
            );
        }
        if let Some(first) = providers.get(&m.ns) {
            a.add(
                "duplicate-provider",
                p,
                m.line,
                format!("{} also occurs in {first}", m.ns),
            )
        }
        providers.entry(m.ns.clone()).or_insert_with(|| p.clone());
        bodies(&s, p, &mut shapes);
        modules.insert(p.clone(), m);
    }
    for (path, m) in &modules {
        for ns in &m.uses {
            referenced.insert(ns.clone());
            let Some(target) = providers.get(ns) else {
                continue;
            };
            if target == path {
                continue;
            }
            imports
                .entry(path.clone())
                .or_default()
                .insert(target.clone());
            let other = &modules[target].owner;
            if other == &m.owner {
                continue;
            }
            let edge = format!("{} → {ns}", m.ns);
            if ns.split('.').any(|x| x == "internal") {
                a.add("private-import", path, m.line, edge.clone())
            }
            if m.owner.starts_with("packages/") {
                if other.starts_with("apps/") {
                    a.add("package-app", path, m.line, edge.clone())
                } else if let Some(dep) = other.strip_prefix("packages/") {
                    if !declared.get(&m.owner).is_some_and(|d| d.contains(dep)) {
                        a.missing
                            .entry(m.owner.clone())
                            .or_default()
                            .insert(dep.to_string());
                        a.add(
                            "undeclared-dependency",
                            path,
                            m.line,
                            format!("{edge} · add {dep} to {}/env.ec", m.owner),
                        );
                    }
                }
            }
            owners
                .entry(m.owner.clone())
                .or_default()
                .insert(other.clone());
        }
    }
    // Examples, scripts and tests are consumers, never production providers.
    // Deliberately malformed fixtures must not block the architecture scan.
    if all || modules.keys().any(|p| changed(p)) {
        for path in tree.files.iter().filter(|p| client(p)) {
            if let Ok(raw) = fs::read_to_string(path) {
                if let Ok(s) = Source::parse(Path::new(path), &raw) {
                    for &form in &s.roots {
                        scan(&s, form, &mut referenced);
                        uses(&s, form, &mut referenced);
                    }
                }
            }
        }
    }
    cycles(&imports, &mut a);
    cycles(&owners, &mut a);
    for (path, m) in &modules {
        // Boundary errors apply to every module. Only advice is diff-scoped.
        a.modules.push(Value::vec(vec![
            Value::string(path),
            Value::int(m.line as i64),
            Value::string(&m.ns),
            Value::vec(m.exports.keys().map(|n| Value::string(n)).collect()),
            Value::bool(public(&m.ns)),
            Value::bool(
                referenced.contains(&m.ns) || exposed.contains(&(m.ns.clone(), path.clone())),
            ),
            Value::bool(m.owner.starts_with("apps/")),
            Value::bool(changed(path)),
            Value::vec(m.uses.union(&m.references).map(|n| Value::string(n)).collect()),
        ]));
    }
    for group in shapes.values().filter(|g| g.len() > 1) {
        if let Some(item) = group.iter().find(|item| changed(&item.0)) {
            let other = group.iter().find(|n| *n != item).unwrap();
            a.add(
                "similar",
                &item.0,
                item.1,
                format!("{} matches {} at {}:{}", item.2, other.2, other.0, other.1),
            );
        }
    }
    for path in &tree.changed {
        let Some((owner, "src", rel)) = source(path) else {
            continue;
        };
        if owner.starts_with("apps/") {
            continue;
        }
        let Some(raw) = tree.old(path)? else { continue };
        let old = module(&Source::parse(Path::new(path), &raw)?, owner);
        // Bootstrap scripts outside the previous project's namespace layout
        // were never addressable through require.
        if old.ns.is_empty()
            || !public(&old.ns)
            || (owner == "project"
                && old.ns.replace('-', "_") != rel.replace('/', ".").replace('-', "_"))
        {
            continue;
        }
        if smell::is_retired(&old.ns) {
            continue;
        }
        let dest = smell::destination(&old.ns).unwrap_or_else(|| old.ns.clone());
        // Explicit migration destinations can be checkout examples.
        let example;
        let replacement = if let Some(file) = providers.get(&dest) {
            &modules[file]
        } else if dest.starts_with("examples.") && dest != old.ns {
            let file = format!("{}.ec", dest.replace('.', "/"));
            let text = fs::read_to_string(&file).map_err(|e| format!("{file}: {e}"))?;
            example = module(&Source::parse(Path::new(&file), &text)?, "examples");
            if example.ns != dest {
                a.add(
                    "api-break",
                    path,
                    old.line,
                    format!("Missing destination {dest}"),
                );
                continue;
            }
            &example
        } else {
            a.add(
                "api-break",
                path,
                old.line,
                format!("No provider for {} from {}", old.ns, tree.base),
            );
            continue;
        };
        let mut lost = vec![];
        for (name, args) in &old.exports {
            let new_name = smell::member(&old.ns, name);
            let available = if let Some(alias) = replacement.aliases.get(new_name) {
                let (provider, op) = alias.split_once('/').unwrap();
                providers
                    .get(provider)
                    .and_then(|p| modules[p].exports.get(op))
            } else {
                replacement.exports.get(new_name)
            };
            if !available.is_some_and(|now| {
                args.iter().all(|n| {
                    now.contains(n)
                        || now
                            .iter()
                            .filter_map(|sig| sig.strip_suffix('+')?.parse::<usize>().ok())
                            .any(|min| {
                                n.trim_end_matches('+')
                                    .parse::<usize>()
                                    .is_ok_and(|v| v >= min)
                            })
                })
            }) {
                lost.push(format!("{}/{}", old.ns, name));
            }
        }
        if !lost.is_empty() {
            a.add(
                "api-break",
                path,
                old.line,
                format!("Removed names or arities · {}", lost.join(", ")),
            )
        }
    }
    let manual = "docs/man/man1/ec.1";
    if (tree.files.contains("packages/dev/src/cli.ec")
        || tree.previous.contains("packages/dev/src/cli.ec"))
        && (fs::read_to_string(manual).unwrap_or_default() != cli::render_man_page("ec")
            || fs::read_to_string("packages/dev/src/cli.ec").unwrap_or_default()
                != include_str!("../src/cli.ec"))
    {
        a.add(
            "cli-drift",
            manual,
            1,
            "The command schema, this executable and the checked-in manual must agree.",
        )
    }
    Ok(a)
}

// Return only unambiguous, additive manifest edits. Use the graph already
// checked by Smell and the same edit journal as fix and migrate.
pub(super) fn dependency_edits() -> Result<Map<String, (String, String)>, String> {
    let tree = Tree::read(None)?;
    let mut audit = inspect(&tree, false)?;
    let mut edits = Map::new();
    let missing = std::mem::take(&mut audit.missing);
    if missing.is_empty() || !audit.render(&tree.base, false)?.can_add_deps {
        return Ok(edits);
    }
    for (owner, deps) in missing {
        let path = format!("{owner}/env.ec");
        if !tree.files.contains(&path)
            || !deps.iter().all(|dep| {
                !dep.is_empty()
                    && dep.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
                    && tree.files.contains(&format!("packages/{dep}/env.ec"))
            })
        {
            continue;
        }
        let raw = fs::read_to_string(&path).map_err(|e| e.to_string())?;
        let s = Source::parse(Path::new(&path), &raw)?;
        let [root] = s.roots[..] else { continue };
        if !matches!(s.kind(root), K::Map { .. }) {
            continue;
        }
        let fields = s.kids(root);
        let mut entries = fields.chunks_exact(2).filter(|p| s.text(p[0]) == ":deps");
        let field = entries.next();
        if entries.next().is_some() {
            continue;
        }
        let container = field.map(|p| p[1]).unwrap_or(root);
        if !matches!(s.kind(container), K::Map { .. }) {
            continue;
        }
        let mut code = deps
            .iter()
            .map(|n| format!(r#"{n} {{:local/root "../{n}"}}"#))
            .collect::<Vec<_>>()
            .join("\n        ");
        if field.is_none() {
            code = format!(":deps {{{code}}}");
        }
        if !s.kids(container).is_empty() {
            code.insert_str(0, if field.is_some() { "\n        " } else { "\n " });
        }
        let mut after = raw.clone();
        after.insert_str(s.span(container).1 - 1, &code);
        let check = Source::parse(Path::new(&path), &after)?;
        if !deps.is_subset(&dependencies(&check)) {
            return Err(format!("Cannot verify {path}"));
        }
        edits.insert(path, (raw, after));
    }
    Ok(edits)
}

pub fn run(args: &[String]) -> Result<Report, String> {
    let mut base = None;
    let mut all = false;
    let mut json = false;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--json" => json = true,
            "--all" => all = true,
            "--git" => base = Some(it.next().ok_or("usage: ec smell --git REV")?.as_str()),
            _ => {
                return Err(format!(
                    "usage: ec smell [--git REV] [--all] [--json] (unexpected {arg})"
                ))
            }
        }
    }
    let tree = Tree::read(base)?;
    inspect(&tree, all)?.render(&tree.base, json)
}
