//! Thin Rust bridge to the pure-Enchant, Loom-formatted `ec.cli` module.
//!
//! Embeds `priv/lib/ec/surface.bl`, `priv/lib/ec/surface/targets.bl`, and
//! `priv/std/ec/cli.ec` so help, JSON schema, typo suggestions, and `ec(1)`
//! man-page generation all run in Enchant via Loom (`ec.surface.targets/render-tui`)
//! with zero repo checkout required.

use crate::macro_eval::EvalRuntime;
use std::env;
use std::path::Path;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

const EMBEDDED_CLOJURE_STRING_BL: &str = r#"(ns clojure.string)
(defn join
  ([coll] (apply str coll))
  ([sep coll] (apply str (interpose sep coll))))
(defn replace [s match replacement]
  (String/replace (str s) (str match) (str replacement)))
(defn split [s sep]
  (String/split (str s) (str sep)))
(defn split-lines [s]
  (String/split (str s) "\n"))
(defn upper-case [s] (String/upcase (str s)))
(defn lower-case [s] (String/downcase (str s)))
(defn trim [s] (String/trim (str s)))
(defn starts-with? [s prefix] (String/starts_with? (str s) (str prefix)))
(defn includes? [s sub] (String/contains? (str s) (str sub)))
(defn blank? [s] (or (nil? s) (= "" (String/trim (str s)))))
"#;
const EMBEDDED_SURFACE_BL: &str = include_str!("../../priv/lib/ec/surface.bl");
const EMBEDDED_TARGETS_BL: &str = include_str!("../../priv/lib/ec/surface/targets.bl");
const EMBEDDED_CLI_EC: &str = include_str!("../../priv/std/ec/cli.ec");

/// Shared JSON string escaper used across CLI, tools, ecidx, verify, and workbench.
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

fn ec_str_lit(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn boot_cli_rt() -> Result<EvalRuntime, String> {
    let mut rt = EvalRuntime::new(true);
    rt.boot_standard_env(Path::new(""))?;
    rt.eval_source(EMBEDDED_CLOJURE_STRING_BL.as_bytes())?;
    rt.eval_source(EMBEDDED_SURFACE_BL.as_bytes())?;
    rt.eval_source(EMBEDDED_TARGETS_BL.as_bytes())?;
    rt.eval_source(EMBEDDED_CLI_EC.as_bytes())?;
    Ok(rt)
}

fn val_to_string(v: &crate::value::Value) -> String {
    let mut scratch = [0u8; 5];
    v.as_str(&mut scratch)
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("{}", v))
}

fn eval_cli_str(expr: &str) -> Result<String, String> {
    let mut rt = boot_cli_rt()?;
    let val = rt.eval_source(expr.as_bytes())?;
    Ok(val_to_string(&val))
}

fn eval_cli_result(expr: &str) -> Result<String, String> {
    let mut rt = boot_cli_rt()?;
    let val = rt.eval_source(expr.as_bytes())?;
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

pub fn print_version(cli: &str, json_mode: bool) {
    let expr = format!(
        "(ec.cli/render-version {} {} {})",
        ec_str_lit(cli),
        ec_str_lit(VERSION),
        if json_mode { "true" } else { "false" }
    );
    match eval_cli_str(&expr) {
        Ok(s) => println!("{}", s),
        Err(_) => {
            if json_mode {
                println!(
                    "{{\"name\":\"enchant-native\",\"cli\":\"{}\",\"version\":\"{}\",\"schema_version\":1}}",
                    json_escape(cli),
                    json_escape(VERSION)
                );
            } else {
                println!("{} {} (enchant-native)", cli, VERSION);
            }
        }
    }
}

pub fn print_root_help(cli: &str) {
    let expr = format!("(ec.cli/render-root-help {})", ec_str_lit(cli));
    match eval_cli_str(&expr) {
        Ok(s) => println!("{}", s),
        Err(e) => eprintln!("error rendering help: {}", e),
    }
}

pub fn print_command_help(cli: &str, cmd_name: &str) -> Result<(), String> {
    let expr = format!(
        "(ec.cli/render-command-help {} {})",
        ec_str_lit(cli),
        ec_str_lit(cmd_name)
    );
    let text = eval_cli_result(&expr)?;
    println!("{}", text);
    Ok(())
}

pub fn print_help_json(cli: &str, target: Option<&str>) -> Result<(), String> {
    let tgt = match target {
        Some(t) => ec_str_lit(t),
        None => "nil".to_string(),
    };
    let expr = format!(
        "(ec.cli/render-help-json {} {} {})",
        ec_str_lit(cli),
        ec_str_lit(VERSION),
        tgt
    );
    let text = eval_cli_result(&expr)?;
    println!("{}", text);
    Ok(())
}

pub fn render_man_page(cli: &str) -> String {
    let expr = format!(
        "(ec.cli/render-man-page {} {})",
        ec_str_lit(cli),
        ec_str_lit(VERSION)
    );
    eval_cli_str(&expr).unwrap_or_else(|e| format!(".\\\" error: {}\n", e))
}

pub fn format_unknown_command(cli: &str, unknown: &str) -> String {
    let expr = format!(
        "(ec.cli/format-unknown-command {} {})",
        ec_str_lit(cli),
        ec_str_lit(unknown)
    );
    eval_cli_str(&expr).unwrap_or_else(|_| {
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

    #[test]
    fn enchant_cli_typo_suggestions_and_json_work() {
        let msg = format_unknown_command("ec", "chekc");
        assert!(msg.contains("did you mean: ec check"), "got: {}", msg);

        let expr = "(ec.cli/render-help-json \"ec\" \"0.1.0\" \"ask\")";
        let j = eval_cli_result(expr).expect("help json");
        assert!(j.starts_with('{') && j.ends_with('}'));
        assert!(j.contains("\"name\":\"ask\""));
        assert!(j.contains("\"supports_json\":true"));
    }

    #[test]
    fn checked_in_man_page_matches_enchant_generator() {
        let generated = render_man_page("ec");
        assert!(generated.starts_with(".TH \"EC\" \"1\""));
        let checked_in = std::fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../docs/man/man1/ec.1"),
        )
        .expect("docs/man/man1/ec.1 must exist");
        assert_eq!(
            checked_in, generated,
            "docs/man/man1/ec.1 is out of sync — regenerate with `ec man -o docs/man/man1/ec.1`"
        );
    }
}
