//! Verify the installed libraries with the same reader and literate view as Smell.
//! Quoted data, comments and strings are intentionally outside the call audit.
#![allow(dead_code)]
#[path = "../packages/compiler/native/literate.rs"]
mod literate;
#[path = "../packages/compiler/native/reader.rs"]
mod reader;
#[path = "../packages/dev/native/smell.rs"]
mod smell;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
static FAILED: AtomicBool = AtomicBool::new(false);
use reader::{FormId, FormKind};
fn walk(a: &reader::ReaderArena, s: &[u8], i: FormId, p: &str) {
    match a.forms[i.0 as usize] {
        FormKind::Symbol(v) => {
            let n = a.slice_str(s, v);
            if n.starts_with("erlang/") {
                let offset = a.spans[i.0 as usize].start as usize;
                let line = 1 + s[..offset].iter().filter(|&&c| c == b'\n').count();
                eprintln!("{p}:{line} unresolved host symbol {n}");
                FAILED.store(true, Ordering::Relaxed);
            }
        }
        FormKind::Meta { target, .. } => walk(a, s, target, p),
        FormKind::List { start, len }
        | FormKind::Vector { start, len }
        | FormKind::Map { start, len }
        | FormKind::Set { start, len } => {
            let kids = a.child_slice(start, len);
            if matches!(a.forms[i.0 as usize], FormKind::List { .. }) {
                if let Some(k) = kids.first() {
                    if let FormKind::Symbol(v) = a.forms[k.0 as usize] {
                        let head = a.slice_str(s, v);
                        if head == "ec.core.functions/apply" && kids.len() == 4 {
                            let pos = a.spans[kids[1].0 as usize];
                            let start = pos.start as usize;
                            if &s[start..start + pos.len as usize] == b":erlang" {
                                let line = 1 + s[..start].iter().filter(|&&c| c == b'\n').count();
                                eprintln!("{p}:{line} unresolved :erlang dispatch");
                                FAILED.store(true, Ordering::Relaxed);
                            }
                        }
                        if matches!(head, "quote" | "comment") {
                            return;
                        }
                    }
                }
            }
            for k in kids {
                walk(a, s, *k, p)
            }
        }
        _ => (),
    }
}
fn inspect(f: &Path) -> std::io::Result<()> {
    if f.is_symlink() {
        return Ok(());
    }
    if f.is_dir() {
        for e in f.read_dir()? {
            inspect(&e?.path())?
        }
    } else if literate::is_source_file(f) {
        let raw = std::fs::read_to_string(f)?;
        if raw.contains("erlang/") || raw.contains(":erlang") {
            let s = smell::view(f, &raw);
            let mut a = reader::ReaderArena::new();
            let forms = reader::Reader::read_all(s.as_bytes(), &mut a).map_err(|e| {
                std::io::Error::other(format!("{} at byte {}: {}", f.display(), e.offset, e.msg))
            })?;
            for id in forms {
                walk(&a, s.as_bytes(), id, &f.to_string_lossy())
            }
        }
    }
    Ok(())
}
fn main() -> std::io::Result<()> {
    let paths = std::env::args_os().skip(1);
    if paths.len() == 0 {
        return Err(std::io::Error::other("expected source roots"));
    }
    for path in paths {
        inspect(Path::new(&path))?
    }
    if FAILED.load(Ordering::Relaxed) {
        std::process::exit(1)
    }
    Ok(())
}
