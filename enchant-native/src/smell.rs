//! Smell works on the native reader's original UTF-8 spans. No project code runs.
use crate::literate::{self, SourceKind};
use crate::reader::{FormId, FormKind as K, Reader, ReaderArena};
use std::{collections::BTreeMap, path::Path};

pub struct Source {
    code: String,
    a: ReaderArena,
    roots: Vec<FormId>,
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
    fn kind(&self, id: FormId) -> K {
        self.a.forms[id.0 as usize]
    }
    fn span(&self, id: FormId) -> (usize, usize) {
        let s = self.a.spans[id.0 as usize];
        (s.start as usize, (s.start + s.len) as usize)
    }
    fn text(&self, id: FormId) -> &str {
        let (a, b) = self.span(id);
        &self.code[a..b]
    }
    fn sym(&self, id: FormId) -> &str {
        match self.kind(id) {
            K::Symbol(r) => self.a.slice_str(self.code.as_bytes(), r),
            K::Meta { target, .. } => self.sym(target),
            _ => "",
        }
    }
    fn kids(&self, id: FormId) -> &[FormId] {
        match self.kind(id) {
            K::List { start, len }
            | K::Vector { start, len }
            | K::Map { start, len }
            | K::Set { start, len } => self.a.child_slice(start, len),
            _ => &[],
        }
    }
    fn head(&self, id: FormId) -> &str {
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
fn destination(ns: &str) -> Option<String> {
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
                return ns
                    .strip_prefix("loom.")
                    .map(|suffix| format!("ui.{suffix}"));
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
        "setelement" => "ec.core.tuple/replace-at-1",
        "make_tuple" => "ec.core.tuple/filled",
        "module_loaded" => "ec.runtime.invoke/loaded?",
        "make_fun" => "ec.runtime.invoke/capture",
        "processes" => "ec.runtime.process/list-active",
        "unregister" => "ec.runtime.process/unregister",
        "pid_to_list" | "ref_to_list" => "ec.runtime.process/id-chars",
        "group_leader" => "ec.runtime.process/io-leader",
        "port_info" => "ec.runtime.process/port-info",
        "localtime" => "ec.core.time/local-now",
        "statistics" => "ec.runtime.system/statistics",
        "read_timer" => "ec.runtime.timer/remaining",
        "hd" => "ec.core.seq/first",
        "tl" => "ec.core.seq/rest",
        "length" => "ec.core.seq/count",
        "++" => "ec.core.seq/append",
        "+" => "ec.core.number/+",
        "-" => "ec.core.number/-",
        "/" => "ec.core.number//",
        "*" => "ec.core.number/*",
        "div" => "ec.core.number/quot",
        "rem" => "ec.core.number/rem",
        "float" => "ec.core.number/float",
        "trunc" => "ec.core.number/truncate",
        "round" => "ec.core.number/round",
        "abs" => "ec.core.number/abs",
        "min" => "ec.core.number/min",
        "max" => "ec.core.number/max",
        "ceil" => "ec.core.number/ceil",
        "floor" => "ec.core.number/floor",
        "band" => "ec.core.number/bit-and",
        "bor" => "ec.core.number/bit-or",
        "bxor" => "ec.core.number/bit-xor",
        "bnot" => "ec.core.number/bit-not",
        "bsl" => "ec.core.number/shift-left",
        "bsr" => "ec.core.number/shift-right",
        "<" => "ec.core.compare/<",
        ">" => "ec.core.compare/>",
        "=<" => "ec.core.compare/<=",
        ">=" => "ec.core.compare/>=",
        "==" => "ec.core.compare/equivalent?",
        "/=" => "ec.core.compare/not-equivalent?",
        "not" => "ec.core.compare/not",
        "=:=" => "ec.core.compare/=",
        "=/=" => "ec.core.compare/not=",
        "is_integer" => "ec.core.type/integer?",
        "is_float" => "ec.core.type/float?",
        "is_number" => "ec.core.type/number?",
        "is_function" => "ec.core.type/fn?",
        "is_list" => "ec.core.type/list?",
        "is_binary" => "ec.core.type/binary?",
        "is_bitstring" => "ec.core.type/binary?",
        "is_boolean" => "ec.core.type/boolean?",
        "is_tuple" => "ec.core.type/tuple?",
        "is_atom" => "ec.core.type/atom?",
        "is_map" => "ec.core.type/map?",
        "is_port" => "ec.core.type/port?",
        "element" => "ec.core.tuple/element-at-1",
        "tuple_size" => "ec.core.tuple/size",
        "list_to_tuple" => "ec.core.tuple/from-list",
        "tuple_to_list" => "ec.core.tuple/to-list",
        "is_map_key" => "ec.core.map/has-key?",
        "map_get" => "ec.core.map/lookup",
        "map_size" => "ec.core.map/size",
        "error" => "ec.core.condition/error",
        "throw" => "ec.core.condition/throw",
        "raise" => "ec.core.condition/raise",
        "apply" => "ec.runtime.invoke/apply",
        "function_exported" => "ec.runtime.invoke/exported?",
        "fun_info" => "ec.runtime.invoke/function-info",
        "self" => "ec.runtime.process/self",
        "link" => "ec.runtime.process/link",
        "unlink" => "ec.runtime.process/unlink",
        "send" => "ec.runtime.process/send",
        "register" => "ec.runtime.process/register",
        "is_reference" => "ec.runtime.process/ref?",
        "make_ref" => "ec.runtime.process/make-ref",
        "exit" => "ec.runtime.process/exit",
        "is_process_alive" => "ec.runtime.process/alive?",
        "unalias" => "ec.runtime.process/unalias",
        "port_close" => "ec.runtime.process/port-close",
        "get" => "ec.runtime.process/pdict-get",
        "put" => "ec.runtime.process/pdict-put",
        "spawn" => "ec.runtime.process/start",
        "spawn_link" => "ec.runtime.process/start-linked",
        "spawn_monitor" => "ec.runtime.process/start-monitored",
        "is_pid" => "ec.runtime.process/process?",
        "whereis" => "ec.runtime.process/lookup",
        "monitor" => "ec.runtime.process/watch",
        "demonitor" => "ec.runtime.process/unwatch",
        "erase" => "ec.runtime.process/clear-local",
        "alias" => "ec.runtime.process/create-alias",
        "process_info" => "ec.runtime.process/info",
        "process_flag" => "ec.runtime.process/set-flag",
        "open_port" => "ec.runtime.process/open-port",
        "port_command" => "ec.runtime.process/write-port",
        "send_after" => "ec.runtime.timer/send-after",
        "cancel_timer" => "ec.runtime.timer/cancel",
        "node" => "ec.runtime.system/node",
        "nodes" => "ec.runtime.system/nodes",
        "memory" => "ec.runtime.system/memory",
        "system_info" => "ec.runtime.system/info",
        "garbage_collect" => "ec.runtime.system/collect",
        "yield" => "ec.runtime.system/yield",
        "unique_integer" => "ec.runtime.system/unique-id",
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
        "binary_to_integer" => "ec.data.convert/parse-integer",
        "list_to_integer" => "ec.data.convert/digits-to-integer",
        "integer_to_binary" => "ec.data.convert/format-integer",
        "float_to_binary" => "ec.data.convert/format-float",
        "atom_to_binary" => "ec.data.convert/atom-to-string",
        "atom_to_list" => "ec.data.convert/atom-to-list",
        "binary_to_atom" => "ec.data.convert/string-to-atom",
        "binary_to_existing_atom" => "ec.data.convert/string-to-existing-atom",
        "phash2" => "ec.io.crypto/term-hash",
        _ => return None,
    })
}

fn member<'a>(ns: &str, name: &'a str) -> &'a str {
    match (ns, name) {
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
        | "signal-condition" => "ec.core.condition",
        "bench-iters" => "ec.dev.benchmark",
        "dbsp-patch" => "ec.data.views",
        "begin-tx" | "stage-write" | "verify-tx" | "recover-tx!" | "commit-tx!"
        | "rollback-tx!" => "ec.code.transaction",
        "clear-examples!" | "register-example!" | "defexample" | "run-examples!" | "assert-eq!"
        | "*examples*" => "ec.dev.test",
        _ => return Err(format!("unresolved workbench member {name}")),
    })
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
                targets.insert("ec.dev.test");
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
                if parts.len() == 3 && scope.split.contains_key(self.sym(parts[2])) {
                    if self.text(id).contains(';') {
                        return Err("cannot split a commented quote".into());
                    }
                    scope
                        .quoted
                        .insert(self.sym(parts[2]).to_owned(), self.span(id));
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
        if matches!(ns, "ec.workbench" | "ec.dev.workbench") {
            if xs.len() != 3 || self.text(xs[1]) != ":as" || self.text(id).contains(';') {
                return Err("workbench split needs an explicit :as alias".into());
            }
            scope.split.insert(
                self.sym(xs[2]).to_string(),
                (self.span(id), Default::default()),
            );
        }
        if let Some(to) = destination(ns) {
            if !matches!(ns, "ec.workbench" | "ec.dev.workbench") {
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
                            | "ec.dev.workbench"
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
        if matches!(head, "quote" | "comment") || (!migrate && head == "syntax-quote") {
            return Ok(());
        }
        if migrate {
            // These keywords identify a callable only in the three-argument
            // dispatch form. Leave arbitrary data and dynamic targets untouched.
            if xs.len() == 4
                && (head == "ec.runtime.invoke/apply"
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
                    "ec.runtime.invoke/apply" | "ec.runtime.invoke/exported?"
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
                                "ui.controls"
                                    | "loom.controls"
                                    | "loom.ui"
                                    | "ui.kit"
                                    | "loom.kit"
                                    | "ec.ui.live-dom"
                                    | "ec.live-dom"
                                    | "ec.ui.web.reactive"
                                    | "ec.display.web.reactive"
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
                if ns == "erlang" && alias.is_none() && !scope.local_host {
                    if let Some(target) = native_operation(name) {
                        if self.text(id) == self.sym(id) {
                            edits.insert(self.span(id), target.to_owned());
                        }
                    }
                    return Ok(());
                }
                let migrated = destination(ns);
                let new_ns = if matches!(ns, "ec.workbench" | "ec.dev.workbench") {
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
            "(ec.core.tuple/element-at-1 1 (ec.core.tuple/from-list xs))"
        );
        assert_eq!(
            upgrade("(erlang/map_get k m) (erlang/apply m f args)"),
            "(ec.core.map/lookup k m) (ec.runtime.invoke/apply m f args)"
        );
        let data = r#"(ns app (:require [my.module :as erlang])) (erlang/self) 'erlang/send "erlang/get" :erlang/self"#;
        assert_eq!(upgrade(data), data);
        assert_eq!(
            upgrade("(defmacro m [a] `(erlang/hd ~a))"),
            "(defmacro m [a] `(ec.core.seq/first ~a))"
        );
    }
    #[test]
    fn migrate_literal_dispatch_only() {
        assert_eq!(
            upgrade("(erlang/apply :erlang :iolist_to_binary (list xs))"),
            "(ec.runtime.invoke/apply :ec.data.bytes :from-iolist (list xs))"
        );
        let data = "[:erlang :hd] '(erlang/apply :erlang :hd xs) (other/apply :erlang :hd xs)";
        assert_eq!(upgrade(data), data);
    }
    #[test]
    fn preserve_literate_bytes() {
        let old="旅😀 (ec.actor/call x)\r\n#+begin_src enchant\r\n(ns x (:require [deodorant :as d])) ; æ\r\n(d/deodorize x)\r\n#+end_src\r\n";
        let expected = old
            .replace("[deodorant", "[ec.code.smell")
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
        assert_eq!(upgrade("(ns a (:require [ec.live-dom :as page] [ec.ui.live-dom :as ui])) (ui/stop! (page/mount-app! x))"),"(ns a (:require [ec.display.web.reactive :as page])) (page/stop! (page/mount! x))");
    }
    #[test]
    fn split_quote() {
        for expr in ["'[ec.workbench :as wb]", "(quote [ec.workbench :as wb])"] {
            assert_eq!(upgrade(&format!("(require {expr}) (wb/bench-iters x) (wb/assert-eq! x x x)")),"(require '[ec.dev.benchmark] '[ec.dev.test]) (ec.dev.benchmark/bench-iters x) (ec.dev.test/assert-eq! x x x)");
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
    fn consolidate_ui() {
        let before = "(ns a (:require [ui.part :as p] [ui.parts.notebook :as n] [ui.kit :as k] [ui.controls :as c])) (k/button (c/button)) (ui.parts/table x) (loom.kit/badge x) (ec.runtime.invoke/apply :ui.kit :field xs)";
        let after = "(ns a (:require [ui.core :as p] [ui.components.notebook :as n] [ui.controls :as k])) (k/styled-button (k/button)) (ui.components/table x) (ui.controls/styled-badge x) (ec.runtime.invoke/apply :ui.controls :styled-field xs)";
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
        let expected = "(ns example (:require [ui.patterns :as m] [ui.patterns.entry.read :as r])) (ui.patterns/keyed x) (ui.patterns.browse/peek x) (ui.motifs/other x) 'ui.motif";
        assert_eq!(upgrade(input), expected);
        assert_eq!(upgrade(expected), expected);
    }

    #[test]
    fn ui_and_display_names_are_distinct() {
        let input = "(ns demo (:require [loom.ui :as ui] [ec.ui.gui :as gui] [loom.kit :as kit] [onnx :as ml])) (ui/button (gui/run (ec.ui.layout/size))) (kit/button x) (loom.paint/color) (ec.ui/start!) (onnx/backend) 'loom.kit";
        let expected = "(ns demo (:require [ui.controls :as ui] [ec.display.desktop :as gui] [ec.compute.onnx :as ml])) (ui/button (gui/run (ec.display.layout/size))) (ui/styled-button x) (ui.paint/color) (ec.display/start!) (ec.compute.onnx/backend) 'loom.kit";
        assert_eq!(upgrade(input), expected);
        assert_eq!(upgrade(expected), expected);
        assert_eq!(
            upgrade("(require '[ec.ui :as app]) (ec.runtime.invoke/apply :loom.parts :row xs)"),
            "(require '[ec.display :as app]) (ec.runtime.invoke/apply :ui.components :row xs)"
        );
    }
}
