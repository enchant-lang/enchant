use std::process::Command;

fn git(args: &[&str]) -> Option<String> {
    let out = Command::new("git").args(args).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn main() {
    for p in [
        "../runtime/bootstrap/core.ec",
        "../runtime/bootstrap/compat/host/core_ext.ec",
        "../runtime/bootstrap/compat/host/proc.ec",
        "../runtime/bootstrap/compat/host/beam_core.ec",
        "../runtime/bootstrap/compat/host/clojure_compat.ec",
        "../runtime/bootstrap/compat/host/beam_lazy.ec",
    ] {
        println!("cargo:rerun-if-changed={p}");
    }
    let mut version = env!("CARGO_PKG_VERSION").to_owned();
    // An exported release tree has no Git metadata. Watch linked worktree
    // HEAD and its shared branch ref so an incremental local build stays current.
    if std::path::Path::new("../.git").exists() {
        for name in [
            "HEAD",
            &git(&["symbolic-ref", "-q", "HEAD"]).unwrap_or_default(),
        ] {
            if !name.is_empty() {
                if let Some(path) = git(&["rev-parse", "--git-path", name]) {
                    println!("cargo:rerun-if-changed={path}");
                }
            }
        }
        if let Some(rev) = git(&["rev-parse", "--short=12", "HEAD"]) {
            version.push('-');
            version.push_str(&rev);
        }
        if let Some(full_rev) = git(&["rev-parse", "HEAD"]) {
            println!("cargo:rustc-env=EC_GIT_REV={full_rev}");
        } else {
            println!("cargo:rustc-env=EC_GIT_REV=");
        }
    } else {
        println!("cargo:rustc-env=EC_GIT_REV=");
    }
    println!("cargo:rustc-env=EC_BUILD_VERSION={version}");
}
