//! Source extension recognition and line-preserving literate extractor for
//! Enchant (`.ec`, `.ec.org`) and legacy Beam Lisp (`.bl`, `.bl.org`, `.bl.md`).

use std::path::Path;

/// Canonical source extensions recognized by Enchant (new `.ec`/`.ec.org` first,
/// followed by legacy `.bl`/`.bl.org`/`.bl.md`).
pub const SOURCE_EXTENSIONS: &[&str] = &[".ec", ".ec.org", ".bl", ".bl.org", ".bl.md"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceKind {
    Plain,
    LiterateOrg,
    LiterateMd,
}

pub fn source_kind(path: &Path) -> Option<SourceKind> {
    let s = path.to_str()?;
    if s.ends_with(".ec.org") || s.ends_with(".bl.org") {
        Some(SourceKind::LiterateOrg)
    } else if s.ends_with(".bl.md") || s.ends_with(".ec.md") {
        Some(SourceKind::LiterateMd)
    } else if s.ends_with(".ec") || s.ends_with(".bl") {
        Some(SourceKind::Plain)
    } else {
        None
    }
}

pub fn is_source_file(path: &Path) -> bool {
    source_kind(path).is_some()
}

/// Read raw bytes from disk and extract executable Enchant code if literate.
/// Prose rows become blank lines so 1-based line numbers remain exact!
pub fn load_source_bytes(path: &Path) -> Result<Vec<u8>, String> {
    let raw = std::fs::read(path).map_err(|e| format!("read {}: {}", path.display(), e))?;
    match source_kind(path).unwrap_or(SourceKind::Plain) {
        SourceKind::Plain => Ok(raw),
        SourceKind::LiterateOrg => Ok(extract_org_cells(&raw)),
        SourceKind::LiterateMd => Ok(extract_md_cells(&raw)),
    }
}

fn is_enchant_org_opener(trimmed: &str) -> bool {
    // Match lowercase `#+begin_src` (same discipline as BeamLisp.Loader/doc_source & bl.doc.spans)
    // for `enchant`, `ec`, `beam-lisp`, or `bl` language tags.
    let Some(rest) = trimmed.strip_prefix("#+begin_src") else {
        return false;
    };
    let lang = rest.split_whitespace().next().unwrap_or("");
    matches!(lang, "enchant" | "ec" | "beam-lisp" | "bl")
}

/// Extract executable cells from `.ec.org` / `.bl.org`, preserving line numbers.
pub fn extract_org_cells(raw: &[u8]) -> Vec<u8> {
    let text = String::from_utf8_lossy(raw);
    let mut out = Vec::with_capacity(raw.len());
    let mut in_cell = false;
    let mut skip_block_closer: Option<String> = None;

    for line in text.split('\n') {
        let trimmed = line.trim();
        let lower = trimmed.to_ascii_lowercase();

        if let Some(ref closer) = skip_block_closer {
            out.push(b'\n');
            if lower == *closer || lower.starts_with(closer.as_str()) {
                skip_block_closer = None;
            }
            continue;
        }

        if in_cell {
            if lower.starts_with("#+end_src") {
                in_cell = false;
                out.push(b'\n');
            } else {
                out.extend_from_slice(line.as_bytes());
                out.push(b'\n');
            }
            continue;
        }

        if is_enchant_org_opener(trimmed) {
            in_cell = true;
            out.push(b'\n');
        } else if lower.starts_with("#+begin:") {
            skip_block_closer = Some("#+end:".to_string());
            out.push(b'\n');
        } else if lower.starts_with("#+begin_") {
            if let Some(tag) = lower.split_whitespace().next() {
                skip_block_closer = Some(tag.replacen("#+begin_", "#+end_", 1));
            }
            out.push(b'\n');
        } else {
            out.push(b'\n');
        }
    }
    out
}

/// Extract executable cells from `.bl.md` / `.ec.md`, preserving line numbers.
pub fn extract_md_cells(raw: &[u8]) -> Vec<u8> {
    let text = String::from_utf8_lossy(raw);
    let mut out = Vec::with_capacity(raw.len());
    let mut in_cell = false;

    for line in text.split('\n') {
        let trimmed = line.trim();
        if in_cell {
            if trimmed == "```" {
                in_cell = false;
                out.push(b'\n');
            } else {
                out.extend_from_slice(line.as_bytes());
                out.push(b'\n');
            }
        } else if trimmed.starts_with("```enchant")
            || trimmed.starts_with("```ec")
            || trimmed.starts_with("```beam-lisp")
        {
            in_cell = true;
            out.push(b'\n');
        } else {
            out.push(b'\n');
        }
    }
    out
}
