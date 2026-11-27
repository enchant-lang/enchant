// transport.rs — how a `bl` command reaches a VM: cold, warm-attach, warm-start.
// (included via include! into launcher.rs — no //! inner docs allowed here)
//
// The decision is PURE and DECLARED: a flag on the command line beats the
// tree's own `env.bl`, which beats the machine's `~/.config/bl/config.bl`,
// which beats DEFAULT_TRANSPORT. The decision itself reads no environment
// variable. The environment knobs a harness or a saved service sets
// (`BL_WARM=…`, `BL_ATTACH_TIMEOUT`; `ENV_KNOBS`) are turned into the SAME flags,
// once, before anything reads argv (`apply_env_knobs`), so a knob and its flag
// cannot mean two things, and a knob nothing honours says so on stderr.
//
// `Path`/`PathBuf` come from daemon.rs, included before this file.
//
// VM SHARING follows the same declared rule: `--share-vm`/`--own-vm`, then the
// tree's `:vm` declaration, then own. It chooses which VM answers for the
// project (`daemon.rs::endpoint_key`), never whether one is started.
//
// `warm` is the declared spelling. The daemon that answers is the release's
// long-lived VM (`bl realm start`); a cold path boots a fresh one per command.

/// Run this command in a fresh VM; never attach to or start a warm one.
pub const COLD_FLAG: &str = "--cold";
/// Attach to the warm VM, starting one (detached) if none is running.
pub const WARM_FLAG: &str = "--warm";
/// The tree root to key the warm VM on (VALUED: it takes the next token).
pub const ROOT_FLAG: &str = "--root";
/// Use the warm VM when one answers; never start one (`:warm "attach"`).
pub const ATTACH_FLAG: &str = "--attach";
/// How long a client that needs a SHARED VM waits for one to answer before it
/// gives up with `EXIT_NO_SHARED_VM` (VALUED, seconds).
pub const ATTACH_TIMEOUT_FLAG: &str = "--attach-timeout";
/// Boolean; only meaningful to `realm start` (it becomes the VM in the foreground).
pub const FOREGROUND_FLAG: &str = "--foreground";
/// The VM's log file, handed to `realm start` so `bl vm logs` reads the very
/// file the VM writes (VALUED: it takes the next token).
pub const LOG_FLAG: &str = "--log";
/// How long an idle warm VM lingers before it exits (VALUED).
pub const IDLE_FLAG: &str = "--idle";
/// How many trailing log lines a reader shows (VALUED).
pub const LINES_FLAG: &str = "--lines";

/// How a command reaches a VM.
#[derive(PartialEq, Eq, Debug, Clone, Copy)]
pub enum Transport {
    /// A fresh VM for this command; never attach to or start a warm one.
    Cold,
    /// Use the warm VM if one is running; never start one.
    Attach,
    /// Use the warm VM, and start one (detached) if none is running.
    ///
    /// Starting NEVER blocks the command that triggered it: the VM comes up in
    /// the background and THIS command runs cold, immediately. A boot the user
    /// did not ask to wait for must not slow the command that hinted at it, and
    /// a start that fails costs this command nothing.
    Start,
    /// Require a persistent owner: start, await readiness and attach; never fall back cold.
    Require,
}

/// The transport when nothing says otherwise and the project has its OWN VM.
///
/// ATTACH: an own VM belongs to ONE tree, so `Start` would conjure one VM PER
/// DIRECTORY — more than a user asked for, and each one is hundreds of MB. Attach
/// keeps the launcher's promise narrow: a warm VM is used when it is there, never
/// started behind the user's back. A command still runs fine when none is running
/// (it goes cold); `--warm` or a tree's `:warm "start"` asks for a warm VM
/// explicitly.
pub const DEFAULT_TRANSPORT: Transport = Transport::Attach;

/// The transport when nothing says otherwise and the project SHARES its build's VM.
///
/// ATTACH, and never a private VM: a shared VM belongs to an OWNER — `bl
/// --share-vm realm start [--foreground]`, i.e. a service manager — never to the
/// client that happened to run first. A VM started inside a client's process tree
/// dies with that client's unit and strands every other client on it. So a client
/// that finds no shared VM waits `--attach-timeout` for one and then fails with
/// `EXIT_NO_SHARED_VM`; it does not run the command in a VM of its own. A project
/// that wants the launcher to start one declares `:warm "start"` (or passes
/// `--warm`), and that start is fully detached (`shared_absent`).
pub const DEFAULT_TRANSPORT_SHARED: Transport = Transport::Attach;

/// The exit code of a client that needed a shared VM and found none in time
/// (EX_TEMPFAIL: try again once its owner runs). Distinct from every command's own
/// codes (0/1/2) so a service manager can tell "not yet" from "failed".
pub const EXIT_NO_SHARED_VM: i32 = 75;

/// How long a shared-VM client waits for one to answer when nothing says
/// (`--attach-timeout`, `BL_ATTACH_TIMEOUT`). Long enough for an owner started
/// beside it at boot to bind its socket; short enough that a typo'd service
/// fails while someone is still looking.
pub const DEFAULT_ATTACH_TIMEOUT_SECS: u64 = 10;

/// What a shared-VM client does when no shared VM answers it.
#[derive(PartialEq, Eq, Debug, Clone, Copy)]
pub enum SharedAbsent {
    /// The command asked for a fresh VM (`--cold`, `:warm "off"`): that is not a
    /// fallback, it is what was declared.
    RunCold,
    /// Wait up to the attach timeout for an owner's VM, then fail.
    Wait,
    /// Start one fully detached (its own session and service-manager scope, never
    /// in this client's tree), then attach to it.
    StartDetached,
}

/// The whole shared-VM-absent rule, pure. No transport runs a shared project's
/// command in a VM of its own by surprise.
pub fn shared_absent(t: Transport) -> SharedAbsent {
    match t {
        Transport::Cold => SharedAbsent::RunCold,
        Transport::Attach => SharedAbsent::Wait,
        Transport::Start | Transport::Require => SharedAbsent::StartDetached,
    }
}

/// The attach timeout `argv` names (`--attach-timeout SECONDS`), else the default.
/// A value that is not a number is the default: a typo must not make a client wait
/// forever or not at all.
pub fn attach_timeout(argv: &[String]) -> std::time::Duration {
    let secs = flag_value(argv, ATTACH_TIMEOUT_FLAG)
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(DEFAULT_ATTACH_TIMEOUT_SECS);
    std::time::Duration::from_secs(secs)
}

/// The commands the VM's CLI answers itself (`bl.cli/commands`, plus `ward`,
/// which dispatch answers). A word in command position that is none of these —
/// nor a launcher verb — names a project task, and every word after it is the
/// task's argv (`bl.cli/command-state`). One list on each side;
/// test/bl/vm/client_context_test.bl pins this one, bin/bl's and bl.cli's equal.
pub const BUILTIN_COMMANDS: &[&str] = &[
    "run", "world", "eval", "repl", "test", "build", "artifacts", "self-build", "deps", "seed",
    "watch", "version", "doc", "js", "tasks", "lsp", "help", "check", "codebase", "lint", "fix",
    "repair", "ask", "search", "oracle", "cache", "sync", "doctor", "serve", "monitor", "examples",
    "mcp", "override", "install", "vm", "realm", "android", "ward",
];

/// Where the launcher's (and the VM's) own flags end in `argv`: at `--`, or at
/// the word that names a project TASK (the first positional that is neither a
/// builtin command nor a launcher verb), whichever comes first. `bl qualify
/// --cold` hands `--cold` to the task, as the VM does; `bl --cold qualify` is cold.
pub fn flags_end(argv: &[String]) -> usize {
    let dd = argv.iter().position(|a| a == "--").unwrap_or(argv.len());
    match verb_index(argv) {
        Some(i) if i < dd => {
            let v = argv[i].as_str();
            let builtin = BUILTIN_COMMANDS.contains(&v) || LAUNCHER_VERBS.contains(&v) || v == VERB_MAINTENANCE;
            if builtin { dd } else { i }
        }
        _ => dd,
    }
}

/// The value of valued `flag` in `argv` before `--` (and before a task's own
/// words, `flags_end`), if present with a value.
pub fn flag_value<'a>(argv: &'a [String], flag: &str) -> Option<&'a str> {
    let end = flags_end(argv);
    for (i, a) in argv[..end].iter().enumerate() {
        if a == "--" {
            return None;
        }
        if a == flag {
            return argv.get(i + 1).map(String::as_str).filter(|v| !v.is_empty());
        }
    }
    None
}

/// How long a VM the launcher starts IMPLICITLY (for a command, not by `bl realm
/// start`) lingers unused, when nothing configures it. Short on purpose: nobody
/// asked for this VM, so it must not keep ~150-550 MB for the 8 h an explicitly
/// started one does (`bl.realm-lifecycle/DEFAULT-IDLE-SECONDS`); two left behind
/// by agent runs was the measured cost of the old 8 h. Pinned equal to
/// `bl.realm-lifecycle/IMPLICIT-IDLE-SECONDS` by test/bl/vm/client_context_test.bl.
pub const IMPLICIT_IDLE_SECONDS: u64 = 900;

/// The declaration key for an implicit VM's idle limit: `:warm-idle SECONDS` at the
/// top level of `env.bl` or the config (0: never).
pub const WARM_IDLE_KEY: &str = "warm-idle";

/// The idle limit of a VM started implicitly for `argv`: `--idle SECONDS` on the
/// command, then `env.bl`'s `:warm-idle`, then the config's, then
/// `IMPLICIT_IDLE_SECONDS`.
pub fn implicit_idle(argv: &[String], tree_text: Option<&str>, config_text: Option<&str>) -> u64 {
    flag_value(argv, IDLE_FLAG)
        .and_then(|v| v.parse::<u64>().ok())
        .or_else(|| {
            [tree_text, config_text]
                .into_iter()
                .find_map(|t| t.and_then(|t| scan_top_integer(t, WARM_IDLE_KEY)))
        })
        .unwrap_or(IMPLICIT_IDLE_SECONDS)
}

/// A non-negative integer literal under top-level `:key` of a literal map,
/// SCANNED (never evaluated): prose and nested maps cannot set it.
fn scan_top_integer(text: &str, key: &str) -> Option<u64> {
    let tokens = literal_tokens(text);
    let needle = format!(":{key}");
    tokens
        .windows(2)
        .find(|w| w[0].0 == 1 && w[0].1 == needle && w[1].0 == 1)
        .and_then(|w| w[1].1.parse::<u64>().ok())
}

// ── environment knobs: one table, one parse step ─────────────────────────────

/// What an environment knob means.
#[derive(PartialEq, Eq, Debug, Clone, Copy)]
pub enum KnobKind {
    /// A `:warm` spelling (`off`/`attach`/`start`/`require`), as its flag.
    Warm,
    /// Seconds, as `--attach-timeout`.
    AttachTimeout,
    /// Seconds, as `--idle`.
    Idle,
    /// Read by nothing any more; setting it earns a warning naming what replaced it.
    Retired(&'static str),
}

/// EVERY environment variable that says how a command reaches a VM. One table:
/// `apply_env_knobs` reads exactly these, docs/bl/00-the-cli.md lists exactly these
/// (test/bl/vm/client_context_test.bl pins the two equal), and a knob is either
/// honoured or warned about, never silently ignored.
pub const ENV_KNOBS: &[(&str, KnobKind)] = &[
    ("BL_WARM", KnobKind::Warm),
    // Retired in v2026.13: a service unit exporting `BL_DAEMON=off` silently made
    // an explicit `--share-vm` run a private VM. A unit's default is now cold in
    // the unit by itself (`unit_default`), so the knob has nothing left to say.
    ("BL_DAEMON", KnobKind::Retired("--cold, --share-vm, or :warm in env.bl (a service unit already runs cold by default)")),
    ("BL_ATTACH_TIMEOUT", KnobKind::AttachTimeout),
    ("BL_DAEMON_IDLE_SECONDS", KnobKind::Idle),
    ("BL_DAEMON_ROOT", KnobKind::Retired("--root DIR")),
    ("BL_DAEMON_READ_TIMEOUT", KnobKind::Retired("nothing: a warm VM's heartbeat proves it is alive")),
];

/// The flags that name a transport. A command line that has one keeps it: a flag
/// beats an environment knob, as it beats every declaration.
const TRANSPORT_FLAGS: &[&str] = &[COLD_FLAG, WARM_FLAG, ATTACH_FLAG, "--warm-required"];

/// The flags that choose a VM. Choosing one is asking for a VM, so an environment
/// transport knob does not turn the command cold behind them.
const VM_CHOICE_FLAGS: &[&str] = &[SHARED_FLAG, OWN_FLAG];

/// Whether this process runs as (part of) a service unit: systemd sets
/// `INVOCATION_ID` for every unit it runs, and the cgroup of a service's
/// processes ends in `.service`. `env` and `cgroup` are passed in so the rule
/// stays pure.
pub fn in_unit(env: impl Fn(&str) -> Option<String>, cgroup: Option<&str>) -> bool {
    env("INVOCATION_ID").is_some_and(|v| !v.trim().is_empty())
        || cgroup.is_some_and(|text| {
            text.lines()
                .filter_map(|l| l.strip_prefix("0::"))
                .any(|path| path.trim_end().ends_with(".service"))
        })
}

/// The transport when NOTHING was declared (no flag, no `:warm` in env.bl or the
/// config), given where the command runs. A command in a service unit runs cold
/// in that unit: a VM the launcher started for it would live outside the unit's
/// cgroup, beyond its memory limit and its stop. A shared project (`--share-vm`,
/// `:vm "shared"`) declared its VM, so it still attaches; a lifecycle verb (`realm`,
/// `vm`) talks to VMs itself. Anything declared is never passed through here.
pub fn unit_default(default: Transport, shared: bool, lifecycle: bool, in_unit: bool) -> Transport {
    if in_unit && !shared && !lifecycle {
        Transport::Cold
    } else {
        default
    }
}

fn warm_flag(t: Transport) -> &'static str {
    match t {
        Transport::Cold => COLD_FLAG,
        Transport::Attach => ATTACH_FLAG,
        Transport::Start => WARM_FLAG,
        Transport::Require => "--warm-required",
    }
}

/// `argv` with every set environment knob turned into its flag, inserted at the
/// front (where a global flag goes), and the warnings to print. THE one place the
/// launcher reads its transport environment. A flag already on the command line
/// wins over its knob; a knob whose value nothing accepts is a warning, not a
/// silent no-op.
pub fn apply_env_knobs(argv: &[String], env: impl Fn(&str) -> Option<String>) -> (Vec<String>, Vec<String>) {
    let mut flags: Vec<String> = Vec::new();
    let mut warnings = Vec::new();
    for (name, kind) in ENV_KNOBS {
        let Some(value) = env(name).map(|v| v.trim().to_string()).filter(|v| !v.is_empty()) else {
            continue;
        };
        let bad = |what: &str| format!("bl: {name}={value} is not {what}; ignored");
        match kind {
            KnobKind::Warm => {
                let t = warm_spelling(&value);
                // argv beats env: a command line that names a transport, or a VM
                // (`--share-vm`/`--own-vm`: a VM choice is not a cold one), keeps it
                let named = TRANSPORT_FLAGS.iter().any(|f| flag_present(argv, f) || flags.iter().any(|x| x == f))
                    || VM_CHOICE_FLAGS.iter().any(|f| flag_present(argv, f));
                match t {
                    Some(t) if !named => flags.push(warm_flag(t).to_string()),
                    Some(_) => {}
                    None => warnings.push(bad("off, attach, start or require")),
                }
            }
            KnobKind::AttachTimeout | KnobKind::Idle => {
                let flag = if *kind == KnobKind::Idle { IDLE_FLAG } else { ATTACH_TIMEOUT_FLAG };
                if value.parse::<u64>().is_err() {
                    warnings.push(bad("a number of seconds"));
                } else if flag_value(argv, flag).is_none() && !flags.iter().any(|f| f == flag) {
                    flags.push(flag.to_string());
                    flags.push(value.clone());
                }
            }
            KnobKind::Retired(instead) => {
                warnings.push(format!("bl: {name} is no longer read; use {instead}"));
            }
        }
    }
    flags.extend(argv.iter().cloned());
    (flags, warnings)
}

/// The default for a project, by whether it shares its VM.
pub fn default_transport(shared: bool) -> Transport {
    if shared {
        DEFAULT_TRANSPORT_SHARED
    } else {
        DEFAULT_TRANSPORT
    }
}

/// The declaration key: `:warm "…"` in `env.bl` or the config, read by
/// `scan_literal` — SCANNED, never evaluated.
pub const WARM_KEY: &str = "warm";

/// The accepted `:warm` spellings and the transport each names. A value not in
/// this table is ignored: prose must not become policy.
pub const WARM_SPELLINGS: &[(&str, Transport)] = &[
    ("off", Transport::Cold),
    ("attach", Transport::Attach),
    ("start", Transport::Start),
    ("require", Transport::Require),
];

/// The declaration key for VM sharing: `:vm "…"` in `env.bl`, read by
/// `scan_literal` — SCANNED, never evaluated.
pub const VM_KEY: &str = "vm";

/// The accepted `:vm` spellings and whether each asks for a SHARED VM. A value
/// not in this table is ignored: prose must not become policy.
pub const VM_SPELLINGS: &[(&str, bool)] = &[("own", false), ("shared", true)];

/// `--warm-required` waits for a persistent owner and refuses cold fallback.
/// Boolean flag; force a shared VM for this invocation.
pub const SHARED_FLAG: &str = "--share-vm";
/// Boolean flag; force this project's own VM. Beats `SHARED_FLAG`.
pub const OWN_FLAG: &str = "--own-vm";

/// Whether the invocation asks for a SHARED VM: `--share-vm`/`--own-vm` first, then
/// `env_bl_text`'s `:vm` declaration, then the default (own). The flags are
/// BOOLEAN (they take no value), and `--own-vm` wins when both are given: an
/// explicit request for isolation is the safe choice, and an extra flag must
/// never silently share a VM. `--` ends the scan (`flag_present`).
pub fn shared_for(argv: &[String], env_bl_text: Option<&str>) -> bool {
    if flag_present(argv, OWN_FLAG) {
        return false;
    }
    if flag_present(argv, SHARED_FLAG) {
        return true;
    }
    env_bl_text
        .and_then(|t| scan_literal(t, VM_KEY))
        .and_then(|v| vm_spelling(&v))
        .unwrap_or(false)
}

fn vm_spelling(v: &str) -> Option<bool> {
    VM_SPELLINGS.iter().find(|(s, _)| *s == v).map(|(_, b)| *b)
}

/// Is `flag` present in `argv` before a literal `--`? Everything after `--`
/// belongs to the program being run, not to `bl`.
pub fn flag_present(argv: &[String], flag: &str) -> bool {
    for a in &argv[..flags_end(argv)] {
        if a == "--" {
            return false;
        }
        if a == flag {
            return true;
        }
    }
    false
}

/// The `--root DIR` override, when `DIR` is present before `--`. A trailing
/// `--root` with no value is not an override (the release reports the usage
/// error). Returned as written; the caller canonicalizes.
pub fn root_override(argv: &[String]) -> Option<PathBuf> {
    let end = flags_end(argv);
    for (i, a) in argv[..end].iter().enumerate() {
        if a == "--" {
            return None;
        }
        if a == ROOT_FLAG {
            return argv.get(i + 1).filter(|v| !v.is_empty()).map(PathBuf::from);
        }
    }
    None
}

/// The WHOLE precedence rule, pure. First match wins:
///   1. `--cold` → Cold, `--warm` → Start. A flag beats every declaration, and
///      `--cold` is checked first so it wins when both appear (the safer,
///      explicit-debug choice).
///   2. `tree_text` (the tree's `env.bl`) `:warm`.
///   3. `config_text` (`~/.config/bl/config.bl`) `:warm`.
///   4. DEFAULT_TRANSPORT.
///
/// An unrecognised `:warm` value is skipped, so the config below it still gets
/// its say.
pub fn transport_from(argv: &[String], tree_text: Option<&str>, config_text: Option<&str>) -> Transport {
    declared_transport(argv, tree_text, config_text).unwrap_or(DEFAULT_TRANSPORT)
}

/// The transport something DECLARED (a flag, the tree, the config), or `None` when
/// nothing did and the default applies. Kept apart from `transport_from` so the
/// default can depend on whether the project shares its VM, which the declarations
/// cannot know.
pub fn declared_transport(argv: &[String], tree_text: Option<&str>, config_text: Option<&str>) -> Option<Transport> {
    if flag_present(argv, COLD_FLAG) {
        return Some(Transport::Cold);
    }
    if flag_present(argv, "--warm-required") {
        return Some(Transport::Require);
    }
    if flag_present(argv, WARM_FLAG) {
        return Some(Transport::Start);
    }
    if flag_present(argv, ATTACH_FLAG) {
        return Some(Transport::Attach);
    }
    [tree_text, config_text]
        .into_iter()
        .find_map(|text| text.and_then(|t| scan_literal(t, WARM_KEY)).and_then(|v| warm_spelling(&v)))
}

/// Read only literal task service metadata. Balance collections and skip strings
/// and comments so prose, another task or a nested map cannot change transport.
fn literal_tokens(text: &str) -> Vec<(usize, String)> {
    let mut tokens = Vec::<(usize, String)>::new();
    let mut chars = text.chars().peekable();
    let mut depth = 0usize;
    while let Some(c) = chars.next() {
        match c {
            ';' => { while chars.next().is_some_and(|c| c != '\n') {} }
            '"' => {
                let mut value = String::new();
                while let Some(c) = chars.next() {
                    if c == '"' { break; }
                    if c == '\\' {
                        if let Some(c) = chars.next() { value.push(c); }
                    } else { value.push(c); }
                }
                tokens.push((depth, format!("\"{value}\"")));
            }
            '{' | '[' | '(' => { tokens.push((depth, c.to_string())); depth += 1; }
            '}' | ']' | ')' => { depth = depth.saturating_sub(1); tokens.push((depth, c.to_string())); }
            c if c.is_whitespace() || c == ',' => {}
            _ => {
                let mut value = c.to_string();
                while chars.peek().is_some_and(|c| !c.is_whitespace() && !"{}[]();,\"".contains(*c)) {
                    value.push(chars.next().unwrap());
                }
                tokens.push((depth, value));
            }
        }
    }
    tokens
}

fn service_task(text: &str, task: &str) -> bool {
    let tokens = literal_tokens(text);
    let Some(i) = tokens.windows(2).position(|w| w[0] == (1, ":tasks".into()) && w[1] == (1, "{".into())) else { return false; };
    let names = [format!("\"{task}\""), format!(":{task}")];
    for j in i + 2..tokens.len().saturating_sub(1) {
        if tokens[j].0 < 2 { break; }
        if tokens[j].0 == 2 && names.contains(&tokens[j].1) && tokens[j + 1] == (2, "{".into()) {
            for w in tokens[j + 2..].windows(2) {
                if w[0].0 < 3 { break; }
                if w[0] == (3, ":service".into()) { return w[1] == (3, "true".into()); }
            }
            return false;
        }
    }
    false
}

pub fn service_requested(argv: &[String], text: Option<&str>) -> bool {
    verb_of(argv).is_some_and(|task| text.is_some_and(|t| service_task(t, &task)))
}

/// The transport for `root` under `argv`: the thin reader that loads the tree's
/// `env.bl` and the config, then calls `transport_from`.
pub fn transport(root: &Path, argv: &[String], shared: bool) -> Transport {
    let tree_text = std::fs::read_to_string(root.join(PROJECT_FILE)).ok();
    let config_text = std::fs::read_to_string(config_path()).ok();
    declared_transport(argv, tree_text.as_deref(), config_text.as_deref()).unwrap_or_else(|| default_transport(shared))
}

/// The transport actually used, given what the payload can do: starting a VM in the
/// background is only offered by a payload whose VM idles out. Anything else that
/// asked to start attaches to a running VM instead (and runs cold when there is
/// none), so a command is never answered worse, and no VM is started that nothing
/// would end.
pub fn effective_transport(wanted: Transport, payload_can_start: bool) -> Transport {
    match wanted {
        Transport::Start if !payload_can_start => Transport::Attach,
        other => other,
    }
}

/// A native transport directive is consumed before the payload parses argv.
/// Program arguments following `--` remain opaque.
pub fn payload_argv(argv: &[String]) -> Vec<String> {
    let end = flags_end(argv);
    let mut program = false;
    argv.iter().enumerate().filter_map(|(i, argument)| {
        if argument == "--" || i >= end { program = true; }
        if !program && argument == "--warm-required" { None } else { Some(argument.clone()) }
    }).collect()
}

fn warm_spelling(v: &str) -> Option<Transport> {
    WARM_SPELLINGS.iter().find(|(s, _)| *s == v).map(|(_, t)| *t)
}

// ── verb recognition ────────────────────────────────────────────────────────

/// The verb that starts a warm VM in the foreground: `realm start`.
pub const REALM_START: &[&str] = &["realm", "start"];
/// The verb that stops the warm VM: `realm stop`.
pub const REALM_STOP: &[&str] = &["realm", "stop"];

/// Whether `argv` is a request for the launcher to start a warm VM: the verb
/// sequence `realm start`, with the global flags before the verb skipped. The
/// old `daemon start` is NOT recognised here — the launcher knows only the new
/// spelling, so it is just an unknown verb. `--foreground` is NOT a request:
/// that invocation must reach the VM, which becomes the warm VM in the
/// foreground.
pub fn start_requested(argv: &[String]) -> bool {
    if flag_present(argv, FOREGROUND_FLAG) {
        return false;
    }
    let Some(i) = verb_index(argv) else {
        return false;
    };
    REALM_START.iter().enumerate().all(|(k, w)| argv.get(i + k).map(String::as_str) == Some(*w))
}

/// Verbs the launcher never attaches for: `realm` and `vm` manage warm VMs
/// themselves, so they must run in a FRESH process — a `bl vm stop X` running
/// INSIDE warm VM X could not stop X (the command would cut itself off). They
/// never attach to a warm VM.
pub const LIFECYCLE_VERBS: &[&str] = &["realm", "vm"];

/// The release argv that starts a warm VM in the foreground, with its log at
/// `log`. A SHARED VM boots rootless (`--share-vm`, NO `--root`): it serves every
/// shared project of the build and resolves the realm per request from the
/// frame cwd. An own VM is handed its root. The log path is an ARGUMENT so the
/// VM knows where to write and `bl vm logs` reads the very file the launcher's
/// child writes.
pub fn warm_start_argv(root: &Path, shared: bool, log: &Path) -> Vec<String> {
    let mut a = words(REALM_START);
    a.push(FOREGROUND_FLAG.to_string());
    if shared {
        a.push(SHARED_FLAG.to_string());
    } else {
        a.push(ROOT_FLAG.to_string());
        a.push(root.to_string_lossy().into_owned());
    }
    a.push(LOG_FLAG.to_string());
    a.push(log.to_string_lossy().into_owned());
    a
}

/// The release argv that stops the warm VM for `root`.
pub fn warm_stop_argv(root: &Path) -> Vec<String> {
    let mut a = words(REALM_STOP);
    a.push(ROOT_FLAG.to_string());
    a.push(root.to_string_lossy().into_owned());
    a
}

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

#[cfg(test)]
mod transport_tests {
    use super::*;

    #[test]
    fn only_the_selected_literal_service_task_requires_an_owner() {
        let text = r#"{:tasks {"build" {:run "build.bl"}
          :dev {:run "dev.bl" :service true :doc "ignore ; :service false"}
          "other" {:service false :nested {:service true}}}}"#;
        assert!(service_requested(&a(&["dev"]), Some(text)));
        assert!(!service_requested(&a(&["build"]), Some(text)));
        assert!(!service_requested(&a(&["other"]), Some(text)));
        assert!(!service_requested(&a(&["missing"]), Some(text)));
        assert!(!service_requested(&a(&["dev"]), Some("{:tasks {;; :dev {:service true}\n}}")));
    }

    #[test]
    fn persistent_transport_is_explicit_and_cold_still_wins() {
        assert_eq!(transport_from(&[], Some(":warm \"require\""), None), Transport::Require);
        assert_eq!(transport_from(&a(&["--warm-required"]), None, None), Transport::Require);
        assert_eq!(transport_from(&a(&["--cold", "--warm-required"]), None, None), Transport::Cold);
        assert_eq!(transport_from(&a(&["run", "--", "--warm-required"]), None, None), DEFAULT_TRANSPORT);
        // Required ownership must never be downgraded into a cold fallback.
        assert_eq!(effective_transport(Transport::Require, false), Transport::Require);
    }

    #[test]
    fn a_declaration_beats_the_default_for_a_shared_project_too() {
        let a = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(declared_transport(&a(&[]), None, None), None, "nothing declared: the default applies");
        assert_eq!(declared_transport(&a(&["--cold"]), None, None), Some(Transport::Cold));
        assert_eq!(declared_transport(&a(&[]), Some(":warm \"off\""), None), Some(Transport::Cold));
        let own = default_transport(false);
        let shared = default_transport(true);
        assert_eq!(own, shared, "neither starts a VM behind your back");
        // the project said "attach": a shared project still honours it
        assert_eq!(
            declared_transport(&a(&[]), Some(":warm \"attach\""), None).unwrap_or(shared),
            Transport::Attach
        );
    }

    #[test]
    fn a_payload_that_cannot_idle_out_is_never_started_in_the_background() {
        assert_eq!(effective_transport(Transport::Start, true), Transport::Start);
        assert_eq!(effective_transport(Transport::Start, false), Transport::Attach);
        for t in [Transport::Cold, Transport::Attach] {
            assert_eq!(effective_transport(t, false), t, "only Start is withheld");
            assert_eq!(effective_transport(t, true), t);
        }
    }
    use std::path::{Path, PathBuf};

    fn a(args: &[&str]) -> Vec<String> {
        args.iter().map(|s| s.to_string()).collect()
    }

    /// A flag beats both declarations, and `--cold` beats `--warm`.
    #[test]
    fn a_flag_beats_every_declaration_and_cold_beats_warm() {
        let tree = ":warm \"attach\"";
        let config = ":warm \"attach\"";
        assert_eq!(transport_from(&a(&["--cold"]), Some(tree), Some(config)), Transport::Cold);
        assert_eq!(transport_from(&a(&["--warm"]), Some(tree), Some(config)), Transport::Start);
        assert_eq!(transport_from(&a(&["--warm", "--cold"]), None, None), Transport::Cold);
        assert_eq!(transport_from(&a(&["--cold", "--warm"]), None, None), Transport::Cold);
    }

    /// env.bl beats the config; the config beats the default.
    #[test]
    fn the_trees_declaration_beats_the_configs_which_beats_the_default() {
        assert_eq!(transport_from(&[], Some(":warm \"off\""), Some(":warm \"start\"")), Transport::Cold);
        assert_eq!(transport_from(&[], Some(":warm \"attach\""), Some(":warm \"off\"")), Transport::Attach);
        assert_eq!(transport_from(&[], Some(""), Some(":warm \"start\"")), Transport::Start);
        assert_eq!(transport_from(&[], None, Some(":warm \"off\"")), Transport::Cold);
        assert_eq!(transport_from(&[], None, None), DEFAULT_TRANSPORT);
        assert_eq!(DEFAULT_TRANSPORT, Transport::Attach);
        assert_eq!(DEFAULT_TRANSPORT_SHARED, Transport::Attach);
        assert_eq!(default_transport(false), Transport::Attach, "an own VM is never started behind your back");
        assert_eq!(default_transport(true), Transport::Attach, "a shared VM has an owner; a client never starts it by default");
    }

    /// Prose must not become policy: an unknown value is ignored, not obeyed.
    #[test]
    fn an_unrecognised_value_is_ignored() {
        assert_eq!(
            transport_from(&[], Some(":warm \"whenever\""), Some(":warm \"off\"")),
            Transport::Cold,
            "an unknown tree value falls through to the config"
        );
        assert_eq!(transport_from(&[], Some(":warm \"whenever\""), None), DEFAULT_TRANSPORT);
        assert_eq!(
            transport_from(&[], Some(";; :warm \"off\" in a comment\n{:name \"x\"}"), None),
            DEFAULT_TRANSPORT,
            "a comment is not a declaration"
        );
    }

    /// `--` ends the launcher's flags: what follows is the program's argv.
    #[test]
    fn flags_after_a_literal_double_dash_belong_to_the_program() {
        assert!(!flag_present(&a(&["run", "--", "--cold"]), COLD_FLAG));
        assert!(flag_present(&a(&["--cold", "run"]), COLD_FLAG));
        assert_eq!(root_override(&a(&["run", "--", "--root", "/x"])), None);
        assert_eq!(transport_from(&a(&["run", "--", "--cold"]), None, None), DEFAULT_TRANSPORT);
    }

    /// `--root DIR` takes the next token; a trailing `--root` has none.
    #[test]
    fn root_is_a_valued_flag() {
        assert_eq!(root_override(&a(&["--root", "/x", "run"])), Some(PathBuf::from("/x")));
        assert_eq!(root_override(&a(&["run", "--root", "/y"])), Some(PathBuf::from("/y")));
        assert_eq!(root_override(&a(&["--root"])), None, "a trailing --root has no value");
        assert_eq!(root_override(&a(&["--root", ""])), None, "an empty value is no value");
    }

    /// The valued flag is skipped when finding the verb, so `--root DIR` cannot
    /// be mistaken for one.
    #[test]
    fn the_root_flag_is_skipped_by_verb_index() {
        assert_eq!(verb_index(&a(&["--root", "/x", "run", "f"])), Some(2));
        assert_eq!(verb_index(&a(&["--root"])), None);
    }

    /// `realm start` is the request; a global flag before the verb is skipped.
    #[test]
    fn realm_start_is_a_start_request() {
        assert!(start_requested(&a(&["realm", "start"])));
        assert!(
            start_requested(&a(&["--json", "realm", "start"])),
            "a global flag before the verb is skipped"
        );
        assert!(start_requested(&a(&["--root", "/x", "realm", "start"])), "--root takes a value");
        assert!(start_requested(&a(&["realm", "start", "--json"])), "a trailing flag does not hide the request");
    }

    #[test]
    fn realm_start_foreground_is_not_a_start_request() {
        assert!(!start_requested(&a(&["realm", "start", "--foreground"])));
    }

    /// The old spelling is gone: to the launcher it is just an unknown verb.
    #[test]
    fn daemon_start_is_not_a_start_request() {
        assert!(!start_requested(&a(&["daemon", "start"])));
    }

    #[test]
    fn argv_that_is_not_the_verb_is_not_a_request() {
        assert!(!start_requested(&a(&["realm", "stop"])));
        assert!(!start_requested(&a(&["realm"])));
        assert!(!start_requested(&a(&["realm", "started"])));
        assert!(!start_requested(&a(&["run", "realm", "start"])), "an argument is not a verb");
    }

    #[test]
    fn lifecycle_verbs_are_realm_and_vm() {
        assert_eq!(LIFECYCLE_VERBS, &["realm", "vm"]);
        for v in ["test", "run", "eval"] {
            assert!(!LIFECYCLE_VERBS.contains(&v), "{v} attaches to a warm VM");
        }
    }

    /// Warm start/stop hand the release named arguments, not string soup: an own
    /// VM is given its root, a shared VM boots rootless with `--share-vm`.
    #[test]
    fn the_warm_argv_lists_name_realm() {
        let root = Path::new("/tree");
        let log = Path::new("/state/beam-lisp/logs/tree-abc.log");
        assert_eq!(
            warm_start_argv(root, false, log),
            a(&["realm", "start", "--foreground", "--root", "/tree", "--log", "/state/beam-lisp/logs/tree-abc.log"])
        );
        assert_eq!(
            warm_start_argv(root, true, log),
            a(&["realm", "start", "--foreground", "--share-vm", "--log", "/state/beam-lisp/logs/tree-abc.log"]),
            "a shared VM boots rootless: no --root"
        );
        assert_eq!(warm_stop_argv(root), a(&["realm", "stop", "--root", "/tree"]));
    }

    /// Sharing is a DECLARATION a flag may override, never a default: no flag
    /// and no key means own, a spelling outside the table is ignored, and `--own-vm`
    /// wins when both flags are given. `--` ends the scan.
    #[test]
    fn sharing_is_flagged_declared_then_owned() {
        let shared = Some(r#"{:vm "shared"}"#);
        let own = Some(r#"{:vm "own"}"#);
        let bogus = Some(r#"{:vm "bogus"}"#);
        assert!(!shared_for(&a(&[]), None), "the default is own");
        assert!(shared_for(&a(&[]), shared));
        assert!(!shared_for(&a(&[]), own));
        assert!(!shared_for(&a(&[]), bogus), "an unknown spelling is ignored");
        assert!(shared_for(&a(&["--share-vm"]), own), "the flag beats the declaration");
        assert!(!shared_for(&a(&["--own-vm"]), shared));
        assert!(!shared_for(&a(&["--share-vm", "--own-vm"]), None), "own wins when both are given");
        assert!(!shared_for(&a(&["--own-vm", "--share-vm"]), None));
        assert!(!shared_for(&a(&["run", "--", "--share-vm"]), None), "-- ends the scan");
    }

    #[test]
    fn the_sharing_flags_and_key_are_one_spelling_each() {
        assert_eq!(SHARED_FLAG, "--share-vm");
        assert_eq!(OWN_FLAG, "--own-vm");
        assert_eq!(VM_KEY, "vm");
    }

    /// The log/idle/lines flags take a value; one spelling each.
    #[test]
    fn the_log_and_reader_flags_are_valued() {
        assert_eq!(LOG_FLAG, "--log");
        assert_eq!(IDLE_FLAG, "--idle");
        assert_eq!(LINES_FLAG, "--lines");
    }

    #[test]
    fn required_transport_is_consumed_without_changing_program_arguments() {
        assert_eq!(payload_argv(&a(&["--warm-required", "eval", "42"])), a(&["eval", "42"]));
        assert_eq!(payload_argv(&a(&["--warm-required", "run", "x.bl", "--", "--warm-required"])),
                   a(&["run", "x.bl", "--", "--warm-required"]));
    }

    /// A shared project's command never runs in a VM of its own by surprise: only
    /// a declared `off` runs cold, `attach` waits for an owner, and only a declared
    /// `start`/`require` starts one, detached.
    #[test]
    fn no_shared_vm_means_wait_or_a_detached_start_never_a_private_run() {
        assert_eq!(shared_absent(DEFAULT_TRANSPORT_SHARED), SharedAbsent::Wait);
        assert_eq!(shared_absent(Transport::Cold), SharedAbsent::RunCold);
        assert_eq!(shared_absent(Transport::Attach), SharedAbsent::Wait);
        assert_eq!(shared_absent(Transport::Start), SharedAbsent::StartDetached);
        assert_eq!(shared_absent(Transport::Require), SharedAbsent::StartDetached);
        assert_eq!(EXIT_NO_SHARED_VM, 75, "EX_TEMPFAIL: distinct from a command's 0/1/2");
    }

    #[test]
    fn the_attach_timeout_is_a_flag_with_a_default() {
        use std::time::Duration;
        assert_eq!(attach_timeout(&a(&["run", "x"])), Duration::from_secs(DEFAULT_ATTACH_TIMEOUT_SECS));
        assert_eq!(attach_timeout(&a(&["--attach-timeout", "3", "run", "x"])), Duration::from_secs(3));
        assert_eq!(attach_timeout(&a(&["--attach-timeout", "0", "run"])), Duration::from_secs(0));
        assert_eq!(attach_timeout(&a(&["--attach-timeout", "soon"])), Duration::from_secs(DEFAULT_ATTACH_TIMEOUT_SECS));
        assert_eq!(attach_timeout(&a(&["run", "--", "--attach-timeout", "3"])),
                   Duration::from_secs(DEFAULT_ATTACH_TIMEOUT_SECS), "-- ends the scan");
        assert_eq!(super::verb_index(&a(&["--attach-timeout", "3", "run", "f"])), Some(2), "it takes a value");
    }

    /// An implicit VM idles out after 15 min unless something configures it.
    #[test]
    fn an_implicit_vm_has_a_short_idle_unless_configured() {
        assert_eq!(IMPLICIT_IDLE_SECONDS, 900);
        assert_eq!(implicit_idle(&a(&["run", "x"]), None, None), 900);
        assert_eq!(implicit_idle(&a(&["--idle", "60", "run"]), Some("{:warm-idle 5}"), None), 60, "the flag wins");
        assert_eq!(implicit_idle(&a(&["run"]), Some("{:name \"p\" :warm-idle 0}"), Some("{:warm-idle 7}")), 0, "env.bl, then config");
        assert_eq!(implicit_idle(&a(&["run"]), None, Some("{:warm-idle 7}")), 7);
        assert_eq!(implicit_idle(&a(&["run"]), Some("{:x {:warm-idle 5}} ; :warm-idle 6"), None), 900,
                   "only a top-level literal counts");
    }

    fn env_of(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let owned: Vec<(String, String)> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        move |k: &str| owned.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone())
    }

    /// A project task's words are its own: the launcher stops reading its flags at
    /// the task's name, exactly where `bl.cli/command-state` does.
    #[test]
    fn a_tasks_words_are_its_argv_not_the_launchers_flags() {
        let task = a(&["qualify", "--cold"]);
        assert_eq!(flags_end(&task), 0, "the flags end at the task's name");
        assert!(!flag_present(&task, COLD_FLAG), "`bl qualify --cold`: --cold is the task's");
        assert_eq!(declared_transport(&task, None, None), None, "the transport is the default");
        assert_eq!(payload_argv(&task), task, "the task's words reach the VM verbatim");
        assert_eq!(declared_transport(&a(&["--cold", "qualify"]), None, None), Some(Transport::Cold), "`bl --cold qualify` is cold");
        assert!(root_override(&a(&["qualify", "--root", "/x"])).is_none(), "a --root after the task is the task's");
        assert_eq!(root_override(&a(&["--root", "/x", "qualify"])), Some(PathBuf::from("/x")));
        assert!(!shared_for(&a(&["qualify", "--share-vm"]), None));
        let (argv, _) = apply_env_knobs(&a(&["qualify", "--share-vm"]), env_of(&[("BL_WARM", "off")]));
        assert_eq!(argv, a(&["--cold", "qualify", "--share-vm"]), "the task's --share-vm is no VM choice");
        assert_eq!(payload_argv(&a(&["qualify", "--warm-required"])), a(&["qualify", "--warm-required"]));
        // a builtin keeps every flag before `--`
        assert!(flag_present(&a(&["test", "--cold", "x.bl"]), COLD_FLAG));
        assert!(flag_present(&a(&["-p", "lib", "serve", "--cold", "x.bl"]), COLD_FLAG), "a valued flag's value is no verb");
        assert!(!flag_present(&a(&["run", "x.bl", "--", "--cold"]), COLD_FLAG));
        assert_eq!(flags_end(&a(&["which", "--json"])), 2, "a launcher verb is not a task");
    }

    /// BL_DAEMON is retired: any value warns once, naming what replaced it, and
    /// changes nothing — it can no longer turn an explicit `--share-vm` cold.
    #[test]
    fn bl_daemon_is_retired_and_changes_nothing() {
        for value in ["off", "auto", "on", "queue", "nonsense"] {
            let (argv, warnings) = apply_env_knobs(&a(&["version"]), env_of(&[("BL_DAEMON", value)]));
            assert_eq!(argv, a(&["version"]), "BL_DAEMON={value} changes nothing");
            assert_eq!(warnings.len(), 1, "BL_DAEMON={value} warns once: {warnings:?}");
            assert!(warnings[0].contains("BL_DAEMON") && warnings[0].contains("--share-vm"), "{warnings:?}");
        }
        // the observed failure: a unit exporting BL_DAEMON=off ran `--share-vm serve` in its own VM
        let argv = a(&["--share-vm", "--attach-timeout", "120", "serve", "app.bl"]);
        let (argv, _) = apply_env_knobs(&argv, env_of(&[("BL_DAEMON", "off")]));
        assert_eq!(declared_transport(&argv, None, None), None, "nothing declared a transport");
        assert!(shared_for(&argv, None));
        assert_eq!(shared_absent(declared_transport(&argv, None, None).unwrap_or(DEFAULT_TRANSPORT_SHARED)),
                   SharedAbsent::Wait, "BL_DAEMON=off + --share-vm attaches");
    }

    /// argv beats env beats config: BL_WARM applies only when argv names neither a
    /// transport nor a VM; a VM choice on argv is not a cold one.
    #[test]
    fn argv_beats_env_beats_config() {
        let (argv, w) = apply_env_knobs(&a(&["eval", "1"]), env_of(&[("BL_WARM", "off")]));
        assert!(w.is_empty());
        assert_eq!(declared_transport(&argv, None, Some(":warm \"start\"")), Some(Transport::Cold), "env beats config");
        let (argv, _) = apply_env_knobs(&a(&["--warm", "eval", "1"]), env_of(&[("BL_WARM", "off")]));
        assert_eq!(declared_transport(&argv, None, None), Some(Transport::Start), "argv beats env");
        for vm in ["--share-vm", "--own-vm"] {
            let (argv, _) = apply_env_knobs(&a(&[vm, "serve", "x.bl"]), env_of(&[("BL_WARM", "off")]));
            assert_eq!(argv, a(&[vm, "serve", "x.bl"]), "{vm} keeps its VM over BL_WARM=off");
        }
        let (argv, _) = apply_env_knobs(&a(&["--share-vm", "--cold", "eval", "1"]), env_of(&[("BL_WARM", "start")]));
        assert_eq!(declared_transport(&argv, None, None), Some(Transport::Cold), "argv's own --cold still wins");
        let (argv, _) = apply_env_knobs(&a(&["run", "x", "--", "--share-vm"]), env_of(&[("BL_WARM", "off")]));
        assert_eq!(argv[0], "--cold", "a program argument is not a VM choice");
        let (argv, _) = apply_env_knobs(&a(&["eval", "1"]), env_of(&[]));
        assert_eq!(argv, a(&["eval", "1"]), "no knob, no change");
    }

    /// In a service unit nothing declared means cold in the unit; an explicit VM
    /// choice or a declaration still decides.
    #[test]
    fn a_service_unit_runs_cold_unless_a_vm_is_declared() {
        let none = env_of(&[]);
        let unit = env_of(&[("INVOCATION_ID", "0123abcd")]);
        assert!(!in_unit(&none, None));
        assert!(in_unit(&unit, None), "INVOCATION_ID marks a unit");
        assert!(in_unit(&none, Some("0::/user.slice/user-1000.slice/user@1000.service/app.slice/knowledger-next.service\n")));
        assert!(!in_unit(&none, Some("0::/user.slice/user-1000.slice/session-3.scope\n")));
        assert!(!in_unit(&env_of(&[("INVOCATION_ID", " ")]), None));
        // no knob + INVOCATION_ID → cold in the unit
        let argv = a(&["serve", "app.bl"]);
        let declared = declared_transport(&argv, None, None);
        assert_eq!(declared, None);
        assert_eq!(unit_default(default_transport(false), false, false, in_unit(&unit, None)), Transport::Cold);
        assert_eq!(unit_default(Transport::Require, false, false, true), Transport::Cold, "a command-VM payload too");
        assert_eq!(unit_default(default_transport(false), false, false, false), default_transport(false), "outside a unit: unchanged");
        // INVOCATION_ID + --share-vm → attach (the shared path never asks unit_default for less)
        assert_eq!(unit_default(DEFAULT_TRANSPORT_SHARED, true, false, true), Transport::Attach);
        assert_eq!(shared_absent(unit_default(DEFAULT_TRANSPORT_SHARED, true, false, true)), SharedAbsent::Wait);
        // a lifecycle verb keeps its default
        assert_eq!(unit_default(Transport::Attach, false, true, true), Transport::Attach);
        // a declaration never reaches the default
        assert_eq!(declared_transport(&a(&["--warm", "serve", "x"]), None, None), Some(Transport::Start));
        assert_eq!(declared_transport(&argv, Some(":warm \"start\""), None), Some(Transport::Start));
    }

    /// Every knob in the table, set to a value it accepts, changes the command;
    /// set to one it does not (or retired), it warns. Nothing is silently ignored.
    #[test]
    fn every_knob_is_honoured_or_warned_about() {
        for (name, kind) in ENV_KNOBS {
            let good = match kind {
                KnobKind::Warm => "off",
                KnobKind::AttachTimeout | KnobKind::Idle => "5",
                KnobKind::Retired(_) => "anything",
            };
            let (argv, warnings) = apply_env_knobs(&a(&["eval", "1"]), env_of(&[(*name, good)]));
            match kind {
                KnobKind::Retired(_) => {
                    assert_eq!(warnings.len(), 1, "{name} is retired: it must say so");
                    assert!(warnings[0].contains(name));
                }
                _ => {
                    assert_ne!(argv, a(&["eval", "1"]), "{name}={good} must change the command");
                    assert!(warnings.is_empty(), "{name}={good}: {warnings:?}");
                }
            }
            if !matches!(kind, KnobKind::Retired(_)) {
                let (argv, warnings) = apply_env_knobs(&a(&["eval", "1"]), env_of(&[(*name, "nonsense")]));
                assert_eq!(argv, a(&["eval", "1"]), "{name}=nonsense changes nothing");
                assert_eq!(warnings.len(), 1, "{name}=nonsense must warn");
            }
        }
        let (argv, _) = apply_env_knobs(&a(&["eval", "1"]), env_of(&[("BL_ATTACH_TIMEOUT", "4"), ("BL_DAEMON_IDLE_SECONDS", "30")]));
        assert_eq!(attach_timeout(&argv), std::time::Duration::from_secs(4));
        assert_eq!(implicit_idle(&argv, None, None), 30);
    }
}
