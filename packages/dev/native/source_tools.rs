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
#[path = "upgrade.rs"]
pub(crate) mod upgrade;
type Result<T> = std::result::Result<T, String>;

fn json(s: &str) -> String {
    format!("\"{}\"", crate::cli::json_escape(s))
}
fn collect(p: &Path, files: &mut BTreeSet<PathBuf>, explicit: bool) -> Result<()> {
    collect_inner(p, files, explicit, false, p)
}
fn collect_inner(
    p: &Path,
    files: &mut BTreeSet<PathBuf>,
    explicit: bool,
    strict: bool,
    root: &Path,
) -> Result<()> {
    let meta = p
        .symlink_metadata()
        .map_err(|e| format!("{}: {e}", p.display()))?;
    if meta.is_symlink() {
        return if explicit || strict {
            Err(format!("refusing symlink {}", p.display()))
        } else {
            Ok(())
        };
    }
    if meta.is_dir() {
        if strict && p != root && p.join(".git").exists() {
            return Err(format!("nested repository {}", p.display()));
        }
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
            collect_inner(&e.path(), files, false, strict, root)?;
        }
    } else if meta.is_file() && literate::is_source_file(p) {
        files.insert(p.canonicalize().map_err(|e| e.to_string())?);
    } else if explicit {
        return Err(format!("expected Enchant source: {}", p.display()));
    }
    Ok(())
}
// A checkout may already have moved its vendored UI before updating env.ec.
// Read the destination only when the old root is absent.
fn migrated_root(root: &Path, path: PathBuf) -> PathBuf {
    if let Some(new) = path.strip_prefix(root).ok().and_then(Path::to_str).and_then(smell::package_path) {
        if !path.exists() {
            return root.join(new);
        }
    }
    path
}

fn files(paths: &[String]) -> Result<Vec<PathBuf>> {
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let mut roots: Vec<_> = paths.iter().map(PathBuf::from).collect();
    let mut root = cwd.clone();
    if let Some(p) = tasks::discover_manifest(&cwd) {
        let m = tasks::load_manifest(&p)?;
        root = m.root;
        if roots.is_empty() {
            roots = m.paths.into_iter().map(|p| migrated_root(&root, p)).collect();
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

// Discovery groups need no empty source modules. Only declarations own definitions.
fn module_guide(name: &str) -> &'static str {
    match name {
        "ec" => "Explore a running project and the standard library",
        "ecvm.hypervisor" => "Boot, isolate and snapshot virtual machines with KVM",
        "ecvm.device" => "Attach virtual disks, consoles and sockets",
        "ecvm.guest" => "Build guest filesystems, profiles and workspaces",
        "ecvm.network" => "Relay guest connections and enforce egress policy",
        "ecvm.control" => "Manage VM leases, gateways and fleets",
        "ecvm.test" => "Exercise virtual devices with generated inputs",
        "gateway" => "Run the credential broker and relay approved requests",
        "gateway.client" => "Call services through the local broker",
        "integrations.providers" => "Adapt provider-specific HTTP APIs",
        "integrations.sync" => "Project remote observations into local Datom facts",
        "integrations.preview" => "Preview a read-only integration with fixtures",
        "integrations.domains" => "Shared schemas for files, mail and other domains",
        "integrations.provider" => "Define and validate an integration provider",
        "auth.access" => "Evaluate grants, group membership and resource access",
        "gateway.policy" => "Configure allowed routes and operations",
        "gateway.audit" => "Observe gateway decisions without recording credentials",
        "gateway.catalog" => "Discover service capabilities",
        "auth.boundary" => "Validate incoming requests and isolate host operations",
        "auth.factor" => "Verify passwords and time-based codes",
        "auth.policy" => "Authorize resources, delegations and record access",
        "auth.session" => "Register identities and establish sessions",
        "auth.biscuit" => "Encode and validate Biscuit tokens",
        "auth.engine" => "Evaluate authorization rules",
        "auth.identity" => "Represent and resolve identities",
        "auth.audit" => "Record access decisions",
        "datom.store" => "Choose, open and manage storage engines",
        "datom.index" => "Search indexes and check coverage",
        "datom.blob" => "Store and retain large values",
        "datom.query" => "Plan, explain and run queries",
        "datom.time" => "Work with valid time, zones and scheduled observations",
        "datom.change" => "Watch, project and reconcile database changes",
        "datom.schema" => "Describe attributes, identity and schema changes",
        "datom.codec" => "Encode keys, values and frames",
        "datom.migrate" => "Plan and admit database migrations",
        "datom.db" => "Read immutable database values",
        "datom.conn" => "Manage database connections",
        "datom.tx" => "Validate and apply transactions",
        "datom.replica" => "Replicate committed data",
        "datom.offline" => "Work with disconnected replicas",
        "compiler.datalog" => "Parse and analyze Datalog expressions and recursive rules",
        "editor" => "Edit Enchant source and literate notebooks",
        "editor.notebook" => "Present notebook cells and their evidence",
        "editor.workspace" => "Navigate documents and preview changes",
        "editor.experiment" => "Compare speculative branches",
        "editor.review" => "Review evidence and recorded changes",
        "editor.web" => "Serve the Enchant editor in a browser",
        "editor.view" => "Render the editor on a portable surface",
        "dev.workspace" => "Coordinate project revisions, transactions and document changes",
        "dev.connections" => "Manage connected accounts and program grants",
        "dev.notebook" => "Inspect cells, check evidence and replay structural edits",
        "dev.workspace.document" => "Resolve document revisions and preview source changes",
        "dev.source.analysis" => "Maintain outlines, references and inferred facts across edits",
        "ui.edit" => "Edit and synchronize structured documents",
        "ui.patterns.progress" => "Render grouped progress and terminal dashboards",
        "gen.harness.document" => "Read and update session transcripts",
        "gen.harness.mcp" => "Expose session tools over MCP",
        "gen.harness.repl" => "Control interactive sessions at the prompt",
        "gen.harness.model" => "Run one model step against the transcript",
        "ecvm" => "Build and run Enchant virtual machines and manage guest workspaces",
        "ec.core" => "Work with values, collections, time and conditions",
        "ec.data" => "Encode data, store records and maintain incremental views",
        "ec.io" => "Read files and use networks and HTTP",
        "ec.system" => "Manage processes, concurrency, clusters and compilation",
        "compute" => "Run numerical workloads, models and GPU kernels",
        "dev" => "Build projects, change source, check code and inspect live programs",
        "dev.build" => "Run tasks and build packages, images and Nix targets",
        "dev.source" => "Parse, edit and migrate source with Smell",
        "dev.test" => "Test, simulate, benchmark and verify programs",
        "dev.realm" => "Inspect and debug a running project realm",
        "dev.mcp" => "Integrate with the CLI, agents and MCP",
        "ui" => "Build applications with ui/button, ui/column and ui/run!",
        "ui.components.controls" => "Add buttons, fields and individual controls",
        "ui.components" => "Compose dialogs, tables and tabs",
        "ui.patterns.forms" => "Edit and validate structured data",
        "ui.layout" => "Arrange children into rows, columns and grids",
        "ui.style.theme" => "Choose application colors and appearance",
        "ui.patterns" => "Compose navigation, input and drag interactions",
        "ui.catalog" => "Register components and explore their examples",
        "ui.style" => "Customize color, tokens, motion and styles",
        "ui.behavior" => "Describe control state and interaction",
        "ui.render" => "Run desktop, terminal, Android and browser surfaces",
        "datom" => "Query and transact with an immutable database",
        "datom.wal" => "Open the independent bitemporal write-ahead log store",
        "auth" => "Manage identities, sessions and access",
        "compiler" => "Inspect lowering, compilation profiles and execution tiers",
        "integrations" => "Connect services with managed credentials",
        "compute.model" => "Work with model services",
        "logic" => "Express relations, search for solutions and check proofs",
        "dev.smell" => "Explain architecture checks and remedies",
        "dev.migrate" => "Upgrade source code and fix smells",
        "logic.proof" => "Use logical reasoning and solvers",
        "gen" => "Generate code and run interactive model sessions",
        "gen.harness" => "Run model turns, evaluate cells and steer sessions",
        "browser.kernel" => "Create a hosted Kernel browser client",
        "browser.page" => "Navigate, interact with and record a native browser page",
        "browser.port" => "Connect to the optional native browser helper",
        "browser.film" => "Replay actions in browser worlds",
        "scenario.runner" => "Inspect a recorded scenario with a playback UI",
        "gen.harness.session" => "Evaluate cells, steer running turns and inspect saved history",
        "gen.chat" => "Send model requests to a configured provider",
        "gen.code" => "Generate and check callable functions",
        "browser" => "Control browser pages, record films or connect to Kernel",
        "scenario" => "Describe multi-user histories, check outcomes and replay demos",
        "rig" => "Reconcile blueprints with one pure step function, a Datom world and process trees",
        "rig.core" => "Pure blueprint validation, diffing and reconciler step function",
        "rig.store" => "Datom-backed blueprint world, speculative checks and history queries",
        "rig.ecinit" => "Translate ecinit service maps into rig blueprints",
        "rig.sim" => "Seeded fuzzing with reordered and lost messages",
        "rig.explore" => "Exhaustive schedule exploration for small rig blueprints",
        "vc" => "Datom-native SHA-256 version control with JJ workflows, polyglot structural merge and replication",
        "vc.repo" => "Core repository operations: init, takeover, commit, rebase, merge, undo, workspaces and proofs",
        "vc.store" => "Content-addressed SHA-256 blob, persistent tree and commit store",
        "vc.schema" => "Datom schema for commits, stable changes, bookmarks, workspaces, stat cache and proofs",
        "vc.dag" => "Generation-numbered commit DAG algorithms, LCA, revsets and Datalog queries",
        "vc.merge" => "Algebraic conflict trees, patience line merge, structural Lisp merge and tree merge",
        "vc.polyglot" => "Tree-sitter and pure-Enchant structural parser for TS, JS, Rust, Python, Go and JSON",
        "vc.worktree" => "Batched ls-stat worktree scanner, sharded stat cache, materializer and definition indexer",
        "vc.logic" => "Relational VCS verification, automated culprit bisect and conflict-free merge planning",
        "vc.push" => "Group-commit concurrent push coordinator with automatic disjoint merging",
        "vc.proto" => "Native EVC1 Datom-to-Datom replication wire protocol over local, SSH and HTTP transports",
        "vc.hub" => "Hosted multi-repository HTTP evchub server for bare Datom repositories",
        "vc.system" => "Rig-supervised live repository component topology with optional inotify watcher",
        "vc.bridge" => "Edge bridges between Datom-native version control and external formats",
        "vc.bridge.git" => "Opt-in Git SHA-1 boundary import, export and index stat-cache seeding",
        "vc.cli" => "CLI argument parser, dispatcher and JSON/human formatters for ec vc",
        "dev.repair" => "Verify and apply source repairs",
        "gaming" => "Build 2D/3D and HD-2D games with GPU shaders, dioramas, lighting and audio",
        "gaming.scene" => "Compile HD-2D diorama scenes, cameras and lighting rigs",
        "gaming.render" => "GPU rendering pipelines, WebGL2 backends and shader libraries",
        "gaming.render.shaders" => "GLSL shadow, bloom, blur and lighting fragment/vertex shaders",
        "live" => "Build real-time LiveView web apps, reactive DOM diffs and monotone Datalog watches",
        "live.reactive-view" => "Memoized reactive views and incremental DOM diff updates",
        "live.socket" => "Live WebSocket transport and tracked reactive rendering",
        "live.view-compiler" => "Compile Hiccup templates into static/dynamic reactive trees",
        "live.epistemic" => "4-axis epistemic and bitemporal LiveView projection and devtools",
        "scene" => "Compose 2D/3D vector pictures, cameras, transforms and motion choreography",
        "scene.picture" => "2D vector scene graph primitives: group, rect, circle and path",
        "scene.geometry" => "2D affine transforms, paths and bounding boxes",
        "scene.camera" => "Camera tracking, pose sampling and projection matrices",
        "scene.motion" => "Keyframe and spring motion sampling",
        "scene.choreo" => "Multi-object camera and animation choreography",
        "ui.split" => "Resizable split-pane desktop and workspace layouts",
        "ui.style.material" => "Optical glassmorphism, frosted glass, blur and tactile surface presets",
        "ui.style.motion" => "Animation springs, easing transitions and motion combinators",
        "ui.style.color" => "Color scales, tone palettes and CSS shadow formatting",
        "ui.style.tokens" => "Design system spacing, radius, shadow and typography tokens",
        "ui.render.engine" => "2D/3D UI render engine: geometry, atlas, GLES3, shaders, layout and scene",
        "ui.render.engine.gl" => "GLES3 / OpenGL UI renderer and optical material draw pipeline",
        "ui.render.engine.shader" => "UI shader compilation and uniform binding",
        "ui.render.web.reactive" => "Reactive browser LiveView DOM bridge",
        _ => "",
    }
}

fn visibility(name: &str, file: &str) -> &'static str {
    let root = name.split('.').next().unwrap_or("");
    let path = Path::new(file);
    if matches!(name, "dev.connections.cli" | "dev.connections.demo" | "dev.connections.components"
        | "editor.main" | "gateway.main" | "gateway.protocol") {
        return "internal";
    }
    if name == "ecvmd" && path.ends_with("packages/ecvm/lib/ecvmd.ec") {
        return "internal";
    }
    if path.ends_with("packages/dev/src/change.ec") {
        return "compatibility";
    }
    let installed = crate::macro_eval::PACKAGE_ROOTS.iter().any(|root| {
        file.starts_with(&format!("{root}/")) || file.contains(&format!("/{root}/"))
    });
    let library = installed || path.components().any(|c| c.as_os_str() == "runtime")
        || file.contains("runtime/bootstrap/compat/host/")
        || path.ends_with("runtime/bootstrap/compat/pure.ec")
        || path.ends_with("packages/ui/src/platform/android/host.ec")
        || path.ends_with("packages/ec/src/io/net/ssh.ec")
        || path.ends_with("tools/mcp/src/ec.ec");
    if library && module_guide(root).is_empty() {
        "compatibility"
    } else if name
        .split('.')
        .any(|part| part == "internal" || part == "compat")
    {
        "internal"
    } else if [
        "ui.style",
        "ui.behavior",
        "ui.render",
        "ui.catalog",
        "compute.backend",
    ]
    .iter()
    .any(|p| name == *p || name.starts_with(&format!("{p}.")))
    {
        "advanced"
    } else {
        "public"
    }
}

pub fn discover(kind: &str, rest: &[String], as_json: bool) -> Result<()> {
    let tree = kind == "modules" && rest.iter().any(|v| v == "--tree");
    let all = kind == "modules" && rest.iter().any(|v| v == "--all");
    let args: Vec<_> = rest
        .iter()
        .filter(|v| kind != "modules" || !matches!(v.as_str(), "--tree" | "--all"))
        .cloned()
        .collect();
    let rest = args.as_slice();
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
            for sub in crate::macro_eval::PACKAGE_ROOTS {
                let dir = root.join(sub);
                if dir.is_dir() {
                    collect(&dir, &mut libraries, false)?;
                }
            }
            let tiers: &[&str] = if all { &["runtime/bootstrap"] } else { &[] };
            for tier in tiers {
                let dir = root.join(tier);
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
    if kind == "modules" && !all {
        let mut modules = std::collections::BTreeMap::new();
        let depth = if target.is_empty() {
            1
        } else {
            target.split('.').count() + 1
        };
        for (name, file, line, doc, _) in rows {
            if matches!(visibility(&name, &file), "internal" | "compatibility") {
                continue;
            }
            let count = name.split('.').count();
            let start = depth.min(count);
            for end in start..=if tree { count } else { start } {
                let group = name.split('.').take(end).collect::<Vec<_>>().join(".");
                let description = module_guide(&group);
                let row = modules.entry(group.clone()).or_insert_with(|| {
                    (
                        group,
                        String::new(),
                        0,
                        description.to_string(),
                        String::new(),
                    )
                });
                if end == count && row.1.is_empty() {
                    row.1 = file.clone();
                    row.2 = line;
                    if description.is_empty() {
                        row.3 = doc.clone();
                    }
                }
            }
        }
        if !tree && modules.len() > 1 {
            modules.remove(target);
        }
        rows = modules.into_values().collect();
    }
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
                    r#"{{"name":{},"file":{},"line":{},"doc":{},"source":{},"owner":{},"visibility":{},"group":{}}}"#,
                    json(name),
                    json(p),
                    line,
                    json(doc),
                    json(source),
                    json(name.split('.').next().unwrap_or(name)),
                    json(visibility(name, p)),
                    p.is_empty()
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
            if kind == "modules" && !all {
                let indent = if tree {
                    "  ".repeat(
                        name.matches('.')
                            .count()
                            .saturating_sub(target.matches('.').count()),
                    )
                } else {
                    String::new()
                };
                println!("{indent}{name:<26} {}", doc.lines().next().unwrap_or(""));
                continue;
            }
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
    let mut expected = None;
    let mut paths = vec![];
    let mut it = args.iter();
    while let Some(s) = it.next() {
        match s.as_str() {
            "--apply" => apply = true,
            "--check" => check = true,
            "--json" => structured = true,
            "--commit" if cmd == "migrate" => {
                expected = Some(
                    it.next()
                        .ok_or("run ec migrate first, then use --commit PLAN")?
                        .as_str(),
                );
            }
            "--to" if cmd == "migrate" => {
                version = Some(
                    it.next()
                        .ok_or("--to requires a version. Omit --to for the installed version")?
                        .as_str(),
                )
            }
            "--undo" => receipt = Some(it.next().ok_or("--undo requires a receipt")?),
            flag if flag.starts_with('-') => return Err(format!("unknown flag {flag}")),
            _ => paths.push(s.clone()),
        }
    }
    let project = cmd == "migrate" && paths.is_empty() && receipt.is_none();
    if expected.is_some() {
        if !project || check || apply {
            return Err("use ec migrate --commit PLAN alone".into());
        }
        apply = true;
    }
    if project {
        if let Some(m) =
            tasks::discover_manifest(&std::env::current_dir().map_err(|e| e.to_string())?)
        {
            std::env::set_current_dir(m.parent().unwrap()).map_err(|e| e.to_string())?;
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
        if cmd == "migrate" && version.is_some_and(|v| v != "native-v1" && v != crate::cli::VERSION)
        {
            return Err(format!(
                "this build targets {}. Run ec migrate without --to",
                crate::cli::VERSION
            ));
        }
        let mut selected = files(&paths)?;
        if cmd == "smell" && paths.is_empty() {
            for (file, (before, after)) in crate::architecture::dependency_edits()? {
                let path = PathBuf::from(file);
                selected.retain(|p| p != &path);
                changes.push(Change { path, before, after });
            }
        }
        if project {
            let cwd = std::env::current_dir().map_err(|e| e.to_string())?;
            if let Some(manifest) = tasks::discover_manifest(&cwd) {
                if manifest.is_symlink() {
                    return Err(format!("refusing symlink {}", manifest.display()));
                }
                if !selected.iter().any(|p| cwd.join(p) == manifest) {
                    selected.push(manifest);
                }
            }
        }
        for mut path in selected {
            if project {
                path = path.canonicalize().map_err(|e| e.to_string())?;
            }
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
    let mut fields = String::new();
    if cmd == "migrate" {
        fields = format!(r#","version":{}"#, json(crate::cli::VERSION));
        if !structured {
            println!("Enchant {}", crate::cli::VERSION);
        }
        if (project && !check && !apply) || expected.is_some() {
            fields.push_str(&upgrade::review(&changes, expected, structured)?);
        }
    }
    let receipt = if apply && expected.is_none() && !changes.is_empty() {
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
            r#"{{"changed":{},"applied":{},"receipt":{},"files":[{}]{fields}}}"#,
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
        } else if cmd == "smell" && !check && !changes.is_empty() {
            println!("Run the same preview with --apply to write these edits.")
        }
    }
    Ok(check && !changes.is_empty())
}
