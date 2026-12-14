use std::path::Path;
use std::process::{Command, Output};

fn ec(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_enchant-native"))
        .env("ENCHANT_CORE", concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/bootstrap/core.ec"))
        .env("ENCHANT_CLI_NAME", "ec")
        .args(args)
        .output()
        .expect("launch the Enchant CLI")
}

#[test]
fn script_paths_forward_cli_flags_verbatim() {
    let dir = std::env::temp_dir().join(format!("ec-script-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    for name in ["hello.ec", "./hello"] {
        let path = dir.join(name);
        std::fs::write(&path, "#!/usr/bin/env ec\n(prn (ec.sys/argv))\n").unwrap();
        let result = Command::new(env!("CARGO_BIN_EXE_enchant-native"))
            .current_dir(&dir)
            .env("ENCHANT_CORE", concat!(env!("CARGO_MANIFEST_DIR"), "/bootstrap/core.ec"))
            .args([name, "--help", "--json", "--path", "a b", "--"])
            .output()
            .unwrap();
        std::fs::remove_file(path).unwrap();
        assert!(result.status.success(), "{}", String::from_utf8_lossy(&result.stderr));
        assert_eq!(String::from_utf8_lossy(&result.stdout).trim(),
                   r#"["--help" "--json" "--path" "a b" "--"]"#);
    }
    std::fs::remove_dir(dir).unwrap();
}

#[test]
fn enchant_cli_typo_suggestions_and_json_work() {
    let typo = ec(&["chekc"]);
    assert!(!typo.status.success());
    assert!(String::from_utf8_lossy(&typo.stderr).contains("did you mean: ec check"));

    let help = ec(&["help", "ask", "--json"]);
    assert!(help.status.success());
    let json = String::from_utf8(help.stdout).unwrap();
    assert!(json.trim().starts_with('{') && json.trim().ends_with('}'));
    assert!(json.contains("\"name\":\"ask\""));
    assert!(json.contains("\"supports_json\":true"));

    let update_help = ec(&["help", "update", "--json"]);
    assert!(update_help.status.success());
    let ujson = String::from_utf8(update_help.stdout).unwrap();
    assert!(ujson.contains("\"name\":\"update\""));
    assert!(ujson.contains("\"self-update\""));

    let bad_update = ec(&["update", "--not-a-real-flag"]);
    assert_eq!(bad_update.status.code(), Some(2));
}

#[test]
fn checked_in_man_page_matches_enchant_generator() {
    let man = ec(&["man"]);
    assert!(man.status.success());
    let generated = String::from_utf8(man.stdout).unwrap();
    assert!(generated.starts_with(".TH \"EC\" \"1\""));
    let checked_in = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../docs/man/man1/ec.1"),
    ).unwrap();
    assert_eq!(checked_in, generated);
}

#[test]
#[cfg(target_os = "linux")]
fn memory_pid_and_invalid_budgets() {
    let pid = std::process::id().to_string();
    let result = ec(&["mem", "--pid", &pid, "--interval-ms", "1", "--json"]);
    assert!(result.status.success());
    let report = String::from_utf8(result.stdout).unwrap();
    assert!(report.contains("\"schema\":\"ec.mem.v1\""));
    assert!(report.contains("\"swap-kib\":"));
    assert!(!report.contains("live-atoms"));
    for bad in ["live-atoms=0", "rss-kib=-1", "rss-kib", "unknown=0"] {
        assert!(!ec(&["mem", "--pid", &pid, "--max-growth", bad]).status.success());
    }
}

#[test]
#[cfg(target_os = "linux")]
fn memory_probe_gates_peak_even_after_release() {
    let dir = std::env::temp_dir().join(format!("ec-probe-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let path = dir.join("probe.ec");
    std::fs::write(&path, "(let [slot (atom nil)] (fn [] (if @slot (do (ec.atom/dispose! @slot) (reset! slot nil)) (reset! slot (atom 1)))))").unwrap();
    let run = |budget| ec(&["mem", "--probe", path.to_str().unwrap(), "--samples", "2",
                            "--warmup", "0", "--json", "--max-growth", budget]);
    let failed = run("live-atoms=0");
    let passed = run("live-atoms=1");
    std::fs::write(&path, "(defn risky [] (loop [] (atom 1) (gensym) (recur)))").unwrap();
    let lint = ec(&["lint", "--json", path.to_str().unwrap()]);
    std::fs::remove_file(path).unwrap();
    std::fs::remove_dir(dir).unwrap();
    let findings = String::from_utf8(lint.stdout).unwrap();
    assert!(findings.contains("memory/loop-cell"));
    assert!(findings.contains("memory/loop-gensym"));
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stdout).contains("\"exceeded\":{\"live-atoms\":0}"));
    assert!(passed.status.success());
}

#[test]
fn migration_preview_apply_check_and_guarded_undo() {
    let dir = std::env::temp_dir().join(format!("ec-migrate-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let path = dir.join("demo.ec");
    let original = "(ns demo (:require [ec.fs :as fs]))\n;; ec.fs\n";
    std::fs::write(&path, original).unwrap();
    let run = |args: &[&str]| Command::new(env!("CARGO_BIN_EXE_enchant-native"))
        .env("ENCHANT_CORE", concat!(env!("CARGO_MANIFEST_DIR"), "/../runtime/bootstrap/core.ec"))
        .current_dir(&dir).args(args).output().unwrap();
    let preview = run(&["migrate", "--to", "native-v1", "--json"]);
    assert!(preview.status.success());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
    assert!(!run(&["migrate", "--to", "native-v1", "--check"]).status.success());
    let applied = run(&["migrate", "--to", "native-v1", "--apply", "--json"]);
    assert!(applied.status.success());
    let json = String::from_utf8(applied.stdout).unwrap();
    let receipt = json.split("\"receipt\":\"").nth(1).unwrap().split('"').next().unwrap();
    let updated = std::fs::read_to_string(&path).unwrap();
    assert_eq!(updated, original.replacen("ec.fs", "ec.io.files", 1));
    assert!(run(&["migrate", "--to", "native-v1", "--check"]).status.success());
    std::fs::write(&path, ";; user edit").unwrap();
    assert!(!run(&["migrate", "--undo", receipt]).status.success());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), ";; user edit");
    std::fs::write(&path, updated).unwrap();
    assert!(run(&["migrate", "--undo", receipt]).status.success());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn test_files_release_cyclic_atoms_before_the_next_realm() {
    let dir = std::env::temp_dir().join(format!("ec-test-realms-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let probe = dir.join("b_test.ec");
    std::fs::write(dir.join("a_test.ec"), "(let [a (atom nil)] (reset! a a) nil)").unwrap();
    std::fs::write(&probe, r#"(println (str "probe-live=" (:live-atoms (ec.mem/stats))))"#).unwrap();
    let measure = |path: &Path| {
        let result = ec(&["test", path.to_str().unwrap(), "--serial", "-v"]);
        assert!(result.status.success(), "{result:?}");
        let output = String::from_utf8(result.stdout).unwrap();
        output.lines().find_map(|line| line.strip_prefix("probe-live="))
            .expect("test file ran").trim().parse::<usize>().unwrap()
    };
    let baseline = measure(&probe);
    let after_cycle = measure(&dir);
    std::fs::remove_dir_all(dir).unwrap();
    assert_eq!(after_cycle, baseline);
}
