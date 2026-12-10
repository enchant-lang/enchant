//! Structured, self-describing CLI specification, help renderer, and JSON schema
//! emitter for `ec` / `enchant-native`.
//!
//! Designed for two audiences simultaneously:
//!   - **Humans**: grouped, scannable help, per-command `--help`, typo suggestions,
//!     and subtle ANSI styling only on a TTY (honoring `NO_COLOR`).
//!   - **AI agents & tools**: `ec help --json` / `ec <cmd> --help --json` emits a
//!     deterministic machine-readable schema of every command, group, flag,
//!     subcommand, example, and `--json` capability, with clean stdout/stderr
//!     separation and exit codes (`0` = ok, `1` = runtime error, `2` = usage error).

use std::env;
use std::path::Path;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
pub const SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Group {
    Run,
    Check,
    Intel,
    Images,
    Servers,
    Internal,
}

impl Group {
    pub const ALL: &'static [Group] = &[
        Group::Run,
        Group::Check,
        Group::Intel,
        Group::Images,
        Group::Servers,
        Group::Internal,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Group::Run => "run",
            Group::Check => "check",
            Group::Intel => "intelligence",
            Group::Images => "images",
            Group::Servers => "servers",
            Group::Internal => "internal",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Group::Run => "RUN & DEVELOP",
            Group::Check => "CHECK & VERIFY",
            Group::Intel => "CODE INTELLIGENCE",
            Group::Images => "IMAGES",
            Group::Servers => "SERVERS & AGENTS",
            Group::Internal => "BENCHMARKS & INTERNAL",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct OptionSpec {
    pub short: Option<&'static str>,
    pub long: &'static str,
    pub arg: Option<&'static str>,
    pub description: &'static str,
}

#[derive(Debug, Clone, Copy)]
pub struct SubcommandSpec {
    pub name: &'static str,
    pub args: &'static str,
    pub summary: &'static str,
    pub legacy_alias: Option<&'static str>,
}

#[derive(Debug, Clone, Copy)]
pub struct CommandSpec {
    pub name: &'static str,
    pub group: Group,
    pub summary: &'static str,
    pub description: &'static str,
    pub usage: &'static str,
    pub supports_json: bool,
    pub options: &'static [OptionSpec],
    pub subcommands: &'static [SubcommandSpec],
    pub examples: &'static [&'static str],
    pub aliases: &'static [&'static str],
}

pub const GLOBAL_OPTIONS: &[OptionSpec] = &[
    OptionSpec {
        short: Some("-p"),
        long: "--path",
        arg: Some("DIR"),
        description: "Add a module load path (repeatable)",
    },
    OptionSpec {
        short: Some("-A"),
        long: "--alias",
        arg: Some("ALIASES"),
        description: "Activate env.ec/env.bl :aliases (e.g. -A:dev:test or --alias dev,test)",
    },
    OptionSpec {
        short: None,
        long: "--core",
        arg: Some("FILE"),
        description: "Override path to priv/boot/core.bl (or set ENCHANT_CORE_BL)",
    },
    OptionSpec {
        short: None,
        long: "--json",
        arg: None,
        description: "Emit machine-readable JSON output where supported (also `help --json`)",
    },
    OptionSpec {
        short: Some("-h"),
        long: "--help",
        arg: None,
        description: "Show help (use `<cmd> --help` or `help <cmd>` for details)",
    },
    OptionSpec {
        short: Some("-V"),
        long: "--version",
        arg: None,
        description: "Print version information",
    },
];

pub const COMMANDS: &[CommandSpec] = &[
    // ── RUN & DEVELOP ───────────────────────────────────────────────────────
    CommandSpec {
        name: "run",
        group: Group::Run,
        summary: "Run an .ec/.ec.org/.bl file, expression, or snapshot image",
        description: "Loads and executes an Enchant/Beam-Lisp source file (.ec, .ec.org, .bl, .bl.org, .bl.md), an inline expression, or runs against a pre-built snapshot image. Arguments after `--` are passed directly to the script.",
        usage: "{cli} run [OPTIONS] <file|expr> [-- args...]",
        supports_json: false,
        options: &[
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Add a module load path (repeatable)" },
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "Path to core.bl prelude" },
            OptionSpec { short: None, long: "--image", arg: Some("FILE"), description: "Run against a pre-built .ecimg snapshot" },
            OptionSpec { short: None, long: "--root", arg: Some("DIR"), description: "Change working directory before running" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} run hello.ec",
            "{cli} run notebook.ec.org",
            "{cli} run script.ec -- --arg1 value",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "eval",
        group: Group::Run,
        summary: "Evaluate an expression against core.bl (or a snapshot image)",
        description: "Evaluates one or more Enchant expressions with the standard core.bl environment booted and prints the resulting value.",
        usage: "{cli} eval [OPTIONS] <expr>",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "Path to core.bl prelude" },
            OptionSpec { short: None, long: "--image", arg: Some("FILE"), description: "Evaluate inside a pre-built .ecimg snapshot" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} eval '(+ 20 22)'",
            "{cli} eval '(map inc [1 2 3])'",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "repl",
        group: Group::Run,
        summary: "Start an interactive Enchant REPL (or `--socket` for TCP/Unix)",
        description: "Boots an interactive Enchant session with multi-line S-expression balancing, `*1`/`*2`/`*3`/`*e` history vars, and `:help`, `:ns`, `:vars`, `:load`, `:reset`, `:quit` meta-commands. Works standalone with the embedded core prelude. Pass `--socket` to start a socket REPL.",
        usage: "{cli} repl [OPTIONS]",
        supports_json: false,
        options: &[
            OptionSpec { short: Some("-i"), long: "--init", arg: Some("FILE"), description: "Pre-load an .ec/.ec.org/.bl file into the REPL session" },
            OptionSpec { short: None, long: "--image", arg: Some("FILE"), description: "Boot the REPL from a pre-built .ecimg snapshot" },
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Add a module load path (repeatable)" },
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "Override path to core.bl prelude" },
            OptionSpec { short: None, long: "--socket", arg: Some("ADDR"), description: "Start a TCP ([host:]port) or Unix socket REPL instead of stdio" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} repl",
            "{cli} repl --init app.ec",
            "{cli} repl --socket 127.0.0.1:1666",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "tasks",
        group: Group::Run,
        summary: "List project tasks declared in env.ec / env.bl",
        description: "Inspects `:tasks` and `:aliases` in the nearest `env.ec` (or legacy `env.bl`) without executing any code. Run any task with `ec <task>` or `ec task <name>`.",
        usage: "{cli} tasks [--all] [--json] [-f <manifest>]",
        supports_json: true,
        options: &[
            OptionSpec { short: Some("-a"), long: "--all", arg: None, description: "Include private (`:private true` or `-`-prefixed) tasks" },
            OptionSpec { short: Some("-f"), long: "--manifest", arg: Some("FILE"), description: "Use a specific env.ec / env.bl manifest file" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON task catalog (for agents & tools)" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} tasks",
            "{cli} tasks --all --json",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "task",
        group: Group::Run,
        summary: "Run (or plan) a task and its :depends DAG from env.ec / env.bl",
        description: "Executes a project task (`:run`, inline `:task`, `:shell`, or `:fn`) after running its deduplicated `:depends` DAG. Skips tasks whose `:inputs` are older than `:outputs` unless `--force` is passed. Tasks that do not shadow a built-in command can also be invoked directly as `ec <name>`.",
        usage: "{cli} task [OPTIONS] <name> [-- args...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--plan", arg: None, description: "Show the resolved DAG execution plan without running (alias: --dry-run)" },
            OptionSpec { short: None, long: "--force", arg: None, description: "Bypass :inputs/:outputs up-to-date caching" },
            OptionSpec { short: Some("-f"), long: "--manifest", arg: Some("FILE"), description: "Use a specific env.ec / env.bl manifest file" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON plan or execution summary" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} task build",
            "{cli} task --plan --json test",
            "{cli} demo",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "test",
        group: Group::Run,
        summary: "Discover and run *_test.ec / *_test.bl files",
        description: "Discovers *_test.ec, *_test.bl, *_test.ec.org, and *_test.bl.org files (defaulting to `test/ec`) and runs each in an isolated runtime.",
        usage: "{cli} test [--json] [paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON pass/fail report" },
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "Path to core.bl prelude" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} test",
            "{cli} test --json test/ec",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "serve",
        group: Group::Run,
        summary: "Start an Enchant web or application server",
        description: "Runs an Enchant application entry point and keeps the process alive while active HTTP/server listeners remain running.",
        usage: "{cli} serve [OPTIONS] <app.ec|app.bl> [-- args...]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--port", arg: Some("PORT"), description: "Set PORT environment variable for the server" },
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Add a module load path (repeatable)" },
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "Path to core.bl prelude" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} serve --port 8080 app.ec",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "watch",
        group: Group::Run,
        summary: "Watch files and run `gate` automatically on save",
        description: "Lightweight (~4 MB RSS) save-loop watcher that runs `gate` (and optionally executes files with `--run`) whenever tracked files change.",
        usage: "{cli} watch [OPTIONS] <paths...>",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--run", arg: None, description: "Also evaluate changed files via `probe`" },
            OptionSpec { short: None, long: "--git", arg: Some("REV"), description: "Include semantic drift check against a git revision" },
            OptionSpec { short: None, long: "--no-radar", arg: None, description: "Skip corpus overlap radar check" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} watch src/ --run",
            "{cli} watch --git HEAD app.ec",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "probe",
        group: Group::Run,
        summary: "Boot a file and inspect return value, timing, purity, and FBIP",
        description: "Loads a source file in a fresh runtime, optionally evaluates `--expr`, and reports return value, elapsed microseconds, ANF purity ratio, FBIP reuse hits, and peak RSS.",
        usage: "{cli} probe [OPTIONS] <file>",
        supports_json: true,
        options: &[
            OptionSpec { short: Some("-e"), long: "--expr", arg: Some("EXPR"), description: "Evaluate an expression after loading the file" },
            OptionSpec { short: None, long: "--no-fuel", arg: None, description: "Disable default 5M step evaluation fuel cap" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON telemetry" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} probe --json hello.ec",
            "{cli} probe app.ec --expr '(my-fn 42)'",
        ],
        aliases: &[],
    },

    // ── CHECK & VERIFY ──────────────────────────────────────────────────────
    CommandSpec {
        name: "check",
        group: Group::Check,
        summary: "Fast syntax, ANF lowering, and fact check",
        description: "Parses, lowers to flat ANF, and runs the fact pass across all files/directories provided.",
        usage: "{cli} check [--json] <paths...>",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON diagnostics" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} check app.ec",
            "{cli} check --json src/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "lint",
        group: Group::Check,
        summary: "Static linter (including datalog N+1 read detection)",
        description: "Scans ANF definitions for static anti-patterns such as datalog reads inside loops (`datalog/n+1-read`).",
        usage: "{cli} lint [--json] <paths...>",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON findings" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} lint priv/",
            "{cli} lint --json src/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "verify",
        group: Group::Check,
        summary: "Static and deep proof verification (IC3/PDR, AARA, QTT)",
        description: "Verifies purity, borrow eligibility, and (with `--deep`) kernel-checked loop invariants (IC3/PDR), heap bounds (AARA), QTT linearity, and concolic hazard witnesses.",
        usage: "{cli} verify [OPTIONS] <paths...>",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--deep", arg: None, description: "Run deep IC3/PDR, AARA, QTT, and concolic checks" },
            OptionSpec { short: None, long: "--strict", arg: None, description: "Exit non-zero if any warnings or witnesses are found" },
            OptionSpec { short: None, long: "--emit-repro", arg: None, description: "Emit executable reproducer examples for witnesses (implies --deep)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON verification report" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} verify --deep --strict app.ec",
            "{cli} verify --json src/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "gate",
        group: Group::Check,
        summary: "Unified pre-flight check (check + lint + verify + radar/drift/run)",
        description: "Runs check, lint, verify, optional overlap radar (when .ecidx exists), optional git drift, and optional live execution in one fast call.",
        usage: "{cli} gate [OPTIONS] <paths...>",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--git", arg: Some("REV"), description: "Check semantic drift against git revision (e.g. HEAD)" },
            OptionSpec { short: None, long: "--run", arg: None, description: "Also execute target files via `probe`" },
            OptionSpec { short: None, long: "--no-radar", arg: None, description: "Skip corpus overlap radar check" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON summary" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} gate --git HEAD --run --json app.ec",
        ],
        aliases: &[],
    },

    // ── CODE INTELLIGENCE ───────────────────────────────────────────────────
    CommandSpec {
        name: "ask",
        group: Group::Intel,
        summary: "Query code by natural language or call-graph question",
        description: "Unified code-intelligence entrypoint. Accepts either a structured graph query (`callers`, `impact`, `reachable`, `symbols`, `dead-code`) or a free-form natural-language search query.",
        usage: "{cli} ask [OPTIONS] <question|callers|impact|reachable|symbols|dead-code> [target] [paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Use a specific .ecidx index file" },
            OptionSpec { short: None, long: "--pure", arg: None, description: "Restrict natural-language search results to pure functions" },
            OptionSpec { short: Some("-k"), long: "--top-k", arg: Some("N"), description: "Maximum number of results to return (default: 8)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON results" },
        ],
        subcommands: &[
            SubcommandSpec { name: "callers", args: "<target> [paths...]", summary: "Direct callers of a symbol", legacy_alias: None },
            SubcommandSpec { name: "impact", args: "<target> [paths...]", summary: "Transitively impacted functions", legacy_alias: None },
            SubcommandSpec { name: "reachable", args: "<target> [paths...]", summary: "Transitively reachable callees", legacy_alias: None },
            SubcommandSpec { name: "symbols", args: "[paths...]", summary: "List indexed definitions with arity & purity", legacy_alias: None },
            SubcommandSpec { name: "dead-code", args: "[paths...]", summary: "Find unreferenced private definitions", legacy_alias: None },
        ],
        examples: &[
            "{cli} ask \"validate transaction schema\" priv/",
            "{cli} ask --json impact datom.tx/validate priv/",
            "{cli} ask callers core/map priv/boot",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "search",
        group: Group::Intel,
        summary: "Semantic + BM25 + ANF code search",
        description: "Searches indexed functions using hybrid semantic embeddings, BM25 lexical matching, and ANF structural features.",
        usage: "{cli} search [OPTIONS] <query> [paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Use a specific .ecidx index file" },
            OptionSpec { short: None, long: "--pure", arg: None, description: "Filter to pure functions only" },
            OptionSpec { short: Some("-k"), long: "--top-k", arg: Some("N"), description: "Number of top hits to return (default: 8)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON hits" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} search --pure -k 5 \"parse edn\" priv/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "similar",
        group: Group::Intel,
        summary: "Find structurally and semantically similar functions",
        description: "Finds functions across the indexed corpus that are structurally (ANF) and semantically closest to a target function.",
        usage: "{cli} similar [OPTIONS] <fn> [paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Use a specific .ecidx index file" },
            OptionSpec { short: Some("-k"), long: "--top-k", arg: Some("N"), description: "Number of matches to return (default: 8)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON matches" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} similar --json datom.tx/validate priv/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "clones",
        group: Group::Intel,
        summary: "Find cross-namespace algorithmic clone pairs",
        description: "Detects pairs of functions in different namespaces with high ANF structural similarity.",
        usage: "{cli} clones [OPTIONS] [paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Use a specific .ecidx index file" },
            OptionSpec { short: Some("-k"), long: "--top-k", arg: Some("N"), description: "Maximum clone pairs to show (default: 12)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON clone pairs" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} clones --json priv/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "index",
        group: Group::Intel,
        summary: "Build or incrementally update the .ecidx code index",
        description: "Indexes Enchant/Beam-Lisp source files into `.enchant-cache/code.ecidx` (or `--out`) for sub-millisecond `ask`, `search`, `radar`, `daemon`, and `mcp` queries.",
        usage: "{cli} index [OPTIONS] <paths...>",
        supports_json: true,
        options: &[
            OptionSpec { short: Some("-o"), long: "--out", arg: Some("FILE"), description: "Output .ecidx path (default: .enchant-cache/code.ecidx)" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON index stats" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} index priv/",
            "{cli} index --json -o code.ecidx src/",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "radar",
        group: Group::Intel,
        summary: "Detect overlap between a file and the indexed corpus",
        description: "Scans every function in `<file>` against the indexed corpus to flag duplicated or overlapping functionality before committing.",
        usage: "{cli} radar [OPTIONS] <file> [corpus-paths...]",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--threshold", arg: Some("FLOAT"), description: "Similarity threshold (default: 0.72)" },
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Use a specific .ecidx index file" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON overlap report" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} radar --threshold 0.75 --json new_module.ec",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "drift",
        group: Group::Intel,
        summary: "Detect semantic and contract drift between file versions",
        description: "Compares ANF signatures, purity, arity, and structure between two files or between a git revision and the current working copy.",
        usage: "{cli} drift [--json] (<old> <new> | --git <rev> <file>)",
        supports_json: true,
        options: &[
            OptionSpec { short: None, long: "--git", arg: Some("REV"), description: "Compare <file> against git revision <rev>" },
            OptionSpec { short: None, long: "--json", arg: None, description: "Emit structured JSON drift report" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} drift --git HEAD --json src/app.ec",
            "{cli} drift old.ec new.ec",
        ],
        aliases: &[],
    },

    // ── IMAGES ──────────────────────────────────────────────────────────────
    CommandSpec {
        name: "image",
        group: Group::Images,
        summary: "Build, run, or execute .ecimg world snapshots",
        description: "Manages pre-compiled `.ecimg` world snapshots for instant cold start. Passing an entry file directly (`image <entry.ec>`) is shorthand for `image build <entry.ec>`.",
        usage: "{cli} image <build|run|exec> [ARGS...]",
        supports_json: false,
        options: &[
            OptionSpec { short: Some("-o"), long: "--out", arg: Some("FILE"), description: "(build) Output .ecimg file (default: world.ecimg)" },
            OptionSpec { short: Some("-I"), long: "--include", arg: Some("DIR"), description: "(build) Add load path directory" },
            OptionSpec { short: None, long: "--shake", arg: None, description: "(build) Tree-shake unreachable functions (pair with --root=ns/fn)" },
            OptionSpec { short: None, long: "--keep-repl", arg: None, description: "(build) Retain all definitions and macros for interactive eval" },
            OptionSpec { short: None, long: "--root", arg: Some("NS/FN"), description: "(build) Keep root entrypoint when shaking (--root=ns/fn)" },
            OptionSpec { short: None, long: "--prewarm", arg: Some("NS/FN"), description: "(build) Invoke a function before snapshotting (--prewarm=ns/fn)" },
            OptionSpec { short: None, long: "--core", arg: Some("FILE"), description: "(build) Override core.bl path (--core=path)" },
        ],
        subcommands: &[
            SubcommandSpec { name: "build", args: "<entry.ec> [-o out.ecimg] [opts...]", summary: "Compile & snapshot an entrypoint into an .ecimg file", legacy_alias: None },
            SubcommandSpec { name: "run", args: "<file.ecimg> [expr]", summary: "Load a snapshot and optionally evaluate an expression", legacy_alias: Some("run-image") },
            SubcommandSpec { name: "exec", args: "<file.ecimg> <expr> [-- args...]", summary: "Execute an expression in a snapshot with script argv", legacy_alias: Some("exec-image") },
        ],
        examples: &[
            "{cli} image build app.ec -o app.ecimg",
            "{cli} image run app.ecimg '(main)'",
            "{cli} image exec app.ecimg '(main)' -- --port 8080",
        ],
        aliases: &["run-image", "exec-image"],
    },

    // ── SERVERS & AGENTS ────────────────────────────────────────────────────
    CommandSpec {
        name: "socket-repl",
        group: Group::Servers,
        summary: "Start a TCP or Unix-socket REPL server (plain text, nc/inf-clojure)",
        description: "Serves a live shared Enchant REPL over TCP (default 127.0.0.1:1666) or a Unix domain socket (`--socket /path/to/repl.sock`). Supports multiple clients, multi-line forms, stdout capture, and `:repl/quit`.",
        usage: "{cli} socket-repl [OPTIONS] [[HOST:]PORT | SOCKET_PATH]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--host", arg: Some("HOST"), description: "TCP bind host (default: 127.0.0.1)" },
            OptionSpec { short: None, long: "--port", arg: Some("PORT"), description: "TCP bind port (default: 1666; 0 for ephemeral)" },
            OptionSpec { short: None, long: "--socket", arg: Some("PATH"), description: "Bind a Unix domain socket instead of TCP" },
            OptionSpec { short: Some("-i"), long: "--init", arg: Some("FILE"), description: "Pre-load an .ec/.ec.org/.bl file on startup" },
            OptionSpec { short: None, long: "--image", arg: Some("FILE"), description: "Boot from a pre-built .ecimg snapshot" },
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Add a module load path (repeatable)" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} socket-repl 1666",
            "{cli} socket-repl --socket /tmp/enchant-repl.sock",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "nrepl-server",
        group: Group::Servers,
        summary: "Start a bencode nREPL server over TCP or Unix socket (CIDER/Calva/brepl)",
        description: "Runs a zero-dependency bencode nREPL server supporting `clone`, `close`, `describe`, `eval`, `load-file`, `ls-sessions`, `completions`/`complete`, `info`/`lookup`, `interrupt`, and `stdin`. Listens on TCP (default 127.0.0.1:1667, writing `.nrepl-port`) or a Unix domain socket (`--socket`).",
        usage: "{cli} nrepl-server [OPTIONS] [[HOST:]PORT | SOCKET_PATH]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--host", arg: Some("HOST"), description: "TCP bind host (default: 127.0.0.1)" },
            OptionSpec { short: None, long: "--port", arg: Some("PORT"), description: "TCP bind port (default: 1667; 0 for ephemeral)" },
            OptionSpec { short: None, long: "--socket", arg: Some("PATH"), description: "Bind a Unix domain socket (`nrepl+unix://`) instead of TCP" },
            OptionSpec { short: None, long: "--port-file", arg: Some("FILE"), description: "Write bound TCP port to FILE (default: .nrepl-port)" },
            OptionSpec { short: None, long: "--no-port-file", arg: None, description: "Do not write a .nrepl-port file" },
            OptionSpec { short: Some("-i"), long: "--init", arg: Some("FILE"), description: "Pre-load an .ec/.ec.org/.bl file on startup" },
            OptionSpec { short: None, long: "--image", arg: Some("FILE"), description: "Boot from a pre-built .ecimg snapshot" },
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Add a module load path (repeatable)" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} nrepl-server",
            "{cli} nrepl-server 127.0.0.1:7888",
            "{cli} nrepl-server --socket /tmp/enchant-nrepl.sock",
        ],
        aliases: &["nrepl"],
    },
    CommandSpec {
        name: "lsp",
        group: Group::Servers,
        summary: "Run Language Server Protocol (LSP) server over stdio",
        description: "Zero-dependency LSP JSON-RPC 2.0 server backed by the flat Reader, ANF Arena, FactTable, and verifier (live diagnostics, proof hover, outline, definitions, references, codeLens).",
        usage: "{cli} lsp [--self-test]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--self-test", arg: None, description: "Run built-in end-to-end LSP self-test and exit" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} lsp",
            "{cli} lsp --self-test",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "mcp",
        group: Group::Servers,
        summary: "Run Model Context Protocol (MCP) JSON-RPC server over stdio",
        description: "Exposes Enchant code-intelligence and verification tools to AI coding agents over newline-delimited JSON-RPC 2.0 stdio.",
        usage: "{cli} mcp [OPTIONS]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Path to .ecidx code index" },
            OptionSpec { short: None, long: "--root", arg: Some("DIR"), description: "Workspace root directory" },
            OptionSpec { short: None, long: "--self-test", arg: None, description: "Run built-in MCP stdio self-test and exit" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} mcp --root .",
            "{cli} mcp --self-test",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "daemon",
        group: Group::Servers,
        summary: "Run persistent epoll HTTP + MCP code-intelligence daemon",
        description: "Keeps the .ecidx index and reverse call graph hot in memory, serving sub-5ms HTTP endpoints (/health, /ask, /impact, /radar) and POST /mcp.",
        usage: "{cli} daemon [OPTIONS] [paths...]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--port", arg: Some("PORT"), description: "HTTP listen port (default: 7420)" },
            OptionSpec { short: None, long: "--index", arg: Some("FILE"), description: "Path to .ecidx index" },
            OptionSpec { short: None, long: "--self-test", arg: None, description: "Run built-in daemon self-test and exit" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} daemon --port 7420",
            "{cli} daemon --self-test",
        ],
        aliases: &[],
    },
    CommandSpec {
        name: "realm",
        group: Group::Servers,
        summary: "Run multi-tenant isolated Enchant realm daemon",
        description: "Starts a Unix-socket multi-tenant realm process capable of mounting and hot-reloading isolated Enchant tenant worlds.",
        usage: "{cli} realm start [OPTIONS]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--root", arg: Some("DIR"), description: "Default tenant root directory" },
            OptionSpec { short: None, long: "--socket", arg: Some("PATH"), description: "Unix domain socket path" },
            OptionSpec { short: None, long: "--entry", arg: Some("FILE"), description: "Initial tenant entry file to mount" },
            OptionSpec { short: Some("-p"), long: "--path", arg: Some("DIR"), description: "Extra load path (repeatable)" },
        ],
        subcommands: &[
            SubcommandSpec { name: "start", args: "[--root DIR] [--socket PATH] [--entry FILE]", summary: "Start the realm Unix-socket supervisor", legacy_alias: None },
        ],
        examples: &[
            "{cli} realm start --root . --entry app.ec",
        ],
        aliases: &[],
    },

    CommandSpec {
        name: "man",
        group: Group::Run,
        summary: "Open the built-in ec(1) manual page (or emit roff)",
        description: "Opens the built-in ec(1) manual page in `man` when run interactively in a terminal. When piped, redirected, or passed `--roff`/`-o`, emits raw roff source so you can install it to your MANPATH.",
        usage: "{cli} man [--roff] [--out <ec.1>]",
        supports_json: false,
        options: &[
            OptionSpec { short: None, long: "--roff", arg: None, description: "Always print raw roff source to stdout (even on a TTY)" },
            OptionSpec { short: Some("-o"), long: "--out", arg: Some("FILE"), description: "Write the manual page roff source to FILE" },
        ],
        subcommands: &[],
        examples: &[
            "{cli} man",
            "{cli} man -o ~/.local/share/man/man1/ec.1",
            "{cli} man --roff | man -l -",
        ],
        aliases: &[],
    },

    // ── BENCHMARKS & INTERNAL ───────────────────────────────────────────────
    CommandSpec {
        name: "bench",
        group: Group::Internal,
        summary: "Run compiler & runtime benchmarks (reader|corpus|kernels|memory)",
        description: "Grouped benchmark suite for reader throughput, full corpus compilation, Tier-0/Tier-1 JIT kernels, and FBIP/actor memory behavior. Legacy top-level `bench-*` names remain supported as aliases.",
        usage: "{cli} bench <reader|corpus|kernels|memory> [ARGS...]",
        supports_json: false,
        options: &[],
        subcommands: &[
            SubcommandSpec { name: "reader", args: "[priv/boot/reader.bl]", summary: "Matched reader + ANF + Core Erlang benchmark", legacy_alias: Some("bench-reader") },
            SubcommandSpec { name: "corpus", args: "[priv]", summary: "Compile full Enchant corpus front-to-Core", legacy_alias: Some("bench-corpus") },
            SubcommandSpec { name: "kernels", args: "<kernels.bl> <compiler.bl>", summary: "Tier-0 VM + Tier-1 x86_64 JIT kernel benchmark", legacy_alias: Some("bench-kernels") },
            SubcommandSpec { name: "memory", args: "[priv/boot/reader.bl]", summary: "Perceus FBIP, lazy ANF map view, and 100k actor benchmark", legacy_alias: Some("bench-memory") },
        ],
        examples: &[
            "{cli} bench reader priv/boot/reader.bl",
            "{cli} bench corpus priv",
        ],
        aliases: &["bench-reader", "bench-corpus", "bench-kernels", "bench-memory"],
    },
    CommandSpec {
        name: "dev",
        group: Group::Internal,
        summary: "Internal compiler diagnostics & research verification tracks",
        description: "Internal development harnesses, core bootstrap checks, demand-paging fixture builder, and research tracks. Legacy top-level names remain supported as hidden aliases.",
        usage: "{cli} dev <subcommand> [ARGS...]",
        supports_json: false,
        options: &[],
        subcommands: &[
            SubcommandSpec { name: "boot-core", args: "[priv/boot/core.bl]", summary: "Verify native core.bl bootstrap", legacy_alias: Some("boot-core") },
            SubcommandSpec { name: "build-image", args: "<out.ecimg>", summary: "Build 16 MB demand-paging benchmark fixture image", legacy_alias: Some("build-image") },
            SubcommandSpec { name: "horizons", args: "[repo-root]", summary: "Run all Horizons verification probes", legacy_alias: Some("horizons") },
            SubcommandSpec { name: "track3a", args: "", summary: "Run Track 3a verification harness", legacy_alias: Some("track3a") },
            SubcommandSpec { name: "track3b", args: "", summary: "Run Track 3b AOT comparison harness", legacy_alias: Some("track3b") },
            SubcommandSpec { name: "track4", args: "", summary: "Run Track 4 evaluation harness", legacy_alias: Some("track4") },
            SubcommandSpec { name: "track6", args: "[--no-gpu]", summary: "Run Track 6 dispatch harness", legacy_alias: Some("track6") },
        ],
        examples: &[
            "{cli} dev boot-core priv/boot/core.bl",
            "{cli} dev track4",
        ],
        aliases: &["boot-core", "build-image", "horizons", "track3a", "track3b", "track4", "track6"],
    },
];

/// Determine display CLI name (`ec` when invoked via `bin/ec` or symlink named `ec`,
/// otherwise basename of `argv[0]`).
pub fn detect_cli_name(argv0: &str) -> String {
    if let Ok(v) = env::var("ENCHANT_CLI_NAME") {
        let trimmed = v.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    Path::new(argv0)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("ec")
        .to_string()
}

/// Returns true if `-h` or `--help` appears in `args` before any `--` separator.
pub fn has_help_flag(args: &[String]) -> bool {
    for a in args {
        if a == "--" {
            break;
        }
        if a == "-h" || a == "--help" {
            return true;
        }
    }
    false
}

/// Returns true if `--json` appears in `args` before any `--` separator.
pub fn has_json_flag(args: &[String]) -> bool {
    for a in args {
        if a == "--" {
            break;
        }
        if a == "--json" {
            return true;
        }
    }
    false
}

pub fn stdout_is_tty() -> bool {
    #[cfg(unix)]
    {
        extern "C" {
            fn isatty(fd: i32) -> i32;
        }
        unsafe { isatty(1) != 0 }
    }
    #[cfg(not(unix))]
    {
        false
    }
}

fn use_color() -> bool {
    if env::var_os("NO_COLOR").is_some() {
        return false;
    }
    if env::var("TERM").map(|t| t == "dumb").unwrap_or(false) {
        return false;
    }
    stdout_is_tty()
}

struct Style {
    bold: &'static str,
    dim: &'static str,
    cyan: &'static str,
    yellow: &'static str,
    green: &'static str,
    reset: &'static str,
}

impl Style {
    fn detect() -> Self {
        if use_color() {
            Self {
                bold: "\x1b[1m",
                dim: "\x1b[2m",
                cyan: "\x1b[36m",
                yellow: "\x1b[33m",
                green: "\x1b[32m",
                reset: "\x1b[0m",
            }
        } else {
            Self {
                bold: "",
                dim: "",
                cyan: "",
                yellow: "",
                green: "",
                reset: "",
            }
        }
    }
}

pub fn find_command(name: &str) -> Option<&'static CommandSpec> {
    COMMANDS
        .iter()
        .find(|c| c.name == name || c.aliases.iter().any(|&a| a == name))
}

pub fn print_version(cli: &str, json_mode: bool) {
    if json_mode {
        println!(
            "{{\"name\":\"enchant-native\",\"cli\":\"{}\",\"version\":\"{}\",\"schema_version\":{}}}",
            json_escape(cli),
            json_escape(VERSION),
            SCHEMA_VERSION
        );
    } else {
        println!("{} {} (enchant-native)", cli, VERSION);
    }
}

pub fn print_root_help(cli: &str) {
    let st = Style::detect();
    println!(
        "{}{}{} — Enchant native runtime, verifier, and code-intelligence CLI",
        st.bold, cli, st.reset
    );
    println!(
        "{}Runs plain .ec and literate .ec.org (Org-mode) files standalone with an embedded core prelude.{}\n",
        st.dim, st.reset
    );
    println!("{}USAGE:{}", st.yellow, st.reset);
    println!("  {} [GLOBAL OPTIONS] <COMMAND> [ARGS...]\n", cli);

    println!("{}QUICK START (works anywhere, no local repo required):{}", st.yellow, st.reset);
    let qs = [
        (format!("{} repl", cli), "Start an interactive REPL immediately"),
        (format!("{} eval '(map inc [1 2 3])'", cli), "Evaluate a one-shot expression"),
        (format!("{} run hello.ec", cli), "Run an .ec or literate .ec.org file"),
        (format!("{} tasks", cli), "List project tasks from env.ec / env.bl"),
        (format!("{} nrepl-server", cli), "Start an nREPL server for CIDER/Calva/brepl"),
        (format!("{} gate --json app.ec", cli), "Run check + lint + verify as JSON"),
        (format!("{} man", cli), "Open the full built-in manual page"),
    ];
    for (cmd_str, desc) in &qs {
        println!("  {}{:<34}{} {}", st.cyan, cmd_str, st.reset, desc);
    }
    println!();

    for &group in Group::ALL {
        println!("{}{}:{}", st.yellow, group.title(), st.reset);
        for cmd in COMMANDS.iter().filter(|c| c.group == group) {
            let badge = if cmd.supports_json {
                format!(" {}[--json]{}", st.dim, st.reset)
            } else {
                String::new()
            };
            println!(
                "  {}{:<13}{} {}{}",
                st.cyan, cmd.name, st.reset, cmd.summary, badge
            );
        }
        println!();
    }

    println!("{}GLOBAL OPTIONS:{}", st.yellow, st.reset);
    for opt in GLOBAL_OPTIONS {
        let flag = format_option_label(opt);
        println!("  {}{:<22}{} {}", st.green, flag, st.reset, opt.description);
    }
    println!();
    println!("{}FILES & ENVIRONMENT:{}", st.yellow, st.reset);
    println!("  Sources: *.ec (plain), *.ec.org (literate Org `#+begin_src enchant`), legacy *.bl");
    println!("  Config:  optional env.ec (or env.bl) for :paths, :deps, :aliases, :tasks, and :env");
    println!("  Prelude: core.bl is embedded; set ENCHANT_CORE_BL or --core only to override\n");
    println!(
        "{}More help:  `{} help <cmd>` | `{} <cmd> --help` | `{} man` | `{} help --json`{}",
        st.dim, cli, cli, cli, cli, st.reset
    );
}

pub fn print_command_help(cli: &str, target: &str) -> Result<(), String> {
    let Some(cmd) = find_command(target) else {
        return Err(format_unknown_command(cli, target));
    };
    let st = Style::detect();
    let badge = if cmd.supports_json { "  [--json]" } else { "" };
    println!(
        "{}{} {}{} — {}{}\n",
        st.bold, cli, cmd.name, st.reset, cmd.summary, badge
    );
    println!("{}\n", cmd.description);

    println!("{}USAGE:{}", st.yellow, st.reset);
    println!("  {}\n", cmd.usage.replace("{cli}", cli));

    if !cmd.subcommands.is_empty() {
        println!("{}SUBCOMMANDS:{}", st.yellow, st.reset);
        for sc in cmd.subcommands {
            let lhs = if sc.args.is_empty() {
                sc.name.to_string()
            } else {
                format!("{} {}", sc.name, sc.args)
            };
            let alias_note = match sc.legacy_alias {
                Some(a) => format!(" {}(alias: {}){}", st.dim, a, st.reset),
                None => String::new(),
            };
            println!(
                "  {}{:<30}{} {}{}",
                st.cyan, lhs, st.reset, sc.summary, alias_note
            );
        }
        println!();
    }

    if !cmd.options.is_empty() {
        println!("{}OPTIONS:{}", st.yellow, st.reset);
        for opt in cmd.options {
            let flag = format_option_label(opt);
            println!("  {}{:<24}{} {}", st.green, flag, st.reset, opt.description);
        }
        println!();
    }

    if !cmd.examples.is_empty() {
        println!("{}EXAMPLES:{}", st.yellow, st.reset);
        for ex in cmd.examples {
            println!("  {}", ex.replace("{cli}", cli));
        }
        println!();
    }

    if !cmd.aliases.is_empty() {
        println!(
            "{}COMPAT ALIASES:{} {}",
            st.dim,
            st.reset,
            cmd.aliases.join(", ")
        );
    }
    Ok(())
}

fn format_option_label(opt: &OptionSpec) -> String {
    let mut s = match opt.short {
        Some(sh) => format!("{}, {}", sh, opt.long),
        None => format!("    {}", opt.long),
    };
    if let Some(arg) = opt.arg {
        s.push(' ');
        s.push('<');
        s.push_str(arg);
        s.push('>');
    }
    s
}

pub fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn option_to_json(opt: &OptionSpec) -> String {
    let short = match opt.short {
        Some(s) => format!("\"{}\"", json_escape(s)),
        None => "null".to_string(),
    };
    let arg = match opt.arg {
        Some(a) => format!("\"{}\"", json_escape(a)),
        None => "null".to_string(),
    };
    format!(
        "{{\"short\":{},\"long\":\"{}\",\"arg\":{},\"description\":\"{}\"}}",
        short,
        json_escape(opt.long),
        arg,
        json_escape(opt.description)
    )
}

fn subcommand_to_json(sc: &SubcommandSpec) -> String {
    let alias = match sc.legacy_alias {
        Some(a) => format!("\"{}\"", json_escape(a)),
        None => "null".to_string(),
    };
    format!(
        "{{\"name\":\"{}\",\"args\":\"{}\",\"summary\":\"{}\",\"legacy_alias\":{}}}",
        json_escape(sc.name),
        json_escape(sc.args),
        json_escape(sc.summary),
        alias
    )
}

fn command_to_json(cli: &str, cmd: &CommandSpec) -> String {
    let opts: Vec<String> = cmd.options.iter().map(option_to_json).collect();
    let subs: Vec<String> = cmd.subcommands.iter().map(subcommand_to_json).collect();
    let examples: Vec<String> = cmd
        .examples
        .iter()
        .map(|e| format!("\"{}\"", json_escape(&e.replace("{cli}", cli))))
        .collect();
    let aliases: Vec<String> = cmd
        .aliases
        .iter()
        .map(|a| format!("\"{}\"", json_escape(a)))
        .collect();
    format!(
        "{{\"name\":\"{}\",\"group\":\"{}\",\"summary\":\"{}\",\"description\":\"{}\",\"usage\":\"{}\",\"supports_json\":{},\"options\":[{}],\"subcommands\":[{}],\"examples\":[{}],\"aliases\":[{}]}}",
        json_escape(cmd.name),
        cmd.group.id(),
        json_escape(cmd.summary),
        json_escape(cmd.description),
        json_escape(&cmd.usage.replace("{cli}", cli)),
        cmd.supports_json,
        opts.join(","),
        subs.join(","),
        examples.join(","),
        aliases.join(",")
    )
}

pub fn print_help_json(cli: &str, maybe_cmd: Option<&str>) -> Result<(), String> {
    if let Some(target) = maybe_cmd {
        let Some(cmd) = find_command(target) else {
            return Err(format_unknown_command(cli, target));
        };
        println!(
            "{{\"schema_version\":{},\"cli\":\"{}\",\"binary\":\"enchant-native\",\"version\":\"{}\",\"command\":{}}}",
            SCHEMA_VERSION,
            json_escape(cli),
            json_escape(VERSION),
            command_to_json(cli, cmd)
        );
        return Ok(());
    }
    let gopts: Vec<String> = GLOBAL_OPTIONS.iter().map(option_to_json).collect();
    let cmds: Vec<String> = COMMANDS.iter().map(|c| command_to_json(cli, c)).collect();
    println!(
        "{{\"schema_version\":{},\"cli\":\"{}\",\"binary\":\"enchant-native\",\"version\":\"{}\",\"global_options\":[{}],\"commands\":[{}]}}",
        SCHEMA_VERSION,
        json_escape(cli),
        json_escape(VERSION),
        gopts.join(","),
        cmds.join(",")
    );
    Ok(())
}

fn edit_distance(a: &str, b: &str) -> usize {
    let av: Vec<char> = a.chars().collect();
    let bv: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=bv.len()).collect();
    let mut cur = vec![0usize; bv.len() + 1];
    for (i, &ca) in av.iter().enumerate() {
        cur[0] = i + 1;
        for (j, &cb) in bv.iter().enumerate() {
            let cost = usize::from(ca != cb);
            cur[j + 1] = (prev[j + 1] + 1)
                .min(cur[j] + 1)
                .min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    prev[bv.len()]
}

pub fn suggest_command(input: &str) -> Option<&'static str> {
    let mut best: Option<(&'static str, usize)> = None;
    for cmd in COMMANDS {
        let d = edit_distance(input, cmd.name);
        if d <= 2 && best.map_or(true, |(_, bd)| d < bd) {
            best = Some((cmd.name, d));
        }
    }
    for extra in ["help", "version"] {
        let d = edit_distance(input, extra);
        if d <= 2 && best.map_or(true, |(_, bd)| d < bd) {
            best = Some((extra, d));
        }
    }
    best.map(|(name, _)| name)
}

fn roff_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 16);
    for (idx, ch) in s.chars().enumerate() {
        match ch {
            '\\' => out.push_str("\\e"),
            '-' => out.push_str("\\-"),
            '.' if idx == 0 => out.push_str("\\&."),
            '\'' if idx == 0 => out.push_str("\\&'"),
            c => out.push(c),
        }
    }
    out
}

/// Render a complete, self-contained Unix man(1) roff manual page for `ec`.
pub fn render_man_page(cli: &str) -> String {
    let mut out = String::with_capacity(16 * 1024);
    let upper = cli.to_uppercase();
    out.push_str(&format!(
        ".TH \"{}\" \"1\" \"\" \"Enchant {}\" \"Enchant User Manual\"\n",
        roff_escape(&upper),
        roff_escape(VERSION)
    ));

    out.push_str(".SH NAME\n");
    out.push_str(&format!(
        "{} \\- Enchant native runtime, verifier, and code\\-intelligence CLI\n",
        roff_escape(cli)
    ));

    out.push_str(".SH SYNOPSIS\n");
    out.push_str(&format!(
        ".B {}\n[\\fIGLOBAL OPTIONS\\fR] \\fICOMMAND\\fR [\\fIARGS\\fR...]\n",
        roff_escape(cli)
    ));

    out.push_str(".SH DESCRIPTION\n");
    out.push_str(
        ".B Enchant\n\
         is a Lisp\\-family language with a fast native runtime (tier\\-0 bytecode VM and tier\\-1 JIT), \
         static and deep proof verification (IC3/PDR, AARA, QTT), and built\\-in semantic + ANF code intelligence.\n\
         .PP\n\
         It runs standalone with no local repository checkout required: the core prelude \
         (\\fIcore.bl\\fR and \\fIcompat.ec\\fR) is embedded directly inside the binary. \
         Both plain source files (\\fB.ec\\fR, legacy \\fB.bl\\fR) and literate Org\\-mode notebooks \
         (\\fB.ec.org\\fR, \\fB.bl.org\\fR with \\fB#+begin_src enchant\\fR blocks) are first\\-class.\n"
    );

    out.push_str(".SH QUICK START\n");
    out.push_str("Evaluate an expression with zero setup:\n.PP\n.RS 4\n.nf\n");
    out.push_str(&format!("{} eval '(map inc [1 2 3])'\n", roff_escape(cli)));
    out.push_str(".fi\n.RE\n.PP\nCreate and run a plain Enchant file (\\fIhello.ec\\fR):\n.PP\n.RS 4\n.nf\n");
    out.push_str("(ns hello)\n(defn greet [who] (str \"Hello, \" who \"!\"))\n(println (greet \"world\"))\n");
    out.push_str(".fi\n.RE\n.PP\nRun, check, and probe it:\n.PP\n.RS 4\n.nf\n");
    out.push_str(&format!("{} run hello.ec\n", roff_escape(cli)));
    out.push_str(&format!("{} check hello.ec\n", roff_escape(cli)));
    out.push_str(&format!("{} gate --json hello.ec\n", roff_escape(cli)));
    out.push_str(".fi\n.RE\n.PP\nRead this manual anytime without installing it:\n.PP\n.RS 4\n.nf\n");
    out.push_str(&format!("{} man | man -l -\n", roff_escape(cli)));
    out.push_str(".fi\n.RE\n");

    out.push_str(".SH GLOBAL OPTIONS\n");
    for opt in GLOBAL_OPTIONS {
        let lbl = format_option_label(opt);
        out.push_str(&format!(
            ".TP\n.B {}\n{}\n",
            roff_escape(lbl.trim()),
            roff_escape(opt.description)
        ));
    }

    out.push_str(".SH COMMANDS\n");
    for &group in Group::ALL {
        out.push_str(&format!(".SS {}\n", roff_escape(group.title())));
        for cmd in COMMANDS.iter().filter(|c| c.group == group) {
            let usage = cmd.usage.replace("{cli}", cli);
            out.push_str(&format!(
                ".TP\n.B {}\n{}\n",
                roff_escape(&usage),
                roff_escape(cmd.description)
            ));
            if cmd.supports_json {
                out.push_str(".br\nSupports \\fB\\-\\-json\\fR structured output.\n");
            }
            if !cmd.subcommands.is_empty() {
                out.push_str(".RS 4\n");
                for sc in cmd.subcommands {
                    let lhs = if sc.args.is_empty() {
                        sc.name.to_string()
                    } else {
                        format!("{} {}", sc.name, sc.args)
                    };
                    let alias = sc
                        .legacy_alias
                        .map(|a| format!(" (compat alias: {})", a))
                        .unwrap_or_default();
                    out.push_str(&format!(
                        ".TP\n.B {}\n{}{}\n",
                        roff_escape(&lhs),
                        roff_escape(sc.summary),
                        roff_escape(&alias)
                    ));
                }
                out.push_str(".RE\n");
            }
            if !cmd.options.is_empty() {
                out.push_str(".RS 4\n");
                for opt in cmd.options {
                    let lbl = format_option_label(opt);
                    out.push_str(&format!(
                        ".TP\n.B {}\n{}\n",
                        roff_escape(lbl.trim()),
                        roff_escape(opt.description)
                    ));
                }
                out.push_str(".RE\n");
            }
            if !cmd.examples.is_empty() {
                out.push_str(".RS 4\n.I Examples:\n.nf\n");
                for ex in cmd.examples {
                    out.push_str(&format!("  {}\n", roff_escape(&ex.replace("{cli}", cli))));
                }
                out.push_str(".fi\n.RE\n");
            }
        }
    }

    out.push_str(".SH AGENT AND AUTOMATION INTERFACE\n");
    out.push_str(&format!(
        "AI agents and scripts can discover the complete CLI contract in one call via:\n\
         .PP\n.RS 4\n.nf\n{} help \\-\\-json\n{} <command> \\-\\-help \\-\\-json\n.fi\n.RE\n\
         .PP\n\
         Structured JSON output (\\fB\\-\\-json\\fR) is supported on \\fBcheck\\fR, \\fBlint\\fR, \
         \\fBverify\\fR, \\fBgate\\fR, \\fBtest\\fR, \\fBprobe\\fR, \\fBask\\fR, \\fBsearch\\fR, \
         \\fBsimilar\\fR, \\fBclones\\fR, \\fBindex\\fR, \\fBradar\\fR, and \\fBdrift\\fR. \
         Help and command data are written to stdout; diagnostics and CLI errors are written to stderr \
         (as JSON when \\fB\\-\\-json\\fR is active). For persistent tool access, run \\fB{} mcp\\fR \
         (MCP JSON\\-RPC 2.0 over stdio) or \\fB{} daemon\\fR (HTTP + MCP).\n",
        roff_escape(cli),
        roff_escape(cli),
        roff_escape(cli),
        roff_escape(cli)
    ));

    out.push_str(".SH ENVIRONMENT\n");
    for (var, desc) in [
        ("ENCHANT_CORE_BL", "Override path to priv/boot/core.bl (optional; a copy is embedded in the binary)."),
        ("ENCHANT_COMPAT_EC", "Override path to priv/std/ec/compat.ec (optional; embedded in the binary)."),
        ("ENCHANT_CLI_NAME", "Display name shown in help and usage output (set to `ec` by bin/ec)."),
        ("ENCHANT_NATIVE_BIN", "Override path to the compiled enchant-native binary used by bin/ec."),
        ("NO_COLOR", "When set, disables ANSI colors in terminal help output."),
        ("PORT", "Default HTTP port used by `serve`."),
    ] {
        out.push_str(&format!(
            ".TP\n.B {}\n{}\n",
            roff_escape(var),
            roff_escape(desc)
        ));
    }

    out.push_str(".SH FILES\n");
    for (file, desc) in [
        ("*.ec, *.bl", "Plain Enchant / Beam-Lisp source files."),
        ("*.ec.org, *.bl.org", "Literate Org-mode files; code inside `#+begin_src enchant` blocks is extracted with line-number preservation."),
        ("*_test.ec, *_test.bl", "Test files discovered automatically by `test`."),
        ("env.ec, env.bl", "Optional project manifest in the working directory or parent directory providing `:paths`, `:deps` (`:local/root`), `:aliases`, `:tasks`, and `:env`."),
        (".enchant-cache/code.ecidx", "Default incremental semantic + ANF index generated by `index`."),
        ("*.ecimg", "Pre-compiled snapshot images produced by `image build`."),
    ] {
        out.push_str(&format!(
            ".TP\n.I {}\n{}\n",
            roff_escape(file),
            roff_escape(desc)
        ));
    }

    out.push_str(".SH EXIT STATUS\n");
    out.push_str(".TP\n.B 0\nSuccess (including help, version, and man output).\n");
    out.push_str(".TP\n.B 1\nRuntime, evaluation, check, verification, or test failure.\n");
    out.push_str(".TP\n.B 2\nCLI usage error or unknown command.\n");

    out
}

pub fn format_unknown_command(cli: &str, unknown: &str) -> String {
    let mut msg = format!("unknown command '{}'", unknown);
    if let Some(sugg) = suggest_command(unknown) {
        msg.push_str(&format!("\n\n  did you mean: {} {}", cli, sugg));
    }
    msg.push_str(&format!("\n\nRun '{} --help' to list all commands.", cli));
    msg
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_commands_discoverable_and_unique() {
        let mut names = std::collections::HashSet::new();
        for c in COMMANDS {
            assert!(names.insert(c.name), "duplicate command name: {}", c.name);
            assert!(find_command(c.name).is_some());
            for &alias in c.aliases {
                assert_eq!(find_command(alias).unwrap().name, c.name);
            }
        }
    }

    #[test]
    fn help_flag_respects_double_dash() {
        let before = vec!["script.ec".into(), "--help".into()];
        assert!(has_help_flag(&before));

        let after = vec!["script.ec".into(), "--".into(), "--help".into()];
        assert!(!has_help_flag(&after));
    }

    #[test]
    fn typo_suggestions_find_nearest_command() {
        assert_eq!(suggest_command("chekc"), Some("check"));
        assert_eq!(suggest_command("evl"), Some("eval"));
        assert_eq!(suggest_command("verfy"), Some("verify"));
        assert_eq!(suggest_command("zzzzzzzz"), None);
    }

    #[test]
    fn command_json_is_well_formed() {
        let j = command_to_json("ec", find_command("ask").unwrap());
        assert!(j.starts_with('{') && j.ends_with('}'));
        assert!(j.contains("\"name\":\"ask\""));
        assert!(j.contains("\"supports_json\":true"));
        assert!(j.contains("\"usage\":\"ec ask"));
    }

    #[test]
    fn man_page_contains_required_sections_and_commands() {
        let m = render_man_page("ec");
        assert!(m.starts_with(".TH \"EC\" \"1\""));
        assert!(m.contains(".SH NAME"));
        assert!(m.contains(".SH QUICK START"));
        assert!(m.contains(".SH COMMANDS"));
        assert!(m.contains(".SH AGENT AND AUTOMATION INTERFACE"));
        assert!(m.contains(".SH ENVIRONMENT"));
        assert!(m.contains(".SH EXIT STATUS"));
        for c in COMMANDS {
            assert!(
                m.contains(&roff_escape(c.name)),
                "man page missing command {}",
                c.name
            );
        }
    }
}
