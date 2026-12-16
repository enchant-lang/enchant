//! Thin Rust bridge to the pure-Enchant, Loom-formatted `dev.cli` module.
//!
//! Embeds `packages/ui/src/render/engine/surface.ec`, `packages/ui/src/render/engine/surface/targets.ec`, and
//! `packages/dev/src/cli.ec` so help, JSON schema, typo suggestions, and `ec(1)`
//! man-page generation all run in Enchant via Loom (`ui.render.engine.surface.targets/render-tui`)
//! with zero repo checkout required.

use crate::macro_eval::EvalRuntime;
use std::env;
use std::path::Path;

pub const VERSION: &str = env!("EC_BUILD_VERSION");

const EMBEDDED_CLOJURE_STRING: &str = include_str!("../../ec/lib/clojure/string.ec");
const EMBEDDED_SURFACE_BL: &str = include_str!("../../ui/src/render/engine/surface.ec");
const EMBEDDED_TARGETS_BL: &str = include_str!("../../ui/src/render/engine/surface/targets.ec");
const INSTALL: &[u8] = include_bytes!("../src/install.ec");
const EMBEDDED_CLI_EC: &str = include_str!("../src/cli.ec");

/// Shared JSON string escaper used across CLI, tools, ecidx, verify, and development commands.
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

fn cli_cache_key() -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    let mut mix = |chunk: &[u8]| {
        for &b in chunk {
            h ^= b as u64;
            h = h.wrapping_mul(0x100000001b3);
        }
    };
    let compat_override = env::var_os("ENCHANT_COMPAT_EC").and_then(|path| std::fs::read(path).ok());
    mix(crate::ecimg::MAGIC.as_slice());
    mix(crate::macro_eval::EMBEDDED_CORE_BL);
    if let Some(bytes) = compat_override.as_deref() {
        mix(bytes);
    } else {
        for &(_, src) in crate::macro_eval::EMBEDDED_COMPAT_MODULES {
            mix(src.as_bytes());
        }
        mix(crate::macro_eval::EMBEDDED_BEAM_LAZY_EC.as_bytes());
    }
    for chunk in [
        include_bytes!("../../ec/src/core/time.ec").as_slice(),
        include_bytes!("../../datom/src/wal.ec").as_slice(),
        EMBEDDED_CLOJURE_STRING.as_bytes(),
        EMBEDDED_SURFACE_BL.as_bytes(),
        EMBEDDED_TARGETS_BL.as_bytes(),
        INSTALL,
        EMBEDDED_CLI_EC.as_bytes(),
    ] {
        mix(chunk);
    }
    h
}

fn cli_cache_path() -> std::path::PathBuf {
    let base = env::var_os("XDG_CACHE_HOME")
        .map(std::path::PathBuf::from)
        .or_else(|| env::var_os("HOME").map(|h| std::path::PathBuf::from(h).join(".cache")))
        .unwrap_or_else(env::temp_dir);
    base.join("enchant")
        .join(format!("ec-cli-{:016x}.ecimg", cli_cache_key()))
}

fn boot_cli_rt() -> Result<EvalRuntime, String> {
    let cache_p = cli_cache_path();
    if let Ok(bytes) = std::fs::read(&cache_p) {
        if let Ok(rt) = crate::ecimg::load_ecimg(&bytes) {
            return Ok(rt);
        }
    }
    // Cold macro expansion needs the compiler stack even when called by a small host thread.
    std::thread::Builder::new()
        .name("ec-cli-compiler".into())
        .stack_size(32 * 1024 * 1024)
        .spawn(move || compile_cli_rt(&cache_p))
        .map_err(|e| e.to_string())?
        .join()
        .map_err(|_| "CLI compiler thread panicked".to_string())?
}

fn compile_cli_rt(cache_path: &Path) -> Result<EvalRuntime, String> {
    let mut rt = EvalRuntime::new(true);
    rt.boot_standard_env(Path::new(""))?;
    rt.eval_source(EMBEDDED_CLOJURE_STRING.as_bytes())?;
    rt.eval_source(EMBEDDED_SURFACE_BL.as_bytes())?;
    rt.eval_source(EMBEDDED_TARGETS_BL.as_bytes())?;
    rt.eval_source(INSTALL)?;
    rt.eval_source(EMBEDDED_CLI_EC.as_bytes())?;
    // Best-effort persist precompiled snapshot for sub-2ms subsequent invocations
    let opts = crate::ecimg::ImageOptions {
        shake: true,
        roots: vec![
            "dev.install/destinations".into(),
            "dev.install/receipt".into(),
            "dev.cli/render-root-help".into(),
            "dev.cli/print-root-help!".into(),
            "dev.cli/render-command-help".into(),
            "dev.cli/print-command-help!".into(),
            "dev.cli/render-help-json".into(),
            "dev.cli/render-version".into(),
            "dev.cli/render-man-page".into(),
            "dev.cli/format-unknown-command".into(),
        ],
        ..crate::ecimg::ImageOptions::default()
    };
    if let Ok((bytes, _)) = crate::ecimg::save_ecimg_with_options(&mut rt, &opts) {
        let _ = crate::install::write_atomic(cache_path, &bytes, false);
        return crate::ecimg::load_ecimg(&bytes);
    }
    Ok(rt)
}

pub(crate) fn val_to_string(v: &crate::value::Value) -> String {
    let mut scratch = [0u8; 5];
    v.as_str(&mut scratch)
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("{}", v))
}

pub(crate) fn call_cli_fn(sym: &str, args: &[crate::value::Value]) -> Result<crate::value::Value, String> {
    let mut rt = boot_cli_rt()?;
    let f = rt
        .resolve_symbol(crate::value::intern_atom(sym))
        .ok_or_else(|| format!("dev.cli symbol not found: {}", sym))?;
    rt.apply_value(&f, args)
}

fn call_cli_str(sym: &str, args: &[crate::value::Value]) -> Result<String, String> {
    let val = call_cli_fn(sym, args)?;
    Ok(val_to_string(&val))
}

fn call_cli_result(sym: &str, args: &[crate::value::Value]) -> Result<String, String> {
    let val = call_cli_fn(sym, args)?;
    let ok = val.map_get(&crate::value::Value::keyword("ok")).is_truthy();
    if ok {
        let text_v = val.map_get(&crate::value::Value::keyword("text"));
        Ok(val_to_string(&text_v))
    } else {
        let err_v = val.map_get(&crate::value::Value::keyword("error"));
        Err(val_to_string(&err_v))
    }
}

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

fn append_update_json_field(cli: &str, json: String) -> String {
    let Some(u) = crate::install::cached_update_info() else {
        return json;
    };
    let trimmed = json.trim_end();
    let Some(prefix) = trimmed.strip_suffix('}') else {
        return json;
    };
    let cmd = format!("{cli} update");
    format!(
        "{prefix},\"update_available\":{{\"latest_tag\":\"{}\",\"latest_rev\":\"{}\",\"current_version\":\"{}\",\"release_url\":\"{}\",\"command\":\"{}\"}}}}",
        json_escape(&u.latest_tag),
        json_escape(&u.latest_rev),
        json_escape(&u.current_version),
        json_escape(&u.release_url),
        json_escape(&cmd),
    )
}

pub fn print_version(cli: &str, json_mode: bool) {
    use crate::value::Value;
    match call_cli_str(
        "dev.cli/render-version",
        &[Value::string(cli), Value::string(VERSION), Value::bool(json_mode)],
    ) {
        Ok(s) => {
            if json_mode {
                println!("{}", append_update_json_field(cli, s));
            } else {
                println!("{}", s);
            }
        }
        Err(_) => {
            if json_mode {
                let raw = format!(
                    "{{\"name\":\"enchant-native\",\"cli\":\"{}\",\"version\":\"{}\",\"schema_version\":1}}",
                    json_escape(cli),
                    json_escape(VERSION)
                );
                println!("{}", append_update_json_field(cli, raw));
            } else {
                println!("{} {} (enchant-native)", cli, VERSION);
            }
        }
    }
}

pub fn print_root_help(cli: &str) {
    use crate::value::Value;
    if let Err(e) = call_cli_fn("dev.cli/print-root-help!", &[Value::string(cli)]) {
        eprintln!("error rendering help: {}", e);
    }
}

pub fn print_command_help(cli: &str, cmd_name: &str) -> Result<(), String> {
    use crate::value::Value;
    let _ = call_cli_result(
        "dev.cli/print-command-help!",
        &[Value::string(cli), Value::string(cmd_name)],
    )?;
    Ok(())
}

pub fn print_help_json(cli: &str, target: Option<&str>) -> Result<(), String> {
    use crate::value::Value;
    let tgt = match target {
        Some(t) => Value::string(t),
        None => Value::nil(),
    };
    let text = call_cli_result(
        "dev.cli/render-help-json",
        &[Value::string(cli), Value::string(VERSION), tgt],
    )?;
    if target.is_none() {
        println!("{}", append_update_json_field(cli, text));
    } else {
        println!("{}", text);
    }
    Ok(())
}

pub fn render_man_page(cli: &str) -> String {
    use crate::value::Value;
    call_cli_str(
        "dev.cli/render-man-page",
        &[Value::string(cli), Value::string(env!("CARGO_PKG_VERSION"))],
    )
    .unwrap_or_else(|e| format!(".\\\" error: {}\n", e))
}

pub fn format_unknown_command(cli: &str, unknown: &str) -> String {
    use crate::value::Value;
    call_cli_str(
        "dev.cli/format-unknown-command",
        &[Value::string(cli), Value::string(unknown)],
    )
    .unwrap_or_else(|_| {
        format!(
            "unknown command '{}'\n\nRun '{} --help' to list all commands.",
            unknown, cli
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn help_flag_respects_double_dash() {
        let before = vec!["script.ec".into(), "--help".into()];
        assert!(has_help_flag(&before));

        let after = vec!["script.ec".into(), "--".into(), "--help".into()];
        assert!(!has_help_flag(&after));
    }

}
