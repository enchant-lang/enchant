// Native rationale: the graph borrows form IDs and source spans from the native reader arena.
//! Use the real source reader and literate extractor. Never execute inspected code.
use super::{FormId, Source, K};
use std::collections::{BTreeMap, BTreeSet};
#[cfg(test)]
use std::path::Path;

pub(super) type Graph = BTreeMap<String, BTreeSet<String>>;

pub(super) fn scan(source: &Source, id: FormId, deps: &mut BTreeSet<String>) {
    if matches!(source.head(id), "quote" | "syntax-quote" | "comment") {
        return;
    }
    let children = source.kids(id);
    if let Some(&first) = children.first() {
        if matches!(source.kind(id), K::List { .. })
            && matches!(
                source.text(first),
                "require" | ":require" | ":use" | "use" | ":require-macros"
            )
        {
            for &arg in &children[1..] {
                let mut spec = arg;
                if source.head(spec) == "quote" {
                    let Some(&item) = source.kids(spec).get(1) else {
                        continue;
                    };
                    spec = item;
                } else if matches!(source.text(first), "require" | "use") {
                    continue; // runtime expression
                }
                if matches!(source.kind(spec), K::Vector { .. }) {
                    let Some(&item) = source.kids(spec).first() else {
                        continue;
                    };
                    spec = item;
                }
                let name = source.sym(spec);
                if name.is_empty() {
                    continue;
                }
                let items = source.kids(arg);
                if items.len() > 1 && matches!(source.kind(items[1]), K::Vector { .. }) {
                    for &group in &items[1..] {
                        if let Some(&child) = source.kids(group).first() {
                            deps.insert(format!("{name}.{}", source.sym(child)));
                        }
                    }
                } else {
                    deps.insert(name.to_owned());
                }
            }
            return;
        }
    }
    for &child in children {
        scan(source, child, deps);
    }
}

#[cfg(test)]
fn visit(dir: &Path, root: &Path, providers: &mut Graph, imports: &mut Graph) {
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            visit(&path, root, providers, imports);
            continue;
        }
        let file = path.strip_prefix(root).unwrap().to_str().unwrap();
        if !file.ends_with(".ec") && !file.ends_with(".ec.org") {
            continue;
        }
        let source = Source::parse(&path, &std::fs::read_to_string(&path).unwrap()).unwrap();
        let deps = imports.entry(file.to_owned()).or_default();
        for &id in &source.roots {
            if source.head(id) == "ns" {
                if let Some(&name) = source.kids(id).get(1) {
                    providers
                        .entry(source.sym(name).to_owned())
                        .or_default()
                        .insert(file.to_owned());
                }
            }
            scan(&source, id, deps);
        }
    }
}

#[cfg(test)]
fn check(graph: &Graph, node: &str, stack: &mut Vec<String>, done: &mut BTreeSet<String>) {
    if done.contains(node) {
        return;
    }
    assert!(
        !stack.iter().any(|v| v == node),
        "import cycle {stack:?} -> {node}"
    );
    stack.push(node.to_owned());
    for next in graph.get(node).into_iter().flatten() {
        check(graph, next, stack, done);
    }
    stack.pop();
    done.insert(node.to_owned());
}

#[test]
fn package_imports_are_acyclic() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
    let (mut providers, mut imports) = (Graph::new(), Graph::new());
    for entry in std::fs::read_dir(root.join("packages")).unwrap() {
        let package = entry.unwrap().path();
        for dir in ["src", "lib"] {
            let src = package.join(dir);
            if src.is_dir() {
                visit(&src, root, &mut providers, &mut imports);
            }
        }
    }
    visit(
        &root.join("apps/editor/src"),
        root,
        &mut providers,
        &mut imports,
    );
    for app in ["enchantos/ecinit", "enchantos/ecwm", "enchantos/systools"] {
        visit(
            &root.join("apps").join(app).join("src"),
            root,
            &mut providers,
            &mut imports,
        );
    }
    let (mut files, mut packages) = (Graph::new(), Graph::new());
    for (file, deps) in &imports {
        let owner = file.split('/').nth(1).unwrap();
        for target in deps.iter().filter_map(|name| providers.get(name)).flatten() {
            if target == file {
                continue;
            }
            files
                .entry(file.clone())
                .or_default()
                .insert(target.clone());
            let other = target.split('/').nth(1).unwrap();
            if other != owner {
                packages
                    .entry(owner.into())
                    .or_default()
                    .insert(other.into());
            }
        }
    }
    assert!(packages["integrations"].contains("gateway"));
    assert!(!packages["gateway"].contains("integrations"));
    assert!(packages["gen"].contains("gateway"));
    assert!(packages["gen"].contains("dev"));
    assert!(!packages["dev"].contains("editor"));
    assert!(!packages["ui"].contains("editor"));
    assert!(packages["editor"].contains("ui"));
    for graph in [&files, &packages] {
        let mut done = BTreeSet::new();
        for node in graph.keys() {
            check(graph, node, &mut vec![], &mut done);
        }
    }
    eprintln!(
        "{} files, {} source edges, {} owner edges",
        imports.len(),
        files.values().map(BTreeSet::len).sum::<usize>(),
        packages.values().map(BTreeSet::len).sum::<usize>()
    );
}
