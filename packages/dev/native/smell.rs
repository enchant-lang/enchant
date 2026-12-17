//! Smell works on the native reader's original UTF-8 spans. No project code runs.
use crate::literate::{self, SourceKind};
use crate::reader::{FormId, FormKind as K, Reader, ReaderArena};
use std::{collections::BTreeMap, path::Path};

pub struct Source {
    pub(crate) code: String,
    a: ReaderArena,
    pub(crate) roots: Vec<FormId>,
}

#[derive(Debug)]
pub struct Definition {
    pub name: String,
    pub line: usize,
    pub doc: String,
    pub source: String,
}

pub fn view(path: &Path, src: &str) -> String {
    let bytes = src.as_bytes();
    let extracted = match literate::source_kind(path) {
        Some(SourceKind::LiterateOrg) => literate::extract_org_cells(bytes),
        Some(SourceKind::LiterateMd) => literate::extract_md_cells(bytes),
        _ => return src.to_string(),
    };
    let mut aligned = bytes.to_vec();
    for (raw, line) in aligned
        .split_mut(|&c| c == 10)
        .zip(extracted.split(|&c| c == 10))
    {
        if line.is_empty() {
            raw.fill(b' ')
        }
    }
    String::from_utf8(aligned).unwrap()
}

impl Source {
    pub fn parse(path: &Path, src: &str) -> Result<Self, String> {
        let code = view(path, src);
        let mut a = ReaderArena::new();
        let roots = Reader::read_all(code.as_bytes(), &mut a)
            .map_err(|e| format!("{} at byte {}: {}", path.display(), e.offset, e.msg))?;
        Ok(Self { code, a, roots })
    }
    pub(crate) fn kind(&self, id: FormId) -> K {
        self.a.forms[id.0 as usize]
    }
    pub(crate) fn span(&self, id: FormId) -> (usize, usize) {
        let s = self.a.spans[id.0 as usize];
        (s.start as usize, (s.start + s.len) as usize)
    }
    pub(crate) fn text(&self, id: FormId) -> &str {
        let (a, b) = self.span(id);
        &self.code[a..b]
    }
    pub(crate) fn sym(&self, id: FormId) -> &str {
        match self.kind(id) {
            K::Symbol(r) => self.a.slice_str(self.code.as_bytes(), r),
            K::Meta { target, .. } => self.sym(target),
            _ => "",
        }
    }
    pub(crate) fn kids(&self, id: FormId) -> &[FormId] {
        match self.kind(id) {
            K::List { start, len }
            | K::Vector { start, len }
            | K::Map { start, len }
            | K::Set { start, len } => self.a.child_slice(start, len),
            _ => &[],
        }
    }
    pub(crate) fn head(&self, id: FormId) -> &str {
        if !matches!(self.kind(id), K::List { .. }) {
            return "";
        }
        self.kids(id).first().map(|&x| self.sym(x)).unwrap_or("")
    }
    pub fn definitions(&self, query: Option<&str>) -> Vec<Definition> {
        let mut ns = "user";
        let mut out = vec![];
        for &id in &self.roots {
            let xs = self.kids(id);
            if xs.len() < 2 {
                continue;
            }
            let n = self.sym(xs[1]);
            if n.is_empty() {
                continue;
            }
            let head = self.head(id);
            if head == "ns" {
                ns = n
            }
            let name = match query {
                None if head == "ns" => ns.to_owned(),
                Some(q)
                    if matches!(
                        head,
                        "def"
                            | "defn"
                            | "defn-"
                            | "defmacro"
                            | "defprotocol"
                            | "defrecord"
                            | "defmulti"
                            | "defonce"
                    ) && q == format!("{ns}/{n}") =>
                {
                    q.to_owned()
                }
                _ => continue,
            };
            let doc = xs
                .get(2)
                .and_then(|&i| match self.kind(i) {
                    K::Str(r) => Some(self.a.slice_str(self.code.as_bytes(), r)),
                    _ => None,
                })
                .unwrap_or("");
            out.push(Definition {
                name,
                line: self.code[..self.span(id).0]
                    .bytes()
                    .filter(|&c| c == 10)
                    .count()
                    + 1,
                doc: doc.to_string(),
                source: if query.is_some() {
                    self.text(id).to_string()
                } else {
                    String::new()
                },
            });
        }
        out
    }
}

// Each entry has a corresponding provider in the installed library tree.
// Embed the same Enchant data in the CLI and standalone source checks.
// Loading migration rules must never evaluate project code.
pub const PACKAGE_RULES: &str = include_str!("../../../tools/smell/packages.ec");

fn package_rules() -> &'static [(&'static str, &'static str)] {
    static RULES: std::sync::OnceLock<Vec<(&str, &str)>> = std::sync::OnceLock::new();
    RULES.get_or_init(|| {
        let table = Source::parse(Path::new("packages.ec"), PACKAGE_RULES).expect("package rules");
        let symbol = |id| {
            let (start, end) = table.span(id);
            assert!(!table.sym(id).is_empty());
            &PACKAGE_RULES[start..end]
        };
        table.kids(table.roots[0]).iter().map(|&row| {
            let pair = table.kids(row);
            assert_eq!(pair.len(), 2);
            (symbol(pair[0]), symbol(pair[1]))
        }).collect()
    })
}

pub(crate) fn destination(ns: &str) -> Option<String> {
    let old = legacy_destination(ns);
    let resolved = old.as_deref().unwrap_or(ns);
    let mut target = resolved.to_owned();
    // Earlier releases can resolve through an intermediate namespace.
    for _ in 0..package_rules().len() {
        let resolved = target.as_str();
        let next = package_rules().iter().find_map(|&(before, after)| {
            if matches!(before, "model" | "files" | "msg" | "split") && resolved != before {
                return None;
            }
            let rest = resolved.strip_prefix(before)?;
            (rest.is_empty() || rest.starts_with('.')).then(|| format!("{after}{rest}"))
        });
        match next {
            Some(value) if value != target => target = value,
            _ => break,
        }
    }
    (target != ns).then_some(target)
}

pub(crate) fn is_retired(ns: &str) -> bool {
    matches!(
        ns,
        "rig"
            | "rig.cluster"
            | "rig.graph"
            | "rig.proc"
            | "rig.signal"
            | "rig.sim"
            | "rig.state"
            | "rig.supervisor"
            | "rig.trace"
            | "rig.vm"
    )
}

fn legacy_destination(ns: &str) -> Option<String> {
    let previous = previous_destination(ns);
    let current = previous.as_deref().unwrap_or(ns);
    let target = match current {
        "rig.native" => "rig",
        "rig.native.core" => "rig.core",
        "rig.native.store" => "rig.store",
        "rig.native.ecinit" => "rig.ecinit",
        "rig.native.sim" => "rig.sim",
        "rig.native.explore" => "rig.explore",
        "rig.graph" => "rig.core",
        "rig.state" => "rig.store",
        "rig.trace" => "rig.store",
        "rig.proc" => "rig",
        "rig.signal" => "rig",
        "rig.supervisor" => "rig",
        "rig.vm" => "rig",
        "rig.cluster" => "rig",
        "ec.api" => "gateway.client",
        "ec.api.access" => "integrations.preview",
        "ec.api.broker" => "gateway",
        "ec.api.calendar" => "gateway.enrollment.google-calendar",
        "ec.api.catalog" => "gateway.catalog",
        "ec.api.cli" => "gateway.cli",
        "ec.api.demo" => "dev.connections.demo",
        "ec.api.dlp" => "gateway.dlp",
        "ec.api.events" => "gateway.audit",
        "ec.api.http" => "gateway.http",
        "ec.api.identity" => "gateway.identity",
        "ec.api.main" => "gateway.main",
        "ec.api.policy" => "gateway.policy",
        "ec.api.relay" => "gateway.relay",
        "ec.api.settings" => "dev.connections",
        "ec.api.station" => "gateway.station",
        "ec.api.wire" => "gateway.protocol",
        "ec.code" => "ec.dev.source",
        "ec.code.change" => "ec.dev.source.change",
        "ec.code.deduce" => "ec.dev.source.deduce",
        "ec.code.desk" => "editor.workspace",
        "ec.code.edit" => "ec.dev.source.edit",
        "ec.code.editor" => "editor",
        "ec.code.experiment" => "dev.notebook.evaluation",
        "ec.code.flow" => "ec.dev.source.flow",
        "ec.code.harness" => "ec.dev.tools.mcp.notebook",
        "ec.code.history" => "ec.dev.source.history",
        "ec.code.lessons" => "dev.source.explain",
        "ec.code.logic.evidence" => "ec.dev.source.logic.evidence",
        "ec.code.logic.version-space" => "ec.dev.source.logic.version-space",
        "ec.code.notebook" => "dev.notebook",
        "ec.code.ops" => "ec.dev.source.ops",
        "ec.code.org" => "ec.dev.source.org",
        "ec.code.parts" => "editor.internal.components",
        "ec.code.rehearsal" => "dev.source.rehearsal",
        "ec.code.selection" => "ec.dev.source.selection",
        "ec.code.smell" => "ec.dev.source.smell",
        "ec.code.smell.advice" => "ec.dev.source.smell.advice",
        "ec.code.surface" => "editor.internal.surface",
        "ec.code.syntax" => "ec.dev.source.syntax",
        "ec.code.transaction" => "ec.dev.source.transaction",
        "ec.code.verify" => "ec.dev.check.verify",
        "ec.code.verify.incremental" => "ec.dev.check.verify.incremental",
        "ec.code.verify.rules" => "ec.dev.check.verify.rules",
        "ec.code.verify.solver" => "ec.dev.check.verify.solver",
        "ec.code.view" => "editor.view",
        "ec.code.views" => "dev.source.analysis",
        "ec.code.web" => "editor.web",
        "ec.code.witness" => "dev.notebook.evidence",
        "ec.code.workspace" => "dev.workspace.document",
        "ec.compat.runner" => "ec.runtime.internal.compat.runner",
        "ec.compute.npu.place" => "ec.compute.backend.npu.place",
        "ec.compute.onnx" => "ec.compute.ml.onnx",
        "ec.compute.spirv" => "ec.compute.backend.spirv",
        "ec.compute.spirv.asm" => "ec.compute.backend.spirv.asm",
        "ec.compute.spirv.compile" => "ec.compute.backend.spirv.compile",
        "ec.compute.spirv.gemm" => "ec.compute.backend.spirv.gemm",
        "ec.compute.spirv.nn" => "ec.compute.backend.spirv.nn",
        "ec.concurrent.actor" => "ec.runtime.concurrent.actor",
        "ec.concurrent.choreography" => "ec.runtime.concurrent.choreography",
        "ec.concurrent.cluster" => "ec.runtime.cluster",
        "ec.concurrent.cluster.gpu" => "ec.runtime.cluster.gpu",
        "ec.concurrent.cluster.recovery" => "ec.runtime.cluster.recovery",
        "ec.concurrent.cluster.routing" => "ec.runtime.cluster.routing",
        "ec.concurrent.cluster.sync" => "ec.runtime.cluster.sync",
        "ec.concurrent.cluster.trace" => "ec.runtime.cluster.trace",
        "ec.concurrent.distribution" => "ec.runtime.concurrent.distribution",
        "ec.core" => "ec.lang",
        "ec.core.compare" => "ec.lang.compare",
        "ec.core.condition" => "ec.lang.conditions",
        "ec.core.map" => "ec.lang.collections.map",
        "ec.core.number" => "ec.lang.numbers",
        "ec.core.seq" => "ec.lang.collections.seq",
        "ec.core.time" => "ec.lang.time",
        "ec.core.tuple" => "ec.lang.collections.tuple",
        "ec.core.type" => "ec.lang.types",
        "ec.data.convert" => "ec.data.codec",
        "ec.data.json" => "ec.data.codec.json",
        "ec.datom" => "datom.wal",
        "ec.destructure" => "ec.lang.destructure",
        "ec.dev.agent" => "ec.dev.tools.agent",
        "ec.dev.benchmark" => "ec.dev.check.benchmark",
        "ec.dev.cli" => "ec.dev.tools.cli",
        "ec.dev.cli.entry" => "ec.dev.tools.cli.entry",
        "ec.dev.harness" => "ec.dev.tools.agent.harness",
        "ec.dev.mcp.instructions" => "ec.dev.tools.mcp.instructions",
        "ec.dev.mcp.server" => "ec.dev.tools.mcp.server",
        "ec.dev.nix" => "ec.dev.build.nix",
        "ec.dev.nix.cli" => "ec.dev.build.nix.cli",
        "ec.dev.nix.data" => "ec.dev.build.nix.data",
        "ec.dev.nix.host" => "ec.dev.build.nix.host",
        "ec.dev.project.tasks" => "ec.dev.build.tasks",
        "ec.dev.realm.host" => "ec.dev.live.realm.host",
        "ec.dev.realm.policy" => "ec.dev.live.realm.policy",
        "ec.dev.realm.revision" => "ec.dev.live.realm.revision",
        "ec.dev.repl" => "ec.dev.live.repl",
        "ec.dev.repl.core" => "ec.dev.live.repl.core",
        "ec.dev.repl.debugger" => "ec.dev.live.repl.debugger",
        "ec.dev.repl.inspector" => "ec.dev.live.repl.inspector",
        "ec.dev.repl.reload" => "ec.dev.live.repl.reload",
        "ec.dev.repl.remote" => "ec.dev.live.repl.remote",
        "ec.dev.repl.terminal" => "ec.dev.live.repl.terminal",
        "ec.dev.replay" => "ec.dev.check.replay",
        "ec.dev.simulation" => "ec.dev.check.simulation",
        "ec.dev.test" => "ec.dev.check.test",
        "ec.dev.watch" => "ec.dev.build.watch",
        "ec.dev.workspace" => "ec.dev.live.workspace",
        "ec.display" => "ui.render",
        "ec.display.android" => "ui.render.android",
        "ec.display.browser" => "ui.render.web.browser",
        "ec.display.client" => "ui.internal.client",
        "ec.display.desktop" => "ui.render.desktop",
        "ec.display.desktop.wayland" => "ui.render.desktop.wayland",
        "ec.display.diff" => "ui.render.engine.diff",
        "ec.display.dom" => "ui.render.web.dom",
        "ec.display.editor" => "ui.input.text",
        "ec.display.gpu-dom" => "ui.render.web.gpu.dom",
        "ec.display.gpu-gui" => "ui.render.desktop.gpu",
        "ec.display.gpu-shader" => "ui.render.engine.shader",
        "ec.display.keyboard" => "ui.render.input",
        "ec.display.layout" => "ui.render.engine.layout",
        "ec.display.live-compat" => "ui.internal.compat",
        "ec.display.motifs" => "ui.patterns.keyboard",
        "ec.display.oracle" => "ui.catalog.audit",
        "ec.display.org" => "ui.input.org",
        "ec.display.parts" => "ui.components.portable",
        "ec.display.portable" => "ui.render.portable",
        "ec.display.projection" => "ui.render.engine.projection",
        "ec.display.region" => "ui.render.engine.region",
        "ec.display.repl-client" => "ui.internal.repl",
        "ec.display.router" => "ui.render.routing",
        "ec.display.scene" => "ui.render.engine.scene",
        "ec.display.session" => "ui.render.session",
        "ec.display.terminal" => "ui.render.terminal",
        "ec.display.terminal.dashboard" => "ui.patterns.progress",
        "ec.display.theme" => "ui.theme",
        "ec.display.train-board" => "examples.compute.training",
        "ec.display.web" => "ui.render.web",
        "ec.display.web.gpu" => "ui.render.web.gpu",
        "ec.display.web.reactive" => "ui.render.web.reactive",
        "ec.io.net.websockets" => "ec.io.net.websocket",
        "ec.io.ssh" => "ec.io.net.ssh",
        "ec.lazy" => "ec.lang.lazy",
        "ec.multi" => "ec.lang.dispatch",
        "ec.runtime.invoke" => "ec.lang.functions",
        "ec.surface" => "ui.render.engine.surface",
        "ec.surface.motif" => "ui.render.engine.surface.motif",
        "ec.surface.targets" => "ui.render.engine.surface.targets",
        "ui.box" => "ui.layout",
        "ui.components.notebook" => "editor.notebook.components",
        "ui.core" => "ui.catalog",
        "ui.desktop" => "ui.render.desktop.webview",
        "ui.edit" => "ui.forms.edit",
        "ui.fact" => "ui.behavior.state",
        "ui.fold" => "ui.behavior.interaction",
        "ui.fold.host" => "ui.behavior.interaction.host",
        "ui.form" => "ui.forms",
        "ui.gl" => "ui.render.engine.gl",
        "ui.live" => "ui.internal.live",
        "ui.look" => "ui.design.styles",
        "ui.material" => "ui.design.styles.material",
        "ui.motion" => "ui.design.motion",
        "ui.paint" => "ui.design.color",
        "ui.patterns.beat" => "ui.patterns.activity.beat",
        "ui.patterns.browse" => "ui.patterns.navigation.browse",
        "ui.patterns.carry" => "ui.patterns.drag",
        "ui.patterns.carry.match" => "ui.patterns.drag.match",
        "ui.patterns.command" => "ui.patterns.navigation.command",
        "ui.patterns.connections" => "dev.connections.components",
        "ui.patterns.dock" => "ui.patterns.navigation.dock",
        "ui.patterns.editor" => "editor.internal.appearance",
        "ui.patterns.entry" => "ui.patterns.input",
        "ui.patterns.entry.read" => "ui.patterns.input.read",
        "ui.patterns.experiment" => "editor.experiment",
        "ui.patterns.notebook" => "editor.notebook.patterns",
        "ui.patterns.review" => "editor.review",
        "ui.patterns.time" => "ui.patterns.activity",
        "ui.patterns.workspace" => "editor.workspace.patterns",
        "ui.presence" => "ui.patterns.collaboration",
        "ui.shape" => "ui.internal.projection",
        "ui.space" => "ui.layout.space",
        "ui.surface" => "ui.internal.host",
        "ui.systems" => "ui.design.systems",
        "ui.token" => "ui.design.tokens",
        "ui.tone" => "ui.design.color.tone",
        "ui.transform" => "ui.internal.transform",
        _ => return previous,
    };
    Some(target.to_owned())
}

/// The roots of the loom.* namespaces Enchant shipped before they became ui.*.
const SHIPPED_LOOM_ROOTS: &[&str] = &[
    "box", "carry-test", "catalog", "desktop", "desktop-test", "edit", "fact", "fold", "form", "gl",
    "kit", "live", "look", "material", "motif", "motion", "paint", "part", "parts", "parts-test",
    "presence", "shape", "space", "surface", "systems", "token", "tone", "transform", "ui",
];
fn previous_destination(ns: &str) -> Option<String> {
    Some(
        match ns {
            "ec.fs" => "ec.io.fs",
            "ec.net" => "ec.io.net",
            "ec.crypto" => "ec.io.crypto",
            "ec.path" => "ec.io.path",
            "ec.time" => "ec.core.time",
            "ec.bytes" => "ec.data.bytes",
            "ec.store" => "ec.data.store",
            "ec.json" => "ec.data.json",
            "ec.proc" => "ec.runtime.process",
            "ec.gpu" => "ec.compute.gpu",
            "ec.agent-loop" => "ec.dev.agent",
            "ec.app-cli" => "ec.dev.cli.entry",
            "ec.choreography" => "ec.concurrent.choreography",
            "ec.dist" => "ec.concurrent.distribution",
            "ec.dist.gpu-cluster" => "ec.concurrent.cluster.gpu",
            "ec.gpu-daemon" => "ec.compute.gpu.daemon",
            "ec.gpu-diff" => "ec.compute.gpu.diff",
            "ec.gpu-image" | "ec.compute.gpu.image" => "ec.compute.gpu.mirror",
            "ec.gpu-live-dom" => "ec.display.web.gpu",
            "ec.harness" => "ec.dev.harness",
            "ec.jit" => "ec.runtime.compiler.jit",
            "ec.living-workspace" => "ec.dev.workspace",
            "ec.replay" => "ec.dev.replay",
            "ec.sim" => "ec.dev.simulation",
            "ec.simd" => "ec.compute.simd",
            "ec.smt" => "ec.code.verify.solver",
            "ec.ssh" => "ec.io.ssh",
            "ec.sync" => "ec.concurrent.cluster.sync",
            "ec.tune" => "ec.runtime.compiler.tune",
            "ec.watch" => "ec.dev.watch",
            "ec.ui.app" => "ec.display",
            "ec.ui.live" => "ec.display.session",
            "ec.ui.gui" => "ec.display.desktop",
            "ec.ui.tui" => "ec.display.terminal",
            "ec.ui.wayland-client" => "ec.display.desktop.wayland",
            "ec.gpu.diff" => "ec.compute.gpu.diff",
            "ec.gpu.place" => "ec.compute.gpu.place",
            "ec.gpu.sidecar" => "ec.compute.gpu.sidecar",
            "ec.gpu.mirror" => "ec.compute.gpu.mirror",
            "ec.npu.place" => "ec.compute.npu.place",
            "ec.workbench" | "ec.dev.workbench" => "ec.dev.test",
            "ec.ws-hub" => "ec.io.net.websockets",
            "ec.mem.scope" => "ec.runtime.memory.scope",
            "ec.realm.host" => "ec.dev.realm.host",
            "ec.android.host" => "ec.runtime.android.host",
            "ec.tui.dashboard" => "ec.display.terminal.dashboard",
            "ec.repl.core" => "ec.dev.repl.core",
            "ec.repl.debugger" => "ec.dev.repl.debugger",
            "ec.repl.inspector" => "ec.dev.repl.inspector",
            "ec.repl.reload" => "ec.dev.repl.reload",
            "ec.repl.remote" => "ec.dev.repl.remote",
            "ec.repl.terminal" => "ec.dev.repl.terminal",
            "ec.mcp.instructions" => "ec.dev.mcp.instructions",
            "ec.mcp.server" => "ec.dev.mcp.server",
            "ec.spirv.asm" => "ec.compute.spirv.asm",
            "ec.spirv.compile" => "ec.compute.spirv.compile",
            "ec.spirv.gemm" => "ec.compute.spirv.gemm",
            "ec.spirv.nn" => "ec.compute.spirv.nn",
            "ec.logic.evidence" => "ec.code.logic.evidence",
            "ec.logic.version-space" => "ec.code.logic.version-space",
            "ec.repl" => "ec.dev.repl",
            "ec.spirv" => "ec.compute.spirv",
            "deodorant" => "ec.code.smell",
            "deodorant.advice" => "ec.code.smell.advice",
            "ec.cli" => "ec.dev.cli",
            "ec.actor" => "ec.concurrent.actor",
            "ec.tasks" => "ec.dev.project.tasks",
            "ec.cluster" => "ec.concurrent.cluster",
            "ec.cluster-debug" => "ec.concurrent.cluster.trace",
            "ec.immune" => "ec.concurrent.cluster.recovery",
            "ec.mesh" => "ec.concurrent.cluster.routing",
            "ec.dbsp" | "ec.dbsp-graph" => "ec.data.views",
            "ec.lens" => "ec.data.lens",
            "ec.image" => "ec.data.history",
            "ec.image-owner" => "ec.data.history.owner",
            "ec.image-build" => "ec.dev.build.image",
            "ec.live-reactive" => "ec.data.views.service",
            "ec.live-dom" | "ec.ui.live-dom" => "ec.display.web.reactive",
            "ec.edit" => "ec.code.edit",
            "ec.verify" => "ec.code.verify",
            "ec.verify-rules" => "ec.code.verify.rules",
            "ec.incremental-verify" => "ec.code.verify.incremental",
            "ec.auto-tier" => "ec.runtime.compiler.tiering",
            "ec.pgo" => "ec.runtime.compiler.profile",
            "ec.revision" => "ec.dev.realm.revision",
            "ec.realm-policy" => "ec.dev.realm.policy",
            "ec.live-service" => "ec.runtime.service",
            "ec.ml" => "ec.compute.ml",
            "ec.ui.keymap" => "ec.display.keyboard",
            "loom.motif" | "ui.motif" => "ui.patterns",
            "loom.ui" | "loom.controls" | "loom.kit" | "ui.kit" => "ui.controls",
            "loom.part" | "ui.part" => "ui.core",
            "loom.parts" | "ui.parts" => "ui.components",
            "loom.parts.notebook" | "ui.parts.notebook" => "ui.components.notebook",
            "onnx" => "ec.compute.onnx",
            "loom" => "ui",
            "ec.ui" => "ec.display",
            _ => {
                if let Some(suffix) = ns
                    .strip_prefix("loom.motif.")
                    .or_else(|| ns.strip_prefix("ui.motif."))
                {
                    return Some(format!("ui.patterns.{suffix}"));
                }
                if let Some(suffix) = ns.strip_prefix("ec.ui.") {
                    return Some(format!("ec.display.{suffix}"));
                }
                // Only namespaces Enchant shipped under loom. moved to ui.;
                // a project's own loom.* namespaces (loom.mux, …) keep their names.
                return ns.strip_prefix("loom.").filter(|suffix| {
                    let root = suffix.split('.').next().unwrap_or("");
                    SHIPPED_LOOM_ROOTS.contains(&root)
                }).map(|suffix| format!("ui.{suffix}"));
            }
        }
        .to_owned(),
    )
}
/// Native targets with the same calling convention. In particular, tuple
/// element indices are one-based and map lookup takes the key first.
fn native_operation(name: &str) -> Option<&'static str> {
    Some(match name {
        "and" => "ec.core.compare/and",
        "setelement" => "ec.core.collections.tuple/replace-at-1",
        "make_tuple" => "ec.core.collections.tuple/filled",
        "module_loaded" => "ec.core.functions/loaded?",
        "make_fun" => "ec.core.functions/capture",
        "processes" => "ec.system.process/list-active",
        "unregister" => "ec.system.process/unregister",
        "pid_to_list" | "ref_to_list" => "ec.system.process/id-chars",
        "group_leader" => "ec.system.process/io-leader",
        "port_info" => "ec.system.process/port-info",
        "localtime" => "ec.core.time/local-now",
        "statistics" => "ec.system/statistics",
        "read_timer" => "ec.system.timer/remaining",
        "hd" => "ec.core.collections.seq/first",
        "tl" => "ec.core.collections.seq/rest",
        "length" => "ec.core.collections.seq/count",
        "++" => "ec.core.collections.seq/append",
        "+" => "ec.core.numbers/+",
        "-" => "ec.core.numbers/-",
        "/" => "ec.core.numbers//",
        "*" => "ec.core.numbers/*",
        "div" => "ec.core.numbers/quot",
        "rem" => "ec.core.numbers/rem",
        "float" => "ec.core.numbers/float",
        "trunc" => "ec.core.numbers/truncate",
        "round" => "ec.core.numbers/round",
        "abs" => "ec.core.numbers/abs",
        "min" => "ec.core.numbers/min",
        "max" => "ec.core.numbers/max",
        "ceil" => "ec.core.numbers/ceil",
        "floor" => "ec.core.numbers/floor",
        "band" => "ec.core.numbers/bit-and",
        "bor" => "ec.core.numbers/bit-or",
        "bxor" => "ec.core.numbers/bit-xor",
        "bnot" => "ec.core.numbers/bit-not",
        "bsl" => "ec.core.numbers/shift-left",
        "bsr" => "ec.core.numbers/shift-right",
        "<" => "ec.core.compare/<",
        ">" => "ec.core.compare/>",
        "=<" => "ec.core.compare/<=",
        ">=" => "ec.core.compare/>=",
        "==" => "ec.core.compare/equivalent?",
        "/=" => "ec.core.compare/not-equivalent?",
        "not" => "ec.core.compare/not",
        "=:=" => "ec.core.compare/=",
        "=/=" => "ec.core.compare/not=",
        "is_integer" => "ec.core.types/integer?",
        "is_float" => "ec.core.types/float?",
        "is_number" => "ec.core.types/number?",
        "is_function" => "ec.core.types/fn?",
        "is_list" => "ec.core.types/list?",
        "is_binary" => "ec.core.types/binary?",
        "is_bitstring" => "ec.core.types/binary?",
        "is_boolean" => "ec.core.types/boolean?",
        "is_tuple" => "ec.core.types/tuple?",
        "is_atom" => "ec.core.types/atom?",
        "is_map" => "ec.core.types/map?",
        "is_port" => "ec.core.types/port?",
        "element" => "ec.core.collections.tuple/element-at-1",
        "tuple_size" => "ec.core.collections.tuple/size",
        "list_to_tuple" => "ec.core.collections.tuple/from-list",
        "tuple_to_list" => "ec.core.collections.tuple/to-list",
        "is_map_key" => "ec.core.collections.map/has-key?",
        "map_get" => "ec.core.collections.map/lookup",
        "map_size" => "ec.core.collections.map/size",
        "error" => "ec.core.conditions/error",
        "throw" => "ec.core.conditions/throw",
        "raise" => "ec.core.conditions/raise",
        "apply" => "ec.core.functions/apply",
        "function_exported" => "ec.core.functions/exported?",
        "fun_info" => "ec.core.functions/function-info",
        "self" => "ec.system.process/self",
        "link" => "ec.system.process/link",
        "unlink" => "ec.system.process/unlink",
        "send" => "ec.system.process/send",
        "register" => "ec.system.process/register",
        "is_reference" => "ec.system.process/ref?",
        "make_ref" => "ec.system.process/make-ref",
        "exit" => "ec.system.process/exit",
        "is_process_alive" => "ec.system.process/alive?",
        "unalias" => "ec.system.process/unalias",
        "port_close" => "ec.system.process/port-close",
        "get" => "ec.system.process/pdict-get",
        "put" => "ec.system.process/pdict-put",
        "spawn" => "ec.system.process/start",
        "spawn_link" => "ec.system.process/start-linked",
        "spawn_monitor" => "ec.system.process/start-monitored",
        "is_pid" => "ec.system.process/process?",
        "whereis" => "ec.system.process/lookup",
        "monitor" => "ec.system.process/watch",
        "demonitor" => "ec.system.process/unwatch",
        "erase" => "ec.system.process/clear-local",
        "alias" => "ec.system.process/create-alias",
        "process_info" => "ec.system.process/info",
        "process_flag" => "ec.system.process/set-flag",
        "open_port" => "ec.system.process/open-port",
        "port_command" => "ec.system.process/write-port",
        "send_after" => "ec.system.timer/send-after",
        "cancel_timer" => "ec.system.timer/cancel",
        "node" => "ec.system/node",
        "nodes" => "ec.system/nodes",
        "memory" => "ec.system/memory",
        "system_info" => "ec.system/info",
        "garbage_collect" => "ec.system/collect",
        "yield" => "ec.system/yield",
        "unique_integer" => "ec.system/unique-id",
        "monotonic_time" => "ec.core.time/monotonic-time",
        "system_time" => "ec.core.time/system-time",
        "os_time" => "ec.core.time/system-time",
        "universaltime" => "ec.core.time/utc-now",
        "byte_size" => "ec.str/byte-size",
        "binary_part" => "ec.str/binary-part",
        "binary_to_float" => "ec.str/parse-float",
        "list_to_binary" => "ec.data.bytes/from-iolist",
        "iolist_to_binary" => "ec.data.bytes/from-iolist",
        "binary_to_list" => "ec.data.bytes/to-list",
        "term_to_binary" => "ec.data.bytes/term-encode",
        "binary_to_term" => "ec.data.bytes/term-decode",
        "external_size" => "ec.data.bytes/encoded-size",
        "binary_to_integer" => "ec.data.codec/parse-integer",
        "list_to_integer" => "ec.data.codec/digits-to-integer",
        "integer_to_binary" => "ec.data.codec/format-integer",
        "float_to_binary" => "ec.data.codec/format-float",
        "atom_to_binary" => "ec.data.codec/atom-to-string",
        "atom_to_list" => "ec.data.codec/atom-to-list",
        "binary_to_atom" => "ec.data.codec/string-to-atom",
        "binary_to_existing_atom" => "ec.data.codec/string-to-existing-atom",
        "phash2" => "ec.io.crypto/term-hash",
        _ => return None,
    })
}

pub(crate) fn member<'a>(ns: &str, name: &'a str) -> &'a str {
    match (ns, name) {
        ("ui.render" | "ec.ui", "resolve-priv-asset") => "resolve-asset",
        ("web", "priv-dir") => "runtime-dir",
        ("ui.kit" | "loom.kit", "button") => "styled-button",
        ("ui.kit" | "loom.kit", "field") => "styled-field",
        ("ui.kit" | "loom.kit", "badge") => "styled-badge",
        ("ui.kit" | "loom.kit", "divider") => "styled-divider",
        ("ui.kit" | "loom.kit", "skeleton") => "styled-skeleton",
        ("deodorant", "deodorize") => "fix",
        ("deodorant", "deodorize-with") => "fix-with",
        ("deodorant", "deodorize-source") => "format-fixed-source",
        ("deodorant", "fix-source") => "fix-forms-source",
        ("ec.dbsp-graph", "step-delta") => "step-pipeline",
        ("ec.live-dom", "mount-app!") => "mount!",
        ("ec.live-dom", "stop-app!") => "stop!",
        ("ec.live-dom", "render-editable-span") => "render-editable",
        ("rig", "start!") => "apply!",
        ("rig", "sync!") => "apply!",
        ("rig", "stop!") => "close!",
        ("rig", "check") => "plan",
        ("rig", "history") => "status",
        ("rig.sim", "simulate") => "fuzz",
        ("rig.state", "open!") => "open",
        ("rig.state", "history") => "timeline",
        ("rig.graph", "check") => "problems",
        ("split.wire" | "ui.internal.split.protocol", "wire-ok?") => "ok?",
        ("split.wire" | "ui.internal.split.protocol", "wire-project") => "project",
        ("split.wire" | "ui.internal.split.protocol", "wire-resolve") => "spec-type",
        ("split.wire" | "ui.internal.split.protocol", "wire-text-length") => "text-length",
        ("split.wire" | "ui.internal.split.protocol", "wire-intent") => "intent",
        ("split.wire" | "ui.internal.split.protocol", "wire-args-ok?") => "args-ok?",
        ("split.wire" | "ui.internal.split.protocol", "wire-snapshot-ok?") => "board-ok?",
        ("split.wire" | "ui.internal.split.protocol", "wire-snapshot") => "board",
        ("split.core" | "ui.internal.split.authority", "current-of") => "current",
        _ => name,
    }
}
fn workbench_target(name: &str) -> Result<&'static str, String> {
    Ok(match name {
        "current-handlers"
        | "current-restarts"
        | "list-restarts"
        | "with-condition-handler"
        | "with-restarts"
        | "signal-condition" => "ec.core.conditions",
        "bench-iters" => "dev.benchmark",
        "dbsp-patch" => "ec.data.views",
        "begin-tx" | "stage-write" | "verify-tx" | "recover-tx!" | "commit-tx!"
        | "rollback-tx!" => "dev.source.transaction",
        "clear-examples!" | "register-example!" | "defexample" | "run-examples!" | "assert-eq!"
        | "*examples*" => "dev.test",
        _ => return Err(format!("unresolved workbench member {name}")),
    })
}
// An old import can now supply members from several owners.
fn divided_target(ns: &str, name: &str) -> Option<&'static str> {
    match (ns, name) {
        ("split", "" | "defapp") => Some("ui"),
        ("split", _) => Some("ui.split"),
        ("apis.access.acl" | "apis.acl" | "connector.acl", member) => Some(match member {
            "drive-role" => "integrations.providers.google.drive",
            "graph-role" => "integrations.providers.microsoft.graph",
            _ => "auth.access.acl",
        }),
        _ => None,
    }
}

type Edits = BTreeMap<(usize, usize), String>;
#[derive(Default)]
struct Scope {
    local_host: bool,
    aliases: BTreeMap<String, String>,
    canonical: BTreeMap<String, String>,
    redirects: BTreeMap<String, String>,
    quoted: BTreeMap<String, (usize, usize)>,
    // Each old import accumulates only the providers its consumers need.
    split: BTreeMap<String, ((usize, usize), std::collections::BTreeSet<&'static str>)>,
}
impl Scope {
    fn finish(&mut self, edits: &mut Edits) {
        for (alias, (span, mut targets)) in std::mem::take(&mut self.split) {
            if targets.is_empty() {
                let old = self.aliases.get(&alias).unwrap_or(&alias);
                targets.insert(divided_target(old, "").unwrap_or("dev.test"));
            }
            let quoted = self.quoted.remove(&alias);
            edits.insert(
                quoted.unwrap_or(span),
                targets
                    .iter()
                    .map(|ns| {
                        if quoted.is_some() {
                            format!("'[{ns}]")
                        } else {
                            format!("[{ns}]")
                        }
                    })
                    .collect::<Vec<_>>()
                    .join(" "),
            );
        }
        self.aliases.clear();
        self.redirects.clear();
        self.canonical.clear();
    }
}
impl Source {
    fn spec(&self, id: FormId, scope: &mut Scope, edits: &mut Edits) -> Result<(), String> {
        if self.head(id) == "quote" {
            if let Some(&inner) = self.kids(id).get(1) {
                self.spec(inner, scope, edits)?;
                let parts = self.kids(inner);
                let key = match parts.len() {
                    3 => self.sym(parts[2]),
                    1 => self.sym(parts[0]),
                    _ => self.sym(inner),
                };
                if scope.split.contains_key(key) {
                    if self.text(id).contains(';') {
                        return Err("cannot split a commented quote".into());
                    }
                    scope
                        .quoted
                        .insert(key.to_owned(), self.span(id));
                }
                return Ok(());
            }
        }
        let xs = self.kids(id);
        let module = xs.first().copied().unwrap_or(id);
        let ns = self.sym(module);
        if ns.is_empty() {
            return Err(format!("dynamic import at byte {}", self.span(id).0));
        }
        if xs.len() > 1 && !matches!(self.kind(xs[1]), K::Keyword(_)) {
            if xs[1..].iter().any(|&i| {
                destination(&format!(
                    "{}.{}",
                    ns,
                    self.sym(self.kids(i).first().copied().unwrap_or(i))
                ))
                .is_some()
            }) {
                return Err(format!(
                    "expand grouped import {} before migrating",
                    self.text(id)
                ));
            }
            return Ok(());
        }
        if divided_target(ns, "").is_some() {
            let alias = match xs.len() {
                0 | 1 => ns,
                3 if self.text(xs[1]) == ":as" => self.sym(xs[2]),
                _ if ns == "split" => {
                    edits.insert(self.span(module), "ui.split".to_owned());
                    return Ok(());
                }
                _ => return Err(format!("review referred ACL bindings in {}", self.text(id))),
            };
            if self.text(id).contains(';') || self.code.contains(&format!("::{alias}/"))
                || self.code.contains(&format!("#::{alias}/")) {
                return Err(format!("review divided import {}", self.text(id)));
            }
            if scope.aliases.insert(alias.to_owned(), ns.to_owned()).is_some() {
                return Err(format!("ambiguous alias {alias}"));
            }
            scope.split.insert(alias.to_owned(), (self.span(id), Default::default()));
            return Ok(());
        }
        if matches!(ns, "ec.workbench" | "ec.dev.workbench" | "dev.workbench") {
            if xs.len() != 3 || self.text(xs[1]) != ":as" || self.text(id).contains(';') {
                return Err("workbench split needs an explicit :as alias".into());
            }
            scope.split.insert(
                self.sym(xs[2]).to_string(),
                (self.span(id), Default::default()),
            );
        }
        if let Some(to) = destination(ns) {
            if !matches!(ns, "ec.workbench" | "ec.dev.workbench" | "dev.workbench") {
                edits.insert(self.span(module), to.to_string());
            }
        }
        for pair in xs.get(1..).unwrap_or_default().chunks_exact(2) {
            match self.text(pair[0]) {
                ":as" | ":as-alias" => {
                    let alias = self.sym(pair[1]);
                    if let Some(prev) = scope.aliases.insert(alias.to_string(), ns.to_string()) {
                        if prev != ns {
                            return Err(format!("ambiguous alias {alias}"));
                        }
                    }
                }
                ":refer" | ":rename" if destination(ns).is_some() => {
                    if matches!(
                        ns,
                        "ec.live-dom"
                            | "ec.dbsp-graph"
                            | "ui.kit"
                            | "loom.kit"
                            | "deodorant"
                            | "ec.workbench"
                            | "dev.workbench"
                    ) && (self.text(pair[1]) == ":all"
                        || self.text(pair[0]) == ":rename"
                        || self
                            .kids(pair[1])
                            .iter()
                            .any(|&i| member(ns, self.sym(i)) != self.sym(i)))
                    {
                        return Err(format!("review referred bindings in {}", self.text(id)));
                    }
                }
                _ => (),
            }
        }
        Ok(())
    }
    fn walk(
        &self,
        id: FormId,
        migrate: bool,
        scope: &mut Scope,
        edits: &mut Edits,
    ) -> Result<(), String> {
        if let K::Meta { target, .. } = self.kind(id) {
            return self.walk(target, migrate, scope, edits);
        }
        let xs = self.kids(id);
        let head = self.head(id);
        // Pattern declarations contain source as data, including the very forms
        // the simplifier is looking for. A qualified macro has the same contract.
        let form = head.rsplit('/').next().unwrap_or(head);
        if matches!(head, "quote" | "comment")
            || (!migrate && matches!(form, "syntax-quote" | "defsmell" | "deftextsmell" | "defrule"))
        {
            return Ok(());
        }
        if migrate {
            // These keywords identify a callable only in the three-argument
            // dispatch form. Leave arbitrary data and dynamic targets untouched.
            if xs.len() == 4
                && (matches!(head, "ec.system.invoke/apply" | "ec.core.functions/apply")
                    || (head == "erlang/apply"
                        && !scope.local_host
                        && !scope.aliases.contains_key("erlang")))
                && self.text(xs[1]) == ":erlang"
            {
                if let Some((module, function)) = self
                    .text(xs[2])
                    .strip_prefix(':')
                    .and_then(native_operation)
                    .and_then(|v| v.split_once('/'))
                {
                    edits.insert(self.span(xs[1]), format!(":{module}"));
                    edits.insert(self.span(xs[2]), format!(":{function}"));
                }
            }
            if xs.len() == 4
                && (matches!(
                    head,
                    "ec.system.invoke/apply" | "ec.system.invoke/exported?" | "ec.core.functions/apply" | "ec.core.functions/exported?"
                ) || (matches!(head, "erlang/apply" | "erlang/function_exported")
                    && !scope.local_host
                    && !scope.aliases.contains_key("erlang")))
            {
                if let Some(old) = self.text(xs[1]).strip_prefix(':') {
                    if let Some(ns) = destination(old) {
                        edits.insert(self.span(xs[1]), format!(":{ns}"));
                        if let Some(name) = self.text(xs[2]).strip_prefix(':') {
                            let new_name = member(old, name);
                            if name != new_name {
                                edits.insert(self.span(xs[2]), format!(":{new_name}"));
                            }
                        }
                    }
                }
            }
            if head == "ns" {
                scope.finish(edits);
                scope.local_host = xs.get(1).is_some_and(|&x| self.sym(x) == "erlang");
                for &clause in xs.iter().skip(2) {
                    let spec = self.kids(clause);
                    if spec
                        .first()
                        .is_some_and(|&h| matches!(self.text(h), ":require" | ":use"))
                    {
                        for &x in &spec[1..] {
                            self.spec(x, scope, edits)?;
                            let fields = self.kids(x);
                            if fields.len() != 3 || self.text(fields[1]) != ":as" {
                                continue;
                            }
                            let old = self.sym(fields[0]);
                            if !matches!(
                                old,
                                "ui.controls" | "ui.components.controls"
                                    | "loom.controls"
                                    | "loom.ui"
                                    | "ui.kit"
                                    | "loom.kit"
                                    | "ec.ui.live-dom"
                                    | "ec.live-dom"
                                    | "ec.ui.web.reactive"
                                    | "ec.display.web.reactive"
                                    | "ui.render.web.reactive"
                                    | "ec.dbsp"
                                    | "ec.dbsp-graph"
                                    | "ec.data.views"
                            ) {
                                continue;
                            }
                            let migrated = destination(old);
                            let target = migrated.as_deref().unwrap_or(old);
                            let alias = self.sym(fields[2]);
                            if let Some(primary) = scope.canonical.get(target) {
                                if self.text(x).contains(';')
                                    || self.code.contains(&format!("::{alias}/"))
                                    || self.code.contains(&format!("#::{alias}"))
                                    || self.a.forms.iter().enumerate().any(|(i, _)| {
                                        self.head(FormId(i as u32)) == "syntax-quote"
                                    })
                                {
                                    return Err(format!(
                                        "review merged alias {alias} before migration"
                                    ));
                                }
                                scope.redirects.insert(alias.to_owned(), primary.clone());
                                edits.remove(&self.span(fields[0]));
                                let (a, b) = self.span(x);
                                let padding = self.code[..a]
                                    .chars()
                                    .rev()
                                    .take_while(|c| matches!(c, ' ' | '\t'))
                                    .count();
                                edits.insert((a - padding, b), String::new());
                            } else {
                                scope.canonical.insert(target.to_owned(), alias.to_owned());
                            }
                        }
                    }
                }
                return Ok(());
            }
            if head == "require"
                || (head == "use" && xs.get(1).is_some_and(|&x| self.head(x) == "quote"))
            {
                for &x in &xs[1..] {
                    if matches!(self.kind(x), K::Keyword(_)) {
                        continue;
                    }
                    if matches!(self.kind(x), K::List { .. }) && self.head(x) != "quote" {
                        return Err(format!("dynamic require at byte {}", self.span(x).0));
                    }
                    self.spec(x, scope, edits)?
                }
                return Ok(());
            }
            if let Some((prefix, name)) = self.sym(id).split_once('/') {
                let alias = scope.aliases.get(prefix);
                let ns = alias.map(String::as_str).unwrap_or(prefix);
                if ns == "ec.image" && alias.is_none() && name == "paged-stats" {
                    return Ok(());
                }
                if ns == "erlang" && alias.is_none() && !scope.local_host {
                    if let Some(target) = native_operation(name) {
                        if self.text(id) == self.sym(id) {
                            edits.insert(self.span(id), target.to_owned());
                        }
                    }
                    return Ok(());
                }
                let migrated = destination(ns);
                let new_ns = if let Some(to) = divided_target(ns, name) {
                    if let Some((_, targets)) = scope.split.get_mut(prefix) {
                        targets.insert(to);
                    }
                    to
                } else if matches!(ns, "ec.workbench" | "ec.dev.workbench" | "dev.workbench") {
                    let to = workbench_target(name)?;
                    if let Some((_, targets)) = scope.split.get_mut(prefix) {
                        targets.insert(to);
                    }
                    to
                } else if alias.is_some() {
                    scope
                        .redirects
                        .get(prefix)
                        .map(|s| s.as_str())
                        .unwrap_or(prefix)
                } else {
                    migrated.as_deref().unwrap_or(prefix)
                };
                let target = format!("{new_ns}/{}", member(ns, name));
                if target != self.sym(id) && self.text(id) == self.sym(id) {
                    edits.insert(self.span(id), target);
                }
            }
        } else if matches!(head, "if" | "when")
            && xs.len() >= 3
            && (head != "if" || xs.len() <= 4)
            && self.head(xs[1]) == "not"
            && self.kids(xs[1]).len() == 2
        {
            let test = xs[1];
            let (start, end) = self.span(test);
            if self.text(test).starts_with('(') && self.text(test).ends_with(')') {
                edits.insert(self.span(xs[0]), format!("{head}-not"));
                let op = self.span(self.kids(test)[0]);
                let arg = self.span(self.kids(test)[1]);
                if !self.code[start..arg.0].contains(['\r', '\n'])
                    && self.code[start + 1..op.0].trim().is_empty()
                    && self.code[op.1..arg.0].trim().is_empty()
                {
                    edits.insert((start, arg.0), String::new());
                } else {
                    edits.insert((start, start + 1), String::new());
                    edits.insert(op, String::new());
                }
                edits.insert((end - 1, end), String::new());
            }
        }
        for &x in xs {
            self.walk(x, migrate, scope, edits)?
        }
        Ok(())
    }
}
pub fn package_path(old: &str) -> Option<&'static str> {
    match old {
        "packages/enchant/src" | "apps/workbench/src" => Some("apps/editor/src"),
        "packages/job-runner/src" => Some("packages/dev/src"),
        "runtime/browser-port/bl" => Some("packages/browser/src"),
        "packages/loom/src" => Some("packages/ui/src"),
        "packages/model/src" => Some("packages/compute/src"),
        "packages/proof/src" => Some("packages/logic/src"),
        "apps/gateway/src" => Some("packages/gateway/src"),
        "packages/connector/src" | "packages/apis/src" => Some("packages/integrations/src"),
        _ => None,
    }
}

pub fn transform(path: &Path, src: &str, migrate: bool) -> Result<String, String> {
    let mut out = src.to_string();
    for _ in 0..64 {
        let parsed = Source::parse(path, &out)?;
        // A local binding, destructuring or referral can redefine the
        // predicate or target macros. Leave the file alone when uncertain.
        if !migrate
            && parsed.a.forms.iter().enumerate().any(|(i, k)| {
                let id = FormId(i as u32);
                let children = parsed.kids(id);
                let sensitive =
                    |x: &FormId| matches!(parsed.sym(*x), "not" | "if-not" | "when-not");
                match k {
                    K::Vector { .. } | K::Map { .. } => children.iter().any(sensitive),
                    K::List { .. }
                        if matches!(
                            parsed.head(id),
                            "def" | "defn" | "defmacro" | "defn-" | "fn"
                        ) =>
                    {
                        children.get(1).is_some_and(sensitive)
                    }
                    _ => false,
                }
            })
        {
            return Ok(out);
        }
        let mut edits = Edits::new();
        if migrate && matches!(path.file_name().and_then(|s| s.to_str()), Some("env.ec" | "env.bl")) {
            // Only rewrite literal package roots in the manifest, never arbitrary strings.
            for &root in &parsed.roots {
                if !matches!(parsed.kind(root), K::Map { .. }) { continue; }
                for kv in parsed.kids(root).chunks_exact(2) {
                    if parsed.text(kv[0]) != ":paths" { continue; }
                    for &entry in parsed.kids(kv[1]) {
                        if let Some(new) = package_path(parsed.text(entry).trim_matches('"')) {
                            if matches!(parsed.kind(entry), K::Str(_)) {
                                edits.insert(parsed.span(entry), format!("\"{new}\""));
                            }
                        }
                    }
                }
            }
        }
        let mut scope = Scope::default();
        for &id in &parsed.roots {
            parsed.walk(id, migrate, &mut scope, &mut edits)?
        }
        scope.finish(&mut edits);
        if edits.is_empty() {
            return Ok(out);
        }
        let mut right = out.len();
        for ((a, b), v) in edits.into_iter().rev() {
            if b > right || a >= b || parsed.code[a..b] != out[a..b] {
                return Err("unsafe source span".into());
            }
            out.replace_range(a..b, &v);
            right = a;
        }
    }
    Err("rewrite did not converge".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserve_rewriter_patterns() {
        let rules = "(defsmell neg :safe (if (not ?p) ?a ?b) => (if-not ?p ?a ?b))\n(rewrite/defrule neg (when (not ?p) ?a))";
        let source = format!("{rules}\n(if (not ready) a b)");
        let fixed = transform(Path::new("rules.ec"), &source, false).unwrap();
        assert_eq!(fixed, format!("{rules}\n(if-not ready a b)"));
    }

    fn upgrade(s: &str) -> String {
        let p = Path::new("app.ec");
        let v = transform(p, s, true).unwrap();
        assert_eq!(transform(p, &v, true).unwrap(), v);
        v
    }
    #[test]
    fn migrate_native_calls_preserving_data_and_aliases() {
        assert_eq!(
            upgrade("(erlang/element 1 (erlang/list_to_tuple xs))"),
            "(ec.core.collections.tuple/element-at-1 1 (ec.core.collections.tuple/from-list xs))"
        );
        assert_eq!(
            upgrade("(erlang/map_get k m) (erlang/apply m f args)"),
            "(ec.core.collections.map/lookup k m) (ec.core.functions/apply m f args)"
        );
        let data = r#"(ns app (:require [my.module :as erlang])) (erlang/self) 'erlang/send "erlang/get" :erlang/self"#;
        assert_eq!(upgrade(data), data);
        assert_eq!(
            upgrade("(defmacro m [a] `(erlang/hd ~a))"),
            "(defmacro m [a] `(ec.core.collections.seq/first ~a))"
        );
    }
    #[test]
    fn migrate_literal_dispatch_only() {
        assert_eq!(
            upgrade("(erlang/apply :erlang :iolist_to_binary (list xs))"),
            "(ec.core.functions/apply :ec.data.bytes :from-iolist (list xs))"
        );
        let data = "[:erlang :hd] '(erlang/apply :erlang :hd xs) (other/apply :erlang :hd xs)";
        assert_eq!(upgrade(data), data);
    }
    #[test]
    fn preserve_literate_bytes() {
        let old="旅😀 (ec.actor/call x)\r\n#+begin_src enchant\r\n(ns x (:require [deodorant :as d])) ; æ\r\n(d/deodorize x)\r\n#+end_src\r\n";
        let expected = old
            .replace("[deodorant", "[dev.migrate")
            .replace("d/deodorize", "d/fix");
        assert_eq!(
            transform(Path::new("x.ec.org"), old, true).unwrap(),
            expected
        )
    }
    #[test]
    fn binding_and_data() {
        let code = r#"(ns demo (:require [other :as deodorant])) (deodorant/deodorize x) 'ec.actor/call "ec.actor/call" :ec.actor/call ; ec.actor/call"#;
        assert_eq!(upgrade(code), code);
        assert_eq!(
            upgrade("(require '[ec.dbsp-graph :as g]) (g/step-delta v r w)"),
            "(require '[ec.data.views :as g]) (g/step-pipeline v r w)"
        );
    }
    #[test]
    fn merge_aliases() {
        assert_eq!(upgrade("(ns a (:require [ec.live-dom :as page] [ec.ui.live-dom :as ui])) (ui/stop! (page/mount-app! x))"),"(ns a (:require [ui.render.web.reactive :as page])) (page/stop! (page/mount! x))");
    }
    #[test]
    fn split_quote() {
        for expr in ["'[ec.workbench :as wb]", "(quote [ec.workbench :as wb])"] {
            assert_eq!(upgrade(&format!("(require {expr}) (wb/bench-iters x) (wb/assert-eq! x x x)")),"(require '[dev.benchmark] '[dev.test]) (dev.benchmark/bench-iters x) (dev.test/assert-eq! x x x)");
        }
    }
    #[test]
    fn conditionals() {
        let p = Path::new("x.ec");
        let shadowed = "(let [not identity] (if (not x) a b))";
        assert_eq!(transform(p, shadowed, false).unwrap(), shadowed);
        assert_eq!(
            transform(p, "(if (not x) a b) ; test\n'(if (not x) a b)", false).unwrap(),
            "(if-not x a b) ; test\n'(if (not x) a b)"
        );
    }

    #[test]
    fn package_paths_are_manifest_scoped() {
        let src = r#"{:paths ["src" "packages/loom/src"] :doc "packages/loom/src"}"#;
        assert_eq!(transform(Path::new("env.ec"), src, true).unwrap(),
                   src.replacen("loom", "ui", 1));
        assert_eq!(transform(Path::new("demo.ec"), src, true).unwrap(), src);
    }

    #[test]
    fn application_and_generation_moves_are_idempotent() {
        let src = "(ns demo (:require [dev.agent.harness :as harness] [enchant.editor :as editor] [harness.doc :as doc])) (harness/chat! p m) (ec.harness/chat! p m) (gen.llm/chat ms) (dev.agent/diagnose-source f) (enchant.broker.wire/encode x)";
        let expected = "(ns demo (:require [gen.harness :as harness] [editor :as editor] [gen.harness.document :as doc])) (harness/chat! p m) (gen.harness/chat! p m) (gen.chat/chat ms) (dev.repair/diagnose-source f) (gateway.protocol/encode x)";
        assert_eq!(upgrade(src), expected);
        assert_eq!(upgrade(expected), expected);
        assert_eq!(upgrade("(ns a (:require [harness :as h])) (h/status id)"), "(ns a (:require [gen.harness.session :as h])) (h/status id)");
    }

    #[test]
    fn provider_and_ui_ownership() {
        let src = "(ns x (:require [apis.access.acl :as a] [split :as s])) (a/graph-role x) (a/role-max x y) (s/defapp demo {})";
        let after = "(ns x (:require [auth.access.acl] [integrations.providers.microsoft.graph] [ui])) (integrations.providers.microsoft.graph/graph-role x) (auth.access.acl/role-max x y) (ui/defapp demo {})";
        assert_eq!(upgrade(src), after);
        assert_eq!(upgrade(after), after);
        assert_eq!(upgrade("(require 'split) (split/defapp hello {})"), "(require '[ui]) (ui/defapp hello {})");
    }

    #[test]
    fn rig_native_and_superseded_rig_migrate() {
        assert_eq!(
            upgrade("(ns x (:require [rig.native :as r] [rig.native.core :as c] [rig.native.store :as st])) (r/open) (c/step w e) (st/timeline db :a)"),
            "(ns x (:require [rig :as r] [rig.core :as c] [rig.store :as st])) (r/open) (c/step w e) (st/timeline db :a)"
        );
        assert_eq!(
            upgrade("(ns x (:require [rig :as r] [rig.sim :as sim])) (r/start! h bp) (r/stop! h) (sim/simulate bp)"),
            "(ns x (:require [rig :as r] [rig.sim :as sim])) (r/apply! h bp) (r/close! h) (sim/fuzz bp)"
        );
    }

    #[test]
    fn split_tools_and_renamed_members() {
        assert_eq!(
            upgrade("(ns x (:require [split :as s])) (s/defapp demo {}) (s/digest c)"),
            "(ns x (:require [ui] [ui.split])) (ui/defapp demo {}) (ui.split/digest c)"
        );
        assert_eq!(
            upgrade("(ns x (:require [split.core :as core] [split.wire :as wire])) (core/current-of a w) (wire/wire-ok? {} :bool v)"),
            "(ns x (:require [ui.internal.split.authority :as core] [ui.internal.split.protocol :as wire])) (core/current a w) (wire/ok? {} :bool v)"
        );
        assert_eq!(
            upgrade("(ns x (:require [ui.internal.split.protocol :as wire])) (wire/wire-snapshot c s)"),
            "(ns x (:require [ui.internal.split.protocol :as wire])) (wire/board c s)"
        );
    }

    #[test]
    fn package_merges_preserve_local_aliases() {
        assert_eq!(upgrade("(ns a (:require [proof.proof :as proof] [connector.http :as c] [model.onnx :as m])) (proof/check x) (connector/get! x) (formal.temporal/instant x)"),
                   "(ns a (:require [logic.proof :as proof] [integrations.providers.http :as c] [compute.model.onnx :as m])) (proof/check x) (integrations/get! x) (logic.proof.temporal/instant x)");
    }

    #[test]
    fn package_cutover_is_idempotent() {
        let before = "(ns demo (:require [ec.dev.source.smell :as s] [ec.runtime.compiler.lower :as l] [ec.compute.ml.onnx :as o] [ec.dev.live.repl :as r] [ui.forms :as f])) (ec.lang.time/now-ms) (ec.io.fs/read path)";
        let after = "(ns demo (:require [dev.migrate :as s] [compiler.lower :as l] [compute.model.onnx :as o] [dev.repl :as r] [ui.patterns.forms :as f])) (ec.core.time/now-ms) (ec.io.files/read path)";
        assert_eq!(upgrade(before), after);
        assert_eq!(upgrade(after), after);
    }

    #[test]
    fn consolidate_ui() {
        let before = "(ns a (:require [ui.part :as p] [ui.parts.notebook :as n] [ui.kit :as k] [ui.components.controls :as c])) (k/button (c/button)) (ui.parts/table x) (loom.kit/badge x) (ec.core.functions/apply :ui.kit :field xs)";
        let after = "(ns a (:require [ui.catalog :as p] [editor.notebook.components :as n] [ui.components.controls :as k])) (k/styled-button (k/button)) (ui.components/table x) (ui.components.controls/styled-badge x) (ec.core.functions/apply :ui.components.controls :styled-field xs)";
        assert_eq!(upgrade(before), after);
        assert_eq!(upgrade(after), after);
        assert!(transform(
            Path::new("x.ec"),
            "(ns a (:require [ui.kit :refer [button]]))",
            true
        )
        .is_err());
    }

    #[test]
    fn patterns_migrate_in_one_pass() {
        let input = "(ns example (:require [loom.motif :as m] [ui.motif.entry.read :as r])) (ui.motif/keyed x) (loom.motif.browse/peek x) (ui.motifs/other x) 'ui.motif";
        let expected = "(ns example (:require [ui.patterns :as m] [ui.patterns.input.read :as r])) (ui.patterns/keyed x) (ui.patterns.navigation.browse/peek x) (ui.motifs/other x) 'ui.motif";
        assert_eq!(upgrade(input), expected);
        assert_eq!(upgrade(expected), expected);
    }

    #[test]
    fn a_projects_own_loom_namespaces_keep_their_names() {
        let input = "(ns loom.mux.jobs (:require [loom.mux.org-jobs :as oj] [loom.paint :as p])) (loom.mux/*state*) (loom.mux.org-jobs/run x)";
        let expected = "(ns loom.mux.jobs (:require [loom.mux.org-jobs :as oj] [ui.style.color :as p])) (loom.mux/*state*) (loom.mux.org-jobs/run x)";
        assert_eq!(upgrade(input), expected);
    }

    #[test]
    fn ui_and_display_names_are_distinct() {
        let input = "(ns demo (:require [loom.ui :as ui] [ec.ui.gui :as gui] [loom.kit :as kit] [onnx :as ml])) (ui/button (gui/run (ec.ui.layout/size))) (kit/button x) (loom.paint/color) (ec.ui/start!) (onnx/backend) 'loom.kit";
        let expected = "(ns demo (:require [ui.components.controls :as ui] [ui.render.desktop :as gui] [compute.model.onnx :as ml])) (ui/button (gui/run (ui.render.engine.layout/size))) (ui/styled-button x) (ui.style.color/color) (ui.render/start!) (compute.model.onnx/backend) 'loom.kit";
        assert_eq!(upgrade(input), expected);
        assert_eq!(upgrade(expected), expected);
        assert_eq!(
            upgrade("(require '[ec.ui :as app]) (ec.core.functions/apply :loom.parts :row xs)"),
            "(require '[ui.render :as app]) (ec.core.functions/apply :ui.components :row xs)"
        );
    }
}
