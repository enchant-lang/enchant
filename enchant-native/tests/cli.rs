use std::path::Path;
use std::process::{Command, Output};

fn ec(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_enchant-native"))
        .env("ENCHANT_CLI_NAME", "ec")
        .args(args)
        .output()
        .expect("launch the Enchant CLI")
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
